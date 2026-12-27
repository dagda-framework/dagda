#+test
package sdlhost

import "core:mem"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Issue #130: colour pickers on existing toolbar buttons.

@(private = "file")
CP_FIELD :: dagda.Object_Id(0) // editable document text
@(private = "file")
CP_FILL :: dagda.Object_Id(30) // .Full with alpha
@(private = "file")
CP_TEXT :: dagda.Object_Id(31) // .Palette, opaque
@(private = "file")
CP_PLAIN :: dagda.Object_Id(12) // ordinary button
@(private = "file")
CP_FILL_SW :: dagda.Object_Id(400) // 400..409
@(private = "file")
CP_TEXT_SW :: dagda.Object_Id(500) // 500..502

@(private = "file")
CP_Event :: struct {
	ev:     Color_Event,
	origin: Action_Origin,
}

@(private = "file")
CP_App :: struct {
	body:          string,
	fill:          Maybe(dagda.Color),
	text_color:    Maybe(dagda.Color),
	fill_disabled: bool,
	collide:       bool, // give one text swatch the ID of CP_PLAIN
	zero_swatch:   bool, // the first text swatch has ID 0 (the field moves to 40)
	reverse_text:  bool, // list the text swatches in reverse order
	refuse:        bool,
	keep_focus:    bool,
	events:        [dynamic]CP_Event,
	activates:     int,
	elements:      [4]dagda.Canvas_Element,
	editable:      [1]dagda.Object_Id,
	fill_sw:       [10]dagda.Color_Swatch,
	text_sw:       [3]dagda.Color_Swatch,
	pickers:       [3]dagda.Color_Picker,
}

@(private = "file")
FILL_COLORS := [10]dagda.Color{
	{255, 255, 255, 255}, {0, 0, 0, 255}, {68, 114, 196, 255}, {237, 125, 49, 255}, {165, 165, 165, 255},
	{192, 0, 0, 255}, {255, 192, 0, 255}, {0, 176, 80, 255}, {0, 112, 192, 255}, {112, 48, 160, 255},
}

@(private = "file")
cp_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^CP_App)(user_data)
	for i in 0 ..< 10 {
		a.fill_sw[i] = {info = {id = CP_FILL_SW + dagda.Object_Id(i), role = "fill.swatch"}, color = FILL_COLORS[i], name = "Swatch"}
	}
	a.text_sw = {
		{info = {id = a.zero_swatch ? 0 : CP_TEXT_SW, role = "text.swatch"}, color = {0, 0, 0, 255}, name = "Black"},
		{info = {id = a.collide ? CP_PLAIN : CP_TEXT_SW + 1, role = "text.swatch"}, color = {192, 0, 0, 255}, name = "Dark red"},
		{info = {id = CP_TEXT_SW + 2, role = "text.swatch"}, color = {0, 112, 192, 255}, name = "Blue"},
	}
	if a.reverse_text {
		a.text_sw[0], a.text_sw[2] = a.text_sw[2], a.text_sw[0]
	}
	field := a.zero_swatch ? dagda.Object_Id(40) : CP_FIELD
	a.editable = {field}
	a.pickers = {
		{}, // unbound slot: must never shadow CP_FIELD (ID 0)
		{id = CP_FILL, kind = .Full, swatches = a.fill_sw[:], value = a.fill, alpha = true, disabled = a.fill_disabled},
		{id = CP_TEXT, kind = .Palette, swatches = a.text_sw[:], value = a.text_color},
	}
	a.elements = {
		{info = {id = field, role = "doc.body"}, kind = .Label, text = a.body, bounds = {x = 20, y = 380, width = 400, height = 40}},
		{info = {id = CP_FILL, role = "fmt.fill"}, kind = .Button, text = "Fill", bounds = {x = 20, y = 20, width = 120, height = 32}},
		{info = {id = CP_TEXT, role = "fmt.text_color"}, kind = .Button, text = "Text", bounds = {x = 200, y = 20, width = 120, height = 32}},
		{info = {id = CP_PLAIN, role = "btn.plain"}, kind = .Button, text = "OK", bounds = {x = 500, y = 20, width = 80, height = 32}},
	}
	return {size = {width = 640, height = 472}, elements = a.elements[:]}
}

@(private = "file")
cp_on_color :: proc(user_data: rawptr, ev: Color_Event) -> Color_Result {
	a := (^CP_App)(user_data)
	append(&a.events, CP_Event{ev, current_action_origin()})
	if ev.kind != .Commit {
		return .Accepted
	}
	if a.refuse {
		return .Refused
	}
	if ev.picker_id == CP_FILL {
		a.fill = ev.color
	} else {
		a.text_color = ev.color
	}
	return .Accepted
}

@(private = "file")
cp_commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	a := (^CP_App)(user_data)
	delete(a.body)
	a.body = strings.clone(new_text)
	return true
}

@(private = "file")
cp_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	(^CP_App)(user_data).activates += 1
	return true
}

@(private = "file")
cp_keep :: proc(user_data: rawptr, hit: Hover_Event) -> bool {
	return (^CP_App)(user_data).keep_focus
}

