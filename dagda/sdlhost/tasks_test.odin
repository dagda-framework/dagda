#+test
package sdlhost

import "core:fmt"
import "core:mem"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(test)
test_task_pool_runs_off_host_and_delivers_on_host :: proc(t: ^testing.T) {
	Job :: struct {
		input:     int,
		output:    int,
		work_tid:  u64,
		want_rb:   bool,
		buf:       []u8, // allocated with task_allocator() inside work
	}
	State :: struct {
		host_tid:    u64,
		delivered:   int,
		cleaned:     int,
		sum:         int,
		off_host_ok: bool,
		on_host_ok:  bool,
	}

	work :: proc(raw: rawptr, cancel: ^Task_Cancel) {
		j := (^Job)(raw)
		_ = cancel
		j.work_tid = u64(sync.current_thread_id())
		j.output = j.input * 10
		j.buf = make([]u8, 64, task_allocator())
		j.buf[0] = u8(j.input & 0xFF)
	}
	deliver :: proc(ud: rawptr, raw: rawptr) -> bool {
		s := (^State)(ud)
		j := (^Job)(raw)
		if j.work_tid == s.host_tid {
			s.off_host_ok = false
		}
		if u64(sync.current_thread_id()) != s.host_tid {
			s.on_host_ok = false
		}
		s.delivered += 1
		s.sum += j.output
		return j.want_rb
	}
	cleanup :: proc(ud: rawptr, raw: rawptr) {
		s := (^State)(ud)
		j := (^Job)(raw)
		if u64(sync.current_thread_id()) != s.host_tid {
			s.on_host_ok = false
		}
		delete(j.buf, task_allocator())
		free(j)
		s.cleaned += 1
	}

	pool: Task_Pool
	task_pool_init(&pool, max_workers = 2)
	defer task_pool_destroy(&pool)

	testing.expect_value(t, task_pool_worker_count(&pool), 0)

	state := State{
		host_tid    = u64(sync.current_thread_id()),
		off_host_ok = true,
		on_host_ok  = true,
	}

	for i in 1 ..= 12 {
		j := new(Job)
		j.input = i
		j.want_rb = (i == 6)
		tid := task_pool_submit(&pool, {
			work      = work,
			deliver   = deliver,
			cleanup   = cleanup,
			user_data = &state,
			job       = j,
		})
		testing.expect(t, tid != 0)
	}

	testing.expect(t, task_pool_wait(&pool, 5 * time.Second))
	testing.expect(t, task_pool_worker_count(&pool) >= 1 && task_pool_worker_count(&pool) <= 2)

	rebuilt := task_pool_drain(&pool)
	testing.expect(t, rebuilt)
	testing.expect_value(t, state.delivered, 12)
	testing.expect_value(t, state.cleaned, 12)
	testing.expect_value(t, state.sum, 780) // (1..12)*10
	testing.expect(t, state.off_host_ok)
	testing.expect(t, state.on_host_ok)
	testing.expect(t, !task_pool_busy(&pool))

	// A task whose deliver returns false reports need_rebuild == false.
	j_no_rb := new(Job)
	j_no_rb.input = 3
	j_no_rb.want_rb = false
	testing.expect(t, task_pool_submit(&pool, {
		work      = work,
		deliver   = deliver,
		cleanup   = cleanup,
		user_data = &state,
		job       = j_no_rb,
	}) != 0)
	testing.expect(t, task_pool_wait(&pool, 5 * time.Second))
	testing.expect(t, !task_pool_drain(&pool))
	testing.expect_value(t, state.delivered, 13)
	testing.expect_value(t, state.cleaned, 13)
}

@(test)
test_task_pool_cancel_queued_running_and_done :: proc(t: ^testing.T) {
	Gate_Job :: struct {
		started:      bool,
		saw_cancel:   bool,
		release:      bool,
		work_ran:     bool,
	}
	Counts :: struct {
		delivered: int,
		cleaned:   int,
	}

	blocking_work :: proc(raw: rawptr, cancel: ^Task_Cancel) {
		j := (^Gate_Job)(raw)
		sync.atomic_store_explicit(&j.work_ran, true, .Release)
		sync.atomic_store_explicit(&j.started, true, .Release)
		for !task_is_canceled(cancel) && !sync.atomic_load_explicit(&j.release, .Acquire) {
			time.sleep(time.Millisecond)
		}
		if task_is_canceled(cancel) {
			sync.atomic_store_explicit(&j.saw_cancel, true, .Release)
		}
	}
	deliver :: proc(ud: rawptr, _: rawptr) -> bool {
		(^Counts)(ud).delivered += 1
		return true
	}
	cleanup :: proc(ud: rawptr, raw: rawptr) {
		(^Counts)(ud).cleaned += 1
		free((^Gate_Job)(raw))
	}

	// Single-worker pool makes queued vs running deterministic.
	pool: Task_Pool
	task_pool_init(&pool, max_workers = 1)
	defer task_pool_destroy(&pool)

	counts: Counts

	// 1. Running task + queued task behind it.
	j_run := new(Gate_Job)
	j_queue := new(Gate_Job)

	id_run := task_pool_submit(&pool, {work = blocking_work, deliver = deliver, cleanup = cleanup, user_data = &counts, job = j_run})
	id_queue := task_pool_submit(&pool, {work = blocking_work, deliver = deliver, cleanup = cleanup, user_data = &counts, job = j_queue})
	testing.expect(t, id_run != 0 && id_queue != 0)

	// Wait until j_run is definitely executing on the worker.
	deadline := time.tick_now()
	for !sync.atomic_load_explicit(&j_run.started, .Acquire) && time.tick_since(deadline) < 5 * time.Second {
		time.sleep(time.Millisecond)
	}
	testing.expect(t, sync.atomic_load_explicit(&j_run.started, .Acquire))

	// Cancel the queued task: removed & cleaned up immediately, work never runs.
	testing.expect(t, task_pool_cancel(&pool, id_queue))
	testing.expect_value(t, counts.cleaned, 1)
	testing.expect_value(t, counts.delivered, 0)

	// Cancel the running task: cooperative flag unblocks worker; deliver skipped.
	testing.expect(t, task_pool_cancel(&pool, id_run))
	testing.expect(t, task_pool_wait(&pool, 5 * time.Second))
	testing.expect(t, sync.atomic_load_explicit(&j_run.saw_cancel, .Acquire))
	testing.expect(t, !task_pool_drain(&pool))
	testing.expect_value(t, counts.delivered, 0)
	testing.expect_value(t, counts.cleaned, 2)

	// 2. Completed-but-undelivered task sitting in done: cancel skips deliver.
	j_done := new(Gate_Job)
	j_done.release = true
	id_done := task_pool_submit(&pool, {work = blocking_work, deliver = deliver, cleanup = cleanup, user_data = &counts, job = j_done})
	testing.expect(t, id_done != 0)
	testing.expect(t, task_pool_wait(&pool, 5 * time.Second))
	testing.expect(t, task_pool_cancel(&pool, id_done))
	testing.expect(t, !task_pool_drain(&pool))
	testing.expect_value(t, counts.delivered, 0)
	testing.expect_value(t, counts.cleaned, 3)
}

