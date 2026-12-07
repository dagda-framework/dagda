#+test
package sdlhost

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Field ID zero is valid and is the one under test.
@(private = "file")
SEL_FIELD :: dagda.Object_Id(0)
@(private = "file")
SEL_OTHER :: dagda.Object_Id(1)
@(private = "file")
SEL_TOOL :: dagda.Object_Id(2)
@(private = "file")
SEL_OUT :: dagda.Object_Id(3)
@(private = "file")
SEL_REMOVE :: dagda.Object_Id(4) // toggles the main field out of the frame
@(private = "file")
SEL_RESTORE :: dagda.Object_Id(5) // asks restore_text_focus(SEL_FIELD)
@(private = "file")
SEL_BAR_Y :: f32(400)

@(private = "file")
Sel_App :: struct {
	text:         string,
	other:        string,
	include:      bool,
	repaint:      bool,
	seen:         [dynamic]Text_Selection,
	builds:       int,
	commits:      int,
	tool_hits:    int,
	tool_focus:   Text_Focus,
	tool_focus_ok: bool,
	tool_label:   string,
	restore_rebuild: bool, // what the Restore button's handler returns
	restore_queued:  bool,
	ids:          [2]dagda.Object_Id,
	elements:     [6]dagda.Canvas_Element,
}

@(private = "file")
sel_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^Sel_App)(user_data)
	a.builds += 1
	// The toolbar label shows the last observed selection, so a repaint
	// requested by the observer is visible in the frame.
	delete(a.tool_label)
	last := len(a.seen) > 0 ? a.seen[len(a.seen) - 1] : Text_Selection{}
	a.tool_label = last.active ? fmt.aprintf("B %d-%d", last.anchor, last.caret) : strings.clone("B")
	a.elements = {
		{info = {id = SEL_OTHER, role = "field.other"}, kind = .Label, text = a.other, bounds = {x = 40, y = 140, width = 560, height = 80}},
		{info = {id = SEL_OUT, role = "btn.out"}, kind = .Button, text = "Out", bounds = {x = 40, y = 260, width = 120, height = 40}},
		{info = {id = SEL_TOOL, role = "bar.bold"}, kind = .Button, text = a.tool_label, bounds = {x = 460, y = 416, width = 140, height = 44}},
		{info = {id = SEL_REMOVE, role = "btn.remove"}, kind = .Button, text = "Remove", bounds = {x = 200, y = 260, width = 120, height = 40}},
		{info = {id = SEL_RESTORE, role = "btn.restore"}, kind = .Button, text = "Restore", bounds = {x = 360, y = 260, width = 120, height = 40}},
		{info = {id = SEL_FIELD, role = "field.main"}, kind = .Label, text = a.text, bounds = {x = 40, y = 40, width = 560, height = 80}},
	}
	n := a.include ? 6 : 5
	return {size = {width = 640, height = 480}, elements = a.elements[:n]}
}

@(private = "file")
sel_commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	a := (^Sel_App)(user_data)
	a.commits += 1
	switch id {
	case SEL_FIELD:
		delete(a.text)
		a.text = strings.clone(new_text)
	case SEL_OTHER:
		delete(a.other)
		a.other = strings.clone(new_text)
	case:
		return false
	}
	return true
}

@(private = "file")
sel_action :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	a := (^Sel_App)(user_data)
	switch id {
	case SEL_OUT:
		return true
	case SEL_REMOVE:
		a.include = !a.include
		return true
	case SEL_RESTORE:
		a.restore_queued = restore_text_focus(SEL_FIELD)
		return a.restore_rebuild
	case SEL_TOOL:
	case:
		return false
	}
	a.tool_hits += 1
	a.tool_focus, a.tool_focus_ok = saved_text_focus()
	return true // rebuild with nothing changed
}

@(private = "file")
sel_keep :: proc(user_data: rawptr, hit: Hover_Event) -> bool {
	return hit.point.y >= SEL_BAR_Y
}

@(private = "file")
sel_observe :: proc(user_data: rawptr, s: Text_Selection) -> bool {
	a := (^Sel_App)(user_data)
	append(&a.seen, s)
	return a.repaint
}

