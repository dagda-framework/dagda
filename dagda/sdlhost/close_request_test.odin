package sdlhost

import "core:sync"
import "core:testing"
import "core:thread"
import "dagda:dagda"
import sdl "vendor:sdl3"

// request_close shares the window's single queued wake with rebuild requests:
// a close is never lost behind a pending rebuild, and the host learns about it
// when it consumes the wake.
@(test)
test_request_close_registry :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	testing.expect_value(t, request_close({}), Rebuild_Result.Stale)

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

	// A plain rebuild wake does not ask to close.
	testing.expect_value(t, request_rebuild(handle), Rebuild_Result.Posted)
	testing.expect_value(t, count_wakes(handle), 1)
	testing.expect(t, !rebuild_consume_pending(handle))

	// A close behind an already queued rebuild rides the same wake.
	testing.expect_value(t, request_rebuild(handle), Rebuild_Result.Posted)
	testing.expect_value(t, request_close(handle), Rebuild_Result.Posted)
	testing.expect_value(t, request_rebuild(handle), Rebuild_Result.Posted)
	testing.expect_value(t, count_wakes(handle), 1)
	testing.expect(t, rebuild_consume_pending(handle), "the consumed wake must report the close")

	// Shutting down and gone windows report Closed and Stale, as for rebuilds.
	rebuild_mark_closing(handle)
	testing.expect_value(t, request_close(handle), Rebuild_Result.Closed)
	rebuild_unregister(handle)
	testing.expect_value(t, request_close(handle), Rebuild_Result.Stale)
}

@(private = "file")
Close_Fixture :: struct {
	t:            ^testing.T,
	host_thread:  int,
	decline:      int, // how many close requests to decline before accepting
	hook_calls:   int,
	hint_off:     bool, // quit-on-last-window-close was "0" inside the hook
	builds_at_hook: int,
	builds:       int,
	prompt_shown: bool,
	finish:       bool, // after the second decline, finish with request_close
	handle:       Rebuild_Handle,
	fields:       [2]dagda.Canvas_Element,
	log:          [dynamic]string,
}

@(private = "file")
close_queue :: proc(t: ^testing.T, kind: sdl.EventType, text: cstring = nil, key: sdl.Keycode = 0) {
	ev: sdl.Event
	ev.type = kind
	#partial switch kind {
	case .KEY_DOWN: ev.key.key = key
	case .TEXT_EDITING: ev.edit.text = text
	}
	testing.expect(t, sdl.PushEvent(&ev))
}

@(private = "file")
close_hook :: proc(ctx: rawptr) -> bool {
	s := (^Close_Fixture)(ctx)
	testing.expect_value(s.t, sync.current_thread_id(), s.host_thread)
	s.hook_calls += 1
	s.hint_off = string(sdl.GetHint(sdl.HINT_QUIT_ON_LAST_WINDOW_CLOSE)) == "0"
	s.builds_at_hook = s.builds
	append(&s.log, "hook")
	if s.hook_calls <= s.decline {
		s.prompt_shown = true
		return false
	}
	return true
}

@(private = "file")
close_observe :: proc(ctx: rawptr, id: dagda.Object_Id, composing: bool) {
	s := (^Close_Fixture)(ctx)
	append(&s.log, composing ? "composition start" : "composition end")
}

@(private = "file")
close_ready :: proc(ctx: rawptr, handle: Rebuild_Handle) {
	(^Close_Fixture)(ctx).handle = handle
}

@(private = "file")
close_canvas :: proc(ctx: rawptr) -> dagda.Canvas {
	s := (^Close_Fixture)(ctx)
	s.builds += 1
	switch {
	case s.builds == 1:
		// Focus the field, start a composition, then press the close button.
		close_queue(s.t, .KEY_DOWN, key = sdl.K_TAB)
		close_queue(s.t, .TEXT_EDITING, "e")
		close_queue(s.t, .WINDOW_CLOSE_REQUESTED)
	case s.prompt_shown && s.hook_calls == 1:
		// The decline rebuilt the frame so the prompt can show. Now the
		// person tries Command+Q (a platform quit) as well.
		append(&s.log, "prompt")
		close_queue(s.t, .QUIT)
		s.prompt_shown = false
	case s.prompt_shown && s.hook_calls == 2 && s.finish:
		// The writer answers the prompt; a worker finishes the close.
		append(&s.log, "prompt")
		s.prompt_shown = false
		worker := thread.create_and_start_with_poly_data(s, proc(s: ^Close_Fixture) {
			testing.expect_value(s.t, request_close(s.handle), Rebuild_Result.Posted)
		})
		thread.join(worker)
		thread.destroy(worker)
		append(&s.log, "request_close")
	}
	return {size = {width = 320, height = 160}, elements = s.fields[:]}
}

@(private = "file")
close_run :: proc(s: ^Close_Fixture) -> int {
	s.host_thread = sync.current_thread_id()
	s.fields = {
		{info = {id = 0, role = "title"}, kind = .Label, text = "a", bounds = {10, 10, 200, 40}},
		{info = {id = 2, role = "body"}, kind = .Label, text = "b", bounds = {10, 70, 200, 40}},
	}
	ids := [?]dagda.Object_Id{0, 2}
	app := App{
		user_data = s, canvas = close_canvas, editable_text_targets = ids[:],
		text_edit = {enabled = true}, on_composition = close_observe,
		on_close_request = close_hook, on_ready = close_ready,
	}
	return run(app, {control_stdin = true})
}

// The close button and a platform quit each ask the app once; declining keeps
// the window, its focus and its live composition, and rebuilds so a prompt
// can show; request_close from another thread then ends the run with 0
// without asking again. The quit-on-last-window hint is off only for the run.
@(test)
test_close_request_declined_then_request_close :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)

	s := Close_Fixture{t = t, decline = 2, finish = true}
	defer delete(s.log)
	testing.expect_value(t, close_run(&s), 0)

	testing.expect_value(t, s.hook_calls, 2)
	testing.expect(t, s.hint_off, "quit-on-last-window-close must be off during the run")
	testing.expect(t, string(sdl.GetHint(sdl.HINT_QUIT_ON_LAST_WINDOW_CLOSE)) != "0", "the hint must be restored after the run")
	expected := [?]string{
		"composition start",
		"hook", "prompt",         // close button declined; rebuilt; composition still live
		"hook", "prompt",         // Command+Q declined the same way
		"request_close",
		"composition end",        // only shutdown ends the composition
	}
	testing.expect_value(t, len(s.log), len(expected))
	for got, i in s.log[:min(len(s.log), len(expected))] {
		testing.expectf(t, got == expected[i], "log[%d] = %q, want %q", i, got, expected[i])
	}
}

// Accepting the first request closes at once with 0, and no rebuild follows
// the hook.
@(test)
test_close_request_accepted :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)

	s := Close_Fixture{t = t, decline = 0}
	defer delete(s.log)
	testing.expect_value(t, close_run(&s), 0)
	testing.expect_value(t, s.hook_calls, 1)
	testing.expect_value(t, s.builds, s.builds_at_hook)
	testing.expect_value(t, len(s.log), 3)
	if len(s.log) == 3 {
		testing.expect_value(t, s.log[0], "composition start")
		testing.expect_value(t, s.log[1], "hook")
		testing.expect_value(t, s.log[2], "composition end")
	}
}
