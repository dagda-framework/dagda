#+test
package sdlhost

import "core:encoding/json"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// #284 through real key dispatch: F6 / Shift+F6 bound in the keymap run an
// action that calls request_focus on a field, a vertical Toolbar (a list)
// and a Group (a rail); refusals for hidden, passive, disabled, modal-blocked
// and empty targets and during a composition or an open menu; notifications
// and the focus ring as for Tab; and the driver op focus-set.

@(private = "file") FR_NOTES :: dagda.Object_Id(1)  // editable field
@(private = "file") FR_OPEN :: dagda.Object_Id(5)   // opens the dialog
@(private = "file") FR_OFF :: dagda.Object_Id(6)    // disabled button
@(private = "file") FR_LABEL :: dagda.Object_Id(9)  // passive label
@(private = "file") FR_ROW1 :: dagda.Object_Id(11)
@(private = "file") FR_ROW2 :: dagda.Object_Id(12)
@(private = "file") FR_ROW3 :: dagda.Object_Id(13)
@(private = "file") FR_RAIL_A :: dagda.Object_Id(21)
@(private = "file") FR_RAIL_B :: dagda.Object_Id(22)
@(private = "file") FR_LIST :: dagda.Object_Id(30)  // vertical Toolbar scope
@(private = "file") FR_RAIL :: dagda.Object_Id(40)  // Group scope
@(private = "file") FR_DIALOG :: dagda.Object_Id(50) // modal scope and panel
@(private = "file") FR_OK :: dagda.Object_Id(52)
@(private = "file") FR_EMPTY :: dagda.Object_Id(60) // Group of a passive label
@(private = "file") FR_GHOST :: dagda.Object_Id(77) // never in the frame

@(private = "file")
FR_KEYMAP :: `{"bindings": [
	{"keys": "f6", "action": "region.next"},
	{"keys": "shift-f6", "action": "region.prev"},
	{"keys": "f7", "action": "focus.target"}
]}`

@(private = "file")
FR_App :: struct {
	notes:       string,
	dialog:      bool,
	elements:    [14]dagda.Canvas_Element,
	editable:    [1]dagda.Object_Id,
	rows:        [3]dagda.Object_Id,
	rail:        [2]dagda.Object_Id,
	dialog_ids:  [1]dagda.Object_Id,
	empty:       [1]dagda.Object_Id,
	scopes:      [4]dagda.Focus_Scope,
	actions:     [3]dagda.Named_Action,
	items:       [1]Menu_Item,
	menus:       [1]Menu,
	target:      dagda.Object_Id,
	queued:      [dynamic]bool,
	changes:     [dynamic]Focus_Change,
}

@(private = "file")
FR_REGIONS := [3]dagda.Object_Id{FR_NOTES, FR_LIST, FR_RAIL}

@(private = "file")
fr_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^FR_App)(data)
	n := 0
	add :: proc(a: ^FR_App, n: ^int, el: dagda.Canvas_Element) {
		a.elements[n^] = el
		n^ += 1
	}
	add(a, &n, {info = {id = FR_NOTES, role = "notes"}, kind = .Label, text = a.notes, bounds = {10, 40, 300, 30}})
	add(a, &n, {info = {id = FR_ROW1, role = "list.row1"}, kind = .Button, text = "One", bounds = {320, 40, 100, 24}})
	add(a, &n, {info = {id = FR_ROW2, role = "list.row2"}, kind = .Button, text = "Two", bounds = {320, 70, 100, 24}})
	add(a, &n, {info = {id = FR_ROW3, role = "list.row3"}, kind = .Button, text = "Three", bounds = {320, 100, 100, 24}})
	add(a, &n, {info = {id = FR_RAIL_A, role = "rail.a"}, kind = .Button, text = "A", bounds = {440, 40, 40, 30}})
	add(a, &n, {info = {id = FR_RAIL_B, role = "rail.b"}, kind = .Button, text = "B", bounds = {440, 80, 40, 30}})
	add(a, &n, {info = {id = FR_OPEN, role = "doc.open"}, kind = .Button, text = "Open", bounds = {10, 200, 80, 30}})
	add(a, &n, {info = {id = FR_OFF, role = "doc.off"}, kind = .Button, text = "Off", bounds = {100, 200, 80, 30}, disabled = true})
	add(a, &n, {info = {id = FR_LABEL, role = "doc.label"}, kind = .Label, text = "Label", bounds = {200, 200, 80, 30}})
	if a.dialog {
		add(a, &n, {info = {id = FR_DIALOG, role = "dialog.panel"}, kind = .Rectangle, bounds = {100, 120, 200, 100}})
		add(a, &n, {info = {id = FR_OK, role = "dialog.ok"}, kind = .Button, text = "OK", bounds = {110, 170, 80, 30}})
	}
	return {size = {500, 300}, elements = a.elements[:n]}
}

