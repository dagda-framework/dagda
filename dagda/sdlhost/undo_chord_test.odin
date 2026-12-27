#+test
package sdlhost

import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Issue #127: an item bound to Standard_Shortcut.Undo shows the built-in undo
// chord on its row and in tooltips, while primary+Z keeps its existing route.

@(private = "file")
UC_FIELD :: dagda.Object_Id(1)
@(private = "file")
UC_UNDO_BUTTON :: dagda.Object_Id(2)
@(private = "file")
UC_SAVE_BUTTON :: dagda.Object_Id(3)
@(private = "file")
UC_UNDO_CMD :: dagda.Object_Id(100)
@(private = "file")
UC_SAVE_CMD :: dagda.Object_Id(101)
@(private = "file")
UC_OTHER_CMD :: dagda.Object_Id(102)

@(private = "file")
UC_App :: struct {
	text:        string,
	elements:    [3]dagda.Canvas_Element,
	editable:    [1]dagda.Object_Id,
	items:       [3]Menu_Item,
	menus:       [1]Menu,
	shortcuts:   [3]Menu_Shortcut,
	tips:        [2]dagda.Tooltip,
	activations: [dynamic]dagda.Object_Id,
	app_undos:   int,
	field_undos: int,
}

@(private = "file")
uc_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^UC_App)(user_data)
	a.elements = {
		{info = {id = UC_FIELD, role = "doc"}, kind = .Label, text = a.text, bounds = {x = 20, y = 120, width = 400, height = 60}},
		{info = {id = UC_UNDO_BUTTON, role = "toolbar.undo"}, kind = .Button, text = "Undo", bounds = {x = 0, y = 40, width = 60, height = 32}},
		{info = {id = UC_SAVE_BUTTON, role = "toolbar.save"}, kind = .Button, text = "Save", bounds = {x = 70, y = 40, width = 60, height = 32}},
	}
	a.tips = {
		{id = UC_UNDO_BUTTON, text = "Undo", command = UC_UNDO_CMD},
		{id = UC_SAVE_BUTTON, text = "Save", command = UC_SAVE_CMD},
	}
	return {size = {width = 480, height = 300}, elements = a.elements[:]}
}

@(private = "file")
uc_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	a := (^UC_App)(user_data)
	append(&a.activations, id)
	return true
}

@(private = "file")
uc_app_undo :: proc(user_data: rawptr) -> bool {
	(^UC_App)(user_data).app_undos += 1
	return true
}

@(private = "file")
uc_field_undo :: proc(user_data: rawptr, id: dagda.Object_Id) -> bool {
	(^UC_App)(user_data).field_undos += 1
	return true
}

@(private = "file")
uc_commit :: proc(user_data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	return true
}

@(private = "file")
uc_setup :: proc(t: ^testing.T, h: ^Host, a: ^UC_App) -> (ok: bool) {
	a.text = "abcd"
	a.editable = {UC_FIELD}
	a.items = {
		{info = {id = UC_UNDO_CMD, role = "edit.undo"}, text = "Undo", enabled = true},
		{info = {id = UC_SAVE_CMD, role = "file.save"}, text = "Save", enabled = true},
		{info = {id = UC_OTHER_CMD, role = "edit.other"}, text = "Other", enabled = true},
	}
	a.menus = {{text = "Edit", items = a.items[:]}}
	a.shortcuts = {{item_id = UC_UNDO_CMD, shortcut = .Undo}, {item_id = UC_SAVE_CMD, shortcut = .Save}, {}}
	h.app = App{
		title                 = "Undo chord",
		width                 = 480,
		height                = 300,
		user_data             = a,
		canvas                = uc_canvas,
		handle                = uc_handle,
		on_undo               = uc_app_undo,
		text_edit             = {enabled = true, on_commit = uc_commit, on_undo = uc_field_undo},
		editable_text_targets = a.editable[:],
		menus                 = a.menus[:],
		menu_shortcuts        = a.shortcuts[:],
		tooltips              = a.tips[:],
	}
	h.viewport = {width = 480, height = 300}
	h.menu.highlighted = -1
	h.tooltip = tooltip_init()
	if !testing.expect(t, host_rebuild_frame(h)) {
		h^ = {}
		return false
	}
	return true
}

@(private = "file")
uc_destroy :: proc(h: ^Host, a: ^UC_App) {
	text_edit_destroy(&h.text_edit)
	dagda.frame_destroy(&h.driver_frame)
	dagda.frame_destroy(&h.frame)
	delete(h.tooltips)
	delete(a.activations)
}

@(private = "file")
uc_key :: proc(t: ^testing.T, h: ^Host, key: sdl.Keycode, mod: sdl.Keymod = {}, repeat := false) {
	ev: sdl.Event
	ev.type = .KEY_DOWN
	ev.key.key = key
	ev.key.mod = mod
	ev.key.down = true
	ev.key.repeat = repeat
	needs_rebuild, has_pending, pending := host_dispatch_key_event(h, &ev)
	if has_pending {
		dagda.edit_destroy(&h.text_edit.session, &pending)
	}
	if needs_rebuild {
		testing.expect(t, host_rebuild_frame(h))
	}
}

@(private = "file")
UC_CHORD :: "Cmd+Z" when ODIN_OS == .Darwin else "Ctrl+Z"