@(private = "file")
cp_host :: proc(h: ^Host, a: ^CP_App) {
	a.body = strings.clone("Sales grew")
	a.fill = FILL_COLORS[2]
	a.text_color = nil
	a.editable = {CP_FIELD}
	h^ = Host{
		app = App{
			title                    = "Colour Picker Test",
			width                    = 640,
			height                   = 472,
			user_data                = a,
			canvas                   = cp_canvas,
			handle                   = cp_handle,
			text_edit                = {enabled = true, on_commit = cp_commit},
			editable_text_targets    = a.editable[:],
			color_pickers            = a.pickers[:],
			on_color                 = cp_on_color,
			keep_text_focus_on_press = cp_keep,
		},
		viewport = {width = 640, height = 472},
	}
	h.menu.highlighted = -1
}

@(private = "file")
cp_setup :: proc(t: ^testing.T, h: ^Host, a: ^CP_App) -> bool {
	cp_host(h, a)
	if !testing.expect(t, font_init(&h.font)) {
		return false
	}
	return testing.expect(t, host_rebuild_frame(h))
}

@(private = "file")
cp_destroy :: proc(h: ^Host, a: ^CP_App) {
	text_edit_destroy(&h.text_edit)
	dagda.frame_destroy(&h.driver_frame)
	dagda.frame_destroy(&h.frame)
	font_destroy(&h.font)
	delete(h.tooltips)
	delete(h.toggle_buttons)
	delete(h.label_styles)
	delete(h.styled_texts)
	delete(h.styled_text_spans)
	delete(h.styled_text_aligns)
	delete(h.dropdown_entries)
	delete(h.dropdown_options)
	delete(h.color_entries)
	delete(h.color_swatches)
	delete(h.driver_menu_checks)
	delete(h.driver_menu_tree)
	delete(h.menu_walk_levels)
	menu_submenu_index_destroy(&h.submenu_index)
	delete(a.events)
	delete(a.body)
}

@(private = "file")
cp_key :: proc(h: ^Host, key: sdl.Keycode, mod: sdl.Keymod = {}) {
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
cp_type :: proc(h: ^Host, s: string) {
	ev: sdl.Event
	ev.type = .TEXT_INPUT
	ev.text.text = strings.clone_to_cstring(s, context.temp_allocator)
	_ = host_dispatch_text_event(h, &ev)
}

@(private = "file")
cp_mouse :: proc(h: ^Host, type: sdl.EventType, p: dagda.Point) {
	ev: sdl.Event
	ev.type = type
	if type == .MOUSE_MOTION {
		ev.motion.x, ev.motion.y = p.x, p.y
	} else {
		ev.button.button = sdl.BUTTON_LEFT
		ev.button.x, ev.button.y = p.x, p.y
	}
	if host_dispatch_mouse_event(h, &ev) {
		_ = host_rebuild_frame(h)
	}
}

@(private = "file")
cp_click :: proc(h: ^Host, p: dagda.Point) {
	cp_mouse(h, .MOUSE_BUTTON_DOWN, p)
	cp_mouse(h, .MOUSE_BUTTON_UP, p)
}

@(private = "file")
cp_centre :: proc(h: ^Host, id: dagda.Object_Id) -> dagda.Point {
	el, _ := dagda.find(h.frame, id)
	return {el.bounds.x + el.bounds.width * 0.5, el.bounds.y + el.bounds.height * 0.5}
}

@(private = "file")
cp_item_centre :: proc(h: ^Host, i: int) -> dagda.Point {
	e, _ := color_picker_find(h, h.popup.owner_id)
	r := color_item_rect(h, e, color_popup_rect(h), i)
	return {r.x + r.width * 0.5, r.y + r.height * 0.5}
}

@(private = "file")
cp_expanded :: proc(h: ^Host, id: dagda.Object_Id) -> bool {
	e, ok := dagda.color_picker_of(h.frame, id)
	return ok && e.expanded
}

@(private = "file")
cp_focus :: proc(h: ^Host, id: dagda.Object_Id) {
	h.focus = {has_focus = true, focused_id = id}
}

// Resolution, adapters and inspect: the unbound slot never shadows ID 0, a
// swatch whose ID collides with an element is dropped, and the driver sees
// the control's state and each swatch with its colour.
@(test)
test_color_picker_resolution_and_inspect :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: CP_App
	a.collide = true
	h: Host
	ok := cp_setup(t, &h, &a)
	defer cp_destroy(&h, &a)
	if !ok { return }

	_, field_bound := dagda.color_picker_of(h.frame, CP_FIELD)
	testing.expect(t, !field_bound)
	fill, has_fill := dagda.color_picker_of(h.frame, CP_FILL)
	testing.expect(t, has_fill && fill.kind == .Full && fill.alpha && len(fill.swatches) == 10)
	text, has_text := dagda.color_picker_of(h.frame, CP_TEXT)
	testing.expect(t, has_text && len(text.swatches) == 2) // the colliding swatch is dropped
	_, sw, selected, has_sw := dagda.color_swatch_of(h.frame, CP_FILL_SW + 2)
	testing.expect(t, has_sw && selected && sw.color == FILL_COLORS[2])

	frame := host_driver_frame(&h)^
	all, _ := driver.dispatch(frame, nil, nil, `{"op":"inspect"}`)
	defer delete(all)
	testing.expect(t, strings.contains(all, `"color_picker":{"kind":"full","expanded":false,"enabled":true,"alpha":true,"value":"#4472C4FF"}`))
	testing.expect(t, strings.contains(all, `"color_picker":{"kind":"palette","expanded":false,"enabled":true,"alpha":false,"value":null}`))
	testing.expect(t, strings.contains(all, `"swatch":{"picker":30,"color":"#4472C4FF","selected":true},"actions":["activate"]`))
	testing.expect(t, strings.contains(all, `"text":"Dark red"`) == false)
	// Swatches are listed while closed, with zero bounds.
	el, found := dagda.find(frame, CP_TEXT_SW + 2)
	testing.expect(t, found && el.window_overlay && el.bounds == {} && el.text == "Blue")

	// Open: bounds and the expanded view are reported.
	cp_focus(&h, CP_FILL)
	cp_key(&h, sdl.K_SPACE)
	testing.expect(t, cp_expanded(&h, CP_FILL))
	frame = host_driver_frame(&h)^
	el, found = dagda.find(frame, CP_FILL_SW)
	testing.expect(t, found && el.bounds.width > 0)
	open_json, _ := driver.dispatch(frame, nil, nil, `{"op":"inspect","role":"fmt.fill"}`)
	defer delete(open_json)
	testing.expect(t, strings.contains(open_json, `"expanded":true,"enabled":true,"alpha":true,"value":"#4472C4FF","view":"palette","draft":"#4472C4FF"`))
	cp_key(&h, sdl.K_ESCAPE)
}

