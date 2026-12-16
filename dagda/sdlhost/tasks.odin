package sdlhost

import "base:runtime"
import "core:sync"
import "core:thread"
import "core:time"

// Background task pool and latest-wins request helper (#160).
//
// Host-thread rule (AGENTS.md):
//   - Task_Work runs on a bounded worker thread pool off the host thread.
//     It MUST NEVER touch SDL, the Host, or borrowed App/View/Canvas slices.
//     Its context.allocator is task_allocator() (runtime.heap_allocator()).
//   - Task_Deliver and Task_Cleanup ALWAYS run on the host thread.
//     When one or more delivered tasks return true, the host performs one
//     coalesced frame rebuild and present.
//   - When sdlhost.run (or a window in sdlhost.run_multi) exits, the host
//     marks its shared task pool closing, signals cooperative cancellation on
//     running tasks, joins every worker thread cleanly, and runs Task_Cleanup
//     on the host thread for all undelivered tasks before returning.
//
// Zero overhead when unused: the host creates its shared Task_Pool lazily on
// the first submitted task (or async image decode). Apps that submit no tasks
// spawn zero worker threads and do no per-frame task work.

TASK_POOL_DEFAULT_WORKERS :: 4
TASK_POOL_MAX_WORKERS     :: 16

Task_Id :: distinct u64

// Task_Cancel is a cooperative cancellation flag owned by the pool for the
// duration of one Task_Work invocation. Workers poll task_is_canceled(cancel)
// periodically and return early when true. Never retain this pointer after
// Task_Work returns.
Task_Cancel :: struct {
	flag: bool,
}

// task_is_canceled reports whether cancellation or pool shutdown has been
// requested for the running task. Safe to call from any thread.
task_is_canceled :: proc(cancel: ^Task_Cancel) -> bool {
	if cancel == nil {
		return false
	}
	return sync.atomic_load_explicit(&cancel.flag, .Acquire)
}

// task_allocator returns the thread-safe allocator used by Task_Work threads
// (runtime.heap_allocator()). Allocate cross-thread result buffers with this
// allocator and free them with it in Task_Cleanup / Task_Deliver so memory
// tracking (ODIN_TEST_FAIL_ON_BAD_MEMORY) never sees an allocator mismatch.
task_allocator :: proc() -> runtime.Allocator {
	return runtime.heap_allocator()
}

// Task_Work runs on a pool worker thread. Read inputs from job, write results
// into job, and poll task_is_canceled(cancel) during long work. Never touch
// SDL or host-owned borrowed arrays.
Task_Work :: #type proc(job: rawptr, cancel: ^Task_Cancel)

// Task_Deliver runs on the host thread after Task_Work finishes unless the
// task was canceled, superseded, or dropped during shutdown. Return true to
// request a frame rebuild, or false if no visible state changed.
Task_Deliver :: #type proc(user_data: rawptr, job: rawptr) -> bool

// Task_Cleanup runs on the host thread once the task finishes its lifecycle:
// immediately after Task_Deliver on normal completion, or directly (without
// Task_Deliver) if canceled, superseded, or dropped during shutdown.
Task_Cleanup :: #type proc(user_data: rawptr, job: rawptr)

// Task_Spec describes one unit of background work submitted to a Task_Pool.
Task_Spec :: struct {
	work:      Task_Work,
	deliver:   Task_Deliver,
	cleanup:   Task_Cleanup,
	user_data: rawptr, // passed to deliver and cleanup on the host thread (never to work)
	job:       rawptr, // isolated task payload passed to work, deliver, and cleanup
}

@(private = "file")
Task_Node :: struct {
	id:      Task_Id,
	spec:    Task_Spec,
	cancel:  Task_Cancel,
	dropped: bool,
}

// Task_Pool manages a bounded set of lazily-started worker threads and a
// host-thread completion queue. Call task_pool_init before use (or use the
// host's shared pool via submit_task) and task_pool_destroy to join all
// workers and release all resources cleanly.
Task_Pool :: struct {
	initialized:     bool,
	closing:         bool,
	in_drain:        bool,
	max_workers:     int,
	started_workers: int,
	next_id:         Task_Id,
	rebuild:         Rebuild_Handle,
	on_wake:         proc(data: rawptr),
	on_wake_data:    rawptr,
	host_allocator:  runtime.Allocator,
	mu:              sync.Mutex,
	cond:            sync.Cond,
	idle_cond:       sync.Cond,
	pending:         [dynamic]^Task_Node,
	running:         [dynamic]^Task_Node,
	done:            [dynamic]^Task_Node,
	workers:         [dynamic]^thread.Thread,
}