@(test)
test_task_pool_shutdown_joins_and_cleans_up :: proc(t: ^testing.T) {
	Shutdown_State :: struct {
		started:   int,
		exited:    int,
		delivered: int,
		cleaned:   int,
	}
	Shutdown_Job :: struct {
		state: ^Shutdown_State,
	}

	work :: proc(raw: rawptr, cancel: ^Task_Cancel) {
		j := (^Shutdown_Job)(raw)
		sync.atomic_add(&j.state.started, 1)
		for !task_is_canceled(cancel) {
			time.sleep(time.Millisecond)
		}
		sync.atomic_add(&j.state.exited, 1)
	}
	deliver :: proc(ud: rawptr, _: rawptr) -> bool {
		(^Shutdown_State)(ud).delivered += 1
		return true
	}
	cleanup :: proc(ud: rawptr, raw: rawptr) {
		(^Shutdown_State)(ud).cleaned += 1
		free((^Shutdown_Job)(raw))
	}

	pool: Task_Pool
	task_pool_init(&pool, max_workers = 2)

	s: Shutdown_State
	for _ in 0 ..< 6 {
		j := new(Shutdown_Job)
		j.state = &s
		testing.expect(t, task_pool_submit(&pool, {
			work      = work,
			deliver   = deliver,
			cleanup   = cleanup,
			user_data = &s,
			job       = j,
		}) != 0)
	}

	deadline := time.tick_now()
	for sync.atomic_load(&s.started) < 2 && time.tick_since(deadline) < 5 * time.Second {
		time.sleep(time.Millisecond)
	}
	testing.expect_value(t, sync.atomic_load(&s.started), 2)

	// Destroy must signal cancel, join both workers before returning, skip
	// deliver, and clean up all 6 jobs.
	task_pool_destroy(&pool)
	testing.expect_value(t, sync.atomic_load(&s.exited), 2)
	testing.expect_value(t, s.delivered, 0)
	testing.expect_value(t, s.cleaned, 6)
}

@(test)
test_task_pool_zero_threads_when_unused :: proc(t: ^testing.T) {
	pool: Task_Pool
	task_pool_init(&pool)
	testing.expect_value(t, task_pool_worker_count(&pool), 0)
	testing.expect(t, !task_pool_busy(&pool))
	testing.expect(t, !task_pool_drain(&pool))
	task_pool_destroy(&pool)
	// Idempotent destroy.
	task_pool_destroy(&pool)
}

@(test)
test_latest_request_drops_stale_out_of_order :: proc(t: ^testing.T) {
	Gate :: struct {
		started_1: bool,
		release_1: bool,
		delivered: [dynamic]int,
		cleaned:   int,
	}
	Job :: struct {
		seq:  int,
		gate: ^Gate,
	}

	work :: proc(raw: rawptr, cancel: ^Task_Cancel) {
		j := (^Job)(raw)
		_ = cancel // Intentionally ignore cancel to prove generation drop even for non-cooperative work.
		if j.seq == 1 {
			sync.atomic_store_explicit(&j.gate.started_1, true, .Release)
			for !sync.atomic_load_explicit(&j.gate.release_1, .Acquire) {
				time.sleep(time.Millisecond)
			}
		}
	}
	deliver :: proc(ud: rawptr, raw: rawptr) -> bool {
		g := (^Gate)(ud)
		j := (^Job)(raw)
		append(&g.delivered, j.seq)
		return true
	}
	cleanup :: proc(ud: rawptr, raw: rawptr) {
		g := (^Gate)(ud)
		g.cleaned += 1
		free((^Job)(raw))
	}

	pool: Task_Pool
	task_pool_init(&pool, max_workers = 3)
	defer task_pool_destroy(&pool)

	gate: Gate
	defer delete(gate.delivered)

	req: Latest_Request
	latest_request_init(&req, {debounce_ms = 0, pool = &pool})
	defer latest_request_destroy(&req)

	// Submit request 1 (blocks on release_1).
	j1 := new(Job)
	j1^ = {seq = 1, gate = &gate}
	g1, ok1 := latest_request_submit(&req, {work = work, deliver = deliver, cleanup = cleanup, user_data = &gate, job = j1})
	testing.expect(t, ok1 && g1 == 1)

	deadline := time.tick_now()
	for !sync.atomic_load_explicit(&gate.started_1, .Acquire) && time.tick_since(deadline) < 5 * time.Second {
		time.sleep(time.Millisecond)
	}
	testing.expect(t, sync.atomic_load_explicit(&gate.started_1, .Acquire))

	// Submit request 2 then request 3 immediately while request 1 is still stuck.
	j2 := new(Job)
	j2^ = {seq = 2, gate = &gate}
	g2, ok2 := latest_request_submit(&req, {work = work, deliver = deliver, cleanup = cleanup, user_data = &gate, job = j2})
	testing.expect(t, ok2 && g2 == 2)

	j3 := new(Job)
	j3^ = {seq = 3, gate = &gate}
	g3, ok3 := latest_request_submit(&req, {work = work, deliver = deliver, cleanup = cleanup, user_data = &gate, job = j3})
	testing.expect(t, ok3 && g3 == 3)
	testing.expect_value(t, latest_request_generation(&req), u64(3))
	testing.expect(t, latest_request_pending(&req))

	// Wait for request 3 to finish and drain it BEFORE releasing request 1.
	deadline = time.tick_now()
	for len(gate.delivered) == 0 && time.tick_since(deadline) < 5 * time.Second {
		_ = task_pool_drain(&pool)
		time.sleep(time.Millisecond)
	}
	testing.expect_value(t, len(gate.delivered), 1)
	if len(gate.delivered) == 1 {
		testing.expect_value(t, gate.delivered[0], 3)
	}
	testing.expect(t, !latest_request_pending(&req))

	// Now release request 1 (late out-of-order completion): MUST be dropped!
	sync.atomic_store_explicit(&gate.release_1, true, .Release)
	testing.expect(t, task_pool_wait(&pool, 5 * time.Second))
	testing.expect(t, !task_pool_drain(&pool))
	testing.expect_value(t, len(gate.delivered), 1)
	testing.expect_value(t, gate.cleaned, 3)
}

