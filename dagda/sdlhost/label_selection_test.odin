#+test
package sdlhost

import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

@(private = "package")
LS_Test_App :: struct {
	elements:     [6]dagda.Canvas_Element,
	selectable:   [3]dagda.Object_Id,
	editable:     [1]dagda.Object_Id,
	wrap:         [3]dagda.Object_Id,
	label_styles: [4]dagda.Label_Style_Entry,
	ctx_items:    [1]Menu_Item,
	ctx_menus:    [1]Context_Menu,
	palette:      dagda.Palette,
	app_menu_ran: int,
}

@(private = "file")
ls_test_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^LS_Test_App)(data)
	a.elements = {
		{info = {id = 10, role = "msg.one"}, kind = .Label, text = "Hello world\nSecond paragraph here", bounds = {20, 20, 440, 80}},
		{info = {id = 11, role = "msg.meta"}, kind = .Label, text = "10:42 AM", bounds = {20, 108, 440, 24}}, // non-selectable between messages
		{info = {id = 12, role = "msg.two"}, kind = .Label, text = "Alpha beta gamma", bounds = {20, 140, 440, 44}},
		{info = {id = 13, role = "msg.three"}, kind = .Label, text = "Third line", bounds = {20, 192, 440, 44}},
		{info = {id = 14, role = "input.field"}, kind = .Label, text = "Editable", bounds = {20, 244, 240, 40}},
		{info = {id = 15, role = "btn.ok"}, kind = .Button, text = "OK", bounds = {280, 244, 80, 40}},
	}
	return {size = {480, 310}, elements = a.elements[:]}
}

@(private = "file")
ls_test_handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	a := (^LS_Test_App)(data)
	if id == 200 && action == .Activate {
		a.app_menu_ran += 1
		return true
	}
	return false
}

@(private = "package")
ls_test_setup :: proc(h: ^Host, a: ^LS_Test_App, with_ctx := false) {
	a^ = {
		selectable = {10, 12, 13},
		editable   = {14},
		wrap       = {10, 12, 13},
		label_styles = {
			{id = 10, style = {align = .Left, valign = .Top, font_size = 18}},
			{id = 11, style = {align = .Left, valign = .Middle, font_size = 14}},
			{id = 12, style = {align = .Left, valign = .Middle, font_size = 18}},
			{id = 13, style = {align = .Left, valign = .Middle, font_size = 18}},
		},
		ctx_items = {
			{info = {id = 200, role = "msg.pin"}, text = "Pin Message", enabled = true},
		},
		palette = {
			field_selection = dagda.Color{40, 180, 90, 255},
		},
	}
	a.ctx_menus[0] = {target_id = 10, items = a.ctx_items[:]}
	h.viewport = {480, 310}
	h.clipboard = memory_clipboard_interface(&h.mem_clipboard)
	h.app = App{
		title                   = "Label Selection Test",
		width                   = 480,
		height                  = 310,
		user_data               = a,
		canvas                  = ls_test_canvas,
		handle                  = ls_test_handle,
		text_edit               = {enabled = true},
		editable_text_targets   = a.editable[:],
		selectable_text_targets = a.selectable[:],
		wrap_text_targets       = a.wrap[:],
		label_styles            = a.label_styles[:],
		palette                 = &a.palette,
	}
	if with_ctx {
		h.app.context_menus = a.ctx_menus[:]
	}
}

@(private = "file")
ls_point_at_offset :: proc(h: ^Host, id: dagda.Object_Id, offset: int) -> (x, y: f32) {
	el, _ := dagda.find(h.frame, id)
	style := dagda.label_style_of(h.frame, id)
	layout := label_build_styled_layout(&h.font, h.frame, el, style, LABEL_TEXT_COLOR)
	defer styled_text_layout_destroy(&layout)
	cx, cy, _, lh, _ := styled_layout_caret(&layout, &h.font, offset)
	return layout.text_x + cx, layout.first_line_y + cy + lh * 0.5
}