// Keyboard: Space opens on the current value without a preview, arrows
// preview, Enter commits the swatch and closes, focus stays on the control.
// Escape cancels and restores: the app gets .Cancel and keeps its value.
@(test)
test_color_picker_keyboard_swatch_and_cancel :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: CP_App
	h: Host
	ok := cp_setup(t, &h, &a)
	defer cp_destroy(&h, &a)
	if !ok { return }
	cp_focus(&h, CP_FILL)
	cp_key(&h, sdl.K_SPACE)
	testing.expect(t, cp_expanded(&h, CP_FILL))
	testing.expect_value(t, h.popup.highlighted, 2)
	testing.expect_value(t, len(a.events), 0)

	cp_key(&h, sdl.K_RIGHT)
	cp_key(&h, sdl.K_DOWN) // 3 -> 11 is past the end: More colours
	testing.expect_value(t, h.popup.highlighted, 10)
	cp_key(&h, sdl.K_UP)
	testing.expect_value(t, h.popup.highlighted, 9)
	if testing.expect_value(t, len(a.events), 3) {
		testing.expect_value(t, a.events[0].ev.kind, Color_Event_Kind.Preview)
		testing.expect(t, a.events[0].ev.color == FILL_COLORS[3])
		testing.expect(t, a.events[1].ev.color == nil) // More colours shows the committed value
		testing.expect(t, a.events[2].ev.color == FILL_COLORS[9])
	}
	cp_key(&h, sdl.K_RETURN)
	testing.expect(t, !cp_expanded(&h, CP_FILL))
	if testing.expect_value(t, len(a.events), 4) {
		c := a.events[3]
		testing.expect_value(t, c.ev.kind, Color_Event_Kind.Commit)
		testing.expect_value(t, c.origin, Action_Origin.Local)
		testing.expect(t, c.ev.swatch_id == CP_FILL_SW + 9)
	}
	testing.expect(t, a.fill == FILL_COLORS[9])
	testing.expect(t, h.focus.has_focus && h.focus.focused_id == CP_FILL)
	testing.expect_value(t, a.activates, 0)

	// Cancel: preview something, then Escape.
	clear(&a.events)
	cp_key(&h, sdl.K_DOWN, sdl.KMOD_LALT)
	testing.expect(t, cp_expanded(&h, CP_FILL))
	cp_key(&h, sdl.K_HOME)
	cp_key(&h, sdl.K_ESCAPE)
	testing.expect(t, !cp_expanded(&h, CP_FILL))
	if testing.expect_value(t, len(a.events), 2) {
		testing.expect(t, a.events[0].ev.kind == .Preview && a.events[0].ev.color == FILL_COLORS[0])
		testing.expect(t, a.events[1].ev.kind == .Cancel && a.events[1].ev.color == nil)
	}
	testing.expect(t, a.fill == FILL_COLORS[9])
	testing.expect(t, h.focus.has_focus && h.focus.focused_id == CP_FILL)
	// Enter reopens (focus returned to the control).
	cp_key(&h, sdl.K_RETURN)
	testing.expect(t, cp_expanded(&h, CP_FILL))
	cp_key(&h, sdl.K_TAB) // Tab cancels too
	testing.expect(t, !cp_expanded(&h, CP_FILL))
	testing.expect_value(t, a.events[len(a.events) - 1].ev.kind, Color_Event_Kind.Cancel)

	// A refused commit keeps the picker open.
	a.refuse = true
	cp_key(&h, sdl.K_F4)
	cp_key(&h, sdl.K_RETURN)
	testing.expect(t, cp_expanded(&h, CP_FILL))
	cp_key(&h, sdl.K_ESCAPE)
}