// Host_Tasks holds a Host window's lazily-allocated shared task pool.
@(private = "package")
Host_Tasks :: struct {
	pool: ^Task_Pool,
}

@(private = "file")
active_task_host :: proc() -> ^Host {
	if dispatch_host != nil {
		return dispatch_host
	}
	return callback_host
}

// task_pool_init prepares a Task_Pool with at most max_workers worker threads
// (clamped to 1..=TASK_POOL_MAX_WORKERS). No OS threads are spawned until the
// first task is submitted. Must be paired with task_pool_destroy on the same
// thread.
task_pool_init :: proc(
	p: ^Task_Pool,
	max_workers := TASK_POOL_DEFAULT_WORKERS,
	rebuild := Rebuild_Handle{},
	on_wake: proc(data: rawptr) = nil,
	on_wake_data: rawptr = nil,
) {
	if p == nil || p.initialized {
		return
	}
	heap := runtime.heap_allocator()
	mw := max_workers
	if mw <= 0 {
		mw = TASK_POOL_DEFAULT_WORKERS
	}
	mw = clamp(mw, 1, TASK_POOL_MAX_WORKERS)
	p^ = {
		initialized    = true,
		max_workers    = mw,
		rebuild        = rebuild,
		on_wake        = on_wake,
		on_wake_data   = on_wake_data,
		host_allocator = context.allocator,
		pending        = make([dynamic]^Task_Node, heap),
		running        = make([dynamic]^Task_Node, heap),
		done           = make([dynamic]^Task_Node, heap),
		workers        = make([dynamic]^thread.Thread, 0, mw, context.allocator),
	}
}

@(private = "file")
task_pool_worker :: proc(data: rawptr) {
	p := (^Task_Pool)(data)
	for {
		sync.mutex_lock(&p.mu)
		for !p.closing && len(p.pending) == 0 {
			sync.cond_wait(&p.cond, &p.mu)
		}
		if p.closing {
			sync.mutex_unlock(&p.mu)
			return
		}
		node := p.pending[0]
		ordered_remove(&p.pending, 0)
		_, _ = append(&p.running, node)
		sync.mutex_unlock(&p.mu)

		if !task_is_canceled(&node.cancel) {
			node.spec.work(node.spec.job, &node.cancel)
		}
		free_all(context.temp_allocator)

		sync.mutex_lock(&p.mu)
		for r, i in p.running {
			if r == node {
				unordered_remove(&p.running, i)
				break
			}
		}
		_, _ = append(&p.done, node)
		closing := p.closing
		rebuild := p.rebuild
		on_wake := p.on_wake
		on_wake_data := p.on_wake_data
		if len(p.pending) == 0 && len(p.running) == 0 {
			sync.cond_broadcast(&p.idle_cond)
		}
		sync.mutex_unlock(&p.mu)

		if !closing {
			if rebuild.id != 0 {
				_ = rebuild_post_tasks(rebuild)
			}
			if on_wake != nil {
				on_wake(on_wake_data)
			}
		}
	}
}

