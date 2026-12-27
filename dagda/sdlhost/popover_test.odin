#+test
package sdlhost

import "core:encoding/json"
import "core:math"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Issue #346: app-defined popovers.

@(private = "file")
PO_FIELD :: dagda.Object_Id(1)
@(private = "file")
PO_BUTTON :: dagda.Object_Id(2) // opens the card
@(private = "file")
PO_OTHER :: dagda.Object_Id(3) // an ordinary button
@(private = "file")
PO_LIST :: dagda.Object_Id(50)
@(private = "file")
PO_CARD :: dagda.Object_Id(60)
@(private = "file")
PO_CARD_OK :: dagda.Object_Id(61)
@(private = "file")
PO_CARD_CANCEL :: dagda.Object_Id(62)
@(private = "file")
PO_ROW :: dagda.Object_Id(100) // 100..102

@(private = "file")
PO_Event :: struct {
	ev:     Popover_Event,
	origin: Action_Origin,
}

@(private = "file")
PO_App :: struct {
	text:      string,
	list:      bool, // list the caret popover
	card:      bool, // list the card popover
	keep:      bool, // keep listing after a dismissal
	disable_1: bool, // row 101 is a disabled button
	events:    [dynamic]PO_Event,
	activates: [dynamic]dagda.Object_Id,
	elements:  [8]dagda.Canvas_Element,
	editable:  [1]dagda.Object_Id,
	popovers:  [1]dagda.Popover,
	rows:      [3]dagda.Object_Id,
	card_ids:  [2]dagda.Object_Id,
	styles:    [3]dagda.Label_Style_Entry,
}

@(private = "file")
po_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^PO_App)(user_data)
	n := 0
	a.elements[n] = {info = {id = PO_FIELD, role = "msg.field"}, kind = .Label, text = a.text, bounds = {20, 20, 400, 44}}
	n += 1
	a.elements[n] = {info = {id = PO_BUTTON, role = "card.open"}, kind = .Button, text = "Card", bounds = {20, 300, 120, 32}}
	n += 1
	a.elements[n] = {info = {id = PO_OTHER, role = "other"}, kind = .Button, text = "Other", bounds = {400, 300, 120, 32}}
	n += 1
	a.popovers[0] = {}
	if a.list {
		for i in 0 ..< 3 {
			id := PO_ROW + dagda.Object_Id(i)
			a.rows[i] = id
			kind := dagda.Element_Kind.Label
			if i == 1 && a.disable_1 {
				kind = .Button
			}
			a.elements[n] = {info = {id = id, role = "row"}, kind = kind, text = "Row", bounds = {4, 4 + f32(i) * 28, 152, 28}, disabled = i == 1 && a.disable_1}
			n += 1
		}
		a.popovers[0] = {info = {id = PO_LIST, role = "list.popover"}, anchor = .Caret, anchor_id = PO_FIELD, size = {160, 92}, content = a.rows[:], items = a.rows[:]}
	} else if a.card {
		a.card_ids = {PO_CARD_OK, PO_CARD_CANCEL}
		a.elements[n] = {info = {id = PO_CARD_OK, role = "card.ok"}, kind = .Button, text = "OK", bounds = {8, 8, 80, 32}}
		a.elements[n + 1] = {info = {id = PO_CARD_CANCEL, role = "card.cancel"}, kind = .Button, text = "Cancel", bounds = {96, 8, 80, 32}}
		n += 2
		a.popovers[0] = {info = {id = PO_CARD, role = "card"}, anchor = .Element, anchor_id = PO_BUTTON, side = .Above, size = {184, 48}, content = a.card_ids[:]}
	}
	return {size = {640, 400}, elements = a.elements[:n]}
}

@(private = "file")
po_commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	a := (^PO_App)(user_data)
	delete(a.text)
	a.text = strings.clone(new_text)
	return true
}

@(private = "file")
po_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	a := (^PO_App)(user_data)
	append(&a.activates, id)
	return true
}

@(private = "file")
po_event :: proc(user_data: rawptr, ev: Popover_Event) -> bool {
	a := (^PO_App)(user_data)
	append(&a.events, PO_Event{ev, current_action_origin()})
	if ev.kind == .Accept || (ev.kind == .Dismiss && !a.keep) {
		a.list, a.card = false, false
	}
	return ev.kind != .Highlight
}