// More colours: hex entry with alpha, channel keys, typed digits, invalid
// hex, OK/Cancel, and the opaque .Palette picker offering no More colours.
@(test)
test_color_picker_custom_hex_and_channels :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: CP_App
	h: Host
	ok := cp_setup(t, &h, &a)
	defer cp_destroy(&h, &a)
	if !ok { return }
	cp_focus(&h, CP_FILL)
	cp_key(&h, sdl.K_RETURN)
	cp_key(&h, sdl.K_END)
	cp_key(&h, sdl.K_DOWN)
	testing.expect_value(t, h.popup.highlighted, 10)
	cp_key(&h, sdl.K_RETURN)
	e, _ := dagda.color_picker_of(h.frame, CP_FILL)
	testing.expect(t, e.view == .Custom && e.field == .Hex)
	// More colours starts from the colour the person was on (the current value).
	testing.expect(t, e.draft == FILL_COLORS[2])

	// Typed hex replaces the field; it previews once it forms a colour.
	for _ in 0 ..< 8 { cp_key(&h, sdl.K_BACKSPACE) }
	clear(&a.events)
	cp_type(&h, "3366cc")
	testing.expect_value(t, len(a.events), 1)
	cp_type(&h, "80zz") // non-hex dropped
	if testing.expect_value(t, len(a.events), 2) {
		testing.expect(t, a.events[1].ev.color == dagda.Color{0x33, 0x66, 0xCC, 0x80})
	}
	testing.expect_value(t, a.body, "Sales grew") // nothing reached the document

	// Channels: Tab to R, adjust, typed digits.
	cp_key(&h, sdl.K_TAB)
	e, _ = dagda.color_picker_of(h.frame, CP_FILL)
	testing.expect_value(t, e.field, dagda.Color_Picker_Field.R)
	cp_key(&h, sdl.K_RIGHT)
	cp_key(&h, sdl.K_RIGHT, sdl.KMOD_LSHIFT)
	e, _ = dagda.color_picker_of(h.frame, CP_FILL)
	testing.expect_value(t, e.draft.r, 0x33 + 17)
	cp_key(&h, sdl.K_TAB)
	cp_type(&h, "2")
	cp_type(&h, "55")
	e, _ = dagda.color_picker_of(h.frame, CP_FILL)
	testing.expect_value(t, e.draft.g, 255)
	cp_key(&h, sdl.K_TAB, sdl.KMOD_LSHIFT)
	cp_key(&h, sdl.K_TAB, sdl.KMOD_LSHIFT)
	cp_key(&h, sdl.K_RETURN) // Enter on Hex commits the hex text as typed
	if testing.expect(t, !cp_expanded(&h, CP_FILL)) {
		last := a.events[len(a.events) - 1]
		testing.expect(t, last.ev.kind == .Commit && last.ev.swatch_id == nil)
		testing.expect(t, last.ev.color == dagda.Color{0x44, 0xFF, 0xCC, 0x80})
	}

	// An incomplete hex does not commit; Cancel button cancels.
	cp_key(&h, sdl.K_RETURN)
	cp_key(&h, sdl.K_END)
	cp_key(&h, sdl.K_DOWN)
	cp_key(&h, sdl.K_RETURN)
	for _ in 0 ..< 8 { cp_key(&h, sdl.K_BACKSPACE) }
	cp_type(&h, "12345")
	cp_key(&h, sdl.K_RETURN)
	testing.expect(t, cp_expanded(&h, CP_FILL))
	for _ in 0 ..< 6 { cp_key(&h, sdl.K_DOWN) } // Hex -> ... -> Cancel
	e, _ = dagda.color_picker_of(h.frame, CP_FILL)
	testing.expect_value(t, e.field, dagda.Color_Picker_Field.Cancel)
	cp_key(&h, sdl.K_SPACE)
	testing.expect(t, !cp_expanded(&h, CP_FILL))
	testing.expect_value(t, a.events[len(a.events) - 1].ev.kind, Color_Event_Kind.Cancel)
	testing.expect(t, a.fill == dagda.Color{0x44, 0xFF, 0xCC, 0x80})

	// The opaque .Palette picker: no More colours, Down stops at the last row.
	cp_focus(&h, CP_TEXT)
	cp_key(&h, sdl.K_SPACE)
	testing.expect(t, cp_expanded(&h, CP_TEXT))
	testing.expect_value(t, h.popup.highlighted, 0) // no value: the first swatch
	cp_key(&h, sdl.K_DOWN)
	cp_key(&h, sdl.K_END)
	cp_key(&h, sdl.K_DOWN)
	testing.expect_value(t, h.popup.highlighted, 2)
	cp_key(&h, sdl.K_RETURN)
	testing.expect(t, a.text_color == dagda.Color{0, 112, 192, 255})
}