// task_pool_submit queues spec on p and lazily starts a worker thread if all
// existing workers are busy and started_workers < max_workers. Returns 0 when
// submission fails (p uninitialized/closing, spec.work == nil, allocation or
// first worker thread creation failure); on failure spec.cleanup is NOT called
// and the caller retains ownership of spec.job.
// Must be called on the host thread.
task_pool_submit :: proc(p: ^Task_Pool, spec: Task_Spec) -> Task_Id {
	if p == nil || !p.initialized || spec.work == nil {
		return 0
	}
	heap := runtime.heap_allocator()
	node, nerr := new(Task_Node, heap)
	if nerr != nil {
		return 0
	}

	sync.mutex_lock(&p.mu)
	if p.closing {
		sync.mutex_unlock(&p.mu)
		free(node, heap)
		return 0
	}
	p.next_id += 1
	id := p.next_id
	node^ = {
		id   = id,
		spec = spec,
	}
	if _, aerr := append(&p.pending, node); aerr != nil {
		sync.mutex_unlock(&p.mu)
		free(node, heap)
		return 0
	}
	need_worker := p.started_workers < p.max_workers && p.started_workers <= len(p.running) + len(p.pending) - 1
	if need_worker {
		p.started_workers += 1
	}
	sync.cond_signal(&p.cond)
	sync.mutex_unlock(&p.mu)

	if need_worker {
		prev_alloc := context.allocator
		context.allocator = p.host_allocator
		t := thread.create_and_start_with_data(p, task_pool_worker, runtime.default_context(), self_cleanup = false)
		context.allocator = prev_alloc
		if t != nil {
			// Capacity was reserved to max_workers in task_pool_init.
			_, _ = append(&p.workers, t)
		} else {
			sync.mutex_lock(&p.mu)
			p.started_workers -= 1
			have_workers := p.started_workers > 0
			removed := false
			if !have_workers {
				for q, i in p.pending {
					if q == node {
						ordered_remove(&p.pending, i)
						removed = true
						break
					}
				}
			}
			sync.mutex_unlock(&p.mu)
			if !have_workers {
				if removed {
					free(node, heap)
				}
				return 0
			}
		}
	}
	return id
}

// task_pool_cancel cancels a queued, running, or completed-but-undelivered
// task. Queued tasks are removed and cleaned up immediately on the host
// thread; running tasks receive a cooperative cancel signal and will skip
// Task_Deliver when they complete; undelivered completed tasks are marked
// dropped so Task_Deliver is skipped.
// Returns true if id matched a known task. Must be called on the host thread.
task_pool_cancel :: proc(p: ^Task_Pool, id: Task_Id) -> bool {
	if p == nil || !p.initialized || id == 0 {
		return false
	}
	heap := runtime.heap_allocator()
	sync.mutex_lock(&p.mu)
	for node, i in p.pending {
		if node.id == id {
			ordered_remove(&p.pending, i)
			if len(p.pending) == 0 && len(p.running) == 0 {
				sync.cond_broadcast(&p.idle_cond)
			}
			sync.mutex_unlock(&p.mu)
			if node.spec.cleanup != nil {
				node.spec.cleanup(node.spec.user_data, node.spec.job)
			}
			free(node, heap)
			return true
		}
	}
	for node in p.running {
		if node.id == id {
			sync.atomic_store_explicit(&node.cancel.flag, true, .Release)
			node.dropped = true
			sync.mutex_unlock(&p.mu)
			return true
		}
	}
	for node in p.done {
		if node.id == id {
			sync.atomic_store_explicit(&node.cancel.flag, true, .Release)
			node.dropped = true
			sync.mutex_unlock(&p.mu)
			return true
		}
	}
	sync.mutex_unlock(&p.mu)
	return false
}

// task_pool_drain delivers all currently completed tasks on the host thread
// and runs their cleanup callbacks. Returns true if at least one delivered
// task requested a frame rebuild. Must be called on the host thread.
task_pool_drain :: proc(p: ^Task_Pool) -> (need_rebuild: bool) {
	if p == nil || !p.initialized || p.in_drain {
		return false
	}
	p.in_drain = true
	defer p.in_drain = false

	heap := runtime.heap_allocator()
	sync.mutex_lock(&p.mu)
	budget := len(p.done)
	sync.mutex_unlock(&p.mu)

	for _ in 0 ..< budget {
		sync.mutex_lock(&p.mu)
		if len(p.done) == 0 {
			sync.mutex_unlock(&p.mu)
			break
		}
		node := p.done[0]
		ordered_remove(&p.done, 0)
		dropped := node.dropped || sync.atomic_load_explicit(&node.cancel.flag, .Acquire)
		sync.mutex_unlock(&p.mu)

		if !dropped && node.spec.deliver != nil {
			if node.spec.deliver(node.spec.user_data, node.spec.job) {
				need_rebuild = true
			}
		}
		if node.spec.cleanup != nil {
			node.spec.cleanup(node.spec.user_data, node.spec.job)
		}
		free(node, heap)
	}
	return need_rebuild
}

