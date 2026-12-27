#+test
package sdlhost

import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(test)
test_app_key_ordinals_and_up_down_delete :: proc(t: ^testing.T) {
	// Existing values keep their ordinals; Up, Down, Delete are appended.
	testing.expect_value(t, int(Key.Left), 0)
	testing.expect_value(t, int(Key.Right), 1)
	testing.expect_value(t, int(Key.Escape), 2)
	testing.expect_value(t, int(Key.Space), 3)
	testing.expect_value(t, int(Key.PageUp), 4)
	testing.expect_value(t, int(Key.PageDown), 5)
	testing.expect_value(t, int(Key.Home), 6)
	testing.expect_value(t, int(Key.End), 7)
	testing.expect_value(t, int(Key.Up), 8)
	testing.expect_value(t, int(Key.Down), 9)
	testing.expect_value(t, int(Key.Delete), 10)

	Record :: struct {
		calls:  int,
		key:    Key,
		mods:   Key_Mods,
		repeat: bool,
	}
	rec: Record
	h: Host
	h.app.user_data = &rec
	h.app.on_key = proc(data: rawptr, key: Key, mods: Key_Mods, repeat: bool) -> bool {
		r := (^Record)(data)
		r^ = {r.calls + 1, key, mods, repeat}
		return true
	}

	ev: sdl.Event
	ev.type = .KEY_DOWN

	// Up with Shift, non-repeat
	ev.key.key = sdl.K_UP
	ev.key.mod = sdl.KMOD_LSHIFT
	ev.key.repeat = false
	rebuild, _, _ := host_dispatch_key_event(&h, &ev)
	testing.expect(t, rebuild)
	testing.expect_value(t, rec, Record{1, .Up, {.Shift}, false})

	// Down with Ctrl+Alt, repeat
	ev.key.key = sdl.K_DOWN
	ev.key.mod = sdl.KMOD_LCTRL | sdl.KMOD_RALT
	ev.key.repeat = true
	rebuild, _, _ = host_dispatch_key_event(&h, &ev)
	testing.expect(t, rebuild)
	testing.expect_value(t, rec, Record{2, .Down, {.Ctrl, .Alt}, true})

	// Delete plain, non-repeat
	ev.key.key = sdl.K_DELETE
	ev.key.mod = {}
	ev.key.repeat = false
	rebuild, _, _ = host_dispatch_key_event(&h, &ev)
	testing.expect(t, rebuild)
	testing.expect_value(t, rec, Record{3, .Delete, {}, false})

	// Key-up never triggers on_key
	ev.type = .KEY_UP
	rebuild, _, _ = host_dispatch_key_event(&h, &ev)
	testing.expect(t, !rebuild)
	testing.expect_value(t, rec.calls, 3)
}

@(private = "file")
AKF_SINGLE_ID :: dagda.Object_Id(10)
@(private = "file")
AKF_MULTI_ID :: dagda.Object_Id(11)
@(private = "file")
AKF_BOX_ID :: dagda.Object_Id(12)
@(private = "file")
AKF_OUTLINE_ID :: dagda.Object_Id(13)
@(private = "file")
AKF_MENU_ITEM_ID :: dagda.Object_Id(14)

@(private = "file")
AKF_App :: struct {
	single_text:  string,
	single_buf:   [64]u8,
	multi_text:   string,
	multi_buf:    [128]u8,
	box_selected: bool,
	elements:     [4]dagda.Canvas_Element,
	editable:     [2]dagda.Object_Id,
	multiline:    [1]dagda.Object_Id,
	menu_items:   [1]Menu_Item,
	menus:        [1]Menu,
	key_calls:    int,
	last_key:     Key,
	last_mods:    Key_Mods,
	last_repeat:  bool,
	rebuilds:     int,
	sel_events:   int,
	last_sel:     Text_Selection,
	commits:      int,
}

@(private = "file")
akf_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^AKF_App)(data)
	a.rebuilds += 1
	n := 0
	a.elements[n] = {info = {id = AKF_SINGLE_ID, role = "field.single"}, kind = .Label, text = a.single_text, bounds = {20, 48, 200, 36}}
	n += 1
	a.elements[n] = {info = {id = AKF_MULTI_ID, role = "field.multi"}, kind = .Label, text = a.multi_text, bounds = {20, 100, 240, 90}}
	n += 1
	a.elements[n] = {info = {id = AKF_BOX_ID, role = "box.a"}, kind = .Button, text = "Box A", bounds = {290, 48, 120, 60}}
	n += 1
	if a.box_selected {
		a.elements[n] = {info = {id = AKF_OUTLINE_ID, role = "box.outline"}, kind = .Frame, bounds = {286, 44, 128, 68}}
		n += 1
	}
	return {size = {480, 260}, elements = a.elements[:n]}
}