// Pointer: a press opens and focuses the control (keyboard returns there),
// a swatch press commits, an outside press cancels without reaching what is
// under it, and keep_text_focus_on_press keeps a focused document field.
@(test)
test_color_picker_pointer_and_focus :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: CP_App
	h: Host
	ok := cp_setup(t, &h, &a)
	defer cp_destroy(&h, &a)
	if !ok { return }
	cp_focus(&h, CP_PLAIN)
	cp_click(&h, cp_centre(&h, CP_FILL))
	testing.expect(t, cp_expanded(&h, CP_FILL))
	testing.expect(t, h.focus.has_focus && h.focus.focused_id == CP_FILL)
	testing.expect_value(t, len(a.events), 0)
	// Hover previews; a press on a swatch commits it.
	cp_mouse(&h, .MOUSE_MOTION, cp_item_centre(&h, 7))
	testing.expect(t, len(a.events) == 1 && a.events[0].ev.color == FILL_COLORS[7])
	cp_click(&h, cp_item_centre(&h, 7))
	testing.expect(t, !cp_expanded(&h, CP_FILL))
	testing.expect(t, a.fill == FILL_COLORS[7])
	// Escape then Enter operates the picker, not the earlier button.
	cp_key(&h, sdl.K_ESCAPE)
	cp_key(&h, sdl.K_RETURN)
	testing.expect(t, cp_expanded(&h, CP_FILL))
	testing.expect_value(t, a.activates, 0)

	// Outside press: cancels and is not delivered to the OK button.
	cp_click(&h, cp_centre(&h, CP_PLAIN))
	testing.expect(t, !cp_expanded(&h, CP_FILL))
	testing.expect_value(t, a.activates, 0)
	testing.expect_value(t, a.events[len(a.events) - 1].ev.kind, Color_Event_Kind.Cancel)

	// More colours by pointer, then a channel track press sets the value.
	cp_click(&h, cp_centre(&h, CP_FILL))
	cp_click(&h, cp_item_centre(&h, 10))
	e, _ := dagda.color_picker_of(h.frame, CP_FILL)
	testing.expect_value(t, e.view, dagda.Color_Picker_View.Custom)
	popup := color_popup_rect(&h)
	entry, _ := color_picker_find(&h, CP_FILL)
	row := color_field_row(entry, popup, .R)
	box := color_field_box(row)
	cp_click(&h, {box.x, box.y + box.height * 0.5})
	e, _ = dagda.color_picker_of(h.frame, CP_FILL)
	testing.expect_value(t, e.draft.r, 0)
	testing.expect_value(t, e.field, dagda.Color_Picker_Field.R)
	ok_row := color_field_row(entry, popup, .OK)
	cp_click(&h, {ok_row.x + 4, ok_row.y + 4})
	testing.expect(t, !cp_expanded(&h, CP_FILL))
	testing.expect(t, a.fill != nil && a.fill.?.r == 0)

	// keep_text_focus_on_press: the document field keeps focus and caret, and
	// typed hex while open goes to the picker, never the field.
	a.keep_focus = true
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, CP_FIELD, h.app.editable_text_targets))
	h.focus = {}
	cp_click(&h, cp_centre(&h, CP_FILL))
	testing.expect(t, cp_expanded(&h, CP_FILL))
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == CP_FIELD)
	cp_type(&h, "ff")
	testing.expect_value(t, a.body, "Sales grew")
	cp_key(&h, sdl.K_ESCAPE)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == CP_FIELD)
	testing.expect(t, !h.focus.has_focus)
}