@(private = "file")
fr_region_of :: proc() -> int {
	path, focused := current_focus_path()
	if !focused {
		return -1
	}
	for e in path.entries[:path.count] {
		for r, i in FR_REGIONS {
			if e.id == r {
				return i
			}
		}
	}
	return -1
}

@(private = "file")
fr_setup :: proc(t: ^testing.T, a: ^FR_App, h: ^Host) -> bool {
	a.notes = "Notes"
	a.editable = {FR_NOTES}
	a.rows = {FR_ROW1, FR_ROW2, FR_ROW3}
	a.rail = {FR_RAIL_A, FR_RAIL_B}
	a.dialog_ids = {FR_OK}
	a.empty = {FR_LABEL}
	a.scopes = {
		{id = FR_LIST, role = "list", kind = .Toolbar, axis = .Vertical, members = a.rows[:]},
		{id = FR_RAIL, role = "rail", kind = .Group, members = a.rail[:]},
		{id = FR_DIALOG, role = "dialog", kind = .Modal, members = a.dialog_ids[:]},
		{id = FR_EMPTY, role = "empty", kind = .Group, members = a.empty[:]},
	}
	a.actions = {{name = "region.next"}, {name = "region.prev"}, {name = "focus.target"}}
	a.items = {{{id = dagda.Object_Id(90), role = "menu.item"}, "Item", true}}
	a.menus = {{"File", a.items[:]}}
	h.viewport = {500, 300}
	h.app = App{
		user_data             = a,
		canvas                = fr_canvas,
		handle = proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
			a := (^FR_App)(data)
			if id == FR_OPEN { a.dialog = true; return true }
			if id == FR_OK { a.dialog = false; return true }
			return false
		},
		text_edit             = {enabled = true, on_commit = proc(data: rawptr, id: dagda.Object_Id, text: string) -> bool { return true }},
		editable_text_targets = a.editable[:],
		focus_scopes          = a.scopes[:],
		menus                 = a.menus[:],
		actions               = a.actions[:],
		keymap                = FR_KEYMAP,
		on_action = proc(data: rawptr, inv: Action_Invocation) -> bool {
			a := (^FR_App)(data)
			target := a.target
			switch inv.name {
			case "region.next", "region.prev":
				r := fr_region_of()
				step := inv.name == "region.next" ? 1 : -1
				if r < 0 { r = step > 0 ? -1 : 0 }
				target = FR_REGIONS[(r + step + len(FR_REGIONS)) % len(FR_REGIONS)]
			}
			ok := request_focus(target)
			append(&a.queued, ok)
			return ok
		},
		on_focus_change = proc(data: rawptr, c: Focus_Change) -> bool {
			append(&(^FR_App)(data).changes, c)
			return false
		},
	}
	if !testing.expect(t, font_init(&h.font)) {
		return false
	}
	callback_host = h
	return testing.expect(t, host_rebuild_frame(h))
}

@(private = "file")
fr_teardown :: proc(a: ^FR_App, h: ^Host) {
	callback_host = nil
	text_edit_destroy(&h.text_edit)
	delete(h.driver_menu_checks)
	delete(h.driver_menu_tree)
	delete(h.menu_walk_levels)
	delete(h.focus_scopes)
	delete(h.open_modals)
	delete(h.toolbar_memory)
	delete(h.tooltips)
	delete(h.rotations)
	dagda.frame_destroy(&h.driver_frame)
	dagda.frame_destroy(&h.frame)
	font_destroy(&h.font)
	keymap_state_destroy(&h.keymap)
	delete(a.queued)
	delete(a.changes)
}

@(private = "file")
fr_key :: proc(h: ^Host, key: sdl.Keycode, mod: sdl.Keymod = {}) {
	for type in ([?]sdl.EventType{.KEY_DOWN, .KEY_UP}) {
		ev: sdl.Event
		ev.type = type
		ev.key.key = key
		ev.key.mod = mod
		rebuild, has_pending, pending := host_dispatch_key_event(h, &ev)
		if has_pending {
			dagda.edit_destroy(&h.text_edit.session, &pending)
		}
		if rebuild {
			_ = host_rebuild_frame(h)
		}
		_ = host_sync_text_selection(h)
	}
}