@(private = "file")
sel_make :: proc(t: ^testing.T, h: ^Host, a: ^Sel_App, text: string, observe := true) -> bool {
	a.text = strings.clone(text)
	a.other = strings.clone("other")
	a.include = true
	a.repaint = true
	a.ids = {SEL_FIELD, SEL_OTHER}
	h^ = Host{
		app = App{
			title                    = "Selection Test",
			width                    = 640,
			height                   = 480,
			user_data                = a,
			canvas                   = sel_canvas,
			handle                   = sel_action,
			text_edit                = {enabled = true, on_commit = sel_commit},
			editable_text_targets    = a.ids[:],
			keep_text_focus_on_press = sel_keep,
			on_text_selection        = observe ? sel_observe : nil,
		},
		viewport = {width = 640, height = 480},
	}
	h.menu.highlighted = -1
	if !testing.expect(t, font_init(&h.font)) {
		return false
	}
	callback_host = h // saved_text_focus in the toolbar handler
	return testing.expect(t, host_rebuild_frame(h))
}

@(private = "file")
sel_destroy :: proc(h: ^Host, a: ^Sel_App) {
	callback_host = nil
	text_edit_destroy(&h.text_edit)
	dagda.frame_destroy(&h.driver_frame)
	dagda.frame_destroy(&h.frame)
	font_destroy(&h.font)
	delete(a.text)
	delete(a.other)
	delete(a.tool_label)
	delete(a.seen)
}

// The run loop syncs the observer after every dispatched event; the helpers
// below do the same.
@(private = "file")
sel_mouse :: proc(t: ^testing.T, h: ^Host, kind: sdl.EventType, x, y: f32) {
	ev: sdl.Event
	ev.type = kind
	if kind == .MOUSE_MOTION {
		ev.motion.x, ev.motion.y = x, y
		ev.motion.state = {.LEFT}
	} else {
		ev.button.button = sdl.BUTTON_LEFT
		ev.button.x, ev.button.y = x, y
	}
	testing.expect(t, host_dispatch_mouse_event(h, &ev))
	testing.expect(t, host_sync_text_selection(h))
}

@(private = "file")
sel_click :: proc(t: ^testing.T, h: ^Host, x, y: f32) {
	sel_mouse(t, h, .MOUSE_BUTTON_DOWN, x, y)
	sel_mouse(t, h, .MOUSE_BUTTON_UP, x, y)
}

@(private = "file")
sel_key :: proc(t: ^testing.T, h: ^Host, key: sdl.Keycode, mod: sdl.Keymod = {}) {
	ev: sdl.Event
	ev.type = .KEY_DOWN
	ev.key.key = key
	ev.key.mod = mod
	needs_rebuild, has_pending, pending := host_dispatch_key_event(h, &ev)
	if needs_rebuild {
		testing.expect(t, host_rebuild_frame(h))
		if has_pending {
			text_edit_apply_committed(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, &pending, h.app.editable_text_targets, h.app.multiline_text_targets)
		}
	}
	testing.expect(t, host_sync_text_selection(h))
}

@(private = "file")
sel_text :: proc(t: ^testing.T, h: ^Host, kind: sdl.EventType, text: cstring, start: i32 = 0, length: i32 = 0) {
	ev: sdl.Event
	ev.type = kind
	if kind == .TEXT_EDITING {
		ev.edit.text, ev.edit.start, ev.edit.length = text, start, length
	} else {
		ev.text.text = text
	}
	testing.expect(t, host_dispatch_text_event(h, &ev))
	testing.expect(t, host_sync_text_selection(h))
}

// One pipelined driver request, as server_poll handles it: dispatch through
// the host's trampoline, then the per-command rebuild callback when the
// action applied. The next request would be dispatched right after this.
@(private = "file")
sel_driver_invoke :: proc(t: ^testing.T, h: ^Host, id: dagda.Object_Id) -> (applied: bool) {
	d := Action_Dispatch{handler = h.app.handle, user_data = h.app.user_data, origin = .Driver}
	line := fmt.tprintf(`{{"op":"invoke","id":%d,"action":"activate"}}`, id)
	reply: string
	reply, applied = driver.dispatch(host_driver_frame(h)^, action_dispatch_trampoline, &d, line)
	delete(reply)
	if applied {
		testing.expect(t, host_rebuild_cb(h))
	}
	return applied
}

// Window x of the boundary before byte offset k in the main field.
@(private = "file")
sel_x :: proc(h: ^Host, a: ^Sel_App, k: int) -> f32 {
	el, _ := dagda.find(h.frame, SEL_FIELD)
	tx, _, px := text_edit_layout(h.frame, el.bounds)
	return tx + font_measure_width(&h.font, a.text[:k], px)
}

