#+test
package sdlhost

import "core:strings"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(private = "file")
Restore_App :: struct {
	show_a:     bool,
	show_b:     bool,
	text_a:     string, // owned
	text_b:     string,
	commits:    int,
	composing:  [dynamic]bool,
	elements:   [3]dagda.Canvas_Element,
	editable:   [2]dagda.Object_Id,
}

@(private = "file")
FIELD_A :: dagda.Object_Id(10)
@(private = "file")
FIELD_B :: dagda.Object_Id(11)
@(private = "file")
BUTTON :: dagda.Object_Id(20)

@(private = "file")
restore_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	app := (^Restore_App)(user_data)
	n := 0
	if app.show_a {
		app.elements[n] = {info = {id = FIELD_A, role = "field.a"}, kind = .Label, text = app.text_a, bounds = {x = 20, y = 20, width = 300, height = 40}}
		n += 1
	}
	if app.show_b {
		app.elements[n] = {info = {id = FIELD_B, role = "field.b"}, kind = .Label, text = app.text_b, bounds = {x = 20, y = 80, width = 300, height = 40}}
		n += 1
	}
	app.elements[n] = {info = {id = BUTTON, role = "button"}, kind = .Button, text = "Go", bounds = {x = 20, y = 140, width = 100, height = 40}}
	n += 1
	return {size = {width = 400, height = 240}, elements = app.elements[:n]}
}

@(private = "file")
restore_commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	app := (^Restore_App)(user_data)
	if id != FIELD_A {
		return false
	}
	delete(app.text_a)
	app.text_a = strings.clone(new_text)
	app.commits += 1
	return true
}

@(private = "file")
restore_composition :: proc(user_data: rawptr, id: dagda.Object_Id, composing: bool) {
	app := (^Restore_App)(user_data)
	append(&app.composing, composing)
}

// Activation handler for the trampoline tests: id 1 asks for a restore and
// refuses (no rebuild), id 2 asks for a restore and accepts, id 3 accepts an
// unrelated command without asking.
@(private = "file")
restore_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	switch id {
	case 1:
		_ = restore_text_focus(FIELD_A)
		return false
	case 2:
		return restore_text_focus(FIELD_A)
	case 3:
		return true
	}
	return false
}

@(private = "file")
restore_setup :: proc(t: ^testing.T, app: ^Restore_App, h: ^Host) -> bool {
	app.show_a = true
	app.show_b = true
	app.text_a = strings.clone("abcd")
	app.text_b = "other"
	app.editable = {FIELD_A, FIELD_B}
	h.app = App{
		user_data             = app,
		canvas                = restore_canvas,
		text_edit             = {enabled = true, on_commit = restore_commit},
		editable_text_targets = app.editable[:],
		on_composition        = restore_composition,
	}
	h.viewport = {width = 400, height = 240}
	h.menu.highlighted = -1
	callback_host = h
	return testing.expect(t, host_rebuild_frame(h))
}

@(private = "file")
restore_teardown :: proc(app: ^Restore_App, h: ^Host) {
	callback_host = nil
	text_edit_destroy(&h.text_edit)
	dagda.frame_destroy(&h.frame)
	dagda.frame_destroy(&h.driver_frame)
	delete(app.text_a)
	delete(app.composing)
}

@(private = "file")
restore_focus_a :: proc(h: ^Host, anchor, caret: int) {
	_ = text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, FIELD_A, h.app.editable_text_targets)
	h.text_edit.session.anchor = anchor
	h.text_edit.session.caret = caret
}

// restore_request asks from inside a callback scope that returns true, as
// App.handle or on_key would before the rebuild it requests.
@(private = "file")
restore_request :: proc(id: dagda.Object_Id) -> bool {
	scope := focus_restore_enter(true)
	queued := restore_text_focus(id)
	focus_restore_leave(scope, true)
	return queued
}

@(private = "file")
restore_type :: proc(h: ^Host, text: cstring) {
	ev: sdl.Event
	ev.type = .TEXT_INPUT
	ev.text.text = text
	_ = host_dispatch_text_event(h, &ev)
}