@(private = "file")
fr_focused :: proc(h: ^Host) -> dagda.Object_Id {
	id, ok := host_focused_id(h)
	return ok ? id : dagda.Object_Id(999)
}

// fr_request runs the F7 action, which asks for a.target, and reports what
// request_focus returned.
@(private = "file")
fr_request :: proc(a: ^FR_App, h: ^Host, id: dagda.Object_Id) -> bool {
	a.target = id
	clear(&a.queued)
	fr_key(h, sdl.K_F7)
	return len(a.queued) == 1 && a.queued[0]
}

@(test)
test_request_focus_f6_cycles_regions :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: FR_App
	h: Host
	defer fr_teardown(&a, &h)
	if !fr_setup(t, &a, &h) {
		return
	}
	// From nothing, F6 goes to the notes field: a text session.
	fr_key(&h, sdl.K_F6)
	testing.expect_value(t, fr_focused(&h), FR_NOTES)
	testing.expect(t, h.text_edit.focused && !h.focus.has_focus)
	// The list: its first row, the scope on the path, the focus ring state.
	clear(&a.changes)
	fr_key(&h, sdl.K_F6)
	testing.expect_value(t, fr_focused(&h), FR_ROW1)
	testing.expect(t, !h.text_edit.focused && h.focus.has_focus && h.focus.focused_id == FR_ROW1, "a button shows the ring")
	testing.expect_value(t, len(a.changes), 3)
	if len(a.changes) == 3 {
		testing.expect_value(t, a.changes[0], Focus_Change{id = FR_NOTES, is_scope = false, entered = false})
		testing.expect_value(t, a.changes[1], Focus_Change{id = FR_LIST, is_scope = true, entered = true})
		testing.expect_value(t, a.changes[2], Focus_Change{id = FR_ROW1, is_scope = false, entered = true})
	}
	// Arrows move inside the list as after Tab; the list remembers row 2.
	fr_key(&h, sdl.K_DOWN)
	testing.expect_value(t, fr_focused(&h), FR_ROW2)
	fr_key(&h, sdl.K_F6)
	testing.expect_value(t, fr_focused(&h), FR_RAIL_A)
	fr_key(&h, sdl.K_TAB)
	testing.expect_value(t, fr_focused(&h), FR_RAIL_B)
	fr_key(&h, sdl.K_F6)
	testing.expect_value(t, fr_focused(&h), FR_NOTES)
	fr_key(&h, sdl.K_F6)
	testing.expect_value(t, fr_focused(&h), FR_ROW2) // the list's remembered row
	// Shift+F6 goes back; the rail's Group remembers B.
	fr_key(&h, sdl.K_F6, sdl.KMOD_LSHIFT)
	testing.expect_value(t, fr_focused(&h), FR_NOTES)
	fr_key(&h, sdl.K_F6, sdl.KMOD_LSHIFT)
	testing.expect_value(t, fr_focused(&h), FR_RAIL_B)
	// Tab from a requested row continues in Tab order, as after a Tab move.
	testing.expect(t, fr_request(&a, &h, FR_ROW3))
	testing.expect_value(t, fr_focused(&h), FR_ROW3)
	fr_key(&h, sdl.K_TAB)
	testing.expect_value(t, fr_focused(&h), FR_RAIL_A) // a Group is not one stop
	// Focus already inside the requested scope stays where it is.
	testing.expect(t, fr_request(&a, &h, FR_RAIL))
	testing.expect_value(t, fr_focused(&h), FR_RAIL_A)
}

