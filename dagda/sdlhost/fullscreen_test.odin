package sdlhost

import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// request_fullscreen shares the window's single queued wake with
// request_rebuild and request_close: requests coalesce cleanly, never lose a
// rebuild or close, and report Closed / Stale once the window is shutting down
// or gone.
@(test)
test_request_fullscreen_registry_and_coalescing :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	testing.expect_value(t, request_fullscreen({}, true), Rebuild_Result.Stale)

	if !sdl.Init({.VIDEO}) {
		return
	}
	defer sdl.Quit()
	handle, registered := rebuild_register()
	testing.expect(t, registered)

	count_wakes :: proc(handle: Rebuild_Handle) -> int {
		count := 0
		ev: sdl.Event
		for sdl.PollEvent(&ev) {
			if u32(ev.type) == handle.event_type {
				count += 1
			}
		}
		return count
	}

	// Back-to-back fullscreen requests coalesce to one wake with the latest target.
	testing.expect_value(t, request_fullscreen(handle, true), Rebuild_Result.Posted)
	testing.expect_value(t, request_fullscreen(handle, false), Rebuild_Result.Posted)
	testing.expect_value(t, count_wakes(handle), 1)
	w1 := rebuild_consume_wake(handle)
	testing.expect(t, !w1.rebuild)
	testing.expect(t, !w1.close)
	testing.expect(t, w1.fullscreen_requested)
	testing.expect_value(t, w1.fullscreen_target, false)

	// Consuming cleared the fullscreen flag so a subsequent plain rebuild does not re-issue it.
	testing.expect_value(t, request_rebuild(handle), Rebuild_Result.Posted)
	testing.expect_value(t, count_wakes(handle), 1)
	w2 := rebuild_consume_wake(handle)
	testing.expect(t, w2.rebuild)
	testing.expect(t, !w2.fullscreen_requested)

	// Fullscreen and rebuild share one wake and both survive coalescing.
	testing.expect_value(t, request_rebuild(handle), Rebuild_Result.Posted)
	testing.expect_value(t, request_fullscreen(handle, true), Rebuild_Result.Posted)
	testing.expect_value(t, count_wakes(handle), 1)
	w3 := rebuild_consume_wake(handle)
	testing.expect(t, w3.rebuild)
	testing.expect(t, w3.fullscreen_requested)
	testing.expect_value(t, w3.fullscreen_target, true)

	// A close queued alongside a fullscreen request is never lost.
	testing.expect_value(t, request_fullscreen(handle, true), Rebuild_Result.Posted)
	testing.expect_value(t, request_close(handle), Rebuild_Result.Posted)
	testing.expect_value(t, count_wakes(handle), 1)
	w4 := rebuild_consume_wake(handle)
	testing.expect(t, w4.close)

	rebuild_mark_closing(handle)
	testing.expect_value(t, request_fullscreen(handle, true), Rebuild_Result.Closed)
	rebuild_unregister(handle)
	testing.expect_value(t, request_fullscreen(handle, true), Rebuild_Result.Stale)
}

@(private = "file")
Mock_FS_State :: struct {
	set_calls:   int,
	last_target: bool,
	accept_set:  bool,
	sync_apply:  bool,
	actual:      bool,
}

@(private = "file", thread_local)
mock_fs: Mock_FS_State

@(private = "file")
mock_fs_set :: proc(_: ^sdl.Window, fullscreen: bool) -> bool {
	mock_fs.set_calls += 1
	mock_fs.last_target = fullscreen
	if !mock_fs.accept_set {
		return false
	}
	if mock_fs.sync_apply {
		mock_fs.actual = fullscreen
	}
	return true
}

@(private = "file")
mock_fs_is_active :: proc(_: ^sdl.Window) -> bool {
	return mock_fs.actual
}

@(private = "file")
FS_App_State :: struct {
	slide:        int,
	builds:       int,
	observed:     [dynamic]bool,
	rebuild_on_cb: bool,
	elements:     [1]dagda.Canvas_Element,
}

@(private = "file")
fs_app_canvas :: proc(ctx: rawptr) -> dagda.Canvas {
	s := (^FS_App_State)(ctx)
	s.builds += 1
	s.elements[0] = {info = {id = 1, role = "slide.title"}, kind = .Label, text = "Slide", bounds = {16, 16, 200, 40}}
	return {size = {320, 180}, elements = s.elements[:]}
}