// Driver path and enabledness: invoking a swatch commits with origin .Driver
// and leaves the person's popup alone; a disabled picker neither opens nor
// accepts a driver choice, and its control loses .Activate.
@(test)
test_color_picker_driver_and_disabled :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: CP_App
	h: Host
	ok := cp_setup(t, &h, &a)
	defer cp_destroy(&h, &a)
	if !ok { return }
	prev_host := dispatch_host
	dispatch_host = &h
	defer dispatch_host = prev_host
	invoke :: proc(h: ^Host, id: dagda.Object_Id) -> string {
		req := strings.concatenate({`{"op":"invoke","id":`, id == CP_TEXT_SW + 2 ? "502" : "405", `,"action":"activate"}`}, context.temp_allocator)
		resp, _ := driver.dispatch(host_driver_frame(h)^, action_dispatch_trampoline, &Action_Dispatch{handler = h.app.handle, user_data = h.app.user_data, origin = .Driver}, req)
		return resp
	}
	cp_focus(&h, CP_TEXT)
	cp_key(&h, sdl.K_SPACE)
	resp := invoke(&h, CP_TEXT_SW + 2)
	defer delete(resp)
	testing.expect(t, strings.contains(resp, `"ok":true`))
	if testing.expect_value(t, len(a.events), 1) {
		testing.expect_value(t, a.events[0].origin, Action_Origin.Driver)
		testing.expect(t, a.events[0].ev.kind == .Commit && a.events[0].ev.swatch_id == CP_TEXT_SW + 2)
	}
	testing.expect(t, cp_expanded(&h, CP_TEXT)) // the person's popup is untouched
	cp_key(&h, sdl.K_ESCAPE)
	_ = host_rebuild_frame(&h)
	_, sw, selected, _ := dagda.color_swatch_of(h.frame, CP_TEXT_SW + 2)
	testing.expect(t, selected && sw.name == "Blue")

	a.fill_disabled = true
	_ = host_rebuild_frame(&h)
	el, _ := dagda.find(h.frame, CP_FILL)
	testing.expect(t, .Activate not_in el.actions)
	cp_click(&h, cp_centre(&h, CP_FILL))
	testing.expect(t, !cp_expanded(&h, CP_FILL))
	cp_focus(&h, CP_FILL)
	cp_key(&h, sdl.K_SPACE)
	testing.expect(t, !cp_expanded(&h, CP_FILL))
	n := len(a.events)
	resp2 := invoke(&h, CP_FILL_SW + 5)
	defer delete(resp2)
	testing.expect(t, !strings.contains(resp2, `"ok":true`))
	testing.expect_value(t, len(a.events), n)
	all, _ := driver.dispatch(host_driver_frame(&h)^, nil, nil, `{"op":"inspect","role":"fmt.fill"}`)
	defer delete(all)
	testing.expect(t, strings.contains(all, `"enabled":false`))

	// Review (#130): disabling while a preview is showing closes the picker
	// and reports exactly one .Cancel after the rebuild, so the app drops the
	// preview; the committed colour is untouched.
	a.fill_disabled = false
	_ = host_rebuild_frame(&h)
	cp_key(&h, sdl.K_SPACE)
	testing.expect(t, cp_expanded(&h, CP_FILL))
	cp_key(&h, sdl.K_RIGHT)
	n = len(a.events)
	testing.expect(t, a.events[n - 1].ev.kind == .Preview)
	committed := a.fill
	a.fill_disabled = true
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !cp_expanded(&h, CP_FILL))
	if testing.expect_value(t, len(a.events), n + 1) {
		testing.expect(t, a.events[n].ev.kind == .Cancel && a.events[n].ev.picker_id == CP_FILL)
	}
	testing.expect(t, a.fill == committed)
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, len(a.events), n + 1) // once only

	// Removing the picker's table entry while open does the same.
	a.fill_disabled = false
	_ = host_rebuild_frame(&h)
	cp_focus(&h, CP_FILL)
	cp_key(&h, sdl.K_SPACE)
	testing.expect(t, cp_expanded(&h, CP_FILL))
	cp_key(&h, sdl.K_LEFT)
	n = len(a.events)
	saved := h.app.color_pickers
	h.app.color_pickers = saved[2:]
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !control_popup_is_open(&h))
	testing.expect(t, len(a.events) == n + 1 && a.events[n].ev.kind == .Cancel)
	h.app.color_pickers = saved
}

// A failed allocation fails the rebuild safely: no picker is resolved and
// nothing open survives.
@(test)
test_color_picker_allocation_failure :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: CP_App
	h: Host
	ok := cp_setup(t, &h, &a)
	defer cp_destroy(&h, &a)
	if !ok { return }
	cp_focus(&h, CP_FILL)
	cp_key(&h, sdl.K_SPACE)
	testing.expect(t, cp_expanded(&h, CP_FILL))
	delete(h.color_entries)
	delete(h.color_swatches)
	h.color_entries = make([dynamic]dagda.Color_Picker_Entry, mem.nil_allocator())
	h.color_swatches = make([dynamic]dagda.Color_Swatch, mem.nil_allocator())
	testing.expect(t, !host_resolve_color_pickers(&h))
	testing.expect_value(t, len(h.frame.color_pickers), 0)
	testing.expect(t, !control_popup_is_open(&h))
	h.color_entries = {}
	h.color_swatches = {}
	testing.expect_value(t, len(a.events), 0)
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, len(h.frame.color_pickers), 2)
	// The open ended by the failure is cancelled once, on the next rebuild.
	testing.expect(t, len(a.events) == 1 && a.events[0].ev.kind == .Cancel)
}

// Review (#130): a swatch whose ID is 0 keeps the highlight across ordinary
// rebuilds and a reorder, is not mistaken for More colours, and commits with
// swatch_id 0. More colours keeps its highlight across a rebuild too.
@(test)
test_color_picker_swatch_id_zero :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: CP_App
	a.zero_swatch = true
	h: Host
	ok := cp_setup(t, &h, &a)
	defer cp_destroy(&h, &a)
	if !ok { return }
	text, _ := dagda.color_picker_of(h.frame, CP_TEXT)
	testing.expect_value(t, len(text.swatches), 3)
	_, sw, _, found := dagda.color_swatch_of(h.frame, 0)
	testing.expect(t, found && sw.name == "Black")

	cp_focus(&h, CP_TEXT)
	cp_key(&h, sdl.K_SPACE)
	testing.expect_value(t, h.popup.highlighted, 0)
	testing.expect(t, h.color_popup.highlight == .Swatch && h.popup.highlighted_id == 0)
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, h.popup.has_highlighted && h.popup.highlighted == 0 && h.color_popup.highlight == .Swatch)
	a.reverse_text = true
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, h.popup.highlighted, 2) // followed ID 0 to its new place
	testing.expect(t, h.color_popup.highlight == .Swatch && h.popup.highlighted_id == 0)
	testing.expect_value(t, len(a.events), 0)
	cp_key(&h, sdl.K_RETURN)
	if testing.expect_value(t, len(a.events), 1) {
		testing.expect(t, a.events[0].ev.kind == .Commit && a.events[0].ev.swatch_id == dagda.Object_Id(0))
		testing.expect(t, a.events[0].ev.color == dagda.Color{0, 0, 0, 255})
	}

	// More colours keeps its highlight across a rebuild.
	cp_focus(&h, CP_FILL)
	cp_key(&h, sdl.K_SPACE)
	cp_key(&h, sdl.K_END)
	cp_key(&h, sdl.K_DOWN)
	testing.expect(t, h.color_popup.highlight == .More)
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, h.color_popup.highlight == .More && h.popup.highlighted == 10)
	cp_key(&h, sdl.K_ESCAPE)
}