@(test)
test_request_focus_refusals :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: FR_App
	h: Host
	defer fr_teardown(&a, &h)
	if !fr_setup(t, &a, &h) {
		return
	}
	testing.expect(t, fr_request(&a, &h, FR_OPEN))
	testing.expect_value(t, fr_focused(&h), FR_OPEN)
	clear(&a.changes)
	for id in ([?]dagda.Object_Id{FR_GHOST, FR_LABEL, FR_OFF, FR_EMPTY, FR_DIALOG, FR_OK}) {
		testing.expectf(t, !fr_request(&a, &h, id), "request_focus(%v) was accepted", id)
		testing.expect_value(t, fr_focused(&h), FR_OPEN)
	}
	testing.expect_value(t, len(a.changes), 0)
	// Outside a callback it is refused.
	callback_host = nil
	testing.expect(t, !request_focus(FR_ROW1))
	callback_host = &h

	// An open modal: targets outside it are refused, the modal itself and
	// its members accepted.
	fr_key(&h, sdl.K_RETURN)
	testing.expect(t, a.dialog)
	testing.expect_value(t, fr_focused(&h), FR_OK)
	testing.expect(t, !fr_request(&a, &h, FR_ROW1))
	testing.expect(t, !fr_request(&a, &h, FR_LIST))
	testing.expect(t, !fr_request(&a, &h, FR_NOTES))
	testing.expect(t, fr_request(&a, &h, FR_DIALOG))
	testing.expect_value(t, fr_focused(&h), FR_OK)
	fr_key(&h, sdl.K_RETURN)
	testing.expect(t, !a.dialog)
	testing.expect_value(t, fr_focused(&h), FR_OPEN)

	// A composition: refused, and the preedit survives.
	testing.expect(t, fr_request(&a, &h, FR_NOTES))
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == FR_NOTES)
	testing.expect_value(t, dagda.begin_composition(&h.text_edit.session, "かな", 0, 2), dagda.Edit_Error.None)
	callback_host = &h
	scope := focus_restore_enter(true)
	testing.expect(t, !request_focus(FR_ROW1), "accepted during a composition")
	focus_restore_leave(scope, true)
	_ = host_rebuild_frame(&h)
	testing.expect(t, dagda.is_composing(&h.text_edit.session), "the preedit survives")
	testing.expect_value(t, fr_focused(&h), FR_NOTES)
	_ = dagda.cancel_composition(&h.text_edit.session)

	// An open menu: refused, and the menu stays open.
	menu_open_bar(&h, 0, false)
	testing.expect(t, menu_is_open(&h.menu))
	scope = focus_restore_enter(true)
	testing.expect(t, !request_focus(FR_ROW1), "accepted while a menu is open")
	focus_restore_leave(scope, true)
	testing.expect(t, menu_is_open(&h.menu))
	_ = menu_close(&h)

	// A request queued in a callback that asks for no rebuild is dropped.
	scope = focus_restore_enter(true)
	testing.expect(t, request_focus(FR_ROW1))
	focus_restore_leave(scope, false)
	_ = host_rebuild_frame(&h)
	testing.expect_value(t, fr_focused(&h), FR_NOTES)

	// A target that leaves the frame before the rebuild is not focused.
	scope = focus_restore_enter(true)
	testing.expect(t, request_focus(FR_OK) == false)
	a.dialog = true
	focus_restore_leave(scope, true)
	_ = host_rebuild_frame(&h)
	_ = host_sync_text_selection(&h)
	testing.expect_value(t, fr_focused(&h), FR_OK) // the modal's own trap
	a.dialog = false
	_ = host_rebuild_frame(&h)
	_ = host_sync_text_selection(&h)
	testing.expect_value(t, fr_focused(&h), FR_NOTES)
}

@(test)
test_request_focus_driver_op :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: FR_App
	h: Host
	defer fr_teardown(&a, &h)
	if !fr_setup(t, &a, &h) {
		return
	}
	op :: proc(h: ^Host, line: string) -> (reply: json.Object, applied: bool, value: json.Value) {
		req, ok := driver.parse_request(line)
		if !ok {
			return nil, false, nil
		}
		defer driver.request_destroy(&req)
		text: string
		text, applied = host_focus_set_op(h, h.frame, req)
		defer delete(text)
		if applied {
			_ = host_rebuild_frame(h)
			_ = host_sync_text_selection(h)
		}
		value, _ = json.parse_string(text)
		reply, _ = value.(json.Object)
		return
	}
	reply, applied, v := op(&h, `{"op":"focus-set","id":30}`)
	testing.expect(t, applied && reply["ok"].(json.Boolean) == true)
	testing.expect_value(t, reply["focused"].(json.Float), 11)
	testing.expect_value(t, fr_focused(&h), FR_ROW1)
	testing.expect(t, len(a.changes) == 2, "on_focus_change heard the move")
	json.destroy_value(v)

	reply, applied, v = op(&h, `{"op":"focus-set","id":30}`)
	testing.expect(t, !applied && reply["ok"].(json.Boolean) == true && reply["changed"].(json.Boolean) == false)
	json.destroy_value(v)

	for c in ([?]struct{line: string, reason: string}{
		{`{"op":"focus-set","id":77}`, "not_found"},
		{`{"op":"focus-set","id":9}`, "not_focusable"},
		{`{"op":"focus-set","id":6}`, "disabled"},
		{`{"op":"focus-set","id":60}`, "empty_scope"},
	}) {
		reply, applied, v = op(&h, c.line)
		testing.expect(t, !applied && reply["ok"].(json.Boolean) == false)
		testing.expect_value(t, reply["error"].(json.String), "Focus_Refused")
		testing.expect_value(t, reply["reason"].(json.String), c.reason)
		json.destroy_value(v)
	}
	testing.expect_value(t, fr_focused(&h), FR_ROW1)
	reply, applied, v = op(&h, `{"op":"focus-set"}`)
	testing.expect(t, !applied)
	testing.expect_value(t, reply["error"].(json.String), "Malformed_Request")
	json.destroy_value(v)

	// The modal blocks the driver too.
	a.dialog = true
	_ = host_rebuild_frame(&h)
	reply, applied, v = op(&h, `{"op":"focus-set","id":1}`)
	testing.expect_value(t, reply["reason"].(json.String), "modal")
	json.destroy_value(v)
}