// task_pool_busy reports whether any tasks are queued, running, or waiting to
// be drained.
task_pool_busy :: proc(p: ^Task_Pool) -> bool {
	if p == nil || !p.initialized {
		return false
	}
	sync.mutex_lock(&p.mu)
	defer sync.mutex_unlock(&p.mu)
	return len(p.pending) > 0 || len(p.running) > 0 || len(p.done) > 0
}

// task_pool_worker_count reports how many worker threads have been started.
task_pool_worker_count :: proc(p: ^Task_Pool) -> int {
	if p == nil || !p.initialized {
		return 0
	}
	sync.mutex_lock(&p.mu)
	defer sync.mutex_unlock(&p.mu)
	return p.started_workers
}

// task_pool_wait waits up to timeout for all queued and running tasks on p to
// finish executing on worker threads (completed tasks may still sit in done
// awaiting task_pool_drain). Returns true if idle before timeout.
task_pool_wait :: proc(p: ^Task_Pool, timeout := 10 * time.Second) -> bool {
	if p == nil || !p.initialized {
		return true
	}
	start := time.tick_now()
	for {
		sync.mutex_lock(&p.mu)
		idle := len(p.pending) == 0 && len(p.running) == 0
		sync.mutex_unlock(&p.mu)
		if idle {
			return true
		}
		if time.tick_since(start) > timeout {
			return false
		}
		time.sleep(time.Millisecond)
	}
}

// task_pool_destroy shuts down p, signals cooperative cancellation on all
// running tasks, joins every worker thread cleanly, runs Task_Cleanup on the
// host thread for every queued or undelivered task, and frees all pool memory.
// Must be called on the host thread. Idempotent.
task_pool_destroy :: proc(p: ^Task_Pool) {
	if p == nil || !p.initialized {
		return
	}
	heap := runtime.heap_allocator()

	sync.mutex_lock(&p.mu)
	p.closing = true
	for node in p.pending {
		sync.atomic_store_explicit(&node.cancel.flag, true, .Release)
		node.dropped = true
	}
	for node in p.running {
		sync.atomic_store_explicit(&node.cancel.flag, true, .Release)
		node.dropped = true
	}
	sync.cond_broadcast(&p.cond)
	sync.mutex_unlock(&p.mu)

	// Join and destroy every worker thread on the host thread before freeing
	// any task payloads or pool queues.
	for t in p.workers {
		thread.destroy(t)
	}

	// All workers have exited; safely clean up every remaining task node on
	// the host thread.
	for node in p.pending {
		if node.spec.cleanup != nil {
			node.spec.cleanup(node.spec.user_data, node.spec.job)
		}
		free(node, heap)
	}
	for node in p.running {
		if node.spec.cleanup != nil {
			node.spec.cleanup(node.spec.user_data, node.spec.job)
		}
		free(node, heap)
	}
	for node in p.done {
		if node.spec.cleanup != nil {
			node.spec.cleanup(node.spec.user_data, node.spec.job)
		}
		free(node, heap)
	}

	delete(p.pending)
	delete(p.running)
	delete(p.done)
	delete(p.workers)
	p^ = {}
}

// ---------------------------------------------------------------------------
// Host integration
// ---------------------------------------------------------------------------

// host_task_pool returns h's shared task pool, creating it lazily on first use.
@(private = "package")
host_task_pool :: proc(h: ^Host) -> ^Task_Pool {
	if h == nil {
		return nil
	}
	if h.tasks.pool != nil {
		// Keep rebuild handle synchronized in case the pool was created before
		// rebuild_register (rare) or in tests that populate h.rebuild later.
		if h.tasks.pool.rebuild.id == 0 && h.rebuild.id != 0 {
			sync.mutex_lock(&h.tasks.pool.mu)
			h.tasks.pool.rebuild = h.rebuild
			sync.mutex_unlock(&h.tasks.pool.mu)
		}
		return h.tasks.pool
	}
	p, err := new(Task_Pool)
	if err != nil {
		return nil
	}
	task_pool_init(p, TASK_POOL_DEFAULT_WORKERS, h.rebuild)
	h.tasks.pool = p
	return p
}