@(private = "file")
ls_mouse_ev :: proc(kind: sdl.EventType, x, y: f32, button: u8 = sdl.BUTTON_LEFT, clicks: u8 = 1) -> sdl.Event {
	ev: sdl.Event
	ev.type = kind
	if kind == .MOUSE_MOTION {
		ev.motion.x = x
		ev.motion.y = y
		ev.motion.state = {.LEFT}
	} else {
		ev.button.x = x
		ev.button.y = y
		ev.button.button = button
		ev.button.clicks = clicks
	}
	return ev
}

@(private = "file")
ls_key_ev :: proc(key: sdl.Keycode, mod: sdl.Keymod = {}) -> sdl.Event {
	ev: sdl.Event
	ev.type = .KEY_DOWN
	ev.key.key = key
	ev.key.mod = mod
	return ev
}

@(private = "file")
ls_primary_mod :: proc() -> sdl.Keymod {
	when ODIN_OS == .Darwin {
		return sdl.KMOD_LGUI
	} else {
		return sdl.KMOD_LCTRL
	}
}

@(test)
test_label_selection_drag_double_triple_and_cross_label :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: LS_Test_App
	h: Host
	ls_test_setup(&h, &a)
	defer {
		font_destroy(&h.font)
		host_destroy_window_resources(&h)
	}
	if !font_init(&h.font) {
		return
	}
	testing.expect(t, host_rebuild_frame(&h))

	// Resolution: 10, 12, 13 are selectable; 11 (non-selectable), 14 (editable), 15 (button) are not.
	testing.expect(t, dagda.text_selectable(h.frame, 10))
	testing.expect(t, !dagda.text_selectable(h.frame, 11))
	testing.expect(t, dagda.text_selectable(h.frame, 12))
	testing.expect(t, dagda.text_selectable(h.frame, 13))
	testing.expect(t, !dagda.text_selectable(h.frame, 14))
	testing.expect(t, !dagda.text_selectable(h.frame, 15))

	// Hover cursor under Auto: .Text over selectable label, .Default over non-selectable label.
	testing.expect_value(t, hover_shape(&h, {has_target = true, target_id = 10, region = .Interior}), Pointer_Shape.Text)
	testing.expect_value(t, hover_shape(&h, {has_target = true, target_id = 11, region = .Interior}), Pointer_Shape.Default)

	// 1. Double-click on "world" (bytes 6..11 of label 10) selects "world".
	wx, wy := ls_point_at_offset(&h, 10, 8)
	down2 := ls_mouse_ev(.MOUSE_BUTTON_DOWN, wx, wy, sdl.BUTTON_LEFT, 2)
	up2 := ls_mouse_ev(.MOUSE_BUTTON_UP, wx, wy, sdl.BUTTON_LEFT, 2)
	testing.expect(t, host_dispatch_mouse_event(&h, &down2))
	testing.expect(t, host_dispatch_mouse_event(&h, &up2))
	s, e, ok := label_sel_range_for(&h, 10)
	testing.expect(t, ok)
	testing.expect_value(t, s, 6)
	testing.expect_value(t, e, 11)

	// Copy with Primary+C and verify clipboard.
	copy_ev := ls_key_ev(sdl.K_C, ls_primary_mod())
	_, _, _ = host_dispatch_key_event(&h, &copy_ev)
	clip, clip_ok := clipboard_get(h.clipboard)
	defer if clip_ok { delete(clip) }
	testing.expect(t, clip_ok)
	testing.expect_value(t, clip, "world")

	// 2. Triple-click on line 1 ("Second paragraph here", bytes 12..33) selects that paragraph only.
	px, py := ls_point_at_offset(&h, 10, 15)
	down3 := ls_mouse_ev(.MOUSE_BUTTON_DOWN, px, py, sdl.BUTTON_LEFT, 3)
	up3 := ls_mouse_ev(.MOUSE_BUTTON_UP, px, py, sdl.BUTTON_LEFT, 3)
	testing.expect(t, host_dispatch_mouse_event(&h, &down3))
	testing.expect(t, host_dispatch_mouse_event(&h, &up3))
	s, e, ok = label_sel_range_for(&h, 10)
	testing.expect(t, ok)
	testing.expect_value(t, s, 12)
	testing.expect_value(t, e, 33)

	// 3. Cross-label drag from label 10 ("Second...", offset 12) across non-selectable label 11
	//    into label 12 ("Alpha beta gamma", offset 10 = after "Alpha beta").
	x1, y1 := ls_point_at_offset(&h, 10, 12)
	x2, y2 := ls_point_at_offset(&h, 12, 10)
	d_ev := ls_mouse_ev(.MOUSE_BUTTON_DOWN, x1, y1)
	// Also pass through the non-selectable label 11 in the vertical gap.
	m_gap := ls_mouse_ev(.MOUSE_MOTION, x1, 115)
	m_ev := ls_mouse_ev(.MOUSE_MOTION, x2, y2)
	u_ev := ls_mouse_ev(.MOUSE_BUTTON_UP, x2, y2)
	testing.expect(t, host_dispatch_mouse_event(&h, &d_ev))
	testing.expect(t, host_dispatch_mouse_event(&h, &m_gap))
	testing.expect(t, host_dispatch_mouse_event(&h, &m_ev))
	testing.expect(t, host_dispatch_mouse_event(&h, &u_ev))

	s10, e10, ok10 := label_sel_range_for(&h, 10)
	_, _, ok11 := label_sel_range_for(&h, 11)
	s12, e12, ok12 := label_sel_range_for(&h, 12)
	testing.expect(t, ok10 && !ok11 && ok12)
	testing.expect_value(t, s10, 12)
	testing.expect_value(t, e10, 33)
	testing.expect_value(t, s12, 0)
	testing.expect_value(t, e12, 10)

	_, _, _ = host_dispatch_key_event(&h, &copy_ev)
	clip2, clip2_ok := clipboard_get(h.clipboard)
	defer if clip2_ok { delete(clip2) }
	testing.expect(t, clip2_ok)
	testing.expect_value(t, clip2, "Second paragraph here\nAlpha beta")

	// 4. Dragging across 3 labels (10 -> 13) includes all of intermediate label 12, skips 11.
	x3, y3 := ls_point_at_offset(&h, 13, 5) // "Third"
	d3 := ls_mouse_ev(.MOUSE_BUTTON_DOWN, x1, y1)
	m3 := ls_mouse_ev(.MOUSE_MOTION, x3, y3)
	u3 := ls_mouse_ev(.MOUSE_BUTTON_UP, x3, y3)
	testing.expect(t, host_dispatch_mouse_event(&h, &d3))
	testing.expect(t, host_dispatch_mouse_event(&h, &m3))
	testing.expect(t, host_dispatch_mouse_event(&h, &u3))
	sel_txt, sel_ok := label_sel_selected_text(&h)
	defer if sel_ok { delete(sel_txt) }
	testing.expect(t, sel_ok)
	testing.expect_value(t, sel_txt, "Second paragraph here\nAlpha beta gamma\nThird")

	// 5. Clicking elsewhere (empty canvas) clears selection.
	clear_d := ls_mouse_ev(.MOUSE_BUTTON_DOWN, 5, 5)
	clear_u := ls_mouse_ev(.MOUSE_BUTTON_UP, 5, 5)
	testing.expect(t, host_dispatch_mouse_event(&h, &clear_d))
	testing.expect(t, host_dispatch_mouse_event(&h, &clear_u))
	testing.expect(t, !h.label_sel.active)
	testing.expect(t, !label_sel_has_selection(&h))
}

