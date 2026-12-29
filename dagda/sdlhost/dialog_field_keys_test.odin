#+test
package sdlhost

import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Escape and Return in a field inside a modal dialog reach App.on_key (#519),
// and a modal can open with the caret in a field (#518).

@(private = "file")
DF_OK :: dagda.Object_Id(1)
@(private = "file")
DF_CANCEL :: dagda.Object_Id(2)
@(private = "file")
DF_NAME :: dagda.Object_Id(3) // single-line
@(private = "file")
DF_NOTES :: dagda.Object_Id(4) // multiline
@(private = "file")
DF_COMBO :: dagda.Object_Id(5) // single-line with a scoped Escape binding
@(private = "file")
DF_DIALOG :: dagda.Object_Id(10)

@(private = "file")
DF_KEYMAP :: `{"bindings": [
	{"keys": "escape", "action": "combobox.close", "context": "combobox"}
]}`

@(private = "file")
Df_State :: struct {
	modal:       bool,
	initial:     dagda.Object_Id,
	name, notes: string,
	buf_name:    [64]u8,
	buf_notes:   [64]u8,
	keys:        [dynamic]Key,
	actions_run: [dynamic]string,
	members:     [5]dagda.Object_Id,
	elements:    [5]dagda.Canvas_Element,
	editable:    [3]dagda.Object_Id,
	multi:       [1]dagda.Object_Id,
	scopes:      [1]dagda.Focus_Scope,
	contexts:    [1]Key_Context,
	actions:     [1]dagda.Named_Action,
}

@(private = "file")
df_canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^Df_State)(data)
	s.members = {DF_NAME, DF_NOTES, DF_COMBO, DF_OK, DF_CANCEL}
	s.scopes[0] = {
		id = DF_DIALOG, role = "dialog", kind = s.modal ? .Modal : .Group, members = s.members[:],
		initial = s.initial, has_initial = s.initial != 0,
	}
	s.elements = {
		{info = {id = DF_NAME, role = "dialog.name"}, kind = .Label, text = s.name, bounds = {20, 40, 240, 32}},
		{info = {id = DF_NOTES, role = "dialog.notes"}, kind = .Label, text = s.notes, bounds = {20, 90, 240, 64}},
		{info = {id = DF_COMBO, role = "dialog.combo"}, kind = .Label, text = "Inbox", bounds = {20, 170, 240, 32}},
		{info = {id = DF_OK, role = "dialog.ok"}, kind = .Button, text = "OK", bounds = {300, 220, 80, 30}},
		{info = {id = DF_CANCEL, role = "dialog.cancel"}, kind = .Button, text = "Cancel", bounds = {390, 220, 80, 30}},
	}
	return {size = {640, 400}, elements = s.elements[:]}
}

@(private = "file")
df_host :: proc(t: ^testing.T, s: ^Df_State, h: ^Host, modal: bool, initial: dagda.Object_Id = 0) -> bool {
	s.name, s.notes = "Report", "Line"
	s.modal, s.initial = modal, initial
	s.editable = {DF_NAME, DF_NOTES, DF_COMBO}
	s.multi = {DF_NOTES}
	s.contexts = {{id = DF_COMBO, name = "combobox"}}
	s.actions = {{name = "combobox.close"}}
	h.viewport = {640, 400}
	h.app = App{
		title = "dialog fields", width = 640, height = 400, user_data = s,
		canvas = df_canvas,
		text_edit = {enabled = true, on_commit = proc(data: rawptr, id: dagda.Object_Id, proposed: string) -> bool {
			s := (^Df_State)(data)
			switch id {
			case DF_NAME:
				if len(proposed) > len(s.buf_name) { return false }
				copy(s.buf_name[:], proposed); s.name = string(s.buf_name[:len(proposed)])
			case DF_NOTES:
				if len(proposed) > len(s.buf_notes) { return false }
				copy(s.buf_notes[:], proposed); s.notes = string(s.buf_notes[:len(proposed)])
			case:
				return false
			}
			return true
		}},
		editable_text_targets = s.editable[:],
		multiline_text_targets = s.multi[:],
		focus_scopes = s.scopes[:],
		actions = s.actions[:],
		key_contexts = s.contexts[:],
		keymap = DF_KEYMAP,
		on_action = proc(data: rawptr, inv: Action_Invocation) -> bool {
			s := (^Df_State)(data)
			append(&s.actions_run, strings.clone(inv.name))
			return true
		},
		on_key = proc(data: rawptr, k: Key, mods: Key_Mods, repeat: bool) -> bool {
			s := (^Df_State)(data)
			append(&s.keys, k)
			return false
		},
	}
	if !font_init(&h.font) {
		testing.expect(t, false, "font_init failed")
		return false
	}
	callback_host = h
	return host_rebuild_frame(h)
}