@(private = "file")
cp_px :: proc(surface: ^sdl.Surface, x, y: f32, s: f32) -> sdl.Color {
	p := ([^]u8)(surface.pixels)[i32(y * s) * surface.pitch + i32(x * s) * 4:]
	return {p[0], p[1], p[2], p[3]}
}

// The palette and the More colours view paint at the same logical place on
// 1x and 2x surfaces: swatch colours, the popup border, the value bar.
@(test)
test_color_picker_rendering_two_scales :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	for scale in ([?]i32{1, 2}) {
		surface := sdl.CreateSurface(640 * scale, 472 * scale, .RGBA32)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		r := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, r != nil) { return }
		defer sdl.DestroyRenderer(r)
		a: CP_App
		h: Host
		ok := cp_setup(t, &h, &a)
		defer cp_destroy(&h, &a)
		if !ok { return }
		h.renderer = r
		s := f32(scale)
		cp_focus(&h, CP_FILL)
		cp_key(&h, sdl.K_SPACE)
		testing.expect(t, host_render(&h))
		popup := color_popup_rect(&h)
		testing.expect_value(t, cp_px(surface, popup.x, popup.y + popup.height * 0.5, s), MENU_POPUP_BORDER)
		for i in ([?]int{0, 5, 9}) {
			c := cp_item_centre(&h, i)
			want := FILL_COLORS[i]
			testing.expect_value(t, cp_px(surface, c.x, c.y, s), sdl.Color{want.r, want.g, want.b, 255})
		}
		// The control's value bar shows the current fill.
		el, _ := dagda.find(h.frame, CP_FILL)
		testing.expect_value(t, cp_px(surface, el.bounds.x + 20, el.bounds.y + el.bounds.height - 7, s), sdl.Color{68, 114, 196, 255})

		// More colours: the draft half of the preview strip.
		cp_key(&h, sdl.K_END)
		cp_key(&h, sdl.K_DOWN)
		cp_key(&h, sdl.K_RETURN)
		for _ in 0 ..< 8 { cp_key(&h, sdl.K_BACKSPACE) }
		cp_type(&h, "00ff00")
		testing.expect(t, host_render(&h))
		popup = color_popup_rect(&h)
		testing.expect_value(t, cp_px(surface, popup.x + popup.width * 0.75, popup.y + COLOR_PAD + COLOR_PREVIEW_H * 0.5, s), sdl.Color{0, 255, 0, 255})
		testing.expect_value(t, cp_px(surface, popup.x + popup.width * 0.25, popup.y + COLOR_PAD + COLOR_PREVIEW_H * 0.5, s), sdl.Color{68, 114, 196, 255})
		cp_key(&h, sdl.K_ESCAPE)
	}
}

// IME: an active composition in the document keeps precedence over the open
// picker's keys and text.
@(test)
test_color_picker_composition_precedence :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: CP_App
	a.keep_focus = true
	h: Host
	ok := cp_setup(t, &h, &a)
	defer cp_destroy(&h, &a)
	if !ok { return }
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, CP_FIELD, h.app.editable_text_targets))
	cp_click(&h, cp_centre(&h, CP_FILL))
	testing.expect(t, cp_expanded(&h, CP_FILL))
	pre: sdl.Event
	pre.type = .TEXT_EDITING
	pre.edit.text = "ka"
	pre.edit.length = 2
	testing.expect(t, host_dispatch_text_event(&h, &pre))
	testing.expect(t, menu_is_composing(&h))
	cp_key(&h, sdl.K_ESCAPE) // belongs to the composition
	testing.expect(t, cp_expanded(&h, CP_FILL))
	n := len(a.events)
	cp_type(&h, "か")
	testing.expect_value(t, len(a.events), n)
	testing.expect(t, !menu_is_composing(&h))
	cp_key(&h, sdl.K_ESCAPE)
	testing.expect(t, !cp_expanded(&h, CP_FILL))
}