@(test)
test_label_selection_shift_click_and_shift_arrows :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: LS_Test_App
	h: Host
	ls_test_setup(&h, &a)
	defer {
		font_destroy(&h.font)
		host_destroy_window_resources(&h)
	}
	if !font_init(&h.font) {
		return
	}
	testing.expect(t, host_rebuild_frame(&h))

	// Click at start of label 12 ("Alpha beta gamma", offset 0).
	x0, y0 := ls_point_at_offset(&h, 12, 0)
	d := ls_mouse_ev(.MOUSE_BUTTON_DOWN, x0, y0)
	u := ls_mouse_ev(.MOUSE_BUTTON_UP, x0, y0)
	testing.expect(t, host_dispatch_mouse_event(&h, &d))
	testing.expect(t, host_dispatch_mouse_event(&h, &u))
	testing.expect(t, h.label_sel.active)
	testing.expect(t, !label_sel_has_selection(&h))

	// Shift+Right 5 times selects "Alpha".
	sr := ls_key_ev(sdl.K_RIGHT, sdl.KMOD_LSHIFT)
	for _ in 0 ..< 5 {
		_, _, _ = host_dispatch_key_event(&h, &sr)
	}
	sel1, ok1 := label_sel_selected_text(&h)
	defer if ok1 { delete(sel1) }
	testing.expect(t, ok1)
	testing.expect_value(t, sel1, "Alpha")

	// Shift+Down jumps into label 13!
	sd := ls_key_ev(sdl.K_DOWN, sdl.KMOD_LSHIFT)
	_, _, _ = host_dispatch_key_event(&h, &sd)
	testing.expect_value(t, h.label_sel.focus.id, dagda.Object_Id(13))
	sel2, ok2 := label_sel_selected_text(&h)
	defer if ok2 { delete(sel2) }
	testing.expect(t, ok2)
	testing.expect(t, strings.has_prefix(sel2, "Alpha beta gamma\n"))

	// Shift+click on label 12 offset 10 moves focus back to (12, 10) keeping anchor (12, 0).
	h.lshift_held = true
	x10, y10 := ls_point_at_offset(&h, 12, 10)
	sd_click := ls_mouse_ev(.MOUSE_BUTTON_DOWN, x10, y10)
	su_click := ls_mouse_ev(.MOUSE_BUTTON_UP, x10, y10)
	testing.expect(t, host_dispatch_mouse_event(&h, &sd_click))
	testing.expect(t, host_dispatch_mouse_event(&h, &su_click))
	h.lshift_held = false
	sel3, ok3 := label_sel_selected_text(&h)
	defer if ok3 { delete(sel3) }
	testing.expect(t, ok3)
	testing.expect_value(t, sel3, "Alpha beta")
}