// host_tasks_pump drains completed background tasks for h on the host thread.
// Zero cost when no tasks have ever been submitted on h.
@(private = "package")
host_tasks_pump :: proc(h: ^Host) -> bool {
	if h == nil || h.tasks.pool == nil {
		return false
	}
	prev_cb := callback_host
	prev_disp := dispatch_host
	callback_host = h
	dispatch_host = h
	defer {
		callback_host = prev_cb
		dispatch_host = prev_disp
	}
	return task_pool_drain(h.tasks.pool)
}

// host_tasks_destroy shuts down and joins h's shared task pool, freeing it.
// Safe to call even if no tasks were ever submitted (idempotent).
@(private = "package")
host_tasks_destroy :: proc(h: ^Host) {
	if h == nil || h.tasks.pool == nil {
		return
	}
	p := h.tasks.pool
	h.tasks.pool = nil
	alloc := p.host_allocator
	task_pool_destroy(p)
	free(p, alloc)
}

// submit_task submits background work to the active host window's shared task
// pool. Must be called on the host thread inside an app callback (on_ready,
// handle, on_key, text_edit.on_commit, timer, deliver, etc.). Returns 0 when
// called outside a live host window or when submission fails.
submit_task :: proc(spec: Task_Spec) -> Task_Id {
	h := active_task_host()
	if h == nil {
		return 0
	}
	p := host_task_pool(h)
	if p == nil {
		return 0
	}
	return task_pool_submit(p, spec)
}

// cancel_task cancels a task previously submitted with submit_task on the
// active host window. Must be called on the host thread.
cancel_task :: proc(id: Task_Id) -> bool {
	h := active_task_host()
	if h == nil || h.tasks.pool == nil {
		return false
	}
	return task_pool_cancel(h.tasks.pool, id)
}

// ---------------------------------------------------------------------------
// Latest-wins request helper
// ---------------------------------------------------------------------------

// Latest_Request_Config configures a Latest_Request helper.
Latest_Request_Config :: struct {
	// Optional debounce delay in milliseconds on the host clock before
	// submitting work to the task pool. 0 submits immediately on every call.
	debounce_ms: u64,
	// Optional explicit Task_Pool. When nil, uses the active host window's
	// shared task pool.
	pool: ^Task_Pool,
}

@(private = "file")
Latest_Shared :: struct {
	generation:      u64,
	active_task:     Task_Id,
	in_flight:       bool,
	alive:           bool,
	refs:            int, // 1 for Latest_Request + 1 per submitted wrapper
	debounce_ms:     u64,
	pool:            ^Task_Pool, // explicit pool override, or nil for active host
	has_staged:      bool,
	staged:          Task_Spec,
	staged_gen:      u64,
	has_timer:       bool,
	timer_id:        Timer_Id,
	host_rebuild_id: u64,
	allocator:       runtime.Allocator,
}

@(private = "file")
Latest_Job_Wrap :: struct {
	shared:     ^Latest_Shared,
	generation: u64,
	spec:       Task_Spec,
}

// Latest_Request coordinates a stream of superseding background requests (such
// as search-as-you-type filtering): optional host-clock debouncing, monotonic
// generation tracking, cooperative cancellation of superseded work, and
// guaranteed dropping of stale results so only the latest answer is delivered
// on the host thread.
//
// Zero value is valid (debounce_ms = 0, active host shared pool), or call
// latest_request_init to configure debounce_ms / explicit pool. Always call
// latest_request_destroy when done (safe either before or after sdlhost.run
// returns). All Latest_Request procs are host-thread only.
Latest_Request :: struct {
	debounce_ms: u64,
	pool:        ^Task_Pool,
	shared:      ^Latest_Shared,
}

@(private = "file")
latest_shared_release :: proc(s: ^Latest_Shared) {
	if s == nil {
		return
	}
	s.refs -= 1
	if s.refs <= 0 {
		alloc := s.allocator
		free(s, alloc)
	}
}

@(private = "file")
latest_ensure_shared :: proc(r: ^Latest_Request) -> ^Latest_Shared {
	if r == nil {
		return nil
	}
	if r.shared != nil {
		return r.shared
	}
	s, err := new(Latest_Shared)
	if err != nil {
		return nil
	}
	s^ = {
		alive       = true,
		refs        = 1,
		debounce_ms = r.debounce_ms,
		pool        = r.pool,
		allocator   = context.allocator,
	}
	r.shared = s
	return s
}