@(private = "file")
sel_no_repeats :: proc(t: ^testing.T, a: ^Sel_App) {
	for i in 1 ..< len(a.seen) {
		testing.expectf(t, a.seen[i] != a.seen[i - 1], "repeated notification %v at %d", a.seen[i], i)
	}
}

@(private = "file")
sel_last :: proc(a: ^Sel_App) -> Text_Selection {
	return len(a.seen) > 0 ? a.seen[len(a.seen) - 1] : {}
}

// The documented acceptance case: drag backward from the end of
// "Sales grew 20%" to the start of "grew" and observe anchor 14, caret 6 on
// field 0 before anything is committed. A focus-preserving toolbar click and
// unchanged rebuilds add no notification; the observer's repaint shows up.
@(test)
test_text_selection_drag_toolbar_and_unchanged_rebuild :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: Sel_App
	h: Host
	ok := sel_make(t, &h, &a, "Sales grew 20%")
	defer sel_destroy(&h, &a)
	if !ok { return }
	testing.expect_value(t, len(a.seen), 0) // nothing focused at startup

	y: f32 = 80
	sel_mouse(t, &h, .MOUSE_BUTTON_DOWN, sel_x(&h, &a, 14) + 2, y)
	sel_mouse(t, &h, .MOUSE_MOTION, sel_x(&h, &a, 10), y)
	sel_mouse(t, &h, .MOUSE_MOTION, sel_x(&h, &a, 6) + 1, y)
	sel_mouse(t, &h, .MOUSE_BUTTON_UP, sel_x(&h, &a, 6) + 1, y)

	testing.expect_value(t, a.commits, 0)
	testing.expect(t, len(a.seen) >= 2)
	testing.expect_value(t, a.seen[0], Text_Selection{active = true, id = SEL_FIELD, anchor = 14, caret = 14})
	testing.expect_value(t, sel_last(&a), Text_Selection{active = true, id = SEL_FIELD, anchor = 14, caret = 6})
	sel_no_repeats(t, &a)
	// Each notification asked for one rebuild, and the toolbar repainted.
	tool, _ := dagda.find(h.frame, SEL_TOOL)
	testing.expect_value(t, tool.text, "B 14-6")

	// The toolbar keeps text focus and rebuilds without moving the selection.
	count, builds := len(a.seen), a.builds
	sel_click(t, &h, 520, 438)
	testing.expect_value(t, a.tool_hits, 1)
	testing.expect(t, a.tool_focus_ok)
	testing.expect_value(t, a.tool_focus, Text_Focus{id = SEL_FIELD, anchor = 14, caret = 6})
	testing.expect_value(t, len(a.seen), count)
	testing.expect_value(t, a.builds, builds + 1)

	// Unchanged rebuilds report nothing and do not feed back.
	for _ in 0 ..< 3 {
		testing.expect(t, host_rebuild_frame(&h))
		testing.expect(t, host_sync_text_selection(&h))
	}
	testing.expect_value(t, len(a.seen), count)
	testing.expect_value(t, a.builds, builds + 4)

	// Typing replaces the selection; the collapsed caret follows the commit.
	sel_text(t, &h, .TEXT_INPUT, "X")
	testing.expect_value(t, a.text, "Sales X")
	testing.expect_value(t, sel_last(&a), Text_Selection{active = true, id = SEL_FIELD, anchor = 7, caret = 7})
	sel_no_repeats(t, &a)
}

// Keyboard selection changes are reported without a commit, in grapheme
// steps, with the backward direction preserved.
@(test)
test_text_selection_keyboard_grapheme_steps :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: Sel_App
	// a, thumbs up with a skin tone (8 bytes, one grapheme), b.
	h: Host
	ok := sel_make(t, &h, &a, "a\U0001F44D\U0001F3FDb")
	defer sel_destroy(&h, &a)
	if !ok { return }
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, SEL_FIELD, h.app.editable_text_targets))
	testing.expect(t, host_sync_text_selection(&h))
	testing.expect_value(t, sel_last(&a), Text_Selection{active = true, id = SEL_FIELD, anchor = 10, caret = 10})

	sel_key(t, &h, sdl.K_LEFT, sdl.KMOD_LSHIFT)
	testing.expect_value(t, sel_last(&a), Text_Selection{active = true, id = SEL_FIELD, anchor = 10, caret = 9})
	sel_key(t, &h, sdl.K_LEFT, sdl.KMOD_LSHIFT)
	testing.expect_value(t, sel_last(&a), Text_Selection{active = true, id = SEL_FIELD, anchor = 10, caret = 1})
	sel_key(t, &h, sdl.K_RIGHT) // collapse to the selection's right edge
	testing.expect_value(t, sel_last(&a), Text_Selection{active = true, id = SEL_FIELD, anchor = 10, caret = 10})
	sel_key(t, &h, sdl.K_RIGHT) // already at the end: no change, no callback
	testing.expect_value(t, len(a.seen), 4)
	testing.expect_value(t, a.commits, 0)
	sel_no_repeats(t, &a)
}