@(private = "file")
df_destroy :: proc(s: ^Df_State, h: ^Host) {
	callback_host = nil
	text_edit_destroy(&h.text_edit)
	delete(h.driver_menu_checks)
	delete(h.driver_menu_tree)
	delete(h.menu_walk_levels)
	delete(h.tooltips)
	delete(h.focus_scopes)
	delete(h.open_modals)
	delete(h.toolbar_memory)
	dagda.frame_destroy(&h.driver_frame)
	dagda.frame_destroy(&h.frame)
	font_destroy(&h.font)
	keymap_state_destroy(&h.keymap)
	delete(s.keys)
	for a in s.actions_run { delete(a) }
	delete(s.actions_run)
}

@(private = "file")
df_key :: proc(h: ^Host, k: sdl.Keycode, mod: sdl.Keymod = {}, repeat := false) {
	ev: sdl.Event
	ev.type = .KEY_DOWN
	ev.key.key = k
	ev.key.mod = mod
	ev.key.repeat = repeat
	rebuild, has_pe, pe := host_dispatch_key_event(h, &ev)
	if has_pe { delete(pe.text) }
	if rebuild { _ = host_rebuild_frame(h) }
}

@(private = "file")
df_focus_field :: proc(t: ^testing.T, h: ^Host, id: dagda.Object_Id) {
	_ = host_set_keyboard_focus(h, id)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == id)
}

@(test)
test_modal_field_escape_and_return_reach_on_key :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { testing.expect(t, false, "SDL_Init failed"); return }
	defer sdl.Quit()
	s: Df_State
	h: Host
	defer df_destroy(&s, &h)
	if !df_host(t, &s, &h, true) { return }

	// Escape in a single-line field inside the modal reaches on_key, where
	// controls.key dismisses the dialog; the field keeps its text and focus.
	df_focus_field(t, &h, DF_NAME)
	df_key(&h, sdl.K_ESCAPE)
	testing.expect_value(t, len(s.keys), 1)
	if len(s.keys) == 1 { testing.expect_value(t, s.keys[0], Key.Escape) }
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == DF_NAME)
	testing.expect_value(t, s.name, "Report")

	// Return and keypad Enter in it reach on_key too (the default button).
	df_key(&h, sdl.K_RETURN)
	df_key(&h, sdl.K_KP_ENTER)
	testing.expect_value(t, len(s.keys), 3)
	if len(s.keys) == 3 {
		testing.expect_value(t, s.keys[1], Key.Enter)
		testing.expect_value(t, s.keys[2], Key.Enter)
	}

	// Modified and repeated keys stay with the field.
	df_key(&h, sdl.K_RETURN, sdl.KMOD_LSHIFT)
	df_key(&h, sdl.K_ESCAPE, sdl.KMOD_LSHIFT)
	df_key(&h, sdl.K_ESCAPE, repeat = true)
	testing.expect_value(t, len(s.keys), 3)

	// In a multiline field Return still inserts a line break; Escape passes.
	df_focus_field(t, &h, DF_NOTES)
	df_key(&h, sdl.K_RETURN)
	testing.expect_value(t, s.notes, "Line\n")
	testing.expect_value(t, len(s.keys), 3)
	df_key(&h, sdl.K_ESCAPE)
	testing.expect_value(t, len(s.keys), 4)
}