@(test)
test_latest_request_debounce_on_driven_clock :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	defer sdl.Quit()

	h: Host
	host_clock_init(&h, driven = true)
	defer host_clock_destroy(&h.clock)
	defer host_tasks_destroy(&h)

	prev_cb := callback_host
	prev_disp := dispatch_host
	callback_host = &h
	dispatch_host = &h
	defer {
		callback_host = prev_cb
		dispatch_host = prev_disp
	}

	State :: struct {
		work_runs:   int,
		delivered:   int,
		cleaned:     int,
		last_result: int,
	}
	Job :: struct {
		val:   int,
		state: ^State,
	}

	work :: proc(raw: rawptr, _: ^Task_Cancel) {
		j := (^Job)(raw)
		sync.atomic_add(&j.state.work_runs, 1)
	}
	deliver :: proc(ud: rawptr, raw: rawptr) -> bool {
		s := (^State)(ud)
		j := (^Job)(raw)
		s.delivered += 1
		s.last_result = j.val
		return true
	}
	cleanup :: proc(ud: rawptr, raw: rawptr) {
		(^State)(ud).cleaned += 1
		free((^Job)(raw))
	}

	s: State
	req: Latest_Request
	latest_request_init(&req, {debounce_ms = 40})
	defer latest_request_destroy(&req)

	// t = 0: submit val = 10 -> debounced.
	j1 := new(Job); j1^ = {val = 10, state = &s}
	g1, ok1 := latest_request_submit(&req, {work = work, deliver = deliver, cleanup = cleanup, user_data = &s, job = j1})
	testing.expect(t, ok1 && g1 == 1)
	testing.expect(t, latest_request_pending(&req))

	// Advance 20 ms (< 40 ms): still debouncing, nothing submitted to pool.
	_, _, _, _, failed := host_clock_advance(&h, 20)
	testing.expect(t, !failed)
	testing.expect_value(t, sync.atomic_load(&s.work_runs), 0)
	testing.expect(t, h.tasks.pool == nil) // lazy pool not even created yet!

	// t = 20 ms: submit val = 20 -> replaces staged j1 immediately (cleans j1), resets timer to t = 60 ms.
	j2 := new(Job); j2^ = {val = 20, state = &s}
	g2, ok2 := latest_request_submit(&req, {work = work, deliver = deliver, cleanup = cleanup, user_data = &s, job = j2})
	testing.expect(t, ok2 && g2 == 2)
	testing.expect_value(t, s.cleaned, 1)

	// Advance 30 ms (t = 50 ms < 60 ms): still debouncing.
	_, _, _, _, failed = host_clock_advance(&h, 30)
	testing.expect(t, !failed)
	testing.expect_value(t, sync.atomic_load(&s.work_runs), 0)

	// Advance 10 ms (t = 60 ms): debounce timer fires and dispatches j2 to pool.
	_, _, _, _, failed = host_clock_advance(&h, 10)
	testing.expect(t, !failed)
	testing.expect(t, h.tasks.pool != nil)
	testing.expect(t, task_pool_wait(h.tasks.pool, 5 * time.Second))
	testing.expect(t, host_tasks_pump(&h))

	testing.expect_value(t, sync.atomic_load(&s.work_runs), 1)
	testing.expect_value(t, s.delivered, 1)
	testing.expect_value(t, s.last_result, 20)
	testing.expect_value(t, s.cleaned, 2)
	testing.expect(t, !latest_request_pending(&req))
}

@(test)
test_host_run_task_pool_delivers_rebuilds_and_joins :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)

	Run_Job :: struct {
		value:    int,
		work_tid: u64,
	}
	Run_State :: struct {
		handle:         Rebuild_Handle,
		host_tid:       u64,
		work_tid:       u64,
		deliver_tid:    u64,
		result:         int,
		delivered:      int,
		cleaned:        int,
		saw_in_builder: bool,
		label_buf:      [64]u8,
		elements:       [1]dagda.Element,
		req:            Latest_Request,
		watchdog:       ^thread.Thread,
		done_flag:      bool,
	}

	work :: proc(raw: rawptr, _: ^Task_Cancel) {
		j := (^Run_Job)(raw)
		j.work_tid = u64(sync.current_thread_id())
		j.value = 42
	}
	deliver :: proc(ud: rawptr, raw: rawptr) -> bool {
		s := (^Run_State)(ud)
		j := (^Run_Job)(raw)
		s.work_tid = j.work_tid
		s.deliver_tid = u64(sync.current_thread_id())
		s.result = j.value
		s.delivered += 1
		return true
	}
	cleanup :: proc(ud: rawptr, raw: rawptr) {
		(^Run_State)(ud).cleaned += 1
		free((^Run_Job)(raw))
	}

	view :: proc(ud: rawptr) -> dagda.View {
		s := (^Run_State)(ud)
		txt := fmt.bprintf(s.label_buf[:], "res=%d", s.result)
		if s.result == 42 {
			s.saw_in_builder = true
			sync.atomic_store_explicit(&s.done_flag, true, .Release)
			_ = request_close(s.handle)
		}
		s.elements[0] = {info = {id = 1, role = "task.result"}, kind = .Label, text = txt}
		return {elements = s.elements[:]}
	}

	on_ready :: proc(ud: rawptr, handle: Rebuild_Handle) {
		s := (^Run_State)(ud)
		s.handle = handle
		s.host_tid = u64(sync.current_thread_id())
		latest_request_init(&s.req, {debounce_ms = 0})
		j := new(Run_Job)
		_, ok := latest_request_submit(&s.req, {
			work      = work,
			deliver   = deliver,
			cleanup   = cleanup,
			user_data = s,
			job       = j,
		})
		if !ok {
			free(j)
			_ = request_close(handle)
		}
	}

	watchdog_proc :: proc(data: rawptr) {
		s := (^Run_State)(data)
		for _ in 0 ..< 500 {
			if sync.atomic_load_explicit(&s.done_flag, .Acquire) {
				return
			}
			time.sleep(10 * time.Millisecond)
		}
		_ = request_close(s.handle)
	}

	state: Run_State
	defer latest_request_destroy(&state.req)
	state.watchdog = thread.create_and_start_with_data(&state, watchdog_proc)

	code := run({
		title     = "Task Pool Test",
		width     = 240,
		height    = 120,
		user_data = &state,
		view      = view,
		on_ready  = on_ready,
	})
	sync.atomic_store_explicit(&state.done_flag, true, .Release)
	thread.destroy(state.watchdog)

	testing.expect_value(t, code, 0)
	testing.expect_value(t, state.delivered, 1)
	testing.expect_value(t, state.cleaned, 1)
	testing.expect_value(t, state.result, 42)
	testing.expect(t, state.saw_in_builder)
	testing.expect(t, state.work_tid != 0 && state.work_tid != state.host_tid)
	testing.expect_value(t, state.deliver_tid, state.host_tid)
}