@(test)
test_undo_chord_labels_rows_tooltips_and_inspect :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	// Appended: earlier values keep their numbers.
	testing.expect_value(t, int(Standard_Shortcut.Underline), 9)
	testing.expect_value(t, int(Standard_Shortcut.Undo), 10)
	testing.expect_value(t, menu_shortcut_label(.Undo), UC_CHORD)

	a: UC_App
	h: Host
	ok := uc_setup(t, &h, &a)
	if !ok { return }
	defer uc_destroy(&h, &a)

	testing.expect_value(t, menu_item_shortcut_label(&h, UC_UNDO_CMD), UC_CHORD)
	undo_tip, has_undo := dagda.tooltip_of(h.frame, UC_UNDO_BUTTON)
	save_tip, _ := dagda.tooltip_of(h.frame, UC_SAVE_BUTTON)
	testing.expect(t, has_undo)
	testing.expect_value(t, undo_tip.shortcut, UC_CHORD)
	when ODIN_OS != .Darwin {
		testing.expect_value(t, save_tip.shortcut, "Ctrl+S")
	}

	reply, _ := driver.dispatch(host_driver_frame(&h)^, nil, nil, `{"op":"inspect","role":"toolbar.undo"}`)
	defer delete(reply)
	testing.expect(t, strings.contains(reply, `"tooltip":{"text":"Undo","shortcut":"` + UC_CHORD + `"`), reply)
	// The menu item's own text and identity are untouched.
	item_reply, _ := driver.dispatch(host_driver_frame(&h)^, nil, nil, `{"op":"inspect","role":"edit.undo"}`)
	defer delete(item_reply)
	testing.expect(t, strings.contains(item_reply, `"text":"Undo"`) && strings.contains(item_reply, `"actions":["activate"]`), item_reply)

	// A disabled Undo item keeps its label, like other bound items.
	a.items[0].enabled = false
	testing.expect(t, host_rebuild_frame(&h))
	tip, _ := dagda.tooltip_of(h.frame, UC_UNDO_BUTTON)
	testing.expect_value(t, tip.shortcut, UC_CHORD)
	a.items[0].enabled = true

	// Two items claiming Undo conflict: neither shows the chord.
	a.shortcuts[2] = {item_id = UC_OTHER_CMD, shortcut = .Undo}
	testing.expect(t, host_rebuild_frame(&h))
	tip, _ = dagda.tooltip_of(h.frame, UC_UNDO_BUTTON)
	testing.expect_value(t, tip.shortcut, "")
	testing.expect_value(t, menu_item_shortcut_label(&h, UC_UNDO_CMD), "")
	a.shortcuts[2] = {}

	// Unbinding removes it on the next rebuild.
	a.shortcuts[0] = {}
	testing.expect(t, host_rebuild_frame(&h))
	tip, _ = dagda.tooltip_of(h.frame, UC_UNDO_BUTTON)
	testing.expect_value(t, tip.shortcut, "")
}

@(test)
test_undo_chord_never_dispatches_a_second_undo :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: UC_App
	h: Host
	ok := uc_setup(t, &h, &a)
	if !ok { return }
	defer uc_destroy(&h, &a)
	primary := primary_modifier()

	// No field focused: one press reaches App.on_undo once and never the
	// bound item.
	uc_key(t, &h, sdl.K_Z, primary)
	testing.expect_value(t, a.app_undos, 1)
	testing.expect_value(t, a.field_undos, 0)
	testing.expect_value(t, len(a.activations), 0)

	// Key repeat and Shift (redo) never reach the Undo item either.
	uc_key(t, &h, sdl.K_Z, primary, repeat = true)
	uc_key(t, &h, sdl.K_Z, primary | sdl.KMOD_SHIFT)
	testing.expect_value(t, a.app_undos, 1)
	testing.expect_value(t, len(a.activations), 0)

	// The disabled item does not gate the built-in chord.
	a.items[0].enabled = false
	testing.expect(t, host_rebuild_frame(&h))
	uc_key(t, &h, sdl.K_Z, primary)
	testing.expect_value(t, a.app_undos, 2)
	testing.expect_value(t, len(a.activations), 0)
	a.items[0].enabled = true
	testing.expect(t, host_rebuild_frame(&h))

	// A focused field keeps precedence: its own undo runs, the app's does not.
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, UC_FIELD, h.app.editable_text_targets))
	uc_key(t, &h, sdl.K_Z, primary)
	testing.expect_value(t, a.field_undos, 1)
	testing.expect_value(t, a.app_undos, 2)
	testing.expect_value(t, len(a.activations), 0)

	// While composing, the IME keeps the key: no undo and no activation.
	pre: sdl.Event
	pre.type = .TEXT_EDITING
	pre.edit.text = "か"
	pre.edit.start = 1
	testing.expect(t, host_dispatch_text_event(&h, &pre))
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	uc_key(t, &h, sdl.K_Z, primary)
	testing.expect_value(t, a.field_undos, 1)
	testing.expect_value(t, a.app_undos, 2)
	testing.expect_value(t, len(a.activations), 0)
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	_ = text_edit_blur(&h.text_edit, nil)

	// An open menu swallows the chord.
	menu_open_bar(&h, 0, true)
	uc_key(t, &h, sdl.K_Z, primary)
	testing.expect_value(t, a.app_undos, 2)
	testing.expect_value(t, len(a.activations), 0)
	uc_key(t, &h, sdl.K_ESCAPE)

	// Choosing the item from the menu is still an ordinary activation.
	menu_open_bar(&h, 0, true)
	uc_key(t, &h, sdl.K_RETURN)
	testing.expect_value(t, len(a.activations), 1)
	if len(a.activations) == 1 {
		testing.expect_value(t, a.activations[0], UC_UNDO_CMD)
	}
	testing.expect_value(t, a.app_undos, 2)

	// Save, a real bound shortcut, still activates its item.
	uc_key(t, &h, sdl.K_S, primary)
	testing.expect_value(t, len(a.activations), 2)
}
