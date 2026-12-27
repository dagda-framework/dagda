#+test
package sdlhost

import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Typing with no field focused (#305): App.on_unfocused_text hears the text,
// and a field it focuses in response receives it.

@(private = "file")
UT_FIELD :: dagda.Object_Id(10)
@(private = "file")
UT_BOX :: dagda.Object_Id(11)
@(private = "file")
UT_MODAL :: dagda.Object_Id(20)

@(private = "file")
UT_App :: struct {
	text:       string,
	buf:        [64]u8,
	elements:   [2]dagda.Canvas_Element,
	editable:   [1]dagda.Object_Id,
	members:    [1]dagda.Object_Id,
	scopes:     [1]dagda.Focus_Scope,
	claim:      bool, // focus the field when text is offered
	offers:     int,
	last:       Unfocused_Text,
	last_buf:   [64]u8,
	sources:    [dynamic]Text_Edit_Source,
	space_keys: int,
}

@(private = "file")
ut_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^UT_App)(data)
	a.elements[0] = {info = {id = UT_FIELD, role = "shape.text"}, kind = .Label, text = a.text, bounds = {20, 40, 200, 36}}
	a.elements[1] = {info = {id = UT_BOX, role = "box"}, kind = .Button, text = "Box", bounds = {260, 40, 100, 36}}
	return {size = {480, 200}, elements = a.elements[:]}
}

@(private = "file")
ut_setup :: proc(t: ^testing.T, a: ^UT_App, h: ^Host) -> bool {
	n := copy(a.buf[:], "ab")
	a.text = string(a.buf[:n])
	a.editable = {UT_FIELD}
	a.members = {UT_BOX}
	a.scopes = {{id = UT_MODAL, kind = .Modal, members = a.members[:]}}
	h.viewport = {480, 200}
	h.app = App{
		title                 = "UT",
		width                 = 480,
		height                = 200,
		user_data             = a,
		canvas                = ut_canvas,
		text_edit             = {enabled = true, on_commit = proc(data: rawptr, id: dagda.Object_Id, text: string) -> bool {
			a := (^UT_App)(data)
			n := copy(a.buf[:], text)
			a.text = string(a.buf[:n])
			return true
		}},
		editable_text_targets = a.editable[:],
		on_text_before_commit = proc(data: rawptr, p: Text_Edit_Proposal) -> Text_Edit_Decision {
			append(&(^UT_App)(data).sources, p.source)
			return {}
		},
		on_key = proc(data: rawptr, key: Key, mods: Key_Mods, repeat: bool) -> bool {
			a := (^UT_App)(data)
			if key == .Space {
				a.space_keys += 1
				return true // the app took Space (say, to pan)
			}
			return false
		},
		on_unfocused_text = proc(data: rawptr, typed: Unfocused_Text) -> bool {
			a := (^UT_App)(data)
			a.offers += 1
			n := copy(a.last_buf[:], typed.text)
			a.last = {text = string(a.last_buf[:n]), composing = typed.composing}
			if !a.claim {
				return false
			}
			return request_text_focus(UT_FIELD)
		},
	}
	if !testing.expect(t, font_init(&h.font)) {
		return false
	}
	callback_host = h
	return testing.expect(t, host_rebuild_frame(h))
}

@(private = "file")
ut_teardown :: proc(a: ^UT_App, h: ^Host) {
	callback_host = nil
	delete(a.sources)
	text_edit_destroy(&h.text_edit)
	delete(h.focus_scopes)
	delete(h.open_modals)
	delete(h.toolbar_memory)
	dagda.frame_destroy(&h.driver_frame)
	dagda.frame_destroy(&h.frame)
	font_destroy(&h.font)
}

@(private = "file")
ut_text :: proc(h: ^Host, text: cstring) -> bool {
	ev: sdl.Event
	ev.type = .TEXT_INPUT
	ev.text.text = text
	return host_dispatch_text_event(h, &ev)
}

@(private = "file")
ut_preedit :: proc(h: ^Host, text: cstring) -> bool {
	ev: sdl.Event
	ev.type = .TEXT_EDITING
	ev.edit.text = text
	ev.edit.start = 1
	return host_dispatch_text_event(h, &ev)
}

@(private = "file")
ut_key :: proc(h: ^Host, key: sdl.Keycode, mod: sdl.Keymod, down: bool) {
	ev: sdl.Event
	ev.type = down ? .KEY_DOWN : .KEY_UP
	ev.key.key = key
	ev.key.mod = mod
	ev.key.down = down
	rebuild, _, pending := host_dispatch_key_event(h, &ev)
	dagda.edit_destroy(&h.text_edit.session, &pending)
	if rebuild {
		_ = host_rebuild_frame(h)
	}
}