// A builder runs before its frame exists, so request_focus from a builder
// must not check the previous frame: it focuses an element on the first
// build and one that first appears in this build, and the checks against the
// new frame still refuse a missing or disabled target.
@(private = "file") FB_FIRST :: dagda.Object_Id(101)
@(private = "file") FB_NEW :: dagda.Object_Id(102)
@(private = "file") FB_OFF :: dagda.Object_Id(103)
@(private = "file") FB_GHOST :: dagda.Object_Id(177)

@(private = "file")
FB_App :: struct {
	show_new: bool,
	want:     dagda.Object_Id,
	asked:    bool,
	accepted: bool,
	elements: [3]dagda.Canvas_Element,
}

@(private = "file")
fb_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^FB_App)(data)
	n := 0
	a.elements[n] = {info = {id = FB_FIRST, role = "first"}, kind = .Button, text = "First", bounds = {10, 10, 80, 30}}
	n += 1
	a.elements[n] = {info = {id = FB_OFF, role = "off"}, kind = .Button, text = "Off", bounds = {10, 50, 80, 30}, disabled = true}
	n += 1
	if a.show_new {
		a.elements[n] = {info = {id = FB_NEW, role = "new"}, kind = .Button, text = "New", bounds = {10, 90, 80, 30}}
		n += 1
	}
	if a.want != 0 {
		a.asked = true
		a.accepted = request_focus(a.want)
		a.want = 0
	}
	return {size = {200, 200}, elements = a.elements[:n]}
}

@(test)
test_request_focus_from_a_builder :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: FB_App
	h: Host
	h.viewport = {200, 200}
	h.app = App{
		user_data = &a,
		canvas    = fb_canvas,
		handle    = proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool { return false },
	}
	if !testing.expect(t, font_init(&h.font)) {
		return
	}
	callback_host = &h
	defer {
		callback_host = nil
		text_edit_destroy(&h.text_edit)
		delete(h.driver_menu_checks)
		delete(h.driver_menu_tree)
		delete(h.menu_walk_levels)
		delete(h.focus_scopes)
		delete(h.open_modals)
		delete(h.toolbar_memory)
		delete(h.tooltips)
		delete(h.rotations)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		font_destroy(&h.font)
		keymap_state_destroy(&h.keymap)
	}
	focused :: proc(h: ^Host) -> dagda.Object_Id {
		id, ok := host_focused_id(h)
		return ok ? id : dagda.Object_Id(999)
	}

	// The first build: the previous frame is empty.
	a.want = FB_FIRST
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, a.asked && a.accepted, "refused on the first build")
	testing.expect_value(t, focused(&h), FB_FIRST)

	// An element that first appears in this build.
	a.show_new = true
	a.want = FB_NEW
	a.asked = false
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, a.asked && a.accepted, "refused for an element new in this build")
	testing.expect_value(t, focused(&h), FB_NEW)

	// Accepted at the call, then refused by the new frame: focus stays.
	for id in ([?]dagda.Object_Id{FB_GHOST, FB_OFF}) {
		a.want = id
		testing.expect(t, host_rebuild_frame(&h))
		testing.expectf(t, a.accepted, "request_focus(%v) refused at the call", id)
		testing.expect_value(t, focused(&h), FB_NEW)
	}

	// Chrome that owns the keyboard (here KeyTips) is still refused at the call.
	h.keytips.active = true
	a.want = FB_FIRST
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !a.accepted, "accepted while KeyTips are showing")
	testing.expect_value(t, focused(&h), FB_NEW)
	h.keytips.active = false
}
