#+test
package sdlhost

import "base:runtime"
import "core:os"
import "core:strings"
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

// Quit_Env_Guard isolates a hint test from the launching shell: it saves
// the inherited SDL_QUIT_ON_LAST_WINDOW_CLOSE, clears it from the process
// environment, SDL's copy of it and the hint, and puts it back afterwards.
@(private = "file")
Quit_Env_Guard :: struct {
	had:   bool,
	value: string,
}

@(private = "file")
quit_env_isolate :: proc() -> (g: Quit_Env_Guard) {
	name := string(sdl.HINT_QUIT_ON_LAST_WINDOW_CLOSE)
	g.value, g.had = os.lookup_env(name, context.allocator)
	quit_env_clear()
	return
}

@(private = "file")
quit_env_clear :: proc() {
	_ = os.unset_env(string(sdl.HINT_QUIT_ON_LAST_WINDOW_CLOSE))
	// SDL_Quit at the end of each run tears down SDL's environment copy,
	// so it is looked up again whenever it is used.
	_ = sdl.UnsetEnvironmentVariable(sdl.GetEnvironment(), sdl.HINT_QUIT_ON_LAST_WINDOW_CLOSE)
	_ = sdl.ResetHint(sdl.HINT_QUIT_ON_LAST_WINDOW_CLOSE)
}

@(private = "file")
quit_env_set :: proc(t: ^testing.T, value: cstring) {
	testing.expect(t, os.set_env(string(sdl.HINT_QUIT_ON_LAST_WINDOW_CLOSE), string(value)) == nil)
	testing.expect(t, sdl.SetEnvironmentVariable(sdl.GetEnvironment(), sdl.HINT_QUIT_ON_LAST_WINDOW_CLOSE, value, true))
}

@(private = "file")
quit_env_restore :: proc(g: ^Quit_Env_Guard) {
	quit_env_clear()
	if g.had {
		_ = os.set_env(string(sdl.HINT_QUIT_ON_LAST_WINDOW_CLOSE), g.value)
		value_c := strings.clone_to_cstring(g.value)
		_ = sdl.SetEnvironmentVariable(sdl.GetEnvironment(), sdl.HINT_QUIT_ON_LAST_WINDOW_CLOSE, value_c, true)
		delete(value_c)
	}
	delete(g.value)
	g^ = {}
}

@(private = "file")
Hint_Source :: enum { Unset, Code, Environment }

@(private = "file")
hint_now :: proc() -> (value: string, ok: bool) {
	v := sdl.GetHint(sdl.HINT_QUIT_ON_LAST_WINDOW_CLOSE)
	if v == nil {
		return "", false
	}
	return strings.clone(string(v)), true
}

// The caller's SDL_QUIT_ON_LAST_WINDOW_CLOSE is the same after run as before
// it, whether it was unset, set in code, or set in the environment, to "0" or
// "1", after a normal run and after a failed startup. Inside a run with the
// hook the hint is always "0".
@(test)
test_close_request_preserves_quit_hint :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl_test_expect_quit(t) { return }

	// An environment value is set in the process environment, as a shell
	// would, and in SDL's copy of it.
	env_guard := quit_env_isolate()
	defer quit_env_restore(&env_guard)
	defer _ = sdl.ResetHint(sdl.HINT_VIDEO_DRIVER)

	Case :: struct { source: Hint_Source, value: cstring, fail_start: bool }
	cases := [?]Case{
		{.Unset, nil, false}, {.Unset, nil, true},
		{.Code, "0", false}, {.Code, "0", true},
		{.Code, "1", false}, {.Code, "1", true},
		{.Environment, "0", false}, {.Environment, "0", true},
		{.Environment, "1", false}, {.Environment, "1", true},
	}
	for c in cases {
		quit_env_clear()
		switch c.source {
		case .Unset:
		case .Code:
			testing.expect(t, sdl.SetHint(sdl.HINT_QUIT_ON_LAST_WINDOW_CLOSE, c.value))
		case .Environment:
			quit_env_set(t, c.value)
		}
		if c.fail_start {
			// OVERRIDE, because SDL_VIDEODRIVER in the environment outranks a
			// normal-priority hint.
			testing.expect(t, sdl.SetHintWithPriority(sdl.HINT_VIDEO_DRIVER, "dagda-no-such-driver", .OVERRIDE))
		}

		before, had_before := hint_now()
		s := Close_Fixture{t = t, decline = 0}
		code := close_run(&s)
		_ = sdl.ResetHint(sdl.HINT_VIDEO_DRIVER)
		after, had_after := hint_now()

		testing.expectf(t, code == (c.fail_start ? 1 : 0), "%v %v fail_start=%v: run returned %d", c.source, c.value, c.fail_start, code)
		if !c.fail_start {
			testing.expectf(t, s.hint_off, "%v %v: the hint must be 0 inside the run", c.source, c.value)
		}
		testing.expectf(t, had_after == had_before && after == before,
			"%v %v fail_start=%v: hint before=%q (%v) after=%q (%v)", c.source, c.value, c.fail_start, before, had_before, after, had_after)
		delete(before)
		delete(after)
		delete(s.log)
	}
}

