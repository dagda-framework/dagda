# Background Tasks: Task Pool and Latest-Wins Requests

`dagda/sdlhost` provides a small shared background **task pool** and a **latest-wins request helper** (`#160`) so applications can move expensive work (searching, parsing, filtering, I/O) off the host thread without managing their own threads, queues, shutdown joins, or stale-result guards.

[`examples/filter-search`](../examples/filter-search/main.odin) shows a live filter field over 100,000 rows using `Latest_Request` and a virtual scroll list.

## Host-Thread Rules

Dagda's host-thread rules apply strictly to background tasks:

- **`Task_Work`** runs on a worker thread off the host thread. It **must never** touch SDL, the `Host`, or borrowed `App` / `View` / `Canvas` slices. Read immutable or job-owned inputs from `job`, write outputs into `job`, and check `sdlhost.task_is_canceled(cancel)` periodically during long work.
- **`Task_Deliver`** runs on the **host thread** after `Task_Work` finishes (unless the task was canceled, superseded, or dropped during shutdown). Update your app model here and return `true` to request one coalesced frame rebuild, or `false` if no visual state changed.
- **`Task_Cleanup`** runs on the **host thread** once the task's lifecycle ends — immediately after `Task_Deliver` on normal completion, or directly (without `Task_Deliver`) if the task was canceled, superseded, or dropped during shutdown. Free `job` and any buffers it still owns here.
- **Cross-thread allocations (`task_allocator()`):** Worker threads run with `runtime.default_context()`, so `context.allocator` inside `Task_Work` is `sdlhost.task_allocator()` (`runtime.heap_allocator()`). Allocate buffers created on a worker thread (or shared across host and worker) with `sdlhost.task_allocator()` and free them with it in `Task_Deliver` / `Task_Cleanup` so memory-tracking builds (`ODIN_TEST_FAIL_ON_BAD_MEMORY=true`) never see an allocator mismatch.
- **Panics and error handling:** Because workers run with `runtime.default_context()`, there is no panic recovery across threads — a `panic` or failed `assert` in `Task_Work` aborts the process. Return recoverable errors through fields on the `job` struct and handle them on the host thread in `Task_Deliver`.

## Shared Task Pool

Each live host window owns a lazily-created shared `Task_Pool` bounded to `TASK_POOL_DEFAULT_WORKERS` (4) worker threads:

- **Zero overhead when unused:** No worker threads are spawned and no pool memory is allocated until the first task (or asynchronous image decode) is submitted.
- **Coalesced delivery:** Completed tasks wake the host through the same coalesced wake mechanism as `sdlhost.request_rebuild`. Multiple completions arriving before the host wakes are drained together on the host thread and produce at most **one** frame rebuild and present.
- **Clean shutdown:** When `sdlhost.run` returns (or a window closes in `sdlhost.run_multi`), the host marks its pool closing, sets cooperative cancellation on running tasks, **joins every worker thread cleanly**, and runs `Task_Cleanup` on the host thread for all queued or undelivered tasks before returning. Any read-only data owned by the caller (such as a 100,000-row table freed after `sdlhost.run` returns) is guaranteed not to be accessed by workers after `run` returns. Tasks cannot be re-submitted from `Task_Cleanup` during teardown (`submit_task` returns `0`).
- **Shared with image decoding:** Asynchronous image decodes (`Image_Source.async = true`) and async SVG rasterizations (`#343`, `#344`) share the window's task pool rather than spawning a separate thread pool. Decodes are queued ahead of queued app tasks so a backlog of queued app work does not starve them, **but long-running app jobs that occupy all workers and ignore `task_is_canceled` can still delay image decodes** until a worker becomes free. Poll `task_is_canceled(cancel)` regularly in long jobs.

### Submitting a one-off task

Call `sdlhost.submit_task` from any host-thread callback (`App.on_ready`, `App.handle`, `App.on_key`, `text_edit.on_commit`, timer callbacks, `Task_Deliver`, etc.):

```odin
My_Job :: struct {
	input:  int,
	result: int,
}

my_work :: proc(raw: rawptr, cancel: ^sdlhost.Task_Cancel) {
	j := (^My_Job)(raw)
	if sdlhost.task_is_canceled(cancel) {
		return
	}
	j.result = j.input * 2
}

my_deliver :: proc(user_data: rawptr, raw: rawptr) -> bool {
	app := (^App_State)(user_data)
	j := (^My_Job)(raw)
	app.answer = j.result
	return true // trigger one frame rebuild
}

my_cleanup :: proc(_: rawptr, raw: rawptr) {
	free((^My_Job)(raw))
}

// On the host thread:
job := new(My_Job)
job.input = 21
id := sdlhost.submit_task({
	work      = my_work,
	deliver   = my_deliver,
	cleanup   = my_cleanup,
	user_data = app,
	job       = job,
})
if id == 0 {
	free(job) // submission failed; caller retains ownership
}
```