// Losing text focus, switching fields, and removing the field each produce
// exactly one notification of the new state.
@(test)
test_text_selection_blur_switch_and_removal :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: Sel_App
	h: Host
	ok := sel_make(t, &h, &a, "abcd")
	defer sel_destroy(&h, &a)
	if !ok { return }

	sel_click(t, &h, sel_x(&h, &a, 2), 80)
	testing.expect_value(t, sel_last(&a), Text_Selection{active = true, id = SEL_FIELD, anchor = 2, caret = 2})

	// A press outside the toolbar region blurs.
	sel_click(t, &h, 100, 280)
	testing.expect_value(t, sel_last(&a), Text_Selection{})
	n := len(a.seen)
	sel_click(t, &h, 100, 340) // empty space while nothing is focused
	testing.expect_value(t, len(a.seen), n)

	// Switching straight to another field reports only the new field.
	sel_click(t, &h, sel_x(&h, &a, 4) + 2, 80)
	n = len(a.seen)
	sel_click(t, &h, 560, 180)
	testing.expect_value(t, len(a.seen), n + 1)
	testing.expect_value(t, sel_last(&a), Text_Selection{active = true, id = SEL_OTHER, anchor = 5, caret = 5})

	// Removing the focused field from the frame clears the selection once.
	sel_click(t, &h, sel_x(&h, &a, 1), 80)
	testing.expect_value(t, sel_last(&a).id, SEL_FIELD)
	a.include = false
	n = len(a.seen)
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_sync_text_selection(&h))
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_sync_text_selection(&h))
	testing.expect_value(t, len(a.seen), n + 1)
	testing.expect_value(t, sel_last(&a), Text_Selection{})
	sel_no_repeats(t, &a)
}

// Preedit offsets are reported separately from the committed selection, in
// UTF-8 bytes of the preedit text.
@(test)
test_text_selection_preedit_is_separate :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: Sel_App
	h: Host
	ok := sel_make(t, &h, &a, "Sales grew 20%")
	defer sel_destroy(&h, &a)
	if !ok { return }
	sel_click(t, &h, sel_x(&h, &a, 6), 80)
	testing.expect_value(t, sel_last(&a), Text_Selection{active = true, id = SEL_FIELD, anchor = 6, caret = 6})

	// Three kana, IME cursor on the second (bytes 3..6 of the preedit).
	sel_text(t, &h, .TEXT_EDITING, "かなq", 1, 1)
	testing.expect_value(t, sel_last(&a), Text_Selection{active = true, id = SEL_FIELD, anchor = 6, caret = 6, composing = true, preedit_start = 3, preedit_end = 6})
	n := len(a.seen)
	sel_text(t, &h, .TEXT_EDITING, "かなq", 1, 1) // identical update
	testing.expect_value(t, len(a.seen), n)

	sel_text(t, &h, .TEXT_INPUT, "かな")
	testing.expect_value(t, a.text, "Sales かなgrew 20%")
	testing.expect_value(t, sel_last(&a), Text_Selection{active = true, id = SEL_FIELD, anchor = 12, caret = 12})
	sel_no_repeats(t, &a)
}