@(private = "file")
akf_commit :: proc(data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	a := (^AKF_App)(data)
	a.commits += 1
	switch id {
	case AKF_SINGLE_ID:
		n := copy(a.single_buf[:], text)
		a.single_text = string(a.single_buf[:n])
		return true
	case AKF_MULTI_ID:
		n := copy(a.multi_buf[:], text)
		a.multi_text = string(a.multi_buf[:n])
		return true
	}
	return false
}

@(private = "file")
akf_on_key :: proc(data: rawptr, key: Key, mods: Key_Mods, repeat: bool) -> bool {
	a := (^AKF_App)(data)
	a.key_calls += 1
	a.last_key = key
	a.last_mods = mods
	a.last_repeat = repeat
	return true
}

@(private = "file")
akf_on_text_selection :: proc(data: rawptr, sel: Text_Selection) -> bool {
	a := (^AKF_App)(data)
	a.sel_events += 1
	a.last_sel = sel
	if sel.active && a.box_selected {
		a.box_selected = false
		return true
	}
	return false
}

@(private = "file")
akf_has_outline :: proc(h: ^Host) -> bool {
	for el in h.frame.elements {
		if el.info.id == AKF_OUTLINE_ID {
			return true
		}
	}
	return false
}

@(private = "file")
akf_setup :: proc(t: ^testing.T, h: ^Host, a: ^AKF_App) -> bool {
	n1 := copy(a.single_buf[:], "abcd")
	a.single_text = string(a.single_buf[:n1])
	n2 := copy(a.multi_buf[:], "line1\nline2")
	a.multi_text = string(a.multi_buf[:n2])
	a.box_selected = true
	a.editable = {AKF_SINGLE_ID, AKF_MULTI_ID}
	a.multiline = {AKF_MULTI_ID}
	a.menu_items = {{info = {id = AKF_MENU_ITEM_ID, role = "cmd.item"}, text = "Item", enabled = true}}
	a.menus = {{text = "Edit", items = a.menu_items[:]}}

	h.viewport = {480, 260}
	h.app = App{
		title                  = "AKF",
		width                  = 480,
		height                 = 260,
		user_data              = a,
		canvas                 = akf_canvas,
		on_key                 = akf_on_key,
		on_text_selection      = akf_on_text_selection,
		text_edit              = {enabled = true, on_commit = akf_commit},
		editable_text_targets  = a.editable[:],
		multiline_text_targets = a.multiline[:],
		menus                  = a.menus[:],
	}
	if !font_init(&h.font) {
		testing.expect(t, false, "font_init failed")
		return false
	}
	if !host_rebuild_frame(h) {
		font_destroy(&h.font)
		testing.expect(t, false, "initial host_rebuild_frame failed")
		return false
	}
	return true
}

@(private = "file")
akf_teardown :: proc(h: ^Host) {
	text_edit_destroy(&h.text_edit)
	dagda.frame_destroy(&h.driver_frame)
	dagda.frame_destroy(&h.frame)
	font_destroy(&h.font)
}

