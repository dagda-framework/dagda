#+test
package sdlhost

import "core:math"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

@(private = "file")
CZ_CHROME_ID :: dagda.Object_Id(1)
@(private = "file")
CZ_SHAPE_ID :: dagda.Object_Id(2)
@(private = "file")
CZ_FIELD_ID :: dagda.Object_Id(3)
@(private = "file")
CZ_MENU_ITEM_ID :: dagda.Object_Id(4)

@(private = "file")
CZ_App :: struct {
	text:          string,
	buf:           [64]u8,
	zoom:          dagda.Canvas_Zoom,
	chrome_ids:    [1]dagda.Object_Id,
	editable:      [1]dagda.Object_Id,
	elements:      [3]dagda.Canvas_Element,
	menu_items:    [1]Menu_Item,
	menus:         [1]Menu,
	zoom_calls:    int,
	last_zoom:     Zoom_Event,
	pointer_calls: int,
	last_pointer:  Pointer_Event,
}

@(private = "file")
cz_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^CZ_App)(data)
	a.elements = {
		{info = {id = CZ_CHROME_ID, role = "chrome.btn"}, kind = .Button, text = "Chrome", bounds = {0, 0, 800, 80}},
		{info = {id = CZ_SHAPE_ID, role = "slide.shape"}, kind = .Rectangle, bounds = {200, 180, 120, 80}},
		{info = {id = CZ_FIELD_ID, role = "slide.field"}, kind = .Label, text = a.text, bounds = {360, 180, 220, 52}},
	}
	return {size = {800, 500}, elements = a.elements[:]}
}

@(private = "file")
cz_commit :: proc(data: rawptr, id: dagda.Object_Id, proposed: string) -> bool {
	a := (^CZ_App)(data)
	if id != CZ_FIELD_ID || len(proposed) > len(a.buf) { return false }
	n := copy(a.buf[:], proposed)
	a.text = string(a.buf[:n])
	return true
}

@(private = "file")
cz_on_zoom :: proc(data: rawptr, ev: Zoom_Event) -> bool {
	a := (^CZ_App)(data)
	a.zoom_calls += 1
	a.last_zoom = ev
	a.zoom.scale = clamp(a.zoom.scale * ev.scale, f32(0.25), f32(4.0))
	return true
}

@(private = "file")
cz_on_pointer :: proc(data: rawptr, ev: Pointer_Event) -> bool {
	a := (^CZ_App)(data)
	a.pointer_calls += 1
	a.last_pointer = ev
	return false
}