// The field leaves the frame and comes back: a reversed selection
// (anchor after caret) returns with its direction, and typing replaces it.
@(test)
test_restore_text_focus_round_trip :: proc(t: ^testing.T) {
	app: Restore_App
	h: Host
	defer restore_teardown(&app, &h)
	if !restore_setup(t, &app, &h) {
		return
	}
	restore_focus_a(&h, 4, 2)
	live, live_ok := saved_text_focus()
	testing.expect(t, live_ok)
	testing.expect_value(t, live, Text_Focus{id = FIELD_A, anchor = 4, caret = 2})

	app.show_a = false
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !h.text_edit.focused)
	saved, saved_ok := saved_text_focus()
	testing.expect(t, saved_ok)
	testing.expect_value(t, saved, Text_Focus{id = FIELD_A, anchor = 4, caret = 2})

	// Nothing comes back on its own.
	app.show_a = true
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !h.text_edit.focused)

	testing.expect(t, restore_request(FIELD_A))
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, h.text_edit.focused)
	testing.expect_value(t, h.text_edit.active_id, FIELD_A)
	testing.expect_value(t, h.text_edit.session.anchor, 4)
	testing.expect_value(t, h.text_edit.session.caret, 2)

	restore_type(&h, "X")
	testing.expect_value(t, app.text_a, "abX")
	testing.expect_value(t, app.commits, 1)
	// The request was consumed: no second restore without asking again.
	testing.expect(t, !restore_request(FIELD_A))
}

// Text changed while the field was away: offsets clamp to grapheme
// boundaries of the new text and to its end.
@(test)
test_restore_text_focus_clamps_to_graphemes :: proc(t: ^testing.T) {
	app: Restore_App
	h: Host
	defer restore_teardown(&app, &h)
	if !restore_setup(t, &app, &h) {
		return
	}
	delete(app.text_a)
	app.text_a = strings.clone("abcdefgh")
	testing.expect(t, host_rebuild_frame(&h))
	restore_focus_a(&h, 4, 8)
	app.show_a = false
	testing.expect(t, host_rebuild_frame(&h))

	// "a" + e with two combining acutes + "x": graphemes start at 0, 1, 6.
	delete(app.text_a)
	app.text_a = strings.clone("aé́x")
	app.show_a = true
	testing.expect(t, restore_request(FIELD_A))
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, h.text_edit.focused)
	testing.expect_value(t, h.text_edit.session.anchor, 1)
	testing.expect_value(t, h.text_edit.session.caret, 7)

	restore_type(&h, "Z")
	testing.expect_value(t, app.text_a, "aZ")
	testing.expect_value(t, app.commits, 1)
}

// The target is missing on the rebuild that follows the request: nothing is
// focused, and the request does not linger to steal focus later.
@(test)
test_restore_text_focus_missing_target :: proc(t: ^testing.T) {
	app: Restore_App
	h: Host
	defer restore_teardown(&app, &h)
	if !restore_setup(t, &app, &h) {
		return
	}
	restore_focus_a(&h, 1, 1)
	app.show_a = false
	testing.expect(t, host_rebuild_frame(&h))

	testing.expect(t, restore_request(FIELD_A))
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !h.text_edit.focused)
	testing.expect(t, !h.has_focus_restore)

	app.show_a = true
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !h.text_edit.focused)

	// A target that is present but no longer editable is also skipped.
	h.app.editable_text_targets = h.app.editable_text_targets[1:]
	testing.expect(t, restore_request(FIELD_A))
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !h.text_edit.focused)
}

// Only the remembered ID restores; a different field (for example the same
// slot on another slide) is never focused because of it.
@(test)
test_restore_text_focus_other_id :: proc(t: ^testing.T) {
	app: Restore_App
	h: Host
	defer restore_teardown(&app, &h)
	if !restore_setup(t, &app, &h) {
		return
	}
	restore_focus_a(&h, 2, 2)
	app.show_a = false
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !restore_request(FIELD_B))
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !h.text_edit.focused)
}

// Deliberate focus changes in between forget the saved session.
@(test)
test_restore_text_focus_after_focus_change :: proc(t: ^testing.T) {
	app: Restore_App
	h: Host
	defer restore_teardown(&app, &h)
	if !restore_setup(t, &app, &h) {
		return
	}

	// Another field takes focus.
	restore_focus_a(&h, 2, 2)
	app.show_a = false
	testing.expect(t, host_rebuild_frame(&h))
	_ = text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, FIELD_B, h.app.editable_text_targets)
	testing.expect(t, !restore_request(FIELD_A))
	_ = text_edit_blur(&h.text_edit, nil)
	app.show_a = true
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !restore_request(FIELD_A))

	// A button takes keyboard focus through Tab.
	restore_focus_a(&h, 2, 2)
	app.show_a = false
	app.show_b = false
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_step_keyboard_focus(&h, false))
	testing.expect(t, h.focus.has_focus)
	testing.expect_value(t, h.focus.focused_id, BUTTON)
	testing.expect(t, !restore_request(FIELD_A))

	// A request queued while the saved session is valid still yields to a
	// focus that exists when the rebuild applies it.
	_ = focus_clear(&h.focus)
	app.show_a = true
	testing.expect(t, host_rebuild_frame(&h))
	restore_focus_a(&h, 2, 2)
	app.show_a = false
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, restore_request(FIELD_A))
	h.focus.has_focus = true
	h.focus.focused_id = BUTTON
	app.show_a = true
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !h.text_edit.focused)
	testing.expect(t, h.focus.has_focus)
}