Cancel an in-flight or queued task with `sdlhost.cancel_task(id)`:
- If still queued, the task is removed and `Task_Cleanup` runs immediately on the host thread (`Task_Work` never runs).
- If currently running on a worker, its `Task_Cancel` flag is set atomically and `Task_Deliver` is skipped when it finishes (`Task_Cleanup` still runs on the host thread).

For custom worker bounds or standalone tests without an SDL window, use `sdlhost.Task_Pool` directly:
- `task_pool_init(&pool, max_workers)` (bounded to `1..=TASK_POOL_MAX_WORKERS`)
- `task_pool_submit(&pool, spec) -> Task_Id`
- `task_pool_cancel(&pool, id) -> bool`
- `task_pool_drain(&pool) -> (need_rebuild: bool)`
- `task_pool_busy(&pool) -> bool`
- `task_pool_wait(&pool, timeout) -> bool`
- `task_pool_destroy(&pool)`

## Latest-Wins Requests (`Latest_Request`)

Interactive search and filter fields fire on every keystroke. `sdlhost.Latest_Request` coordinates a stream of superseding requests so stale answers never overwrite newer ones:

1. **Optional debouncing (`debounce_ms`):** Uses the window's host clock (`sdlhost.set_timer` / `cancel_timer`), so rapid keystrokes coalesce before submitting to the pool — and work deterministically under `--driven-clock` (`#164`). Set `debounce_ms = 0` to submit immediately on every call.
2. **Monotonic generation counter:** Every `latest_request_submit` increments the request's generation. Any completion whose generation does not match the latest generation is dropped without calling `Task_Deliver`, even if an older slow worker finishes out of order after a newer fast worker.
3. **Cooperative cancellation:** Submitting a newer request immediately cancels any previously staged debounce payload (running `Task_Cleanup` right away) and cancels any previous in-flight pool task (setting its `Task_Cancel` flag so cooperative workers stop early).

### Usage

```odin
App_State :: struct {
	search: sdlhost.Latest_Request,
	// ...
}

// Setup (before sdlhost.run):
sdlhost.latest_request_init(&app.search, {debounce_ms = 30})
defer sdlhost.latest_request_destroy(&app.search)

// On every keystroke (host thread, e.g. text_edit.on_commit):
job := make_filter_job(app, new_query)
_, ok := sdlhost.latest_request_submit(&app.search, {
	work      = filter_work,
	deliver   = filter_deliver,
	cleanup   = filter_cleanup,
	user_data = app,
	job       = job,
})
if !ok {
	free(job)
}
```

Helper queries and lifecycle (host thread only):
- `sdlhost.latest_request_pending(&app.search) -> bool`: `true` while a request is debouncing or running on the pool (useful for displaying a `"Filtering..."` status indicator). Automatically clears to `false` when delivered, canceled, or dropped on window/pool close.
- `sdlhost.latest_request_generation(&app.search) -> u64`: the latest submitted generation.
- `sdlhost.latest_request_cancel(&app.search)`: cancels any staged or in-flight request on its recorded host/pool without destroying `app.search`. Safe across windows in `run_multi`, and a no-op once the bound window has closed.
- `sdlhost.latest_request_destroy(&app.search)`: cancels pending/in-flight work and releases internal state. Safe to call either while the host is running or after `sdlhost.run` / window close returns.
- **Failure handling:** `latest_request_submit` validates the target host/pool and schedules the debounce timer (or submits immediately) *before* canceling or superseding the previous request, so a failed submit leaves the prior request intact and returns `(0, false)`. If a debounced request later fails to dispatch when its debounce timer fires, the optional `Latest_Request_Config.on_fail` callback runs on the host thread before `Task_Cleanup` (and even without `on_fail`, the host requests a frame rebuild so pending indicators clear).

## Example and Verification

[`examples/filter-search`](../examples/filter-search/main.odin) filters 100,000 rows in a virtual scroll list as you type. Its end-to-end test drives rapid keystrokes through `--control-stdin`, verifies exact match counts and stable row IDs, measures typing latency and frame gaps to prove the host thread never blocks, tests out-of-order slow workers that finish after newer queries to verify stale results are dropped, and verifies debounce coalescing and clean shutdown:

```sh
SDL_VIDEODRIVER=dummy python3 examples/filter-search/tests/e2e_filter_search.py
SDL_VIDEODRIVER=dummy DAGDA_DAMAGE_CHECK=1 python3 examples/filter-search/tests/e2e_filter_search.py
```