@(test)
test_label_selection_context_menu_standalone_and_combined :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	// Standalone context menu (no App.context_menus): Copy + Select All.
	{
		a: LS_Test_App
		h: Host
		ls_test_setup(&h, &a, with_ctx = false)
		defer {
			font_destroy(&h.font)
			host_destroy_window_resources(&h)
		}
		if !font_init(&h.font) {
			return
		}
		testing.expect(t, host_rebuild_frame(&h))

		// Select "Alpha" in label 12.
		testing.expect_value(t, host_apply_label_selection(&h, 12, 0, 12, 5), Text_Select_Result.Ok)

		// Right-click inside label 12 -> opens Copy (enabled) + Select All (enabled), preserving selection.
		el12, _ := dagda.find(h.frame, 12)
		rd := ls_mouse_ev(.MOUSE_BUTTON_DOWN, el12.bounds.x + 20, el12.bounds.y + 20, sdl.BUTTON_RIGHT)
		ru := ls_mouse_ev(.MOUSE_BUTTON_UP, el12.bounds.x + 20, el12.bounds.y + 20, sdl.BUTTON_RIGHT)
		testing.expect(t, host_dispatch_mouse_event(&h, &rd))
		testing.expect(t, host_dispatch_mouse_event(&h, &ru))
		testing.expect(t, label_sel_menu_active(&h))
		testing.expect(t, label_sel_has_selection(&h))
		items := menu_active_items(&h)
		testing.expect_value(t, len(items), 2)
		testing.expect_value(t, items[0].text, "Copy")
		testing.expect(t, items[0].enabled)
		testing.expect_value(t, items[1].text, "Select All")

		// Click the "Copy" item in the popup.
		popup := menu_popup_rect(&h)
		copy_rect := menu_level_item_rect(&h, 0, popup, 0)
		cd := ls_mouse_ev(.MOUSE_BUTTON_DOWN, copy_rect.x + 10, copy_rect.y + copy_rect.height * 0.5)
		cu := ls_mouse_ev(.MOUSE_BUTTON_UP, copy_rect.x + 10, copy_rect.y + copy_rect.height * 0.5)
		testing.expect(t, host_dispatch_mouse_event(&h, &cd))
		testing.expect(t, host_dispatch_mouse_event(&h, &cu))
		testing.expect(t, !menu_is_open(&h.menu))
		clip, ok := clipboard_get(h.clipboard)
		defer if ok { delete(clip) }
		testing.expect(t, ok)
		testing.expect_value(t, clip, "Alpha")
	}

	// Combined context menu (label 10 has App.context_menus item "Pin Message"): Copy + separator + Pin Message.
	{
		a: LS_Test_App
		h: Host
		ls_test_setup(&h, &a, with_ctx = true)
		defer {
			font_destroy(&h.font)
			host_destroy_window_resources(&h)
		}
		if !font_init(&h.font) {
			return
		}
		testing.expect(t, host_rebuild_frame(&h))

		testing.expect_value(t, host_apply_label_selection(&h, 10, 0, 10, 5), Text_Select_Result.Ok)
		el10, _ := dagda.find(h.frame, 10)
		rd := ls_mouse_ev(.MOUSE_BUTTON_DOWN, el10.bounds.x + 20, el10.bounds.y + 20, sdl.BUTTON_RIGHT)
		testing.expect(t, host_dispatch_mouse_event(&h, &rd))
		items := menu_active_items(&h)
		testing.expect_value(t, len(items), 2)
		testing.expect_value(t, items[0].text, "Copy")
		testing.expect_value(t, items[1].text, "Pin Message")
		testing.expect(t, menu_top_sep_total(&h, len(items)) > 0)

		// Choose app item "Pin Message" (index 1).
		popup := menu_popup_rect(&h)
		pin_rect := menu_level_item_rect(&h, 0, popup, 1)
		pd := ls_mouse_ev(.MOUSE_BUTTON_DOWN, pin_rect.x + 10, pin_rect.y + pin_rect.height * 0.5)
		pu := ls_mouse_ev(.MOUSE_BUTTON_UP, pin_rect.x + 10, pin_rect.y + pin_rect.height * 0.5)
		testing.expect(t, host_dispatch_mouse_event(&h, &pd))
		testing.expect(t, host_dispatch_mouse_event(&h, &pu))
		testing.expect_value(t, a.app_menu_ran, 1)
	}
}