@(test)
test_modal_field_escape_during_composition_cancels_it_only :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { testing.expect(t, false, "SDL_Init failed"); return }
	defer sdl.Quit()
	s: Df_State
	h: Host
	defer df_destroy(&s, &h)
	if !df_host(t, &s, &h, true) { return }

	df_focus_field(t, &h, DF_NAME)
	pre: sdl.Event
	pre.type = .TEXT_EDITING
	pre.edit.text = "か"
	pre.edit.start = 1
	testing.expect(t, host_dispatch_text_event(&h, &pre))
	testing.expect(t, dagda.is_composing(&h.text_edit.session))

	// The first Escape cancels the composition and goes no further.
	df_key(&h, sdl.K_ESCAPE)
	testing.expect(t, !dagda.is_composing(&h.text_edit.session))
	testing.expect_value(t, len(s.keys), 0)
	testing.expect_value(t, s.name, "Report")

	// Return during a composition is the IME's too.
	testing.expect(t, host_dispatch_text_event(&h, &pre))
	df_key(&h, sdl.K_RETURN)
	testing.expect_value(t, len(s.keys), 0)
	df_key(&h, sdl.K_ESCAPE)
	testing.expect_value(t, len(s.keys), 0)

	// With nothing composing, the next Escape reaches on_key.
	df_key(&h, sdl.K_ESCAPE)
	testing.expect_value(t, len(s.keys), 1)
}

@(test)
test_modal_field_scoped_escape_binding_wins :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { testing.expect(t, false, "SDL_Init failed"); return }
	defer sdl.Quit()
	s: Df_State
	h: Host
	defer df_destroy(&s, &h)
	if !df_host(t, &s, &h, true) { return }

	// A field with its own Escape binding (a combobox closing its popup)
	// keeps Escape: the action runs and on_key hears nothing.
	df_focus_field(t, &h, DF_COMBO)
	df_key(&h, sdl.K_ESCAPE)
	testing.expect_value(t, len(s.actions_run), 1)
	if len(s.actions_run) == 1 { testing.expect_value(t, s.actions_run[0], "combobox.close") }
	testing.expect_value(t, len(s.keys), 0)
}

@(test)
test_non_modal_field_keeps_escape_and_return :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { testing.expect(t, false, "SDL_Init failed"); return }
	defer sdl.Quit()
	s: Df_State
	h: Host
	defer df_destroy(&s, &h)
	if !df_host(t, &s, &h, false) { return }

	// Outside a modal (here a non-modal dialog's Group scope) the field keeps
	// both keys, as before.
	df_focus_field(t, &h, DF_NAME)
	df_key(&h, sdl.K_ESCAPE)
	df_key(&h, sdl.K_RETURN)
	testing.expect_value(t, len(s.keys), 0)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == DF_NAME)
}

@(test)
test_modal_opens_with_caret_in_initial_field :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { testing.expect(t, false, "SDL_Init failed"); return }
	defer sdl.Quit()
	s: Df_State
	h: Host
	defer df_destroy(&s, &h)
	if !df_host(t, &s, &h, true, initial = DF_NAME) { return }

	// The modal's initial member is a field: it opens with text focus there,
	// so typing lands in it with no click first.
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == DF_NAME)
	testing.expect(t, !h.focus.has_focus)
	ev: sdl.Event
	ev.type = .TEXT_INPUT
	ev.text.text = "X"
	_ = host_dispatch_text_event(&h, &ev)
	_ = host_rebuild_frame(&h)
	testing.expect(t, strings.contains(s.name, "X"))
}