@(test)
test_shared_pool_runs_async_image_and_app_tasks :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(16, 16, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	r := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)

	Scene :: struct {
		el:        dagda.Canvas_Element,
		task_done: bool,
	}
	scene_canvas :: proc(data: rawptr) -> dagda.Canvas {
		s := (^Scene)(data)
		return {size = {16, 16}, elements = slice_one(&s.el)}
	}
	slice_one :: proc(el: ^dagda.Canvas_Element) -> []dagda.Canvas_Element {
		return ([^]dagda.Canvas_Element)(el)[:1]
	}

	h := Host{renderer = r, viewport = {16, 16}}
	defer dagda.frame_destroy(&h.frame)
	defer dagda.frame_destroy(&h.driver_frame)
	defer image_fill_cache_destroy(&h.image_fill_cache)
	defer destroy_image_cache(&h)

	s := Scene{el = {info = {1, "pic"}, kind = .Image, bounds = {0, 0, 16, 16}}}
	h.app.user_data = &s
	h.app.canvas = scene_canvas
	raw := [4]u8{20, 40, 60, 255}
	sources := [?]Image_Source{
		{id = 9, format = .RGBA, width = 1, height = 1, bytes = raw[:], async = true, placeholder = {1, 2, 3, 255}},
	}
	h.app.images = sources[:]
	graphics := [?]Graphic{{id = 1, image_id = 9}}
	h.app.graphics = graphics[:]

	// First draw queues async image decode onto h's shared task pool.
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	host_draw(&h)
	testing.expect(t, h.image_async.decoder != nil)
	testing.expect(t, h.tasks.pool != nil)
	testing.expect(t, task_pool_worker_count(h.tasks.pool) >= 1)

	// Submit an app task onto the exact same shared pool.
	App_Job :: struct { ran: bool }
	aj := new(App_Job)
	tid := task_pool_submit(h.tasks.pool, {
		work = proc(raw: rawptr, _: ^Task_Cancel) {
			(^App_Job)(raw).ran = true
		},
		deliver = proc(ud: rawptr, raw: rawptr) -> bool {
			(^Scene)(ud).task_done = (^App_Job)(raw).ran
			return true
		},
		cleanup = proc(_: rawptr, raw: rawptr) {
			free((^App_Job)(raw))
		},
		user_data = &s,
		job       = aj,
	})
	testing.expect(t, tid != 0)

	testing.expect(t, image_async_wait(&h, 10 * time.Second))
	testing.expect(t, task_pool_wait(h.tasks.pool, 10 * time.Second))
	testing.expect(t, host_tasks_pump(&h))
	testing.expect(t, s.task_done)
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	host_draw(&h)
	sdl.FlushRenderer(r)
	col: sdl.Color
	testing.expect(t, sdl.ReadSurfacePixel(surface, 8, 8, &col.r, &col.g, &col.b, &col.a))
	testing.expect_value(t, col, sdl.Color{20, 40, 60, 255})
}

@(test)
test_active_task_host_matches_active_clock_host :: proc(t: ^testing.T) {
	h1, h2: Host
	prev_cb := callback_host
	prev_disp := dispatch_host
	defer {
		callback_host = prev_cb
		dispatch_host = prev_disp
	}

	// Both set to different hosts: callback_host wins in both task and clock helpers.
	callback_host = &h1
	dispatch_host = &h2
	testing.expect_value(t, active_task_host(), &h1)

	// Only dispatch_host set: falls back to dispatch_host.
	callback_host = nil
	dispatch_host = &h2
	testing.expect_value(t, active_task_host(), &h2)
}

@(test)
test_lazy_pool_and_latest_shared_use_heap_allocator :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)

	h: Host
	prev_cb := callback_host
	prev_disp := dispatch_host
	callback_host = &h
	dispatch_host = &h
	defer {
		callback_host = prev_cb
		dispatch_host = prev_disp
	}

	Job :: struct {
		val: int,
	}
	State :: struct {
		delivered: int,
		cleaned:   int,
	}
	work :: proc(raw: rawptr, _: ^Task_Cancel) {
		(^Job)(raw).val += 1
	}
	deliver :: proc(ud: rawptr, raw: rawptr) -> bool {
		s := (^State)(ud)
		s.delivered += (^Job)(raw).val
		return true
	}
	cleanup :: proc(ud: rawptr, raw: rawptr) {
		(^State)(ud).cleaned += 1
		free((^Job)(raw), task_allocator())
	}

	// Use a transient arena allocator during the first lazy submit_task and
	// first latest_request_submit, then wipe the arena before draining/destroying.
	arena_buf := make([]u8, 64 * 1024)
	defer delete(arena_buf)
	arena: mem.Arena
	mem.arena_init(&arena, arena_buf)

	s: State
	req: Latest_Request
	latest_request_init(&req, {debounce_ms = 0})

	{
		prev_alloc := context.allocator
		context.allocator = mem.arena_allocator(&arena)
		defer context.allocator = prev_alloc

		j1 := new(Job, task_allocator())
		j1.val = 10
		tid := submit_task({work = work, deliver = deliver, cleanup = cleanup, user_data = &s, job = j1})
		testing.expect(t, tid != 0)

		j2 := new(Job, task_allocator())
		j2.val = 20
		_, ok := latest_request_submit(&req, {work = work, deliver = deliver, cleanup = cleanup, user_data = &s, job = j2})
		testing.expect(t, ok)
	}

	// Poison the arena backing memory: if Task_Pool, workers, thread.Thread,
	// Latest_Shared, or Latest_Job_Wrap had been allocated from the transient
	// context.allocator, subsequent operations and teardown would crash or fail.
	mem.set(raw_data(arena_buf), 0xAA, len(arena_buf))

	testing.expect(t, h.tasks.pool != nil)
	testing.expect(t, task_pool_wait(h.tasks.pool, 5 * time.Second))
	testing.expect(t, host_tasks_pump(&h))
	testing.expect_value(t, s.delivered, 32) // (10+1) + (20+1)
	testing.expect_value(t, s.cleaned, 2)

	latest_request_destroy(&req)
	host_tasks_destroy(&h)
}