@(private = "file")
po_setup :: proc(t: ^testing.T, h: ^Host, a: ^PO_App) -> (ok: bool) {
	a.text = strings.clone("Hi @an")
	a.editable = {PO_FIELD}
	for i in 0 ..< 3 {
		a.styles[i] = {id = PO_ROW + dagda.Object_Id(i), style = {box = .None}}
	}
	h^ = Host{
		app = App{
			title                 = "Popover Test",
			width                 = 640,
			height                = 400,
			user_data             = a,
			canvas                = po_canvas,
			handle                = po_handle,
			text_edit             = {enabled = true, on_commit = po_commit},
			editable_text_targets = a.editable[:],
			label_styles          = a.styles[:],
			popovers              = a.popovers[:],
			on_popover            = po_event,
		},
		viewport = {width = 640, height = 400},
	}
	h.menu.highlighted = -1
	if !testing.expect(t, font_init(&h.font)) { return false }
	if !testing.expect(t, host_rebuild_frame(h)) { return false }
	return true
}

@(private = "file")
po_destroy :: proc(h: ^Host, a: ^PO_App) {
	text_edit_destroy(&h.text_edit)
	dagda.frame_destroy(&h.driver_frame)
	dagda.frame_destroy(&h.frame)
	font_destroy(&h.font)
	delete(h.focus_scopes)
	delete(h.open_modals)
	delete(h.toolbar_memory)
	delete(h.label_styles)
	delete(h.tooltips)
	delete(h.toggle_buttons)
	delete(h.styled_texts)
	delete(h.styled_text_spans)
	delete(h.styled_text_aligns)
	delete(a.events)
	delete(a.activates)
	delete(a.text)
}

// po_open_list gives the field text focus with the caret at the end and
// lists the caret popover.
@(private = "file")
po_open_list :: proc(t: ^testing.T, h: ^Host, a: ^PO_App) {
	_ = text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, PO_FIELD, h.app.editable_text_targets)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == PO_FIELD)
	dagda.set_caret(&h.text_edit.session, a.text, len(a.text), false)
	a.list = true
	testing.expect(t, host_rebuild_frame(h))
}

@(private = "file")
po_key :: proc(h: ^Host, key: sdl.Keycode, mod: sdl.Keymod = {}) {
	for type in ([?]sdl.EventType{.KEY_DOWN, .KEY_UP}) {
		ev: sdl.Event
		ev.type = type
		ev.key.key = key
		ev.key.mod = mod
		rebuild, has_edit, edit := host_dispatch_key_event(h, &ev)
		if rebuild {
			_ = host_rebuild_frame(h)
			if has_edit {
				text_edit_apply_committed(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, &edit, h.app.editable_text_targets, h.app.multiline_text_targets)
			}
		}
	}
}

@(private = "file")
po_mouse :: proc(h: ^Host, type: sdl.EventType, p: dagda.Point) {
	ev: sdl.Event
	ev.type = type
	if type == .MOUSE_MOTION {
		ev.motion.x, ev.motion.y = p.x, p.y
	} else {
		ev.button.button = sdl.BUTTON_LEFT
		ev.button.x, ev.button.y = p.x, p.y
	}
	_ = host_dispatch_mouse_event(h, &ev)
}

@(private = "file")
po_click :: proc(h: ^Host, p: dagda.Point) {
	po_mouse(h, .MOUSE_BUTTON_DOWN, p)
	po_mouse(h, .MOUSE_BUTTON_UP, p)
}

@(private = "file")
po_centre :: proc(h: ^Host, id: dagda.Object_Id) -> dagda.Point {
	el, _ := dagda.find(h.frame, id)
	return {el.bounds.x + el.bounds.width * 0.5, el.bounds.y + el.bounds.height * 0.5}
}

@(private = "file")
po_highlight :: proc(h: ^Host) -> (dagda.Object_Id, bool) {
	e := popover_entry(h)
	if e == nil {
		return 0, false
	}
	return e.highlighted, e.has_highlighted
}