@(test)
test_canvas_zoom_crisp_text_pointer_driver_and_gestures :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: CZ_App
	n := copy(a.buf[:], "hello")
	a.text = string(a.buf[:n])
	a.chrome_ids = {CZ_CHROME_ID}
	a.editable = {CZ_FIELD_ID}
	a.menu_items = {{info = {id = CZ_MENU_ITEM_ID, role = "cmd.fit"}, text = "Fit", enabled = true}}
	a.menus = {{text = "View", items = a.menu_items[:]}}
	a.zoom = {scale = 1.0, pan = {0, 0}, region = {0, 80, 800, 420}, chrome_ids = a.chrome_ids[:]}

	h: Host
	h.viewport = {800, 500}
	h.app = App{
		title                 = "Zoom test",
		width                 = 800,
		height                = 500,
		user_data             = &a,
		canvas                = cz_canvas,
		canvas_zoom           = &a.zoom,
		on_zoom               = cz_on_zoom,
		on_pointer            = cz_on_pointer,
		text_edit             = {enabled = true, on_commit = cz_commit},
		editable_text_targets = a.editable[:],
		menus                 = a.menus[:],
	}
	if !font_init(&h.font) {
		testing.expect(t, false, "font_init failed")
		return
	}
	defer {
		text_edit_destroy(&h.text_edit)
		delete(h.styled_texts)
		delete(h.styled_text_spans)
		delete(h.styled_text_aligns)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		font_destroy(&h.font)
	}

	// 1. Crisp text font size scales directly at 50%, 100%, 200%, and driver_frame propagates zoom with menus present.
	pxs: [3]f32
	for scale, i in ([?]f32{0.5, 1.0, 2.0}) {
		a.zoom.scale = scale
		testing.expect(t, host_rebuild_frame(&h))
		testing.expect(t, h.driver_frame.has_zoom)
		testing.expect_value(t, h.driver_frame.zoom_transform.scale, scale)
		el, ok := dagda.find(h.frame, CZ_FIELD_ID)
		testing.expect(t, ok)
		_, _, px := text_edit_layout(h.frame, el.bounds, el.zoomed)
		pxs[i] = px
	}
	testing.expect(t, pxs[0] < pxs[1] && pxs[1] < pxs[2])
	testing.expect(t, math.abs(pxs[2] - pxs[1] * 2.0) < 0.01)
	testing.expect(t, math.abs(pxs[0] - pxs[1] * 0.5) < 0.01)

	// 2. Pointer press on zoomed shape at 200% with pan reports exact document canvas coordinates.
	a.zoom.scale = 2.0
	a.zoom.pan = {20, -10}
	testing.expect(t, host_rebuild_frame(&h))
	shape_el, sok := dagda.find(h.frame, CZ_SHAPE_ID)
	testing.expect(t, sok)
	down: sdl.Event
	down.type = .MOUSE_BUTTON_DOWN
	down.button.button = sdl.BUTTON_LEFT
	down.button.down = true
	down.button.x = shape_el.bounds.x + shape_el.bounds.width * 0.5
	down.button.y = shape_el.bounds.y + shape_el.bounds.height * 0.5
	testing.expect(t, host_dispatch_mouse_event(&h, &down))
	testing.expect_value(t, a.pointer_calls, 1)
	testing.expect(t, a.last_pointer.has_target && a.last_pointer.target_id == CZ_SHAPE_ID)
	// Document centre of shape {200, 180, 120, 80} is (260, 220).
	testing.expect(t, math.abs(a.last_pointer.point.x - 260) < 0.5)
	testing.expect(t, math.abs(a.last_pointer.point.y - 220) < 0.5)
	up := down
	up.type = .MOUSE_BUTTON_UP
	up.button.down = false
	testing.expect(t, host_dispatch_mouse_event(&h, &up))

	// File drop over the same zoomed shape matches document coords; drop over chrome uses base coords.
	drop_pt, drop_in, drop_hit, drop_id := drop_map_point(&h, {down.button.x, down.button.y})
	testing.expect(t, drop_in && drop_hit && drop_id == CZ_SHAPE_ID)
	testing.expect(t, math.abs(drop_pt.x - 260) < 0.5 && math.abs(drop_pt.y - 220) < 0.5)
	ch_pt, ch_in, ch_hit, ch_id := drop_map_point(&h, {100, 40})
	testing.expect(t, ch_in && ch_hit && ch_id == CZ_CHROME_ID)
	testing.expect(t, math.abs(ch_pt.x - 100) < 0.5 && math.abs(ch_pt.y - 40) < 0.5)

	// 3. Ctrl+wheel and Pinch dispatch to App.on_zoom; wheel without Ctrl or with open menu does not.
	a.zoom.scale = 1.0
	a.zoom.pan = {0, 0}
	testing.expect(t, host_rebuild_frame(&h))

	wheel: sdl.Event
	wheel.type = .MOUSE_WHEEL
	wheel.wheel.y = 2.0
	wheel.wheel.mouse_x = 400
	wheel.wheel.mouse_y = 250
	// Without Ctrl: ignored.
	testing.expect(t, host_dispatch_zoom_event(&h, &wheel, sdl.Keymod{}))
	testing.expect_value(t, a.zoom_calls, 0)
	// With Ctrl: fires .Wheel with scale > 1 and rebuilds.
	testing.expect(t, host_dispatch_zoom_event(&h, &wheel, sdl.KMOD_LCTRL))
	testing.expect_value(t, a.zoom_calls, 1)
	testing.expect_value(t, a.last_zoom.source, Zoom_Source.Wheel)
	testing.expect(t, a.last_zoom.scale > 1.0)
	testing.expect_value(t, a.last_zoom.delta, f32(2.0))

	// Pinch update: fires .Pinch.
	pinch: sdl.Event
	pinch.type = .PINCH_UPDATE
	pinch.pinch.scale = 0.5
	testing.expect(t, host_dispatch_zoom_event(&h, &pinch))
	testing.expect_value(t, a.zoom_calls, 2)
	testing.expect_value(t, a.last_zoom.source, Zoom_Source.Pinch)
	testing.expect_value(t, a.last_zoom.scale, f32(0.5))

	// Open menu retains precedence over Ctrl+wheel and Pinch.
	menu_open_bar(&h, 0, true)
	testing.expect(t, host_dispatch_zoom_event(&h, &wheel, sdl.KMOD_LCTRL))
	testing.expect(t, host_dispatch_zoom_event(&h, &pinch))
	testing.expect_value(t, a.zoom_calls, 2)
	_ = menu_close(&h)

	// 4. Combined assertion: zoom + chrome dropdown + checked menu item all survive in
	//    driver inspect, inspect-role, and hit-test through the same augmented Frame.
	dd_opts := [1]dagda.Dropdown_Option{{info = {id = 50, role = "dd.opt"}, text = "100%"}}
	dropdowns := [1]dagda.Dropdown{{id = CZ_CHROME_ID, kind = .List, options = dd_opts[:], selected = dagda.Object_Id(50)}}
	checks := [1]dagda.Menu_Check{{id = CZ_MENU_ITEM_ID, checked = true}}
	h.app.dropdowns = dropdowns[:]
	h.app.menu_checks = checks[:]
	a.zoom.scale = 2.0
	a.zoom.pan = {0, 0}
	testing.expect(t, host_rebuild_frame(&h))
	defer {
		delete(h.dropdown_entries)
		delete(h.dropdown_options)
		delete(h.driver_menu_checks)
	}
	df := host_driver_frame(&h)^
	testing.expect(t, df.has_zoom && len(df.dropdowns) == 1 && len(df.menu_checks) == 1)
	rep_all, _ := driver.dispatch(df, nil, nil, `{"op":"inspect"}`)
	defer delete(rep_all)
	testing.expect(t, strings.contains(rep_all, `"dropdown":{"kind":"list"`))
	testing.expect(t, strings.contains(rep_all, `"checked":true`))
	rep_role, _ := driver.dispatch(df, nil, nil, `{"op":"inspect","role":"chrome.btn"}`)
	defer delete(rep_role)
	testing.expect(t, strings.contains(rep_role, `"dropdown":{"kind":"list"`))
	rep_hit_ch, _ := driver.dispatch(df, nil, nil, `{"op":"hit-test","x":100,"y":40}`)
	defer delete(rep_hit_ch)
	testing.expect(t, strings.contains(rep_hit_ch, `"id":1`))
}

