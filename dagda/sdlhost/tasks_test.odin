#+test
package sdlhost

import "core:fmt"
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