// A caller's OVERRIDE keeps its priority across run: it still wins over a
// conflicting environment value afterwards, and an ordinary write it refused
// before run is still refused, after a normal run and after a failed startup.
@(test)
test_close_request_keeps_caller_override_priority :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl_test_expect_quit(t) { return }
	hint :: sdl.HINT_QUIT_ON_LAST_WINDOW_CLOSE
	env_guard := quit_env_isolate()
	defer quit_env_restore(&env_guard)
	defer _ = sdl.ResetHint(sdl.HINT_VIDEO_DRIVER)

	envs := [?]cstring{nil, "1"}
	for env_value in envs {
		for fail_start in ([?]bool{false, true}) {
			quit_env_clear()
			if env_value != nil {
				quit_env_set(t, env_value)
			}
			testing.expect(t, sdl.SetHintWithPriority(hint, "0", .OVERRIDE))
			testing.expect(t, !sdl.SetHint(hint, "1"), "before run, an ordinary write must be refused")
			testing.expect_value(t, string(sdl.GetHint(hint)), "0")
			if fail_start {
				testing.expect(t, sdl.SetHintWithPriority(sdl.HINT_VIDEO_DRIVER, "dagda-no-such-driver", .OVERRIDE))
			}

			s := Close_Fixture{t = t, decline = 0}
			code := close_run(&s)
			delete(s.log)
			_ = sdl.ResetHint(sdl.HINT_VIDEO_DRIVER)

			testing.expectf(t, code == (fail_start ? 1 : 0), "env=%v fail_start=%v: run returned %d", env_value, fail_start, code)
			testing.expectf(t, string(sdl.GetHint(hint)) == "0", "env=%v fail_start=%v: the caller's OVERRIDE must still win, got %q", env_value, fail_start, sdl.GetHint(hint))
			testing.expectf(t, !sdl.SetHint(hint, "1"), "env=%v fail_start=%v: after run, an ordinary write must still be refused", env_value, fail_start)
			testing.expectf(t, string(sdl.GetHint(hint)) == "0", "env=%v fail_start=%v: the refused write must not change the value", env_value, fail_start)
		}
	}
}

// When the host cannot take its own copy of the caller's value, it changes
// nothing: the value and its priority stay as they were.
@(test)
test_close_request_failed_snapshot_leaves_hint :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	hint :: sdl.HINT_QUIT_ON_LAST_WINDOW_CLOSE
	// A shell value would make SDL refuse the normal-priority setup write.
	env_guard := quit_env_isolate()
	defer quit_env_restore(&env_guard)

	testing.expect(t, sdl.SetHint(hint, "1"))
	o, ok := quit_hint_override(runtime.nil_allocator())
	testing.expect(t, !ok, "a failed copy must fail the guard")
	testing.expect(t, !o.active)
	testing.expect_value(t, string(sdl.GetHint(hint)), "1")
	// Still at normal priority: another ordinary write is accepted.
	testing.expect(t, sdl.SetHint(hint, "1"))

	// With a working allocator the same state is guarded and restored.
	o, ok = quit_hint_override()
	testing.expect(t, ok)
	testing.expect_value(t, string(sdl.GetHint(hint)), "0")
	quit_hint_restore(&o)
	testing.expect_value(t, string(sdl.GetHint(hint)), "1")
	testing.expect(t, sdl.SetHint(hint, "1"))
}

// Limited_Allocator passes the first `remaining` allocations to its backing
// allocator and refuses the rest; frees always go through.
@(private = "file")
Limited_Allocator :: struct {
	backing:   runtime.Allocator,
	remaining: int,
}

@(private = "file")
limited_allocator_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	l := (^Limited_Allocator)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if l.remaining <= 0 {
			return nil, .Out_Of_Memory
		}
		l.remaining -= 1
	}
	return l.backing.procedure(l.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// Teardown must not depend on a second allocation: the startup copy of the
// caller's "1" succeeds, the allocator then refuses everything, and the
// restore still puts "1" back at normal priority.
@(test)
test_close_request_restore_needs_no_allocation :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	hint :: sdl.HINT_QUIT_ON_LAST_WINDOW_CLOSE
	env_guard := quit_env_isolate()
	defer quit_env_restore(&env_guard)

	testing.expect(t, sdl.SetHint(hint, "1"))
	limited := Limited_Allocator{backing = context.allocator, remaining = 1}
	o, ok := quit_hint_override(runtime.Allocator{procedure = limited_allocator_proc, data = &limited})
	testing.expect(t, ok, "the startup copy fits in the one allowed allocation")
	testing.expect_value(t, limited.remaining, 0)
	testing.expect_value(t, string(sdl.GetHint(hint)), "0")

	quit_hint_restore(&o)
	testing.expect_value(t, string(sdl.GetHint(hint)), "1")
	testing.expect(t, sdl.SetHint(hint, "1"), "the restored value must keep its normal priority")
}