@(test)
test_label_selection_driver_and_accessibility :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: LS_Test_App
	h: Host
	ls_test_setup(&h, &a)
	m: A11y_Model
	defer {
		a11y_model_destroy(&m)
		font_destroy(&h.font)
		host_destroy_window_resources(&h)
	}
	if !font_init(&h.font) {
		return
	}
	testing.expect(t, host_rebuild_frame(&h))

	// Driver inspect reports "selectable":true on selectable labels and omits it elsewhere.
	insp, _ := driver.dispatch(h.frame, nil, nil, `{"op":"inspect"}`)
	defer delete(insp)
	testing.expect(t, strings.contains(insp, `"id":10,`) && strings.contains(insp, `"selectable":true`))

	run_op :: proc(h: ^Host, line: string) -> (string, bool, json.Object) {
		op_name := strings.contains(line, `"text-select"`) ? "text-select" : "text-selection"
		reply, applied := host_text_selection_op(h, h.frame, {op = op_name, line = line})
		val, err := json.parse_string(reply, allocator = context.temp_allocator)
		obj, _ := val.(json.Object)
		_ = err
		return reply, applied, obj
	}

	// Initially inactive.
	r0, _, o0 := run_op(&h, `{"op":"text-selection"}`)
	defer delete(r0)
	testing.expect_value(t, o0["active"].(bool), false)

	// Refuses non-selectable label 11.
	r_ref, applied_ref, o_ref := run_op(&h, `{"op":"text-select","id":11,"anchor":0,"caret":3}`)
	defer delete(r_ref)
	testing.expect(t, !applied_ref)
	testing.expect_value(t, o_ref["ok"].(bool), false)
	testing.expect_value(t, o_ref["reason"].(string), "not_editable")

	// Sets cross-label selection across 10 and 12 via driver text-select.
	r1, applied1, o1 := run_op(&h, `{"op":"text-select","id":10,"anchor":6,"focus_id":12,"caret":5}`)
	defer delete(r1)
	testing.expect(t, applied1)
	testing.expect_value(t, o1["ok"].(bool), true)
	testing.expect_value(t, o1["active"].(bool), true)
	testing.expect_value(t, o1["readonly"].(bool), true)
	testing.expect_value(t, o1["text"].(string), "world\nSecond paragraph here\nAlpha")

	// Read back via text-selection.
	r2, applied2, o2 := run_op(&h, `{"op":"text-selection"}`)
	defer delete(r2)
	testing.expect(t, !applied2)
	testing.expect_value(t, o2["text"].(string), "world\nSecond paragraph here\nAlpha")

	// Accessibility model: .Selectable_Text on 10, 12, 13 only; reports selection ranges & changes.
	c1 := a11y_model_update(&h, &m)
	testing.expect(t, .Structure in c1)
	testing.expect(t, .Selection in c1)
	n10 := a11y_model_find(&m, {10, .Element})
	n11 := a11y_model_find(&m, {11, .Element})
	n12 := a11y_model_find(&m, {12, .Element})
	testing.expect(t, n10 != nil && .Selectable_Text in n10.states && .Editable not_in n10.states)
	testing.expect(t, n11 != nil && .Selectable_Text not_in n11.states)
	testing.expect(t, n12 != nil && .Selectable_Text in n12.states)

	a10, c10, ok10 := a11y_element_selection(&h, 10)
	a12, c12, ok12 := a11y_element_selection(&h, 12)
	_, _, ok11 := a11y_element_selection(&h, 11)
	testing.expect(t, ok10 && ok12 && !ok11)
	testing.expect_value(t, n10.value[a10:c10], "world\nSecond paragraph here")
	testing.expect_value(t, n12.value[a12:c12], "Alpha")

	// Changing selection emits .Selection delta without .Structure.
	r3, _, _ := run_op(&h, `{"op":"text-select","id":12,"anchor":6,"caret":10}`)
	defer delete(r3)
	c2 := a11y_model_update(&h, &m)
	testing.expect_value(t, c2, A11y_Changes{.Selection})
	a12b, c12b, ok12b := a11y_element_selection(&h, 12)
	testing.expect(t, ok12b)
	testing.expect_value(t, n12.value[a12b:c12b], "beta")

	// Focusing editable field 14 via text-select clears label selection.
	r4, applied4, o4 := run_op(&h, `{"op":"text-select","id":14,"anchor":0,"caret":4}`)
	defer delete(r4)
	testing.expect(t, applied4)
	testing.expect(t, !h.label_sel.active)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == 14)
	_, has_ro := o4["readonly"]
	testing.expect(t, !has_ro)
}