@(test)
test_canvas_zoom_clipped_pan_moves_glyphs_and_pointer_caret :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: CZ_App
	n := copy(a.buf[:], "WWWW\nline2")
	a.text = string(a.buf[:n])
	a.chrome_ids = {CZ_CHROME_ID}
	a.editable = {CZ_FIELD_ID}
	multiline_ids := [1]dagda.Object_Id{CZ_FIELD_ID}
	spans := [1]dagda.Text_Style_Span{{start = 0, end = 4, style = {bold = true}}}
	styled := [1]dagda.Styled_Text_Entry{{id = CZ_FIELD_ID, spans = spans[:]}}
	// Place field so at 200% zoom it crosses both the left and top edges of region {100, 80, 600, 400}.
	a.zoom = {scale = 2.0, pan = {120, 70}, region = {100, 80, 600, 400}, chrome_ids = a.chrome_ids[:]}

	h: Host
	h.viewport = {800, 500}
	h.app = App{
		title                  = "Zoom pan regression",
		width                  = 800,
		height                 = 500,
		user_data              = &a,
		canvas                 = cz_canvas,
		canvas_zoom            = &a.zoom,
		text_edit              = {enabled = true, on_commit = cz_commit},
		editable_text_targets  = a.editable[:],
		multiline_text_targets = multiline_ids[:],
		styled_texts           = styled[:],
	}
	if !font_init(&h.font) {
		testing.expect(t, false, "font_init failed")
		return
	}
	defer {
		text_edit_destroy(&h.text_edit)
		delete(h.styled_texts)
		delete(h.styled_text_spans)
		delete(h.styled_text_aligns)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		font_destroy(&h.font)
	}

	testing.expect(t, host_rebuild_frame(&h))
	el0, ok0 := dagda.find(h.frame, CZ_FIELD_ID)
	testing.expect(t, ok0 && el0.zoomed)
	// Confirm the field is partially clipped on both left and top of zoom_clip_window.
	testing.expect(t, el0.bounds.x < h.frame.zoom_clip_window.x)
	testing.expect(t, el0.bounds.y < h.frame.zoom_clip_window.y)
	tx0, ty0, _ := text_edit_layout(h.frame, el0.bounds, el0.zoomed)
	mtx0, mty0, _, _, mvw0, _ := text_edit_multiline_layout(h.frame, el0.bounds, el0.zoomed)
	rich0, has_rich0 := dagda.styled_text_of(h.frame, CZ_FIELD_ID)
	testing.expect(t, has_rich0)
	sl0 := styled_text_layout_build(&h.font, h.frame, el0.bounds, el0.text, rich0, LABEL_TEXT_COLOR)
	defer styled_text_layout_destroy(&sl0)

	// Pan by (+10, +7.5) in canvas coords -> at scale 2.0, window bounds move by (-20, -15).
	a.zoom.pan.x += 10
	a.zoom.pan.y += 7.5
	testing.expect(t, host_rebuild_frame(&h))
	el1, ok1 := dagda.find(h.frame, CZ_FIELD_ID)
	testing.expect(t, ok1)
	testing.expect(t, math.abs((el1.bounds.x - el0.bounds.x) - (-20)) < 0.01)
	testing.expect(t, math.abs((el1.bounds.y - el0.bounds.y) - (-15)) < 0.01)

	tx1, ty1, _ := text_edit_layout(h.frame, el1.bounds, el1.zoomed)
	mtx1, mty1, _, _, mvw1, _ := text_edit_multiline_layout(h.frame, el1.bounds, el1.zoomed)
	rich1, _ := dagda.styled_text_of(h.frame, CZ_FIELD_ID)
	sl1 := styled_text_layout_build(&h.font, h.frame, el1.bounds, el1.text, rich1, LABEL_TEXT_COLOR)
	defer styled_text_layout_destroy(&sl1)

	// Single-line, multiline, and styled glyph origins all move by exact (-20, -15); view_w stays constant.
	testing.expect(t, math.abs((tx1 - tx0) - (-20)) < 0.01)
	testing.expect(t, math.abs((ty1 - ty0) - (-15)) < 0.01)
	testing.expect(t, math.abs((mtx1 - mtx0) - (-20)) < 0.01)
	testing.expect(t, math.abs((mty1 - mty0) - (-15)) < 0.01)
	testing.expect(t, math.abs(mvw1 - mvw0) < 0.01)
	testing.expect(t, math.abs((sl1.text_x - sl0.text_x) - (-20)) < 0.01)
	testing.expect(t, math.abs((sl1.first_line_y - sl0.first_line_y) - (-15)) < 0.01)

	// Now un-pan to 200% with plain single-line text "WWWW" and verify clicking between glyph 1 and 2
	// places the caret at byte 2, typing "|" yields "WW|WW", and caret X differs across offsets.
	h.app.styled_texts = nil
	h.app.multiline_text_targets = nil
	n2 := copy(a.buf[:], "WWWW")
	a.text = string(a.buf[:n2])
	a.zoom.pan = {0, 0}
	testing.expect(t, host_rebuild_frame(&h))
	el2, _ := dagda.find(h.frame, CZ_FIELD_ID)
	tx2, ty2, px2 := text_edit_layout(h.frame, el2.bounds, el2.zoomed)
	w_two := font_measure_width(&h.font, "WW", px2)

	// Click directly at the boundary after "WW" (tx2 + w_two).
	click: sdl.Event
	click.type = .MOUSE_BUTTON_DOWN
	click.button.button = sdl.BUTTON_LEFT
	click.button.down = true
	click.button.x = tx2 + w_two
	click.button.y = ty2 + px2 * 0.5
	testing.expect(t, host_dispatch_mouse_event(&h, &click))
	up := click
	up.type = .MOUSE_BUTTON_UP
	up.button.down = false
	testing.expect(t, host_dispatch_mouse_event(&h, &up))
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == CZ_FIELD_ID)
	testing.expect_value(t, h.text_edit.session.caret, 2)
	cx_at_2, _, _ := text_edit_caret_pos(&h.text_edit, &h.font, h.frame, el2.bounds, el2.text, false)

	// Type "|" -> must land between the second and third W -> "WW|WW".
	typed: sdl.Event
	typed.type = .TEXT_INPUT
	typed.text.text = "|"
	testing.expect(t, host_dispatch_text_event(&h, &typed))
	testing.expect_value(t, a.text, "WW|WW")
	el3, _ := dagda.find(h.frame, CZ_FIELD_ID)
	cx_at_3, _, _ := text_edit_caret_pos(&h.text_edit, &h.font, h.frame, el3.bounds, el3.text, false)
	testing.expect(t, cx_at_3 > cx_at_2)
}