@(test)
test_host_tasks_destroy_blocks_resubmit_from_cleanup :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)

	h: Host
	prev_cb := callback_host
	prev_disp := dispatch_host
	callback_host = &h
	dispatch_host = &h
	defer {
		callback_host = prev_cb
		dispatch_host = prev_disp
	}

	State :: struct {
		started:          bool,
		cleanup_ran:      bool,
		resubmit_id:      Task_Id,
		resubmit_req_ok:  bool,
		req:              Latest_Request,
	}
	Job :: struct {
		s: ^State,
	}

	blocking_work :: proc(raw: rawptr, cancel: ^Task_Cancel) {
		j := (^Job)(raw)
		sync.atomic_store_explicit(&j.s.started, true, .Release)
		for !task_is_canceled(cancel) {
			time.sleep(time.Millisecond)
		}
	}
	noop_work :: proc(_: rawptr, _: ^Task_Cancel) {}
	cleanup :: proc(ud: rawptr, raw: rawptr) {
		s := (^State)(ud)
		s.cleanup_ran = true
		// Attempting to submit during host_tasks_destroy must NOT lazily create
		// a new pool or schedule anything.
		s.resubmit_id = submit_task({work = noop_work})
		_, s.resubmit_req_ok = latest_request_submit(&s.req, {work = noop_work})
		free((^Job)(raw))
	}

	s: State
	defer latest_request_destroy(&s.req)

	j := new(Job)
	j.s = &s
	tid := submit_task({work = blocking_work, cleanup = cleanup, user_data = &s, job = j})
	testing.expect(t, tid != 0)

	deadline := time.tick_now()
	for !sync.atomic_load_explicit(&s.started, .Acquire) && time.tick_since(deadline) < 5 * time.Second {
		time.sleep(time.Millisecond)
	}
	testing.expect(t, sync.atomic_load_explicit(&s.started, .Acquire))

	host_tasks_destroy(&h)
	testing.expect(t, s.cleanup_ran)
	testing.expect_value(t, s.resubmit_id, Task_Id(0))
	testing.expect(t, !s.resubmit_req_ok)
	testing.expect(t, h.tasks.closing)
	testing.expect(t, h.tasks.pool == nil)
}

@(test)
test_latest_request_pending_clears_on_pool_close_and_debounce_fail_notifies :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	defer sdl.Quit()

	// Part 1: latest_request_pending becomes false when the pool drops an
	// in-flight task at destroy.
	{
		Gate :: struct {
			started:             bool,
			pending_in_cleanup:  bool,
			cleaned:             int,
			req:                 ^Latest_Request,
		}
		work :: proc(raw: rawptr, cancel: ^Task_Cancel) {
			g := (^Gate)(raw)
			sync.atomic_store_explicit(&g.started, true, .Release)
			for !task_is_canceled(cancel) {
				time.sleep(time.Millisecond)
			}
		}
		cleanup :: proc(ud: rawptr, _: rawptr) {
			g := (^Gate)(ud)
			g.pending_in_cleanup = latest_request_pending(g.req)
			g.cleaned += 1
		}

		pool: Task_Pool
		task_pool_init(&pool, max_workers = 1)
		req: Latest_Request
		latest_request_init(&req, {pool = &pool})
		defer latest_request_destroy(&req)

		g := Gate{req = &req}
		_, ok := latest_request_submit(&req, {work = work, cleanup = cleanup, user_data = &g, job = &g})
		testing.expect(t, ok)
		testing.expect(t, latest_request_pending(&req))

		deadline := time.tick_now()
		for !sync.atomic_load_explicit(&g.started, .Acquire) && time.tick_since(deadline) < 5 * time.Second {
			time.sleep(time.Millisecond)
		}
		testing.expect(t, sync.atomic_load_explicit(&g.started, .Acquire))

		task_pool_destroy(&pool)
		testing.expect(t, !latest_request_pending(&req))
		testing.expect(t, !g.pending_in_cleanup)
		testing.expect_value(t, g.cleaned, 1)
	}

	// Part 2: Debounce dispatch failure invokes on_fail and requests rebuild.
	{
		Fail_State :: struct {
			req:                ^Latest_Request,
			fail_called:        int,
			fail_pending_state: bool,
			cleaned:            int,
			fail_before_clean:  bool,
			builds:             int,
			elements:           [1]dagda.Canvas_Element,
		}
		Fail_Job :: struct {
			tag: int,
		}
		build_fn :: proc(ud: rawptr) -> dagda.Canvas {
			fs := (^Fail_State)(ud)
			fs.builds += 1
			fs.elements = {{info = {id = 1, role = "fail.box"}, kind = .Label, text = "ok", bounds = {0, 0, 100, 30}}}
			return {size = {200, 80}, elements = fs.elements[:]}
		}
		noop_work :: proc(_: rawptr, _: ^Task_Cancel) {}
		on_fail :: proc(ud: rawptr, raw: rawptr) -> bool {
			fs := (^Fail_State)(ud)
			j := (^Fail_Job)(raw)
			if j.tag == 77 {
				fs.fail_called += 1
				fs.fail_pending_state = latest_request_pending(fs.req)
				fs.fail_before_clean = (fs.cleaned == 0)
			}
			return true
		}
		cleanup :: proc(ud: rawptr, raw: rawptr) {
			(^Fail_State)(ud).cleaned += 1
			free((^Fail_Job)(raw))
		}

		fs: Fail_State
		h: Host
		h.app = {title = "Debounce Fail", width = 200, height = 80, user_data = &fs, canvas = build_fn}
		if !testing.expect(t, sdl.CreateWindowAndRenderer("Debounce Fail", 200, 80, {}, &h.window, &h.renderer)) {
			return
		}
		host_init_window_resources(&h, true, false, true, string(sdl.GetCurrentVideoDriver()))
		defer host_destroy_window_resources(&h)
		testing.expect(t, host_rebuild_frame(&h))

		prev_cb := callback_host
		prev_disp := dispatch_host
		callback_host = &h
		dispatch_host = &h
		defer {
			callback_host = prev_cb
			dispatch_host = prev_disp
		}

		ext_pool: Task_Pool
		task_pool_init(&ext_pool, max_workers = 1)

		req: Latest_Request
		fs.req = &req
		latest_request_init(&req, {debounce_ms = 30, pool = &ext_pool, on_fail = on_fail})
		defer latest_request_destroy(&req)

		j := new(Fail_Job)
		j.tag = 77
		_, ok := latest_request_submit(&req, {work = noop_work, cleanup = cleanup, user_data = &fs, job = j})
		testing.expect(t, ok)
		testing.expect(t, latest_request_pending(&req))

		// Close the explicit pool BEFORE the debounce timer fires so dispatch fails.
		task_pool_destroy(&ext_pool)
		builds_before := fs.builds

		_, _, _, changed, failed := host_clock_advance(&h, 30)
		testing.expect(t, !failed)
		testing.expect(t, changed)
		testing.expect(t, fs.builds > builds_before)
		testing.expect_value(t, fs.fail_called, 1)
		testing.expect(t, !fs.fail_pending_state)
		testing.expect(t, fs.fail_before_clean)
		testing.expect_value(t, fs.cleaned, 1)
		testing.expect(t, !latest_request_pending(&req))

		// Even with on_fail == nil, deferred dispatch failure still requests
		// one rebuild so UI pending indicators clear and cleanup runs.
		ext_pool2: Task_Pool
		task_pool_init(&ext_pool2, max_workers = 1)
		req2: Latest_Request
		latest_request_init(&req2, {debounce_ms = 30, pool = &ext_pool2})
		defer latest_request_destroy(&req2)

		j2 := new(Fail_Job)
		j2.tag = 88
		_, ok2 := latest_request_submit(&req2, {work = noop_work, cleanup = cleanup, user_data = &fs, job = j2})
		testing.expect(t, ok2)
		task_pool_destroy(&ext_pool2)
		builds_before = fs.builds
		_, _, _, changed2, failed2 := host_clock_advance(&h, 30)
		testing.expect(t, !failed2)
		testing.expect(t, changed2)
		testing.expect(t, fs.builds > builds_before)
		testing.expect_value(t, fs.cleaned, 2)
		testing.expect(t, !latest_request_pending(&req2))
	}
}