@(test)
test_label_selection_paints_palette_selection_color :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: LS_Test_App
	h: Host
	ls_test_setup(&h, &a)
	if !sdl.Init({.VIDEO}) {
		return
	}
	defer sdl.Quit()

	surf := sdl.CreateSurface(480, 310, .RGBA32)
	testing.expect(t, surf != nil)
	if surf == nil {
		return
	}
	defer sdl.DestroySurface(surf)
	ren := sdl.CreateSoftwareRenderer(surf)
	testing.expect(t, ren != nil)
	if ren == nil {
		return
	}
	h.renderer = ren
	defer {
		font_destroy(&h.font)
		host_destroy_window_resources(&h)
	}
	if !font_init(&h.font) {
		return
	}
	testing.expect(t, host_rebuild_frame(&h))

	count_sel_pixels :: proc(surf: ^sdl.Surface, want: dagda.Color) -> int {
		pixels := ([^]u8)(surf.pixels)
		n := 0
		for y in 0 ..< int(surf.h) {
			row := pixels[y * int(surf.pitch):]
			for x in 0 ..< int(surf.w) {
				i := x * 4
				if row[i] == want.r && row[i + 1] == want.g && row[i + 2] == want.b {
					n += 1
				}
			}
		}
		return n
	}

	want := dagda.Color{40, 180, 90, 255}
	// Before selection: zero pixels of palette.field_selection.
	host_draw(&h)
	_ = sdl.RenderPresent(ren)
	testing.expect_value(t, count_sel_pixels(surf, want), 0)

	// After selecting "Alpha beta" on label 12: palette selection colour is painted!
	testing.expect_value(t, host_apply_label_selection(&h, 12, 0, 12, 10), Text_Select_Result.Ok)
	host_draw(&h)
	_ = sdl.RenderPresent(ren)
	testing.expect(t, count_sel_pixels(surf, want) > 100)

	// After clearing selection: zero pixels of palette.field_selection again.
	_ = label_sel_clear(&h.label_sel)
	host_draw(&h)
	_ = sdl.RenderPresent(ren)
	testing.expect_value(t, count_sel_pixels(surf, want), 0)
}