@(private = "file")
fs_app_on_key :: proc(ctx: rawptr, key: Key, mods: Key_Mods, repeat: bool) -> bool {
	s := (^FS_App_State)(ctx)
	if mods != {} || repeat {
		return false
	}
	if key == .Right {
		s.slide += 1
		return true
	}
	return false
}

@(private = "file")
fs_app_on_fullscreen :: proc(ctx: rawptr, fullscreen: bool) -> bool {
	s := (^FS_App_State)(ctx)
	append(&s.observed, fullscreen)
	return s.rebuild_on_cb
}

@(private = "file")
fs_setup_mock_host :: proc(t: ^testing.T, state: ^FS_App_State, accept_set, sync_apply: bool) -> Host {
	mock_fs = {accept_set = accept_set, sync_apply = sync_apply}
	state^ = {slide = 3, rebuild_on_cb = true}
	h: Host
	h.viewport = {width = 320, height = 180}
	h.app = {
		user_data     = state,
		canvas        = fs_app_canvas,
		on_key        = fs_app_on_key,
		on_fullscreen = fs_app_on_fullscreen,
	}
	h.fullscreen_ops = {
		set       = mock_fs_set,
		is_active = mock_fs_is_active,
	}
	testing.expect(t, host_rebuild_frame(&h))
	state.builds = 0
	return h
}

// Asynchronous compositor: requesting fullscreen does NOT trigger on_fullscreen
// until SDL emits WINDOW_ENTER_FULLSCREEN, and ordinary rebuilds while pending
// or active never re-issue SDL_SetWindowFullscreen.
@(test)
test_fullscreen_async_pending_active_and_no_reissue_on_rebuild :: proc(t: ^testing.T) {
	state: FS_App_State
	h := fs_setup_mock_host(t, &state, accept_set = true, sync_apply = false)
	defer {
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		delete(state.observed)
	}

	// 1. Request entering fullscreen on an async compositor: set() called once,
	//    actual state stays false, on_fullscreen NOT called yet.
	rebuild := host_apply_fullscreen_request(&h, true)
	testing.expect(t, !rebuild)
	testing.expect_value(t, mock_fs.set_calls, 1)
	testing.expect_value(t, mock_fs.last_target, true)
	testing.expect_value(t, h.fullscreen, false)
	testing.expect_value(t, len(state.observed), 0)

	// 2. Ordinary rebuilds while fullscreen is pending must NOT re-issue set().
	testing.expect(t, host_rebuild_frame(&h))
	right_ev: sdl.Event
	right_ev.type = .KEY_DOWN
	right_ev.key.key = sdl.K_RIGHT
	key_rebuild, _, _ := host_dispatch_key_event(&h, &right_ev)
	testing.expect(t, key_rebuild)
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, state.slide, 4)
	testing.expect_value(t, mock_fs.set_calls, 1)
	testing.expect_value(t, len(state.observed), 0)

	// 3. Compositor completes the transition via WINDOW_ENTER_FULLSCREEN.
	mock_fs.actual = true
	enter_ev: sdl.Event
	enter_ev.type = .WINDOW_ENTER_FULLSCREEN
	builds_before := state.builds
	testing.expect(t, host_handle_window_event(&h, &enter_ev))
	testing.expect_value(t, h.fullscreen, true)
	testing.expect_value(t, len(state.observed), 1)
	testing.expect_value(t, state.observed[0], true)
	testing.expect_value(t, state.builds, builds_before + 1)

	// 4. Ordinary rebuilds while active, and redundant enter requests, do NOT re-issue set().
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !host_apply_fullscreen_request(&h, true))
	testing.expect_value(t, mock_fs.set_calls, 1)
	testing.expect_value(t, len(state.observed), 1)

	// 5. Request leaving fullscreen: pending until WINDOW_LEAVE_FULLSCREEN arrives.
	testing.expect(t, !host_apply_fullscreen_request(&h, false))
	testing.expect_value(t, mock_fs.set_calls, 2)
	testing.expect_value(t, mock_fs.last_target, false)
	testing.expect_value(t, h.fullscreen, true)
	testing.expect_value(t, len(state.observed), 1)

	// Ordinary rebuild while leave is pending does NOT re-issue set().
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, mock_fs.set_calls, 2)

	// 6. Compositor confirms leave via WINDOW_LEAVE_FULLSCREEN.
	mock_fs.actual = false
	leave_ev: sdl.Event
	leave_ev.type = .WINDOW_LEAVE_FULLSCREEN
	testing.expect(t, host_handle_window_event(&h, &leave_ev))
	testing.expect_value(t, h.fullscreen, false)
	testing.expect_value(t, len(state.observed), 2)
	testing.expect_value(t, state.observed[1], false)

	// Redundant leave request while windowed is a no-op.
	testing.expect(t, !host_apply_fullscreen_request(&h, false))
	testing.expect_value(t, mock_fs.set_calls, 2)
}