@(test)
test_app_key_up_down_delete_precedence_fields_menu_ime :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: AKF_App
	h: Host
	ok := akf_setup(t, &h, &a)
	if !ok { return }
	defer akf_teardown(&h)

	send_key :: proc(h: ^Host, key: sdl.Keycode, mod: sdl.Keymod = {}, repeat := false) -> bool {
		ev: sdl.Event
		ev.type = .KEY_DOWN
		ev.key.key = key
		ev.key.mod = mod
		ev.key.repeat = repeat
		rebuild, _, pending_edit := host_dispatch_key_event(h, &ev)
		defer dagda.edit_destroy(&h.text_edit.session, &pending_edit)
		if rebuild {
			_ = host_rebuild_frame(h)
		}
		return rebuild
	}

	// 1. No field focused: Up, Down, Delete reach on_key.
	testing.expect(t, send_key(&h, sdl.K_UP, sdl.KMOD_LSHIFT))
	testing.expect_value(t, a.key_calls, 1)
	testing.expect_value(t, a.last_key, Key.Up)
	testing.expect_value(t, a.last_mods, Key_Mods{.Shift})
	testing.expect(t, send_key(&h, sdl.K_DOWN))
	testing.expect_value(t, a.key_calls, 2)
	testing.expect_value(t, a.last_key, Key.Down)
	testing.expect(t, send_key(&h, sdl.K_DELETE))
	testing.expect_value(t, a.key_calls, 3)
	testing.expect_value(t, a.last_key, Key.Delete)

	// 2. Open menu popup retains precedence over Up, Down, Delete.
	menu_open_bar(&h, 0, true)
	testing.expect(t, !send_key(&h, sdl.K_UP))
	testing.expect(t, !send_key(&h, sdl.K_DOWN))
	testing.expect(t, !send_key(&h, sdl.K_DELETE))
	testing.expect_value(t, a.key_calls, 3)
	_ = send_key(&h, sdl.K_ESCAPE)
	testing.expect(t, !menu_is_open(&h.menu))

	// 3. Single-line editable field owns Up, Down, Delete (plain and modified).
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, nil, h.frame, h.app.text_edit, AKF_SINGLE_ID, h.app.editable_text_targets))
	h.text_edit.session.anchor = 1
	h.text_edit.session.caret = 1
	_ = send_key(&h, sdl.K_UP)
	_ = send_key(&h, sdl.K_DOWN)
	_ = send_key(&h, sdl.K_UP, sdl.KMOD_LSHIFT)
	_ = send_key(&h, sdl.K_DOWN, sdl.KMOD_LCTRL)
	testing.expect_value(t, a.key_calls, 3)
	// Ctrl+Down is the paragraph chord on Linux and Windows (#270): a
	// single-line field is one paragraph, so it goes to the end of the text.
	// On macOS (Option+Down there) it is consumed without moving.
	when ODIN_OS == .Darwin {
		testing.expect_value(t, h.text_edit.session.caret, 1)
	} else {
		testing.expect_value(t, h.text_edit.session.caret, len(a.single_text))
	}
	h.text_edit.session.anchor = 1
	h.text_edit.session.caret = 1
	// Plain Delete edits the text field without invoking on_key.
	_ = send_key(&h, sdl.K_DELETE)
	testing.expect_value(t, a.single_text, "acd")
	testing.expect_value(t, a.key_calls, 3)
	// Ctrl+Delete is the field's too: word Delete on Linux and Windows (#218),
	// consumed without an edit on macOS (where word Delete is Option+Delete).
	_ = send_key(&h, sdl.K_DELETE, sdl.KMOD_LCTRL)
	when ODIN_OS == .Darwin {
		testing.expect_value(t, a.single_text, "acd")
	} else {
		testing.expect_value(t, a.single_text, "a")
	}
	testing.expect_value(t, a.key_calls, 3)

	// 4. Active IME composition retains precedence over Up, Down, Delete.
	pre: sdl.Event
	pre.type = .TEXT_EDITING
	pre.edit.text = "か"
	pre.edit.start = 1
	testing.expect(t, host_dispatch_text_event(&h, &pre))
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	_ = send_key(&h, sdl.K_UP)
	_ = send_key(&h, sdl.K_DOWN)
	_ = send_key(&h, sdl.K_DELETE)
	testing.expect_value(t, a.key_calls, 3)
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	fin: sdl.Event
	fin.type = .TEXT_INPUT
	fin.text.text = "か"
	testing.expect(t, host_dispatch_text_event(&h, &fin))
	testing.expect(t, !dagda.is_composing(&h.text_edit.session))

	// 5. Multiline editable field moves caret between lines on Down/Up and edits on Delete, never calling on_key.
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, nil, h.frame, h.app.text_edit, AKF_MULTI_ID, h.app.editable_text_targets))
	h.text_edit.session.anchor = 2 // "li|ne1\nline2"
	h.text_edit.session.caret = 2
	_ = send_key(&h, sdl.K_DOWN)
	testing.expect(t, h.text_edit.session.caret > 6) // moved onto "line2"
	testing.expect_value(t, a.key_calls, 3)
	_ = send_key(&h, sdl.K_UP)
	testing.expect(t, h.text_edit.session.caret <= 5) // moved back onto "line1"
	testing.expect_value(t, a.key_calls, 3)
	before_multi := a.multi_text
	_ = send_key(&h, sdl.K_DELETE)
	testing.expect(t, a.multi_text != before_multi)
	testing.expect_value(t, a.key_calls, 3)
}