// Without a listed popover the frame is exactly what the builder made.
@(test)
test_popover_none_leaves_frame_alone :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: PO_App
	h: Host
	ok := po_setup(t, &h, &a)
	defer po_destroy(&h, &a)
	if !ok { return }
	testing.expect_value(t, len(h.frame.elements), 3)
	testing.expect(t, !h.popover.has_tail && !popover_is_open(&h))
	testing.expect_value(t, len(h.frame.popovers), 0)
	testing.expect_value(t, len(a.events), 0)
}

// A caret popover opens below the caret band the IME gets, with its content
// moved into the panel after a panel element; typing goes on in the field
// while Up/Down move the highlight; Enter accepts; Escape dismisses.
@(test)
test_popover_caret_keyboard :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: PO_App
	h: Host
	ok := po_setup(t, &h, &a)
	defer po_destroy(&h, &a)
	if !ok { return }
	po_open_list(t, &h, &a)
	if !testing.expect(t, popover_is_open(&h)) { return }
	e, has := dagda.popover_of(h.frame, PO_LIST)
	testing.expect(t, has)
	field, _ := dagda.find(h.frame, PO_FIELD)
	vis, caret_x, band_y, band_h, _ := text_edit_caret_band(&h.text_edit, &h.font, h.frame, h.app.text_edit, field, h.app.editable_text_targets)
	_ = vis
	testing.expect_value(t, e.anchor_rect, dagda.Rect{caret_x, band_y, TEXT_EDIT_CARET_WIDTH, band_h})
	testing.expect_value(t, e.bounds, dagda.Rect{math.round(caret_x), math.round(band_y + band_h + POPOVER_GAP), 160, 92})
	testing.expect_value(t, e.side, dagda.Popover_Side.Below)
	// Panel, then rows, at the end of the frame; rows offset from the panel.
	n := len(h.frame.elements)
	testing.expect_value(t, n, 7)
	testing.expect_value(t, h.frame.elements[n - 4].info.id, PO_LIST)
	row0, _ := dagda.find(h.frame, PO_ROW)
	testing.expect_value(t, row0.bounds, dagda.Rect{e.bounds.x + 4, e.bounds.y + 4, 152, 28})
	testing.expect(t, .Activate in row0.actions)
	id, hl := po_highlight(&h)
	testing.expect(t, hl && id == PO_ROW)

	// Down moves the highlight; typing still reaches the field.
	po_key(&h, sdl.K_DOWN)
	id, _ = po_highlight(&h)
	testing.expect_value(t, id, PO_ROW + 1)
	if testing.expect_value(t, len(a.events), 1) {
		testing.expect_value(t, a.events[0].ev.kind, Popover_Event_Kind.Highlight)
		testing.expect_value(t, a.events[0].ev.item_id, PO_ROW + 1)
		testing.expect_value(t, a.events[0].origin, Action_Origin.Local)
	}
	ti: sdl.Event
	ti.type = .TEXT_INPUT
	ti.text.text = "n"
	testing.expect(t, host_dispatch_text_event(&h, &ti))
	testing.expect_value(t, a.text, "Hi @ann")
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == PO_FIELD)
	testing.expect(t, popover_is_open(&h))
	// The highlight follows its item through the rebuild; it stops at the
	// end (no wrap); Up goes back.
	id, _ = po_highlight(&h)
	testing.expect_value(t, id, PO_ROW + 1)
	po_key(&h, sdl.K_DOWN)
	po_key(&h, sdl.K_DOWN)
	id, _ = po_highlight(&h)
	testing.expect_value(t, id, PO_ROW + 2)
	po_key(&h, sdl.K_UP)
	// Enter accepts the highlighted item and the field keeps focus.
	po_key(&h, sdl.K_RETURN)
	last := a.events[len(a.events) - 1]
	testing.expect_value(t, last.ev.kind, Popover_Event_Kind.Accept)
	testing.expect_value(t, last.ev.item_id, PO_ROW + 1)
	testing.expect_value(t, last.ev.popover_id, PO_LIST)
	testing.expect(t, !popover_is_open(&h))
	testing.expect_value(t, len(h.frame.elements), 3)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == PO_FIELD)

	// Tab accepts too; Escape dismisses.
	a.list = true
	testing.expect(t, host_rebuild_frame(&h))
	po_key(&h, sdl.K_TAB)
	last = a.events[len(a.events) - 1]
	testing.expect_value(t, last.ev.kind, Popover_Event_Kind.Accept)
	testing.expect_value(t, last.ev.item_id, PO_ROW)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == PO_FIELD)
	a.list = true
	testing.expect(t, host_rebuild_frame(&h))
	po_key(&h, sdl.K_ESCAPE)
	last = a.events[len(a.events) - 1]
	testing.expect_value(t, last.ev.kind, Popover_Event_Kind.Dismiss)
	testing.expect_value(t, last.ev.reason, Popover_Dismiss_Reason.Escape)
	testing.expect(t, !popover_is_open(&h))
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == PO_FIELD)
	// Without a popover Up/Down are the field's again.
	before := len(a.events)
	po_key(&h, sdl.K_DOWN)
	testing.expect_value(t, len(a.events), before)
}