// A composition is cancelled (and reported closed) when its field leaves the
// frame; restoring focus does not reopen it or report a new one.
@(test)
test_restore_text_focus_keeps_ime_lifecycle :: proc(t: ^testing.T) {
	app: Restore_App
	h: Host
	defer restore_teardown(&app, &h)
	if !restore_setup(t, &app, &h) {
		return
	}
	restore_focus_a(&h, 2, 2)
	ev: sdl.Event
	ev.type = .TEXT_EDITING
	ev.edit.text = "e"
	ev.edit.start = 1
	_ = host_dispatch_text_event(&h, &ev)
	testing.expect(t, host_active_composition(&h).active)

	app.show_a = false
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !host_active_composition(&h).active)
	testing.expect_value(t, len(app.composing), 2)
	saved, _ := saved_text_focus()
	testing.expect_value(t, saved, Text_Focus{id = FIELD_A, anchor = 2, caret = 2})

	app.show_a = true
	testing.expect(t, restore_request(FIELD_A))
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, h.text_edit.focused)
	testing.expect(t, !host_active_composition(&h).active)
	testing.expect_value(t, len(app.composing), 2)
	testing.expect_value(t, h.text_edit.session.preedit, "")
	testing.expect_value(t, app.commits, 0)
}

// Off the host thread (no live host on this thread) both calls are inert.
@(test)
test_restore_text_focus_off_host_thread :: proc(t: ^testing.T) {
	callback_host = nil
	_, ok := saved_text_focus()
	testing.expect(t, !ok)
	testing.expect(t, !restore_text_focus(FIELD_A))
}

@(private = "file")
restore_activate :: proc(h: ^Host, id: dagda.Object_Id) -> bool {
	d := Action_Dispatch{handler = restore_handle, user_data = h.app.user_data, origin = .Driver}
	return action_dispatch_trampoline(&d, id, .Activate)
}

@(private = "file")
restore_hide_a :: proc(t: ^testing.T, app: ^Restore_App, h: ^Host) {
	restore_focus_a(h, 1, 3)
	app.show_a = false
	testing.expect(t, host_rebuild_frame(h))
	app.show_a = true
}

// A request belongs to its callback: a refused activation drops it on
// return, so an unrelated activation and rebuild in the same driver poll (or
// any later rebuild) does not restore focus.
@(test)
test_restore_text_focus_refused_callback_drops_request :: proc(t: ^testing.T) {
	app: Restore_App
	h: Host
	defer restore_teardown(&app, &h)
	if !restore_setup(t, &app, &h) {
		return
	}
	restore_hide_a(t, &app, &h)

	testing.expect(t, !restore_activate(&h, 1)) // asks, then refuses
	testing.expect(t, !h.has_focus_restore)
	testing.expect(t, restore_activate(&h, 3)) // unrelated, accepted
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !h.text_edit.focused)

	// The saved session itself is untouched: a later accepted request works.
	testing.expect(t, restore_activate(&h, 2))
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, h.text_edit.focused)
	testing.expect_value(t, h.text_edit.session.anchor, 1)
	testing.expect_value(t, h.text_edit.session.caret, 3)
}

// A request queued by an accepting callback is dropped if another callback
// starts before the rebuild, rather than riding on that callback's rebuild.
@(test)
test_restore_text_focus_next_callback_drops_request :: proc(t: ^testing.T) {
	app: Restore_App
	h: Host
	defer restore_teardown(&app, &h)
	if !restore_setup(t, &app, &h) {
		return
	}
	restore_hide_a(t, &app, &h)
	testing.expect(t, restore_activate(&h, 2))
	testing.expect(t, h.has_focus_restore)
	testing.expect(t, restore_activate(&h, 3))
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !h.text_edit.focused)
}

// Outside App.handle, App.on_key and the builder (for example on_present or
// on_fullscreen on a wake) the call is refused and nothing is queued.
@(test)
test_restore_text_focus_outside_callback_scope :: proc(t: ^testing.T) {
	app: Restore_App
	h: Host
	defer restore_teardown(&app, &h)
	if !restore_setup(t, &app, &h) {
		return
	}
	restore_hide_a(t, &app, &h)
	testing.expect(t, !restore_text_focus(FIELD_A))
	testing.expect(t, !h.has_focus_restore)
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !h.text_edit.focused)
}