// Declined requests (either SDL returns false or the compositor silently
// ignores the request) never report fullscreen active, and compositor-initiated
// transitions are observed faithfully.
@(test)
test_fullscreen_declined_and_compositor_initiated :: proc(t: ^testing.T) {
	// Case 1: SDL rejects SetWindowFullscreen (returns false).
	{
		state: FS_App_State
		h := fs_setup_mock_host(t, &state, accept_set = false, sync_apply = false)
		defer {
			dagda.frame_destroy(&h.driver_frame)
			dagda.frame_destroy(&h.frame)
			delete(state.observed)
		}
		testing.expect(t, !host_apply_fullscreen_request(&h, true))
		testing.expect_value(t, mock_fs.set_calls, 1)
		testing.expect_value(t, h.fullscreen, false)
		testing.expect_value(t, len(state.observed), 0)
		// Ordinary rebuild after decline does not re-issue.
		testing.expect(t, host_rebuild_frame(&h))
		testing.expect_value(t, mock_fs.set_calls, 1)
	}

	// Case 2: Compositor ignores request, then later toggles fullscreen externally.
	{
		state: FS_App_State
		h := fs_setup_mock_host(t, &state, accept_set = true, sync_apply = false)
		defer {
			dagda.frame_destroy(&h.driver_frame)
			dagda.frame_destroy(&h.frame)
			delete(state.observed)
		}
		testing.expect(t, !host_apply_fullscreen_request(&h, true))
		testing.expect_value(t, h.fullscreen, false)
		testing.expect_value(t, len(state.observed), 0)

		// Compositor-initiated enter then leave without any app request.
		mock_fs.actual = true
		enter_ev: sdl.Event
		enter_ev.type = .WINDOW_ENTER_FULLSCREEN
		testing.expect(t, host_handle_window_event(&h, &enter_ev))
		testing.expect_value(t, h.fullscreen, true)
		testing.expect_value(t, len(state.observed), 1)
		testing.expect_value(t, state.observed[0], true)

		mock_fs.actual = false
		leave_ev: sdl.Event
		leave_ev.type = .WINDOW_LEAVE_FULLSCREEN
		testing.expect(t, host_handle_window_event(&h, &leave_ev))
		testing.expect_value(t, h.fullscreen, false)
		testing.expect_value(t, len(state.observed), 2)
		testing.expect_value(t, state.observed[1], false)
	}
}

// Synchronous backend: when SetWindowFullscreen flips the window flag
// immediately and SDL also queues WINDOW_ENTER/LEAVE_FULLSCREEN, on_fullscreen
// is invoked exactly once per actual transition.
@(test)
test_fullscreen_synchronous_backend_is_idempotent :: proc(t: ^testing.T) {
	state: FS_App_State
	h := fs_setup_mock_host(t, &state, accept_set = true, sync_apply = true)
	defer {
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		delete(state.observed)
	}

	testing.expect(t, host_apply_fullscreen_request(&h, true))
	testing.expect_value(t, h.fullscreen, true)
	testing.expect_value(t, len(state.observed), 1)
	testing.expect_value(t, state.observed[0], true)

	// Subsequent WINDOW_ENTER_FULLSCREEN does not double-notify.
	enter_ev: sdl.Event
	enter_ev.type = .WINDOW_ENTER_FULLSCREEN
	testing.expect(t, host_handle_window_event(&h, &enter_ev))
	testing.expect_value(t, len(state.observed), 1)

	testing.expect(t, host_apply_fullscreen_request(&h, false))
	testing.expect_value(t, h.fullscreen, false)
	testing.expect_value(t, len(state.observed), 2)
	testing.expect_value(t, state.observed[1], false)

	leave_ev: sdl.Event
	leave_ev.type = .WINDOW_LEAVE_FULLSCREEN
	testing.expect(t, host_handle_window_event(&h, &leave_ev))
	testing.expect_value(t, len(state.observed), 2)
}