@(private = "file")
latest_resolve_pool :: proc(s: ^Latest_Shared) -> ^Task_Pool {
	if s == nil {
		return nil
	}
	if s.pool != nil {
		return s.pool
	}
	if h := active_task_host(); h != nil {
		return host_task_pool(h)
	}
	return nil
}

@(private = "file")
latest_cancel_debounce_timer :: proc(s: ^Latest_Shared) {
	if s == nil || !s.has_timer {
		return
	}
	tid := s.timer_id
	s.has_timer = false
	s.timer_id = 0
	if cancel_timer(tid) {
		return
	}
	// Multi-window fallback: cancel on the window that scheduled the timer if
	// latest_request_cancel/destroy ran while another window was dispatching.
	if s.host_rebuild_id != 0 && active_window_session != nil {
		for slot in active_window_session.windows {
			if slot != nil && slot.host.rebuild.id == s.host_rebuild_id {
				_ = host_cancel_timer(&slot.host, tid)
				return
			}
		}
	}
}

@(private = "file")
latest_drop_staged :: proc(s: ^Latest_Shared) {
	if s == nil || !s.has_staged {
		return
	}
	staged := s.staged
	s.staged = {}
	s.staged_gen = 0
	s.has_staged = false
	if staged.cleanup != nil {
		staged.cleanup(staged.user_data, staged.job)
	}
}

@(private = "file")
latest_wrap_work :: proc(raw_job: rawptr, cancel: ^Task_Cancel) {
	wrap := (^Latest_Job_Wrap)(raw_job)
	wrap.spec.work(wrap.spec.job, cancel)
}

@(private = "file")
latest_wrap_deliver :: proc(_: rawptr, raw_job: rawptr) -> bool {
	wrap := (^Latest_Job_Wrap)(raw_job)
	s := wrap.shared
	if s == nil || !s.alive || wrap.generation != s.generation {
		return false
	}
	s.in_flight = false
	s.active_task = 0
	if wrap.spec.deliver != nil {
		return wrap.spec.deliver(wrap.spec.user_data, wrap.spec.job)
	}
	return false
}

@(private = "file")
latest_wrap_cleanup :: proc(_: rawptr, raw_job: rawptr) {
	wrap := (^Latest_Job_Wrap)(raw_job)
	s := wrap.shared
	alloc := s.allocator
	if wrap.spec.cleanup != nil {
		wrap.spec.cleanup(wrap.spec.user_data, wrap.spec.job)
	}
	free(wrap, alloc)
	latest_shared_release(s)
}

@(private = "file")
latest_dispatch_now :: proc(s: ^Latest_Shared, spec: Task_Spec, gen: u64) -> bool {
	p := latest_resolve_pool(s)
	if p == nil || !p.initialized {
		return false
	}
	wrap, werr := new(Latest_Job_Wrap, s.allocator)
	if werr != nil {
		return false
	}
	wrap^ = {
		shared     = s,
		generation = gen,
		spec       = spec,
	}
	s.refs += 1
	tid := task_pool_submit(p, {
		work    = latest_wrap_work,
		deliver = latest_wrap_deliver,
		cleanup = latest_wrap_cleanup,
		job     = wrap,
	})
	if tid == 0 {
		free(wrap, s.allocator)
		latest_shared_release(s)
		return false
	}
	s.active_task = tid
	s.in_flight = true
	return true
}

@(private = "file")
latest_debounce_timer_cb :: proc(user_data: rawptr, id: Timer_Id) -> bool {
	s := (^Latest_Shared)(user_data)
	if s == nil || !s.alive || !s.has_timer || s.timer_id != id {
		return false
	}
	s.has_timer = false
	s.timer_id = 0
	if !s.has_staged {
		return false
	}
	staged := s.staged
	gen := s.staged_gen
	s.staged = {}
	s.staged_gen = 0
	s.has_staged = false
	if gen != s.generation {
		if staged.cleanup != nil {
			staged.cleanup(staged.user_data, staged.job)
		}
		return false
	}
	if !latest_dispatch_now(s, staged, gen) {
		if staged.cleanup != nil {
			staged.cleanup(staged.user_data, staged.job)
		}
	}
	return false
}