// Disabled items are skipped; hovering highlights; a press on an item
// accepts it; a press outside dismisses and reaches nothing under it.
@(test)
test_popover_pointer :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: PO_App
	h: Host
	ok := po_setup(t, &h, &a)
	defer po_destroy(&h, &a)
	if !ok { return }
	a.disable_1 = true
	po_open_list(t, &h, &a)
	po_key(&h, sdl.K_DOWN)
	id, _ := po_highlight(&h)
	testing.expect_value(t, id, PO_ROW + 2)
	po_mouse(&h, .MOUSE_MOTION, po_centre(&h, PO_ROW))
	id, _ = po_highlight(&h)
	testing.expect_value(t, id, PO_ROW)
	// The disabled row takes no press and no highlight.
	po_click(&h, po_centre(&h, PO_ROW + 1))
	testing.expect(t, popover_is_open(&h))
	testing.expect_value(t, len(a.activates), 0)
	po_click(&h, po_centre(&h, PO_ROW + 2))
	last := a.events[len(a.events) - 1]
	testing.expect_value(t, last.ev.kind, Popover_Event_Kind.Accept)
	testing.expect_value(t, last.ev.item_id, PO_ROW + 2)
	testing.expect_value(t, last.origin, Action_Origin.Local)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == PO_FIELD)

	a.list = true
	testing.expect(t, host_rebuild_frame(&h))
	po_click(&h, po_centre(&h, PO_OTHER))
	last = a.events[len(a.events) - 1]
	testing.expect_value(t, last.ev.kind, Popover_Event_Kind.Dismiss)
	testing.expect_value(t, last.ev.reason, Popover_Dismiss_Reason.Outside_Press)
	testing.expect_value(t, len(a.activates), 0)
	testing.expect(t, !popover_is_open(&h))
}

// An element popover takes keyboard focus into its content when it opens,
// traps Tab inside, and gives focus back to the opener when it closes.
@(test)
test_popover_element_focus_moves_in_and_back :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: PO_App
	h: Host
	ok := po_setup(t, &h, &a)
	defer po_destroy(&h, &a)
	if !ok { return }
	h.focus = {has_focus = true, focused_id = PO_BUTTON}
	a.card = true
	testing.expect(t, host_rebuild_frame(&h))
	e, has := dagda.popover_of(h.frame, PO_CARD)
	if !testing.expect(t, has) { return }
	// Above the button, left-aligned with it.
	testing.expect_value(t, e.bounds, dagda.Rect{20, 300 - POPOVER_GAP - 48, 184, 48})
	testing.expect(t, h.focus.has_focus && h.focus.focused_id == PO_CARD_OK)
	po_key(&h, sdl.K_TAB)
	testing.expect_value(t, h.focus.focused_id, PO_CARD_CANCEL)
	po_key(&h, sdl.K_TAB)
	testing.expect_value(t, h.focus.focused_id, PO_CARD_OK)
	// No items: Enter is the focused button's.
	po_key(&h, sdl.K_RETURN)
	testing.expect_value(t, len(a.activates), 1)
	a.card = true
	testing.expect(t, host_rebuild_frame(&h))
	po_key(&h, sdl.K_ESCAPE)
	last := a.events[len(a.events) - 1]
	testing.expect_value(t, last.ev.reason, Popover_Dismiss_Reason.Escape)
	testing.expect(t, !popover_is_open(&h))
	testing.expect(t, h.focus.has_focus && h.focus.focused_id == PO_BUTTON)
}