// Without an observer nothing is reported and nothing extra is rebuilt; an
// observer that returns false gets no rebuild.
@(test)
test_text_selection_opt_in_and_no_rebuild_on_false :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	{
		a: Sel_App
		h: Host
	ok := sel_make(t, &h, &a, "abcd", observe = false)
		defer sel_destroy(&h, &a)
		if !ok { return }
		builds := a.builds
		sel_click(t, &h, sel_x(&h, &a, 2), 80)
		sel_key(t, &h, sdl.K_LEFT, sdl.KMOD_LSHIFT)
		testing.expect_value(t, len(a.seen), 0)
		testing.expect_value(t, a.builds, builds)
		testing.expect_value(t, h.reported_selection, Text_Selection{})
	}
	{
		a: Sel_App
		h: Host
	ok := sel_make(t, &h, &a, "abcd")
		defer sel_destroy(&h, &a)
		if !ok { return }
		a.repaint = false
		builds := a.builds
		sel_click(t, &h, sel_x(&h, &a, 2), 80)
		sel_key(t, &h, sdl.K_LEFT, sdl.KMOD_LSHIFT)
		testing.expect_value(t, len(a.seen), 2)
		testing.expect_value(t, sel_last(&a), Text_Selection{active = true, id = SEL_FIELD, anchor = 2, caret = 1})
		testing.expect_value(t, a.builds, builds)
	}
}

// A pipelined Remove is fully reconciled, observer and toolbar repaint
// included, before the driver dispatches its next command.
@(test)
test_text_selection_driver_command_boundary :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: Sel_App
	h: Host
	ok := sel_make(t, &h, &a, "Sales grew 20%")
	defer sel_destroy(&h, &a)
	if !ok { return }
	sel_click(t, &h, sel_x(&h, &a, 14) + 2, 80)
	sel_key(t, &h, sdl.K_LEFT, sdl.KMOD_LSHIFT)
	tool, _ := dagda.find(h.frame, SEL_TOOL)
	testing.expect_value(t, tool.text, "B 14-13")

	n := len(a.seen)
	testing.expect(t, sel_driver_invoke(t, &h, SEL_REMOVE))
	// No run-loop sync has happened yet: this is what the next pipelined
	// command (for example an inspect) sees.
	_, still := dagda.find(h.frame, SEL_FIELD)
	testing.expect(t, !still)
	testing.expect_value(t, len(a.seen), n + 1)
	testing.expect_value(t, sel_last(&a), Text_Selection{})
	tool, _ = dagda.find(h.frame, SEL_TOOL)
	testing.expect_value(t, tool.text, "B")
	frame := host_driver_frame(&h)
	el, found := dagda.find(frame^, SEL_TOOL)
	testing.expect(t, found)
	testing.expect_value(t, el.text, "B")

	// The field returns unfocused: nothing to report.
	testing.expect(t, sel_driver_invoke(t, &h, SEL_REMOVE))
	testing.expect_value(t, len(a.seen), n + 1)
	sel_no_repeats(t, &a)
}

// A restore request refused by its own handler (returns false) is not
// applied by the observer sync of a later, unrelated driver rebuild. One that
// is accepted is applied and reported before the next driver command.
@(test)
test_text_selection_driver_refused_restore :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: Sel_App
	h: Host
	ok := sel_make(t, &h, &a, "Sales grew 20%")
	defer sel_destroy(&h, &a)
	if !ok { return }
	sel_mouse(t, &h, .MOUSE_BUTTON_DOWN, sel_x(&h, &a, 14) + 2, 80)
	sel_mouse(t, &h, .MOUSE_MOTION, sel_x(&h, &a, 6) + 1, 80)
	sel_mouse(t, &h, .MOUSE_BUTTON_UP, sel_x(&h, &a, 6) + 1, 80)
	testing.expect_value(t, sel_last(&a), Text_Selection{active = true, id = SEL_FIELD, anchor = 14, caret = 6})
	sel_click(t, &h, 100, 280) // Out blurs and saves the session
	testing.expect_value(t, sel_last(&a), Text_Selection{})
	n := len(a.seen)

	a.restore_rebuild = false
	testing.expect(t, !sel_driver_invoke(t, &h, SEL_RESTORE))
	testing.expect(t, a.restore_queued)
	testing.expect(t, sel_driver_invoke(t, &h, SEL_OUT)) // unrelated rebuild
	testing.expect(t, !h.text_edit.focused)
	testing.expect_value(t, len(a.seen), n)

	a.restore_rebuild = true
	testing.expect(t, sel_driver_invoke(t, &h, SEL_RESTORE))
	testing.expect(t, a.restore_queued)
	testing.expect(t, h.text_edit.focused)
	testing.expect_value(t, len(a.seen), n + 1)
	testing.expect_value(t, sel_last(&a), Text_Selection{active = true, id = SEL_FIELD, anchor = 14, caret = 6})
	tool, _ := dagda.find(h.frame, SEL_TOOL)
	testing.expect_value(t, tool.text, "B 14-6")
	sel_no_repeats(t, &a)
}