@(test)
test_text_selection_observer_clears_box_outline_on_focus_move :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: AKF_App
	h: Host
	ok := akf_setup(t, &h, &a)
	if !ok { return }
	defer akf_teardown(&h)

	testing.expect(t, akf_has_outline(&h))
	rebuilds_before := a.rebuilds

	// 1. Click into editable field B clears box A's outline in the very next frame.
	down: sdl.Event
	down.type = .MOUSE_BUTTON_DOWN
	down.button.button = sdl.BUTTON_LEFT
	down.button.down = true
	down.button.x = 60
	down.button.y = 66
	testing.expect(t, host_dispatch_mouse_event(&h, &down))
	testing.expect(t, host_sync_text_selection(&h))
	testing.expect(t, !a.box_selected)
	testing.expect(t, !akf_has_outline(&h))
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == AKF_SINGLE_ID)
	testing.expect_value(t, a.rebuilds, rebuilds_before + 1)

	// B's caret and IME preedit survive, and no extra rebuilds occur when focus does not change.
	caret_after_click := h.text_edit.session.caret
	pre: sdl.Event
	pre.type = .TEXT_EDITING
	pre.edit.text = "하"
	pre.edit.start = 1
	testing.expect(t, host_dispatch_text_event(&h, &pre))
	rebuilds_before = a.rebuilds
	testing.expect(t, host_sync_text_selection(&h))
	testing.expect_value(t, a.rebuilds, rebuilds_before)
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	testing.expect_value(t, h.text_edit.session.caret, caret_after_click)
	// Syncing again with unchanged selection fires zero observer calls and zero rebuilds.
	sel_events_before := a.sel_events
	testing.expect(t, host_sync_text_selection(&h))
	testing.expect_value(t, a.sel_events, sel_events_before)
	testing.expect_value(t, a.rebuilds, rebuilds_before)

	// Commit preedit so we can test losing focus and restore_text_focus.
	fin: sdl.Event
	fin.type = .TEXT_INPUT
	fin.text.text = "한"
	testing.expect(t, host_dispatch_text_event(&h, &fin))
	testing.expect(t, host_sync_text_selection(&h))

	// 2. Clicking empty space loses focus and reports active=false.
	empty_click: sdl.Event
	empty_click.type = .MOUSE_BUTTON_DOWN
	empty_click.button.button = sdl.BUTTON_LEFT
	empty_click.button.down = true
	empty_click.button.x = 450
	empty_click.button.y = 240
	testing.expect(t, host_dispatch_mouse_event(&h, &empty_click))
	testing.expect(t, host_sync_text_selection(&h))
	testing.expect(t, !h.text_edit.focused)
	testing.expect(t, !a.last_sel.active)

	// 3. Re-select box A, then Tab into field B: next frame omits outline,
	//    field B is focused, and typing a marker lands at B's caret.
	a.box_selected = true
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, akf_has_outline(&h))
	tab_ev: sdl.Event
	tab_ev.type = .KEY_DOWN
	tab_ev.key.key = sdl.K_TAB
	rebuild, _, pending := host_dispatch_key_event(&h, &tab_ev)
	dagda.edit_destroy(&h.text_edit.session, &pending)
	if rebuild {
		testing.expect(t, host_rebuild_frame(&h))
	}
	testing.expect(t, host_sync_text_selection(&h))
	testing.expect(t, !akf_has_outline(&h))
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == AKF_SINGLE_ID)
	marker_tab: sdl.Event
	marker_tab.type = .TEXT_INPUT
	marker_tab.text.text = "M"
	testing.expect(t, host_dispatch_text_event(&h, &marker_tab))
	testing.expect_value(t, a.single_text, "ab한cdM")

	// 4. Driver-triggered app restore (dagda.Action only offers .Activate;
	//    direct driver focus on a label is intentionally unsupported, so a
	//    driver triggers focus moves via an app command calling
	//    restore_text_focus). Set field text to "abcd" with caret at ab|cd,
	//    blur by clicking empty space, re-select box A, then run the
	//    driver-rebuild path (host_rebuild_cb) after restore_text_focus:
	//    the very next frame omits box.outline and typing "Z" yields "abZcd".
	n_reset := copy(a.single_buf[:], "abcd")
	a.single_text = string(a.single_buf[:n_reset])
	testing.expect(t, host_rebuild_frame(&h))
	h.text_edit.session.anchor = 2
	h.text_edit.session.caret = 2
	testing.expect(t, host_dispatch_mouse_event(&h, &empty_click))
	testing.expect(t, host_sync_text_selection(&h))
	testing.expect(t, !h.text_edit.focused)

	a.box_selected = true
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, akf_has_outline(&h))
	prev_host := callback_host
	callback_host = &h
	defer callback_host = prev_host
	scope := focus_restore_enter(true)
	testing.expect(t, restore_text_focus(AKF_SINGLE_ID))
	focus_restore_leave(scope, true)
	testing.expect(t, host_rebuild_cb(&h))
	testing.expect(t, !akf_has_outline(&h))
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == AKF_SINGLE_ID)
	testing.expect_value(t, h.text_edit.session.caret, 2)
	marker_drv: sdl.Event
	marker_drv.type = .TEXT_INPUT
	marker_drv.text.text = "Z"
	testing.expect(t, host_dispatch_text_event(&h, &marker_drv))
	testing.expect_value(t, a.single_text, "abZcd")
}