// The anchor leaving view and the window losing focus dismiss; an
// Anchor_Hidden dismissal is reported once while the entry stays listed,
// and the hidden content has no bounds and no actions.
@(test)
test_popover_anchor_hidden_and_deactivation :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: PO_App
	h: Host
	ok := po_setup(t, &h, &a)
	defer po_destroy(&h, &a)
	if !ok { return }
	a.keep = true
	a.list = true // the field has no text focus: no caret to anchor to
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !popover_is_open(&h))
	if testing.expect_value(t, len(a.events), 1) {
		testing.expect_value(t, a.events[0].ev.reason, Popover_Dismiss_Reason.Anchor_Hidden)
	}
	row, _ := dagda.find(h.frame, PO_ROW)
	testing.expect_value(t, row.bounds, dagda.Rect{})
	testing.expect_value(t, row.actions, dagda.Action_Set{})
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, len(a.events), 1)

	a.keep = false
	po_open_list(t, &h, &a)
	testing.expect(t, popover_is_open(&h))
	ev: sdl.Event
	ev.type = .WINDOW_FOCUS_LOST
	rebuild, _, _ := host_dispatch_key_event(&h, &ev)
	testing.expect(t, rebuild)
	last := a.events[len(a.events) - 1]
	testing.expect_value(t, last.ev.reason, Popover_Dismiss_Reason.Deactivated)
}

// Drivers: popover reads the state, popover-set moves the highlight,
// accepts and dismisses with origin .Driver; invoking an item accepts it;
// inspect reports the panel and its content.
@(test)
test_popover_driver :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: PO_App
	h: Host
	ok := po_setup(t, &h, &a)
	defer po_destroy(&h, &a)
	if !ok { return }
	run_op :: proc(h: ^Host, line: string) -> string {
		req, pok := driver.parse_request(line)
		defer driver.request_destroy(&req)
		if !pok {
			return strings.clone("parse failed")
		}
		reply, _ := popover_driver_op(h, h.frame, req)
		return reply
	}
	closed := run_op(&h, `{"op":"popover"}`)
	testing.expect_value(t, closed, `{"ok":true,"open":false}`)
	delete(closed)
	r := run_op(&h, `{"op":"popover-set","dismiss":true}`)
	testing.expect(t, strings.contains(r, "Popover_Closed"))
	delete(r)

	po_open_list(t, &h, &a)
	r = run_op(&h, `{"op":"popover-set","highlight":"next"}`)
	testing.expect(t, strings.contains(r, `"highlight":101`))
	delete(r)
	r = run_op(&h, `{"op":"popover-set","highlight":999}`)
	testing.expect(t, strings.contains(r, "No_Item"))
	delete(r)
	r = run_op(&h, `{"op":"popover"}`)
	v, jerr := json.parse_string(r)
	testing.expect(t, jerr == nil)
	obj := v.(json.Object)
	testing.expect_value(t, obj["anchor"].(json.String), "caret")
	testing.expect_value(t, len(obj["items"].(json.Array)), 3)
	json.destroy_value(v)
	delete(r)
	r = run_op(&h, `{"op":"popover-set","accept":true}`)
	testing.expect(t, strings.contains(r, `"open":false`))
	delete(r)
	last := a.events[len(a.events) - 1]
	testing.expect_value(t, last.ev.kind, Popover_Event_Kind.Accept)
	testing.expect_value(t, last.ev.item_id, PO_ROW + 1)
	testing.expect_value(t, last.origin, Action_Origin.Driver)

	// invoke on an item reaches on_popover, not App.handle.
	po_open_list(t, &h, &a)
	d := Action_Dispatch{handler = h.app.handle, user_data = h.app.user_data, origin = .Driver, host = &h}
	testing.expect_value(t, dagda.invoke(h.frame, PO_ROW + 2, .Activate, action_dispatch_trampoline, &d), dagda.Invoke_Result.Applied)
	last = a.events[len(a.events) - 1]
	testing.expect_value(t, last.ev.item_id, PO_ROW + 2)
	testing.expect_value(t, last.origin, Action_Origin.Driver)
	testing.expect_value(t, len(a.activates), 0)
	testing.expect(t, host_rebuild_frame(&h))

	// Inspect.
	po_open_list(t, &h, &a)
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	for el in h.frame.elements {
		driver.write_resolved_element(&b, h.frame, el)
	}
	s := strings.to_string(b)
	testing.expect(t, strings.contains(s, `"popover":{"anchor":"caret","anchor_id":1,"side":"below","highlighted":100}`))
	testing.expect(t, strings.contains(s, `"popover_content":{"popover":50,"item":true,"highlighted":true}`))
	r = run_op(&h, `{"op":"popover-set","dismiss":true}`)
	delete(r)
	last = a.events[len(a.events) - 1]
	testing.expect_value(t, last.ev.reason, Popover_Dismiss_Reason.Driver)
	testing.expect_value(t, last.origin, Action_Origin.Driver)
}