@(test)
test_latest_request_submit_validates_before_superseding :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	defer sdl.Quit()

	h: Host
	host_clock_init(&h, driven = true)
	defer host_clock_destroy(&h.clock)
	defer host_tasks_destroy(&h)

	prev_cb := callback_host
	prev_disp := dispatch_host
	callback_host = &h
	dispatch_host = &h
	defer {
		callback_host = prev_cb
		dispatch_host = prev_disp
	}

	// Move driven clock to 100ms so now + max(u64) overflows in host_set_timer.
	_, _, _, _, adv_fail := host_clock_advance(&h, 100)
	testing.expect(t, !adv_fail)

	State :: struct {
		delivered_val: int,
		delivered:     int,
		cleaned:       int,
	}
	Job :: struct {
		val: int,
	}
	work :: proc(_: rawptr, _: ^Task_Cancel) {}
	deliver :: proc(ud: rawptr, raw: rawptr) -> bool {
		s := (^State)(ud)
		s.delivered += 1
		s.delivered_val = (^Job)(raw).val
		return true
	}
	cleanup :: proc(ud: rawptr, raw: rawptr) {
		(^State)(ud).cleaned += 1
		free((^Job)(raw))
	}

	s: State
	req: Latest_Request
	latest_request_init(&req, {debounce_ms = 40})
	defer latest_request_destroy(&req)

	// Submit valid debounced request #1.
	j1 := new(Job); j1.val = 11
	g1, ok1 := latest_request_submit(&req, {work = work, deliver = deliver, cleanup = cleanup, user_data = &s, job = j1})
	testing.expect(t, ok1 && g1 == 1)
	testing.expect(t, latest_request_pending(&req))

	// Attempt request #2 with overflowing debounce_ms (set_timer returns 0).
	// Request #1 MUST stay staged, un-canceled, and at generation 1!
	req.debounce_ms = max(u64)
	j2 := new(Job); j2.val = 22
	g2, ok2 := latest_request_submit(&req, {work = work, deliver = deliver, cleanup = cleanup, user_data = &s, job = j2})
	testing.expect(t, !ok2 && g2 == 0)
	free(j2) // caller retains ownership on failure
	testing.expect_value(t, latest_request_generation(&req), u64(1))
	testing.expect(t, latest_request_pending(&req))
	testing.expect_value(t, s.cleaned, 0)

	// Advance 40ms: request #1 still fires and delivers cleanly!
	_, _, _, _, adv_fail = host_clock_advance(&h, 40)
	testing.expect(t, !adv_fail)
	testing.expect(t, h.tasks.pool != nil)
	testing.expect(t, task_pool_wait(h.tasks.pool, 5 * time.Second))
	testing.expect(t, host_tasks_pump(&h))
	testing.expect_value(t, s.delivered, 1)
	testing.expect_value(t, s.delivered_val, 11)
	testing.expect_value(t, s.cleaned, 1)
	testing.expect(t, !latest_request_pending(&req))

	// Immediate submit failing against an uninitialized pool also leaves an
	// existing staged request untouched.
	req.debounce_ms = 40
	j3 := new(Job); j3.val = 33
	g3, ok3 := latest_request_submit(&req, {work = work, deliver = deliver, cleanup = cleanup, user_data = &s, job = j3})
	testing.expect(t, ok3 && g3 == 2)

	dead_pool: Task_Pool // uninitialized
	req.debounce_ms = 0
	req.pool = &dead_pool
	j4 := new(Job); j4.val = 44
	g4, ok4 := latest_request_submit(&req, {work = work, deliver = deliver, cleanup = cleanup, user_data = &s, job = j4})
	testing.expect(t, !ok4 && g4 == 0)
	free(j4)
	testing.expect_value(t, latest_request_generation(&req), u64(2))
	testing.expect(t, latest_request_pending(&req))
	testing.expect_value(t, s.cleaned, 1)

	// Restore pool = nil on r (s.pool was never overwritten by the failed submit!)
	// and let request #3 fire and deliver.
	req.pool = nil
	_, _, _, _, adv_fail = host_clock_advance(&h, 40)
	testing.expect(t, !adv_fail)
	testing.expect(t, task_pool_wait(h.tasks.pool, 5 * time.Second))
	testing.expect(t, host_tasks_pump(&h))
	testing.expect_value(t, s.delivered, 2)
	testing.expect_value(t, s.delivered_val, 33)
	testing.expect_value(t, s.cleaned, 2)
}

@(test)
test_task_pool_priority_queue_and_idle_cond_wait :: proc(t: ^testing.T) {
	State :: struct {
		mu:        sync.Mutex,
		started_1: bool,
		release_1: bool,
		order:     [dynamic]int,
		cleaned:   int,
	}
	Job :: struct {
		id: int,
		s:  ^State,
	}
	work :: proc(raw: rawptr, _: ^Task_Cancel) {
		j := (^Job)(raw)
		if j.id == 1 {
			sync.atomic_store_explicit(&j.s.started_1, true, .Release)
			for !sync.atomic_load_explicit(&j.s.release_1, .Acquire) {
				time.sleep(time.Millisecond)
			}
		}
		sync.mutex_lock(&j.s.mu)
		append(&j.s.order, j.id)
		sync.mutex_unlock(&j.s.mu)
	}
	cleanup :: proc(ud: rawptr, raw: rawptr) {
		(^State)(ud).cleaned += 1
		free((^Job)(raw))
	}

	pool: Task_Pool
	task_pool_init(&pool, max_workers = 1)
	defer task_pool_destroy(&pool)

	s: State
	defer delete(s.order)

	j1 := new(Job); j1^ = {id = 1, s = &s}
	j2 := new(Job); j2^ = {id = 2, s = &s}
	j3 := new(Job); j3^ = {id = 3, s = &s}
	j4 := new(Job); j4^ = {id = 4, s = &s}

	testing.expect(t, task_pool_submit(&pool, {work = work, cleanup = cleanup, user_data = &s, job = j1}) != 0)
	deadline := time.tick_now()
	for !sync.atomic_load_explicit(&s.started_1, .Acquire) && time.tick_since(deadline) < 5 * time.Second {
		time.sleep(time.Millisecond)
	}
	testing.expect(t, sync.atomic_load_explicit(&s.started_1, .Acquire))

	// Short timeout wait returns false while job 1 is blocked.
	testing.expect(t, !task_pool_wait(&pool, 10 * time.Millisecond))

	// Queue normal jobs 2 & 3, then high-priority job 4 (e.g. image decode).
	testing.expect(t, task_pool_submit(&pool, {work = work, cleanup = cleanup, user_data = &s, job = j2}) != 0)
	testing.expect(t, task_pool_submit(&pool, {work = work, cleanup = cleanup, user_data = &s, job = j3}) != 0)
	testing.expect(t, task_pool_submit_priority(&pool, {work = work, cleanup = cleanup, user_data = &s, job = j4}) != 0)

	// Release job 1 and wait via idle_cond.
	sync.atomic_store_explicit(&s.release_1, true, .Release)
	testing.expect(t, task_pool_wait(&pool, 5 * time.Second))
	_ = task_pool_drain(&pool)

	testing.expect_value(t, s.cleaned, 4)
	testing.expect_value(t, len(s.order), 4)
	if len(s.order) == 4 {
		testing.expect_value(t, s.order[0], 1)
		testing.expect_value(t, s.order[1], 4) // priority job ran ahead of queued normal jobs
		testing.expect_value(t, s.order[2], 2)
		testing.expect_value(t, s.order[3], 3)
	}
}