@(test)
test_label_selection_on_label_copy_and_helpers :: proc(t: ^testing.T) {
	a: LS_Test_App
	h: Host
	ls_test_setup(&h, &a)
	defer host_destroy_window_resources(&h)

	testing.expect(t, host_rebuild_frame(&h))

	// Exercise request_label_selection, current_label_selection, set_clipboard_text, and on_label_copy.
	prev_host := dispatch_host
	dispatch_host = &h
	defer dispatch_host = prev_host

	testing.expect(t, request_label_selection(10, 0, 12, 5))
	ranges := make([dynamic]Label_Selection_Range, 0, 4)
	defer delete(ranges)
	testing.expect(t, current_label_selection(&ranges))
	testing.expect_value(t, len(ranges), 2)
	testing.expect_value(t, ranges[0].id, dagda.Object_Id(10))
	testing.expect_value(t, ranges[1].id, dagda.Object_Id(12))

	// Default copy (on_label_copy == nil) copies plain text.
	testing.expect(t, label_sel_copy_to_clipboard(&h))
	testing.expect_value(t, h.mem_clipboard.text, "Hello world\nSecond paragraph here\nAlpha")

	// With on_label_copy set and returning handled = true, clipboard gets override text.
	h.app.on_label_copy = proc(ud: rawptr, rs: []Label_Selection_Range, plain: string, alloc: mem.Allocator) -> (string, bool) {
		_ = ud
		_ = rs
		return strings.concatenate({"MD:", plain}, alloc), true
	}
	testing.expect(t, label_sel_copy_to_clipboard(&h))
	testing.expect_value(t, h.mem_clipboard.text, "MD:Hello world\nSecond paragraph here\nAlpha")

	// Direct set_clipboard_text helper works on host thread.
	testing.expect(t, set_clipboard_text("direct-md"))
	testing.expect_value(t, h.mem_clipboard.text, "direct-md")
}