// Accessibility: the panel is a Menu, its items Menu_Items under it, and
// the highlighted item is reported as focus.
@(test)
test_popover_accessibility :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: PO_App
	h: Host
	ok := po_setup(t, &h, &a)
	defer po_destroy(&h, &a)
	if !ok { return }
	po_open_list(t, &h, &a)
	m: A11y_Model
	defer a11y_model_destroy(&m)
	_ = a11y_model_update(&h, &m)
	panel := a11y_model_find(&m, {PO_LIST, .Element})
	if !testing.expect(t, panel != nil) { return }
	testing.expect_value(t, panel.role, Accessibility_Role.Menu)
	row := a11y_model_find(&m, {PO_ROW, .Element})
	if !testing.expect(t, row != nil) { return }
	testing.expect_value(t, row.role, Accessibility_Role.Menu_Item)
	testing.expect(t, row.has_parent && row.parent == A11y_Key{PO_LIST, .Element})
	testing.expect(t, row.can_activate)
	testing.expect(t, m.has_focus && m.focus == A11y_Key{PO_ROW, .Element})
	po_key(&h, sdl.K_DOWN)
	_ = a11y_model_update(&h, &m)
	testing.expect(t, m.focus == A11y_Key{PO_ROW + 1, .Element})
}

@(private = "file")
po_px :: proc(surface: ^sdl.Surface, x, y: i32) -> sdl.Color {
	p := ([^]u8)(surface.pixels)[y * surface.pitch + x * 4:]
	return {p[0], p[1], p[2], p[3]}
}

// The panel paints at the same logical place on 1x and 2x surfaces: popup
// fill, border, and the highlight behind the highlighted row.
@(test)
test_popover_rendering_two_scales :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	for scale in ([?]i32{1, 2}) {
		surface := sdl.CreateSurface(640 * scale, 400 * scale, .RGBA32)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		r := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, r != nil) { return }
		defer sdl.DestroyRenderer(r)
		a: PO_App
		h: Host
		ok := po_setup(t, &h, &a)
		defer po_destroy(&h, &a)
		if !ok { return }
		h.renderer = r
		po_open_list(t, &h, &a)
		po_key(&h, sdl.K_DOWN)
		testing.expect(t, host_render(&h))
		e := popover_entry(&h)
		if !testing.expect(t, e != nil) { return }
		s := f32(scale)
		at :: proc(surface: ^sdl.Surface, x, y, s: f32) -> sdl.Color {
			return po_px(surface, i32(x * s), i32(y * s))
		}
		p := e.bounds
		testing.expect_value(t, at(surface, p.x, p.y + p.height * 0.5, s), MENU_POPUP_BORDER)
		testing.expect_value(t, at(surface, p.x + 2, p.y + 2, s), MENU_POPUP_BG)
		hi, _ := dagda.find(h.frame, PO_ROW + 1)
		testing.expect_value(t, at(surface, hi.bounds.x + hi.bounds.width - 3, hi.bounds.y + 3, s), MENU_ITEM_HIGHLIGHT_BG)
		plain, _ := dagda.find(h.frame, PO_ROW)
		testing.expect_value(t, at(surface, plain.bounds.x + plain.bounds.width - 3, plain.bounds.y + 3, s), MENU_POPUP_BG)
	}
}