@(test)
test_run_multi_two_windows_latest_request_isolation :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)

	MW_Job :: struct {
		tag:     int,
		gate:    ^bool, // if non-nil, wait until gate^ or canceled
		ran:     bool,
	}
	MW_State :: struct {
		win1_id:                      Window_Id,
		win2_id:                      Window_Id,
		h1:                           Rebuild_Handle,
		h2:                           Rebuild_Handle,
		w1_elements:                  [1]dagda.Element,
		w2_elements:                  [1]dagda.Element,
		req1_deb:                     Latest_Request,
		req1_task:                    Latest_Request,
		req1_close_deb:               Latest_Request,
		req1_close_task:              Latest_Request,
		req2_deb:                     Latest_Request,
		req2_task:                    Latest_Request,
		w1_gate:                      bool,
		w2_gate:                      bool,
		w1_deb_delivered:             int,
		w1_deb_cleaned:               int,
		w1_task_delivered:            int,
		w1_task_cleaned:              int,
		w1_close_deb_delivered:       int,
		w1_close_deb_cleaned:         int,
		w1_close_task_delivered:      int,
		w1_close_task_cleaned:        int,
		w1_closed_seen:               bool,
		w1_close_deb_pending_after:   bool,
		w1_close_task_pending_after:  bool,
		dead_submit_deb_ok:           bool,
		dead_submit_task_ok:          bool,
		w2_plain_timer_fired:         bool,
		w2_deb_delivered:             int,
		w2_deb_cleaned:               int,
		w2_task_delivered:            int,
		w2_task_cleaned:              int,
		done_flag:                    bool,
	}

	maybe_finish_w2 :: proc(s: ^MW_State) {
		if s.w1_closed_seen && s.w2_plain_timer_fired && s.w2_deb_delivered == 1 && s.w2_task_delivered == 1 {
			sync.atomic_store_explicit(&s.done_flag, true, .Release)
			_ = request_close(s.h2)
		}
	}

	mw_work :: proc(raw: rawptr, cancel: ^Task_Cancel) {
		j := (^MW_Job)(raw)
		j.ran = true
		if j.gate != nil {
			for !task_is_canceled(cancel) && !sync.atomic_load_explicit(j.gate, .Acquire) {
				time.sleep(time.Millisecond)
			}
		}
	}
	mw_deliver :: proc(ud: rawptr, raw: rawptr) -> bool {
		s := (^MW_State)(ud)
		j := (^MW_Job)(raw)
		switch j.tag {
		case 101: s.w1_deb_delivered += 1
		case 102: s.w1_task_delivered += 1
		case 103: s.w1_close_deb_delivered += 1
		case 104: s.w1_close_task_delivered += 1
		case 201: s.w2_deb_delivered += 1
		case 202: s.w2_task_delivered += 1
		}
		maybe_finish_w2(s)
		return true
	}
	mw_cleanup :: proc(ud: rawptr, raw: rawptr) {
		s := (^MW_State)(ud)
		j := (^MW_Job)(raw)
		switch j.tag {
		case 101: s.w1_deb_cleaned += 1
		case 102: s.w1_task_cleaned += 1
		case 103: s.w1_close_deb_cleaned += 1
		case 104: s.w1_close_task_cleaned += 1
		case 201: s.w2_deb_cleaned += 1
		case 202: s.w2_task_cleaned += 1
		}
		free(j)
	}

	w1_view :: proc(ud: rawptr) -> dagda.View {
		s := (^MW_State)(ud)
		s.w1_elements[0] = {info = {id = 1, role = "w1.label"}, kind = .Label, text = "Win 1"}
		return {elements = s.w1_elements[:]}
	}
	w2_view :: proc(ud: rawptr) -> dagda.View {
		s := (^MW_State)(ud)
		s.w2_elements[0] = {info = {id = 1, role = "w2.label"}, kind = .Label, text = "Win 2"}
		return {elements = s.w2_elements[:]}
	}

	w1_on_ready :: proc(ud: rawptr, handle: Rebuild_Handle) {
		s := (^MW_State)(ud)
		s.h1 = handle
		latest_request_init(&s.req1_deb, {debounce_ms = 60})
		latest_request_init(&s.req1_task, {debounce_ms = 0})
		latest_request_init(&s.req1_close_deb, {debounce_ms = 200})
		latest_request_init(&s.req1_close_task, {debounce_ms = 0})

		j101 := new(MW_Job); j101^ = {tag = 101}
		_, _ = latest_request_submit(&s.req1_deb, {work = mw_work, deliver = mw_deliver, cleanup = mw_cleanup, user_data = s, job = j101})

		j102 := new(MW_Job); j102^ = {tag = 102, gate = &s.w1_gate}
		_, _ = latest_request_submit(&s.req1_task, {work = mw_work, deliver = mw_deliver, cleanup = mw_cleanup, user_data = s, job = j102})

		j103 := new(MW_Job); j103^ = {tag = 103}
		_, _ = latest_request_submit(&s.req1_close_deb, {work = mw_work, deliver = mw_deliver, cleanup = mw_cleanup, user_data = s, job = j103})

		j104 := new(MW_Job); j104^ = {tag = 104, gate = &s.w1_gate}
		_, _ = latest_request_submit(&s.req1_close_task, {work = mw_work, deliver = mw_deliver, cleanup = mw_cleanup, user_data = s, job = j104})
	}

	w2_plain_timer_cb :: proc(ud: rawptr, _: Timer_Id) -> bool {
		s := (^MW_State)(ud)
		s.w2_plain_timer_fired = true
		if s.w1_closed_seen {
			// Calling cancel/submit on Window 1's dead request while Window 2 is
			// active (callback_host == h2) must be a no-op and must not cancel
			// Window 2's still-pending req2_deb timer!
			latest_request_cancel(&s.req1_close_deb)
			j_dead := new(MW_Job); j_dead^ = {tag = 999}
			_, ok := latest_request_submit(&s.req1_close_deb, {work = mw_work, deliver = mw_deliver, cleanup = mw_cleanup, user_data = s, job = j_dead})
			if !ok {
				free(j_dead)
			} else {
				s.dead_submit_deb_ok = true
			}
		}
		maybe_finish_w2(s)
		return false
	}

	w2_on_ready :: proc(ud: rawptr, handle: Rebuild_Handle) {
		s := (^MW_State)(ud)
		s.h2 = handle

		// Window 2 gets timer_id = 1 (collides with Window 1's req1_deb timer_id = 1)
		// and task_id = 1 (collides with Window 1's req1_task task_id = 1).
		_ = set_timer(35, w2_plain_timer_cb, s)

		latest_request_init(&s.req2_deb, {debounce_ms = 45})
		latest_request_init(&s.req2_task, {debounce_ms = 0})

		j201 := new(MW_Job); j201^ = {tag = 201}
		_, _ = latest_request_submit(&s.req2_deb, {work = mw_work, deliver = mw_deliver, cleanup = mw_cleanup, user_data = s, job = j201})

		j202 := new(MW_Job); j202^ = {tag = 202, gate = &s.w2_gate}
		_, _ = latest_request_submit(&s.req2_task, {work = mw_work, deliver = mw_deliver, cleanup = mw_cleanup, user_data = s, job = j202})

		// Cancel & destroy Window 1's requests while Window 2 is active:
		// MUST cancel against Window 1's host/pool, NOT Window 2's colliding IDs!
		latest_request_cancel(&s.req1_deb)
		latest_request_destroy(&s.req1_deb)
		latest_request_cancel(&s.req1_task)

		// Now release Window 2's task and close Window 1 while Window 2 stays open.
		sync.atomic_store_explicit(&s.w2_gate, true, .Release)
		_ = request_close(s.h1)
	}

	on_start :: proc(ud: rawptr, sess: ^Window_Session) -> bool {
		s := (^MW_State)(ud)
		id1, h1, ok1 := open_window(sess, {
			title     = "MW Tasks 1",
			width     = 200,
			height    = 120,
			user_data = s,
			view      = w1_view,
			on_ready  = w1_on_ready,
		})
		if !ok1 {
			return false
		}
		s.win1_id = id1
		s.h1 = h1

		id2, h2, ok2 := open_window(sess, {
			title     = "MW Tasks 2",
			width     = 200,
			height    = 120,
			user_data = s,
			view      = w2_view,
			on_ready  = w2_on_ready,
		})
		if !ok2 {
			return false
		}
		s.win2_id = id2
		s.h2 = h2
		return true
	}

	on_window_closed :: proc(ud: rawptr, wid: Window_Id, _: int) {
		s := (^MW_State)(ud)
		if wid == s.win1_id {
			s.w1_closed_seen = true
			// Window 1's pending requests must now report pending == false and be dead.
			s.w1_close_deb_pending_after = latest_request_pending(&s.req1_close_deb)
			s.w1_close_task_pending_after = latest_request_pending(&s.req1_close_task)

			// Cancelling or resubmitting on the closed window's requests must be no-ops
			// and must not touch Window 2's live timers/tasks.
			latest_request_cancel(&s.req1_close_deb)
			latest_request_cancel(&s.req1_close_task)

			j_dead1 := new(MW_Job); j_dead1^ = {tag = 999}
			_, s.dead_submit_deb_ok = latest_request_submit(&s.req1_close_deb, {work = mw_work, deliver = mw_deliver, cleanup = mw_cleanup, user_data = s, job = j_dead1})
			if !s.dead_submit_deb_ok {
				free(j_dead1)
			}

			j_dead2 := new(MW_Job); j_dead2^ = {tag = 999}
			_, s.dead_submit_task_ok = latest_request_submit(&s.req1_close_task, {work = mw_work, deliver = mw_deliver, cleanup = mw_cleanup, user_data = s, job = j_dead2})
			if !s.dead_submit_task_ok {
				free(j_dead2)
			}

			maybe_finish_w2(s)
		}
	}

	watchdog_proc :: proc(data: rawptr) {
		s := (^MW_State)(data)
		for _ in 0 ..< 500 {
			if sync.atomic_load_explicit(&s.done_flag, .Acquire) {
				return
			}
			time.sleep(10 * time.Millisecond)
		}
		sync.atomic_store_explicit(&s.w1_gate, true, .Release)
		sync.atomic_store_explicit(&s.w2_gate, true, .Release)
		_ = request_close(s.h1)
		_ = request_close(s.h2)
	}

	state: MW_State
	defer {
		latest_request_destroy(&state.req1_deb)
		latest_request_destroy(&state.req1_task)
		latest_request_destroy(&state.req1_close_deb)
		latest_request_destroy(&state.req1_close_task)
		latest_request_destroy(&state.req2_deb)
		latest_request_destroy(&state.req2_task)
	}

	wd := thread.create_and_start_with_data(&state, watchdog_proc)
	code := run_multi({
		user_data          = &state,
		last_window_policy = .Quit,
		on_start           = on_start,
		on_window_closed   = on_window_closed,
	})
	sync.atomic_store_explicit(&state.done_flag, true, .Release)
	thread.destroy(wd)

	testing.expect_value(t, code, 0)
	testing.expect(t, state.w1_closed_seen)
	// Window 1's canceled and closed requests never delivered, all cleaned up.
	testing.expect_value(t, state.w1_deb_delivered, 0)
	testing.expect_value(t, state.w1_deb_cleaned, 1)
	testing.expect_value(t, state.w1_task_delivered, 0)
	testing.expect_value(t, state.w1_task_cleaned, 1)
	testing.expect_value(t, state.w1_close_deb_delivered, 0)
	testing.expect_value(t, state.w1_close_deb_cleaned, 1)
	testing.expect_value(t, state.w1_close_task_delivered, 0)
	testing.expect_value(t, state.w1_close_task_cleaned, 1)
	// Window 1's requests became non-pending and dead when Window 1 closed.
	testing.expect(t, !state.w1_close_deb_pending_after)
	testing.expect(t, !state.w1_close_task_pending_after)
	testing.expect(t, !state.dead_submit_deb_ok)
	testing.expect(t, !state.dead_submit_task_ok)
	// Window 2's colliding timer_id=1 and task_id=1 survived and completed cleanly.
	testing.expect(t, state.w2_plain_timer_fired)
	testing.expect_value(t, state.w2_deb_delivered, 1)
	testing.expect_value(t, state.w2_deb_cleaned, 1)
	testing.expect_value(t, state.w2_task_delivered, 1)
	testing.expect_value(t, state.w2_task_cleaned, 1)
}