@(test)
test_label_selection_virtual_document_select_all_and_scroll :: proc(t: ^testing.T) {
	Virt_App :: struct {
		ids:        [10]dagda.Object_Id,
		texts:      [10]string,
		vis_start:  int,
		vis_count:  int,
		elements:   [10]dagda.Canvas_Element,
		selectable: [10]dagda.Object_Id,
	}

	va := Virt_App{
		vis_start = 0,
		vis_count = 3,
	}
	for i in 0 ..< 10 {
		va.ids[i] = dagda.Object_Id(500 + i)
	}
	va.texts = {"Row 0", "Row 1", "Row 2", "Row 3", "Row 4", "Row 5", "Row 6", "Row 7", "Row 8", "Row 9"}

	h: Host
	h.viewport = {400, 300}
	h.clipboard = memory_clipboard_interface(&h.mem_clipboard)
	h.app = App{
		user_data = &va,
		canvas = proc(ud: rawptr) -> dagda.Canvas {
			a := (^Virt_App)(ud)
			for k in 0 ..< a.vis_count {
				idx := a.vis_start + k
				a.elements[k] = {
					info   = {id = a.ids[idx], role = "doc.row"},
					kind   = .Label,
					text   = a.texts[idx],
					bounds = {10, f32(10 + k * 30), 300, 24},
				}
				a.selectable[k] = a.ids[idx]
			}
			set_frame_tables({selectable_text_targets = a.selectable[:a.vis_count]})
			return {size = {400, 300}, elements = a.elements[:a.vis_count]}
		},
		label_selection_source = {
			user_data = &va,
			index_of = proc(ud: rawptr, id: dagda.Object_Id) -> (int, int, bool) {
				a := (^Virt_App)(ud)
				for rid, i in a.ids {
					if rid == id {
						return i, len(a.texts[i]), true
					}
				}
				return -1, 0, false
			},
			count = proc(ud: rawptr) -> int {
				return 10
			},
			item_at = proc(ud: rawptr, doc_index: int) -> (dagda.Object_Id, string, bool) {
				a := (^Virt_App)(ud)
				if doc_index < 0 || doc_index >= len(a.ids) {
					return 0, "", false
				}
				return a.ids[doc_index], a.texts[doc_index], true
			},
		},
	}
	defer host_destroy_window_resources(&h)

	testing.expect(t, host_rebuild_frame(&h))

	// 1. Start selection at Row 0 offset 2 while Rows 0..2 are visible.
	testing.expect_value(t, host_apply_label_selection(&h, va.ids[0], 2, va.ids[1], 4), Text_Select_Result.Ok)

	// 2. Scroll down so ONLY Rows 6..8 are materialized (anchor Row 0 and focus Row 1 are offscreen).
	va.vis_start = 6
	va.vis_count = 3
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, h.label_sel.active, "selection must survive scrolling anchor & focus out of viewport")
	testing.expect_value(t, h.label_sel.anchor.id, va.ids[0])
	testing.expect_value(t, h.label_sel.focus.id, va.ids[1])

	// 3. Extend focus to Row 7 offset 3 (now materialized) -> spans Rows 0..7 including unmaterialized 1..6.
	h.label_sel.focus = {id = va.ids[7], offset = 3}
	s6, e6, has6 := label_sel_range_for(&h, va.ids[6])
	testing.expect(t, has6 && s6 == 0 && e6 == len("Row 6"), "interior materialized row fully highlighted")
	s7, e7, has7 := label_sel_range_for(&h, va.ids[7])
	testing.expect(t, has7 && s7 == 0 && e7 == 3, "end materialized row partially highlighted")
	_, _, has8 := label_sel_range_for(&h, va.ids[8])
	testing.expect(t, !has8, "row after focus not highlighted")

	txt, tok := label_sel_selected_text(&h)
	defer delete(txt)
	testing.expect(t, tok)
	testing.expect_value(t, txt, "w 0\nRow 1\nRow 2\nRow 3\nRow 4\nRow 5\nRow 6\nRow")

	// 4. Primary+A selects ALL 10 rows (even though only 6..8 are materialized), and Primary+C copies all 10.
	ev_a: sdl.Event
	ev_a.type = .KEY_DOWN
	ev_a.key.key = sdl.K_A
	when ODIN_OS == .Darwin {
		ev_a.key.mod = sdl.KMOD_LGUI
	} else {
		ev_a.key.mod = sdl.KMOD_LCTRL
	}
	consumed_a, _ := label_sel_handle_key_event(&h, &ev_a)
	testing.expect(t, consumed_a)
	testing.expect_value(t, h.label_sel.anchor.id, va.ids[0])
	testing.expect_value(t, h.label_sel.focus.id, va.ids[9])

	ev_c := ev_a
	ev_c.key.key = sdl.K_C
	consumed_c, _ := label_sel_handle_key_event(&h, &ev_c)
	testing.expect(t, consumed_c)
	testing.expect_value(t, h.mem_clipboard.text, "Row 0\nRow 1\nRow 2\nRow 3\nRow 4\nRow 5\nRow 6\nRow 7\nRow 8\nRow 9")
}