@(test)
test_unfocused_text_claimed_starts_editing :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: UT_App
	h: Host
	defer ut_teardown(&a, &h)
	if !ut_setup(t, &a, &h) {
		return
	}
	testing.expect(t, !h.text_edit.focused)
	host_sync_unfocused_text_input(&h)
	testing.expect(t, h.unfocused_text.input_on, "text input stays on with nothing focused")

	// Declined: the text is offered once and dropped.
	testing.expect(t, ut_text(&h, "x"))
	testing.expect_value(t, a.offers, 1)
	testing.expect_value(t, a.last, Unfocused_Text{text = "x"})
	testing.expect(t, !h.text_edit.focused)
	testing.expect_value(t, a.text, "ab")

	// Claimed: the field takes focus and the text lands at its caret as typing.
	a.claim = true
	testing.expect(t, ut_text(&h, "Q"))
	testing.expect_value(t, a.offers, 2)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == UT_FIELD)
	testing.expect_value(t, a.text, "abQ")
	testing.expect_value(t, h.text_edit.session.caret, 3)
	testing.expect_value(t, len(a.sources), 1)
	if len(a.sources) == 1 {
		testing.expect_value(t, a.sources[0], Text_Edit_Source.Typing)
	}
	host_sync_unfocused_text_input(&h)
	testing.expect(t, !h.unfocused_text.input_on, "the field owns text input now")

	// With the field focused, typing goes to it and is never offered.
	testing.expect(t, ut_text(&h, "r"))
	testing.expect_value(t, a.offers, 2)
	testing.expect_value(t, a.text, "abQr")
}

@(test)
test_unfocused_text_shortcuts_and_taken_keys :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: UT_App
	h: Host
	defer ut_teardown(&a, &h)
	if !ut_setup(t, &a, &h) {
		return
	}
	// Primary-modified keys are shortcuts: their text is not offered.
	ut_key(&h, sdl.K_B, sdl.KMOD_LCTRL, true)
	testing.expect(t, ut_text(&h, "b"))
	ut_key(&h, sdl.K_B, sdl.KMOD_LGUI, true)
	testing.expect(t, ut_text(&h, "b"))
	testing.expect_value(t, a.offers, 0)
	ut_key(&h, sdl.K_B, {}, false)
	// A key App.on_key took (Space here) does not type either.
	ut_key(&h, sdl.K_SPACE, {}, true)
	testing.expect_value(t, a.space_keys, 1)
	testing.expect(t, ut_text(&h, " "))
	testing.expect_value(t, a.offers, 0)
	ut_key(&h, sdl.K_SPACE, {}, false)
	// A plain or shifted letter, AltGr (Ctrl+Alt on Windows) and text with no
	// key at all (an on-screen keyboard, a driver) are typing.
	ut_key(&h, sdl.K_A, sdl.KMOD_LSHIFT, true)
	testing.expect(t, ut_text(&h, "A"))
	testing.expect_value(t, a.offers, 1)
	ut_key(&h, sdl.K_Q, sdl.KMOD_LCTRL | sdl.KMOD_RALT, true)
	testing.expect(t, ut_text(&h, "@"))
	testing.expect_value(t, a.offers, 2)
	ut_key(&h, sdl.K_Q, {}, false)
	testing.expect(t, ut_text(&h, "z"))
	testing.expect_value(t, a.offers, 3)

	// A modal scope keeps typed text away from the app.
	h.app.focus_scopes = a.scopes[:]
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, ut_text(&h, "m"))
	testing.expect_value(t, a.offers, 3)
	host_sync_unfocused_text_input(&h)
	testing.expect(t, !h.unfocused_text.input_on)
}

@(test)
test_unfocused_text_composition_continues_in_field :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: UT_App
	h: Host
	defer ut_teardown(&a, &h)
	if !ut_setup(t, &a, &h) {
		return
	}
	// Declined composition: offered once at its start, never per update; its
	// commit is offered as text.
	testing.expect(t, ut_preedit(&h, "か"))
	testing.expect(t, ut_preedit(&h, "かな"))
	testing.expect_value(t, a.offers, 1)
	testing.expect_value(t, a.last, Unfocused_Text{text = "か", composing = true})
	testing.expect(t, ut_text(&h, "かな"))
	testing.expect_value(t, a.offers, 2)
	testing.expect_value(t, a.last, Unfocused_Text{text = "かな"})

	// Claimed composition: the field takes the preedit and the commit.
	a.claim = true
	testing.expect(t, ut_preedit(&h, "に"))
	testing.expect_value(t, a.offers, 3)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == UT_FIELD)
	testing.expect(t, dagda.is_composing(&h.text_edit.session), "the composition continues in the field")
	testing.expect_value(t, a.text, "ab")
	testing.expect(t, ut_preedit(&h, "にほ"))
	testing.expect(t, ut_text(&h, "日本"))
	testing.expect_value(t, a.offers, 3)
	testing.expect(t, !dagda.is_composing(&h.text_edit.session))
	testing.expect_value(t, a.text, "ab日本")
	testing.expect_value(t, len(a.sources), 1)
	if len(a.sources) == 1 {
		testing.expect_value(t, a.sources[0], Text_Edit_Source.IME_Commit)
	}
}

@(test)
test_unfocused_text_not_opted_in :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: UT_App
	h: Host
	defer ut_teardown(&a, &h)
	if !ut_setup(t, &a, &h) {
		return
	}
	h.app.on_unfocused_text = nil
	host_sync_unfocused_text_input(&h)
	testing.expect(t, !h.unfocused_text.input_on)
	testing.expect(t, ut_text(&h, "x"))
	testing.expect(t, ut_preedit(&h, "か"))
	testing.expect(t, !h.text_edit.focused)
	testing.expect_value(t, a.text, "ab")
}