// Live SDL run on dummy backend: starts windowed on slide 3, exercises two
// full enter/exit fullscreen cycles via request_fullscreen and Escape,
// observes actual transitions through App.on_fullscreen, and closes cleanly.
@(test)
test_fullscreen_live_two_cycles_sdl_dummy :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)

	Live_Deck :: struct {
		t:           ^testing.T,
		slide:       int,
		presenting:  bool,
		fullscreen:  bool,
		menus_hidden: bool,
		cycles_done: int,
		handle:      Rebuild_Handle,
		observed:    [dynamic]bool,
		elements:    [1]dagda.Canvas_Element,
	}

	deck := Live_Deck{t = t, slide = 3}
	defer delete(deck.observed)

	canvas :: proc(ctx: rawptr) -> dagda.Canvas {
		d := (^Live_Deck)(ctx)
		d.elements[0] = {info = {id = 1, role = "deck.slide"}, kind = .Label, text = "Slide 3", bounds = {20, 48, 320, 60}}
		return {size = {400, 240}, elements = d.elements[:]}
	}

	on_ready :: proc(ctx: rawptr, handle: Rebuild_Handle) {
		d := (^Live_Deck)(ctx)
		d.handle = handle
		d.presenting = true
		d.menus_hidden = true
		testing.expect_value(d.t, request_fullscreen(handle, true), Rebuild_Result.Posted)
	}

	on_key :: proc(ctx: rawptr, key: Key, mods: Key_Mods, repeat: bool) -> bool {
		d := (^Live_Deck)(ctx)
		if key == .Escape && mods == {} && !repeat && (d.presenting || d.fullscreen) {
			d.presenting = false
			d.menus_hidden = false
			testing.expect_value(d.t, request_fullscreen(d.handle, false), Rebuild_Result.Posted)
			return true
		}
		return false
	}

	on_fullscreen :: proc(ctx: rawptr, fullscreen: bool) -> bool {
		d := (^Live_Deck)(ctx)
		d.fullscreen = fullscreen
		append(&d.observed, fullscreen)
		if fullscreen {
			// Press Escape to exit Present mode.
			ev: sdl.Event
			ev.type = .KEY_DOWN
			ev.key.key = sdl.K_ESCAPE
			ev.key.down = true
			testing.expect(d.t, sdl.PushEvent(&ev))
		} else {
			d.cycles_done += 1
			if d.cycles_done < 2 {
				d.presenting = true
				d.menus_hidden = true
				testing.expect_value(d.t, request_fullscreen(d.handle, true), Rebuild_Result.Posted)
			} else {
				testing.expect_value(d.t, request_close(d.handle), Rebuild_Result.Posted)
			}
		}
		return true
	}

	rc := run({
		title         = "Fullscreen Live Test",
		width         = 400,
		height        = 240,
		user_data     = &deck,
		canvas        = canvas,
		on_ready      = on_ready,
		on_key        = on_key,
		on_fullscreen = on_fullscreen,
		menus_hidden  = &deck.menus_hidden,
	})
	testing.expect_value(t, rc, 0)
	testing.expect_value(t, deck.slide, 3)
	testing.expect_value(t, deck.presenting, false)
	testing.expect_value(t, deck.fullscreen, false)
	testing.expect_value(t, deck.cycles_done, 2)
	if testing.expect_value(t, len(deck.observed), 4) {
		testing.expect_value(t, deck.observed[0], true)
		testing.expect_value(t, deck.observed[1], false)
		testing.expect_value(t, deck.observed[2], true)
		testing.expect_value(t, deck.observed[3], false)
	}
}