// latest_request_init configures r before first use. Safe to call on a
// zero-initialized Latest_Request.
latest_request_init :: proc(r: ^Latest_Request, cfg: Latest_Request_Config = {}) {
	if r == nil {
		return
	}
	if r.shared != nil {
		latest_request_destroy(r)
	}
	r.debounce_ms = cfg.debounce_ms
	r.pool = cfg.pool
}

// latest_request_submit replaces any pending debounced or in-flight request
// with spec. Any older debounced payload is cleaned up immediately; any older
// in-flight task is cooperatively canceled and marked stale so its result will
// never be delivered.
//
// Returns (generation, true) on success, or (0, false) if spec.work == nil or
// no pool/host is available (on failure, spec.cleanup is NOT called and the
// caller retains ownership of spec.job). Must be called on the host thread.
latest_request_submit :: proc(r: ^Latest_Request, spec: Task_Spec) -> (generation: u64, ok: bool) {
	if r == nil || spec.work == nil {
		return 0, false
	}
	eff_debounce := r.debounce_ms
	eff_pool := r.pool
	if r.shared != nil && !r.shared.alive {
		return 0, false
	}
	// Validate target availability before allocating or superseding prior state.
	if eff_debounce > 0 {
		if active_task_host() == nil {
			return 0, false
		}
	} else {
		if eff_pool == nil && active_task_host() == nil {
			return 0, false
		}
	}
	s := latest_ensure_shared(r)
	if s == nil {
		return 0, false
	}
	s.debounce_ms = eff_debounce
	if eff_pool != nil {
		s.pool = eff_pool
	}

	// Supersede any staged debounce or active in-flight task.
	latest_cancel_debounce_timer(s)
	latest_drop_staged(s)
	s.generation += 1
	gen := s.generation

	if s.active_task != 0 {
		if p := latest_resolve_pool(s); p != nil {
			_ = task_pool_cancel(p, s.active_task)
		}
		s.active_task = 0
		s.in_flight = false
	}

	if s.debounce_ms > 0 {
		tid := set_timer(s.debounce_ms, latest_debounce_timer_cb, s)
		if tid == 0 {
			return 0, false
		}
		s.staged = spec
		s.staged_gen = gen
		s.has_staged = true
		s.has_timer = true
		s.timer_id = tid
		if h := active_task_host(); h != nil {
			s.host_rebuild_id = h.rebuild.id
		}
		return gen, true
	}

	if !latest_dispatch_now(s, spec, gen) {
		return 0, false
	}
	return gen, true
}

// latest_request_cancel cancels any debouncing or in-flight request on r,
// bumping the generation so no prior result can be delivered.
latest_request_cancel :: proc(r: ^Latest_Request) {
	if r == nil || r.shared == nil {
		return
	}
	s := r.shared
	latest_cancel_debounce_timer(s)
	latest_drop_staged(s)
	s.generation += 1
	if s.active_task != 0 {
		if p := latest_resolve_pool(s); p != nil {
			_ = task_pool_cancel(p, s.active_task)
		}
		s.active_task = 0
	}
	s.in_flight = false
}

// latest_request_destroy cancels any pending or in-flight request and releases
// r's internal state. Safe to call either while the host is running or after
// sdlhost.run has returned. Idempotent.
latest_request_destroy :: proc(r: ^Latest_Request) {
	if r == nil {
		return
	}
	if s := r.shared; s != nil {
		latest_request_cancel(r)
		s.alive = false
		r.shared = nil
		latest_shared_release(s)
	}
	r^ = {}
}

// latest_request_generation returns the latest submitted generation (0 before
// the first submission).
latest_request_generation :: proc(r: ^Latest_Request) -> u64 {
	if r == nil || r.shared == nil {
		return 0
	}
	return r.shared.generation
}

// latest_request_pending reports whether r has a debouncing or in-flight
// request whose result has not yet been delivered or canceled.
latest_request_pending :: proc(r: ^Latest_Request) -> bool {
	if r == nil || r.shared == nil {
		return false
	}
	return r.shared.has_staged || r.shared.in_flight
}