// With #140 zoom: Ctrl+wheel and pinch do not zoom the canvas under an open
// picker, and zoom again once it is closed.
@(test)
test_color_picker_blocks_zoom_while_open :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: CP_App
	h: Host
	ok := cp_setup(t, &h, &a)
	defer cp_destroy(&h, &a)
	if !ok { return }
	@(static) zooms: int
	zooms = 0
	h.app.on_zoom = proc(user_data: rawptr, ev: Zoom_Event) -> bool {
		zooms += 1
		return false
	}
	wheel: sdl.Event
	wheel.type = .MOUSE_WHEEL
	wheel.wheel.y = 1
	pinch: sdl.Event
	pinch.type = .PINCH_UPDATE
	pinch.pinch.scale = 1.1
	cp_focus(&h, CP_FILL)
	cp_key(&h, sdl.K_SPACE)
	testing.expect(t, cp_expanded(&h, CP_FILL))
	testing.expect(t, host_dispatch_zoom_event(&h, &wheel, sdl.KMOD_LCTRL))
	testing.expect(t, host_dispatch_zoom_event(&h, &pinch))
	testing.expect_value(t, zooms, 0)
	cp_key(&h, sdl.K_ESCAPE)
	testing.expect(t, host_dispatch_zoom_event(&h, &wheel, sdl.KMOD_LCTRL))
	testing.expect_value(t, zooms, 1)
}

// ID uniqueness across tables: a swatch is dropped when its ID belongs to a
// menu item, an item of a nested submenu (two levels down) or a dropdown
// option, and synthetic menu title IDs skip swatches.
@(test)
test_color_picker_id_uniqueness :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: CP_App
	h: Host
	cp_host(&h, &a)
	defer cp_destroy(&h, &a)
	TITLE_ID :: dagda.Object_Id(max(u64) - 1) // the first synthetic title ID
	items := [2]Menu_Item{
		{info = {id = CP_TEXT_SW, role = "edit.cut"}, text = "Cut", enabled = true},
		{info = {id = 600, role = "edit.arrange"}, text = "Arrange", enabled = true},
	}
	menus := [1]Menu{{text = "Edit", items = items[:]}}
	h.app.menus = menus[:]
	level1 := [1]Menu_Item{{info = {id = 601, role = "edit.align"}, text = "Align", enabled = true}}
	level2 := [1]Menu_Item{{info = {id = 777, role = "edit.align.left"}, text = "Left", enabled = true}}
	subs := [2]Submenu{{item_id = 600, items = level1[:]}, {item_id = 601, items = level2[:]}}
	h.app.submenus = subs[:]
	opts := [1]dagda.Dropdown_Option{{info = {id = CP_TEXT_SW + 2, role = "size.option"}, text = "12"}}
	dds := [1]dagda.Dropdown{{id = CP_PLAIN, kind = .List, options = opts[:]}}
	h.app.dropdowns = dds[:]
	// A swatch that takes the first synthetic title ID.
	@(static) extra: [2]dagda.Color_Swatch
	extra = {
		{info = {id = TITLE_ID, role = "x.swatch"}, color = {1, 1, 1, 255}, name = "Edge"},
		{info = {id = 777, role = "x.swatch"}, color = {2, 2, 2, 255}, name = "Nested clash"},
	}
	pickers := [1]dagda.Color_Picker{{id = CP_FILL, kind = .Palette, swatches = extra[:]}}
	if !testing.expect(t, font_init(&h.font)) { return }
	testing.expect(t, host_rebuild_frame(&h)) // the builder fills a.pickers
	a.pickers[1] = pickers[0]
	a.pickers[1].swatches = extra[:]
	h.app.color_pickers = a.pickers[1:]
	// Resolve again without letting the builder overwrite the test table.
	saved := h.app.canvas
	h.app.canvas = proc(user_data: rawptr) -> dagda.Canvas {
		a := (^CP_App)(user_data)
		return {size = {width = 640, height = 472}, elements = a.elements[:]}
	}
	defer h.app.canvas = saved
	testing.expect(t, host_rebuild_frame(&h))

	fill, _ := dagda.color_picker_of(h.frame, CP_FILL)
	testing.expect_value(t, len(fill.swatches), 1) // 777 is a second-level submenu item
	testing.expect(t, fill.swatches[0].info.id == TITLE_ID)
	text, _ := dagda.color_picker_of(h.frame, CP_TEXT)
	testing.expect_value(t, len(text.swatches), 1) // 500 is a menu item, 502 a dropdown option
	testing.expect(t, text.swatches[0].info.id == CP_TEXT_SW + 1)
	frame := host_driver_frame(&h)^
	seen: map[dagda.Object_Id]int
	defer delete(seen)
	for el in frame.elements {
		seen[el.info.id] += 1
	}
	for id, count in seen {
		testing.expectf(t, count == 1, "id %v listed %d times", id, count)
	}
	nested, nested_found := dagda.find(frame, 777)
	testing.expect(t, nested_found && nested.text == "Left") // the submenu item keeps it
	title, found := dagda.find(frame, TITLE_ID)
	testing.expect(t, found && title.text == "Edge") // the swatch kept its ID
	_, has_title := seen[TITLE_ID - 1]
	testing.expect(t, has_title) // the title moved to the next free ID
}
