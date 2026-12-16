#+test
package sdlhost

import "core:encoding/json"
import "core:math"
import "core:slice"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

@(private = "file")
FS_Test_App :: struct {
	elements:         [8]dagda.Canvas_Element,
	count:            int,
	editable:         [6]dagda.Object_Id,
	editable_count:   int,
	multiline:        [2]dagda.Object_Id,
	multiline_count:  int,
	field_styles:     [8]dagda.Field_Style,
	style_count:      int,
	masked:           [3]dagda.Masked_Field,
	masked_count:     int,
	selectable:       [2]dagda.Object_Id,
	selectable_count: int,
	label_styles:     [2]dagda.Label_Style_Entry,
	label_count:      int,
	popovers:         [1]dagda.Popover,
	popover_count:    int,
	measured_sizes:   [3]dagda.Size,
	measure_in_build: bool,
	canvas_size:      dagda.Size,
}

@(private = "file")
fs_canvas :: proc(ud: rawptr) -> dagda.Canvas {
	a := (^FS_Test_App)(ud)
	if a.measure_in_build {
		for i in 0 ..< min(3, a.count) {
			if sz, ok := measure_canvas_element(a.elements[i]); ok {
				a.measured_sizes[i] = sz
			}
		}
	}
	return {size = a.canvas_size, elements = a.elements[:a.count]}
}

@(private = "file")
fs_pixel_rgba :: proc(surface: ^sdl.Surface, x, y: int) -> [4]u8 {
	if surface == nil || x < 0 || y < 0 || x >= int(surface.w) || y >= int(surface.h) {
		return {}
	}
	row := ([^]u8)(surface.pixels)[y * int(surface.pitch):]
	base := x * 4
	return {row[base], row[base + 1], row[base + 2], row[base + 3]}
}

// fs_ink_vertical_span scans a sub-rect (in physical surface pixels) for pixels
// significantly brighter than the field background and returns (min_y, max_y, count).
@(private = "file")
fs_ink_vertical_span :: proc(surface: ^sdl.Surface, x0, y0, x1, y1: int, bg: [4]u8) -> (min_y, max_y, count: int) {
	min_y = max(int)
	max_y = -1
	for y in max(y0, 0) ..< min(y1, int(surface.h)) {
		for x in max(x0, 0) ..< min(x1, int(surface.w)) {
			p := fs_pixel_rgba(surface, x, y)
			diff := abs(int(p[0]) - int(bg[0])) + abs(int(p[1]) - int(bg[1])) + abs(int(p[2]) - int(bg[2]))
			if diff > 40 {
				min_y = min(min_y, y)
				max_y = max(max_y, y)
				count += 1
			}
		}
	}
	return
}

// fs_caret_column_span counts pixels matching the caret color near expected_x.
@(private = "file")
fs_caret_column_span :: proc(surface: ^sdl.Surface, x0, x1, y0, y1: int, caret_col: sdl.Color) -> (min_y, max_y, best_x, best_count: int) {
	best_x = -1
	for x in max(x0, 0) ..< min(x1, int(surface.w)) {
		lo := max(int)
		hi := -1
		cnt := 0
		for y in max(y0, 0) ..< min(y1, int(surface.h)) {
			p := fs_pixel_rgba(surface, x, y)
			if abs(int(p[0]) - int(caret_col.r)) <= 6 &&
			   abs(int(p[1]) - int(caret_col.g)) <= 6 &&
			   abs(int(p[2]) - int(caret_col.b)) <= 6 {
				lo = min(lo, y)
				hi = max(hi, y)
				cnt += 1
			}
		}
		if cnt > best_count {
			best_count = cnt
			best_x = x
			min_y = lo
			max_y = hi
		}
	}
	return
}

@(test)
test_field_styles_resolve_per_rebuild :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: FS_Test_App
	a.canvas_size = {500, 300}
	a.elements[0] = {info = {id = 0, role = "field.zero"}, kind = .Label, text = "Zero ID", bounds = {20, 20, 200, 36}}
	a.elements[1] = {info = {id = 1, role = "field.one"}, kind = .Label, text = "Editable", bounds = {20, 64, 200, 36}}
	a.elements[2] = {info = {id = 2, role = "label.readonly"}, kind = .Label, text = "Readonly", bounds = {20, 108, 200, 36}}
	a.elements[3] = {info = {id = 3, role = "btn.ok"}, kind = .Button, text = "OK", bounds = {20, 152, 120, 36}}
	a.count = 4
	a.editable = {0, 1, 0, 0, 0, 0}
	a.editable_count = 2
	a.field_styles = {
		{id = 0, font_size = 14},           // valid Object_Id(0)
		{id = 1, font_size = -5},           // invalid, skipped
		{id = 1, font_size = math.nan_f32()}, // invalid, skipped
		{id = 1, font_size = 32},           // first valid wins
		{id = 1, font_size = 18},           // duplicate, ignored
		{id = 2, font_size = 14},           // read-only label, ignored
		{id = 3, font_size = 14},           // button, ignored
		{id = 99, font_size = 14},          // missing element, ignored
	}
	a.style_count = 8

	h: Host
	h.viewport = a.canvas_size
	h.app = App{
		title                 = "Resolve Field Styles",
		width                 = 500,
		height                = 300,
		user_data             = &a,
		canvas                = fs_canvas,
		text_edit             = {enabled = true},
		editable_text_targets = a.editable[:a.editable_count],
		field_styles          = a.field_styles[:a.style_count],
	}
	defer {
		text_edit_destroy(&h.text_edit)
		host_destroy_window_resources(&h)
	}

	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, len(h.frame.field_styles), 2)

	sz0, ok0 := dagda.field_font_size_of(h.frame, 0)
	testing.expect(t, ok0 && sz0 == 14)

	sz1, ok1 := dagda.field_font_size_of(h.frame, 1)
	testing.expect(t, ok1 && sz1 == 32)

	_, ok2 := dagda.field_font_size_of(h.frame, 2)
	_, ok3 := dagda.field_font_size_of(h.frame, 3)
	_, ok99 := dagda.field_font_size_of(h.frame, 99)
	testing.expect(t, !ok2 && !ok3 && !ok99)

	// Clearing App.field_styles leaves h.frame.field_styles empty (zero work path).
	h.app.field_styles = nil
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, len(h.frame.field_styles), 0)
}

@(test)
test_field_font_size_layout_hit_test_scroll_and_caret :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: FS_Test_App
	a.canvas_size = {600, 420}
	sample := "Hello World 12345"
	a.elements[0] = {info = {id = 1, role = "f.14"}, kind = .Label, text = sample, bounds = {24, 20, 420, 32}}
	a.elements[1] = {info = {id = 2, role = "f.unset"}, kind = .Label, text = sample, bounds = {24, 62, 420, 44}}
	a.elements[2] = {info = {id = 3, role = "f.24"}, kind = .Label, text = sample, bounds = {24, 116, 420, 44}}
	a.elements[3] = {info = {id = 4, role = "f.32"}, kind = .Label, text = sample, bounds = {24, 170, 420, 56}}
	a.elements[4] = {info = {id = 5, role = "f.multi14"}, kind = .Label, text = "Alpha line\nBeta line\nGamma line", bounds = {24, 240, 260, 72}}
	a.elements[5] = {info = {id = 6, role = "f.scroll32"}, kind = .Label, text = "ABCDEFGHIJKLMNOPQRSTUVWXYZ", bounds = {24, 326, 200, 56}}
	a.count = 6
	a.editable = {1, 2, 3, 4, 5, 6}
	a.editable_count = 6
	a.multiline = {5, 0}
	a.multiline_count = 1
	a.field_styles[0] = {id = 1, font_size = 14}
	a.field_styles[1] = {id = 3, font_size = 24}
	a.field_styles[2] = {id = 4, font_size = 32}
	a.field_styles[3] = {id = 5, font_size = 14}
	a.field_styles[4] = {id = 6, font_size = 32}
	a.style_count = 5

	h: Host
	h.viewport = a.canvas_size
	h.app = App{
		title                  = "Field Font Size Geometry",
		width                  = 600,
		height                 = 420,
		user_data              = &a,
		canvas                 = fs_canvas,
		text_edit              = {enabled = true},
		editable_text_targets  = a.editable[:a.editable_count],
		multiline_text_targets = a.multiline[:a.multiline_count],
		field_styles           = a.field_styles[:a.style_count],
	}
	defer {
		text_edit_destroy(&h.text_edit)
		font_destroy(&h.font)
		host_destroy_window_resources(&h)
	}
	if !font_init(&h.font) {
		return
	}
	testing.expect(t, host_rebuild_frame(&h))

	e1, _ := dagda.find(h.frame, 1)
	e2, _ := dagda.find(h.frame, 2)
	e3, _ := dagda.find(h.frame, 3)
	e4, _ := dagda.find(h.frame, 4)
	e5, _ := dagda.find(h.frame, 5)
	e6, _ := dagda.find(h.frame, 6)

	// Layout: fixed horizontal padding (all start at x = 24 + 16 = 40), distinct px.
	tx1, ty1, px1 := text_edit_layout(h.frame, e1.bounds, false, e1.info.id, &h.font)
	tx2, ty2, px2 := text_edit_layout(h.frame, e2.bounds, false, e2.info.id, &h.font)
	tx3, ty3, px3 := text_edit_layout(h.frame, e3.bounds, false, e3.info.id, &h.font)
	tx4, ty4, px4 := text_edit_layout(h.frame, e4.bounds, false, e4.info.id, &h.font)
	testing.expect_value(t, px1, f32(14))
	testing.expect_value(t, px2, f32(24))
	testing.expect_value(t, px3, f32(24))
	testing.expect_value(t, px4, f32(32))
	testing.expect_value(t, tx1, f32(40))
	testing.expect_value(t, tx2, f32(40))
	testing.expect_value(t, tx3, f32(40))
	testing.expect_value(t, tx4, f32(40))
	testing.expect_value(t, ty1, optical_text_y(&h.font, e1.bounds, 14))
	testing.expect_value(t, ty2 - e2.bounds.y, ty3 - e3.bounds.y)
	testing.expect_value(t, ty4, optical_text_y(&h.font, e4.bounds, 32))

	// Caret positions at end of identical text scale strictly: cx1 < cx2 == cx3 < cx4.
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 1, h.app.editable_text_targets, h.app.multiline_text_targets))
	cx1, cy1, cpx1 := text_edit_caret_pos(&h.text_edit, &h.font, h.frame, e1.bounds, e1.text, false)
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 2, h.app.editable_text_targets, h.app.multiline_text_targets))
	cx2, _, cpx2 := text_edit_caret_pos(&h.text_edit, &h.font, h.frame, e2.bounds, e2.text, false)
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 3, h.app.editable_text_targets, h.app.multiline_text_targets))
	cx3, _, cpx3 := text_edit_caret_pos(&h.text_edit, &h.font, h.frame, e3.bounds, e3.text, false)
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 4, h.app.editable_text_targets, h.app.multiline_text_targets))
	cx4, cy4, cpx4 := text_edit_caret_pos(&h.text_edit, &h.font, h.frame, e4.bounds, e4.text, false)

	testing.expect_value(t, cpx1, f32(14))
	testing.expect_value(t, cpx2, f32(24))
	testing.expect_value(t, cpx3, f32(24))
	testing.expect_value(t, cpx4, f32(32))
	testing.expect_value(t, cy1, ty1)
	testing.expect_value(t, cy4, ty4)
	testing.expect(t, cx1 < cx2)
	testing.expect(t, abs(cx2 - cx3) < 0.01)
	testing.expect(t, cx3 < cx4)

	// Click hit-testing at "Hello" end lands at offset 5 on both 14 px and 32 px fields.
	w14_hello := font_measure_width(&h.font, "Hello", 14)
	w32_hello := font_measure_width(&h.font, "Hello", 32)
	testing.expect(t, w14_hello < w32_hello)
	_ = text_edit_click_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 1, tx1 + w14_hello, h.app.editable_text_targets, false, ty1 + 7, h.app.multiline_text_targets)
	testing.expect_value(t, h.text_edit.session.caret, 5)
	_ = text_edit_click_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 4, tx4 + w32_hello, h.app.editable_text_targets, false, ty4 + 16, h.app.multiline_text_targets)
	testing.expect_value(t, h.text_edit.session.caret, 5)

	// Drag selection at 32 px from offset 0 to "Hello" end selects [0, 5).
	started, _ := text_edit_press_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 4, tx4, h.app.editable_text_targets, false, ty4 + 16, h.app.multiline_text_targets)
	testing.expect(t, started)
	_ = text_edit_drag_move(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, tx4 + w32_hello, h.app.editable_text_targets, ty4 + 16, h.app.multiline_text_targets)
	text_edit_drag_end(&h.text_edit)
	sel_s, sel_e := dagda.selection_bounds(&h.text_edit.session)
	testing.expect_value(t, sel_s, 0)
	testing.expect_value(t, sel_e, 5)

	// Multiline 14 px: line_h = ceil(14 * 1.35) = 19; clicking line 2 lands on "Beta line", vertical move works.
	mtx, mty, mpx, line_h, _, _ := text_edit_multiline_layout(h.frame, e5.bounds, false, e5.info.id)
	testing.expect_value(t, mpx, f32(14))
	testing.expect_value(t, line_h, f32(19))
	testing.expect_value(t, mtx, f32(40))
	_ = text_edit_click_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 5, mtx + font_measure_width(&h.font, "Beta", 14), h.app.editable_text_targets, false, mty + line_h + 7, h.app.multiline_text_targets)
	testing.expect_value(t, h.text_edit.session.caret, len("Alpha line\nBeta"))
	testing.expect(t, text_edit_move_vertical(&h.text_edit, &h.font, h.frame, e5.bounds, e5.text, 1, false))
	testing.expect(t, h.text_edit.session.caret > len("Alpha line\nBeta line\n"))

	// Horizontal scrolling on 32 px field: overflowing text scrolls to keep end caret inside view_w.
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 6, h.app.editable_text_targets, h.app.multiline_text_targets))
	sx6 := text_edit_scroll_x(&h.text_edit, 6)
	testing.expect(t, sx6 > 0)
	cx6, _, _ := text_edit_caret_pos(&h.text_edit, &h.font, h.frame, e6.bounds, e6.text, false)
	tx6, _, _ := text_edit_layout(h.frame, e6.bounds, false, e6.info.id)
	vw6 := text_edit_view_width(h.frame, e6.bounds, false)
	testing.expect(t, cx6 >= tx6 && cx6 <= tx6 + vw6 + 0.5)

	// Canvas scaling (0.5x): explicit 14 px scales by canvas_scale (7 px), while unset clamps to 12 px.
	h.viewport = {300, 210}
	testing.expect(t, host_rebuild_frame(&h))
	e1s, _ := dagda.find(h.frame, 1)
	e2s, _ := dagda.find(h.frame, 2)
	_, _, px1_half := text_edit_layout(h.frame, e1s.bounds, false, e1s.info.id)
	_, _, px2_half := text_edit_layout(h.frame, e2s.bounds, false, e2s.info.id)
	testing.expect_value(t, px1_half, f32(7))
	testing.expect_value(t, px2_half, f32(12))
}

@(test)
test_field_font_size_pixels_1x_and_2x :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	render_fields :: proc(t: ^testing.T, with_explicit_24: bool, scale: int) -> (bytes: []u8, spans: [3][2]int, caret_spans: [3][3]int, ok: bool) {
		a: FS_Test_App
		a.canvas_size = {500, 220}
		a.elements[0] = {info = {id = 1, role = "f.14"}, kind = .Label, text = "Hgp", bounds = {20, 16, 440, 36}}
		a.elements[1] = {info = {id = 2, role = "f.24"}, kind = .Label, text = "Hgp", bounds = {20, 64, 440, 48}}
		a.elements[2] = {info = {id = 3, role = "f.32"}, kind = .Label, text = "Hgp", bounds = {20, 124, 440, 64}}
		a.count = 3
		a.editable = {1, 2, 3, 0, 0, 0}
		a.editable_count = 3
		if with_explicit_24 {
			a.field_styles[0] = {id = 1, font_size = 14}
			a.field_styles[1] = {id = 2, font_size = 24}
			a.field_styles[2] = {id = 3, font_size = 32}
			a.style_count = 3
		} else {
			a.field_styles[0] = {id = 1, font_size = 14}
			a.field_styles[1] = {id = 3, font_size = 32}
			a.style_count = 2
		}

		surf := sdl.CreateSurface(i32(500 * scale), i32(220 * scale), .RGBA32)
		if surf == nil {
			return nil, {}, {}, false
		}
		defer sdl.DestroySurface(surf)
		h: Host
		h.viewport = a.canvas_size
		h.renderer = sdl.CreateSoftwareRenderer(surf)
		if h.renderer == nil {
			return nil, {}, {}, false
		}
		h.app = App{
			title                 = "Field Pixels",
			width                 = 500,
			height                = 220,
			user_data             = &a,
			canvas                = fs_canvas,
			text_edit             = {enabled = true},
			editable_text_targets = a.editable[:a.editable_count],
			field_styles          = a.field_styles[:a.style_count],
		}
		defer {
			text_edit_destroy(&h.text_edit)
			font_destroy(&h.font)
			host_destroy_window_resources(&h)
		}
		if !font_init(&h.font) {
			return nil, {}, {}, false
		}
		testing.expect(t, host_rebuild_frame(&h))

		// Measure glyph vertical spans unfocused first, then caret spans for each focused field.
		host_draw(&h)
		_ = sdl.RenderPresent(h.renderer)

		bg := [4]u8{31, 36, 47, 255}
		for i in 0 ..< 3 {
			el, _ := dagda.find(h.frame, dagda.Object_Id(i + 1))
			x0 := int((el.bounds.x + 6) * f32(scale))
			x1 := int((el.bounds.x + el.bounds.width - 6) * f32(scale))
			y0 := int((el.bounds.y + 3) * f32(scale))
			y1 := int((el.bounds.y + el.bounds.height - 3) * f32(scale))
			lo, hi, cnt := fs_ink_vertical_span(surf, x0, y0, x1, y1, bg)
			testing.expect(t, cnt > 0)
			spans[i] = {lo, hi}
		}

		// Snapshot unfocused bytes (row 2 is 24 px explicit vs unset).
		total := int(surf.h) * int(surf.pitch)
		bytes = make([]u8, total)
		copy(bytes, ([^]u8)(surf.pixels)[:total])

		// Now focus each field in turn and verify painted caret X & height match text_edit_caret_pos.
		caret_col := editing_field_palette(host_editing_colors(&h), LABEL_TEXT_COLOR, {34, 41, 56, 255}, {}).caret
		for i in 0 ..< 3 {
			id := dagda.Object_Id(i + 1)
			el, _ := dagda.find(h.frame, id)
			testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, id, h.app.editable_text_targets))
			h.caret_blink.hidden = false
			host_draw(&h)
			_ = sdl.RenderPresent(h.renderer)
			cx, cy, px := text_edit_caret_pos(&h.text_edit, &h.font, h.frame, el.bounds, el.text, false)
			testing.expect_value(t, cy, optical_text_y(&h.font, el.bounds, px, scale_y = f32(scale)))
			exp_x := int(math.round(cx * f32(scale)))
			lo, hi, bx, cnt := fs_caret_column_span(surf, exp_x - 2 * scale, exp_x + 2 * scale + 1, int(el.bounds.y * f32(scale)), int((el.bounds.y + el.bounds.height) * f32(scale)), caret_col)
			testing.expect(t, cnt > 0)
			exp_h := int(math.round((px + 6) * f32(scale)))
			got_h := hi - lo + 1
			testing.expect(t, abs(bx - exp_x) <= scale)
			testing.expect(t, abs(got_h - exp_h) <= scale)
			testing.expect(t, abs(lo - int(math.round((cy - 3) * f32(scale)))) <= scale)
			caret_spans[i] = {bx, lo, hi}
		}
		return bytes, spans, caret_spans, true
	}

	for scale in ([?]int{1, 2}) {
		b_unset, spans_u, carets_u, ok_u := render_fields(t, false, scale)
		defer delete(b_unset)
		b_exp, spans_e, carets_e, ok_e := render_fields(t, true, scale)
		defer delete(b_exp)
		if !ok_u || !ok_e {
			return
		}
		// Unset 24 px and explicit 24 px paint byte-identically at both 1x and 2x.
		testing.expect(t, slice.equal(b_unset, b_exp))
		testing.expect_value(t, carets_u, carets_e)

		// Glyph vertical height grows monotonically: 14 < 24 < 32.
		h14 := spans_u[0][1] - spans_u[0][0] + 1
		h24 := spans_u[1][1] - spans_u[1][0] + 1
		h32 := spans_u[2][1] - spans_u[2][0] + 1
		testing.expect(t, h14 > 0 && h14 < h24 && h24 < h32)

		// Caret X for identical text grows monotonically: 14 < 24 < 32.
		testing.expect(t, carets_u[0][0] < carets_u[1][0] && carets_u[1][0] < carets_u[2][0])
	}
}

@(test)
test_field_font_size_masked_bullets_caret_and_selection :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: FS_Test_App
	a.canvas_size = {500, 220}
	secret := "S3cr3t!"
	a.elements[0] = {info = {id = 1, role = "pw.14"}, kind = .Label, text = secret, bounds = {20, 16, 440, 36}}
	a.elements[1] = {info = {id = 2, role = "pw.24"}, kind = .Label, text = secret, bounds = {20, 64, 440, 48}}
	a.elements[2] = {info = {id = 3, role = "pw.32"}, kind = .Label, text = secret, bounds = {20, 124, 440, 64}}
	a.count = 3
	a.editable = {1, 2, 3, 0, 0, 0}
	a.editable_count = 3
	a.field_styles[0] = {id = 1, font_size = 14}
	a.field_styles[1] = {id = 3, font_size = 32}
	a.style_count = 2
	a.masked = {
		{id = 1, revealed = false},
		{id = 2, revealed = false},
		{id = 3, revealed = false},
	}
	a.masked_count = 3

	surf := sdl.CreateSurface(500, 220, .RGBA32)
	if !testing.expect(t, surf != nil) {
		return
	}
	defer sdl.DestroySurface(surf)

	h: Host
	h.viewport = a.canvas_size
	h.renderer = sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, h.renderer != nil) {
		return
	}
	h.app = App{
		title                 = "Masked Font Size",
		width                 = 500,
		height                = 220,
		user_data             = &a,
		canvas                = fs_canvas,
		text_edit             = {enabled = true},
		editable_text_targets = a.editable[:a.editable_count],
		field_styles          = a.field_styles[:a.style_count],
		masked_fields         = a.masked[:a.masked_count],
	}
	defer {
		text_edit_destroy(&h.text_edit)
		font_destroy(&h.font)
		host_destroy_window_resources(&h)
	}
	if !font_init(&h.font) {
		return
	}
	testing.expect(t, host_rebuild_frame(&h))

	// Paint unfocused masked fields: bullet bounding height grows 14 < 24 < 32.
	host_draw(&h)
	_ = sdl.RenderPresent(h.renderer)
	bg := [4]u8{31, 36, 47, 255}
	heights: [3]int
	for i in 0 ..< 3 {
		el, _ := dagda.find(h.frame, dagda.Object_Id(i + 1))
		lo, hi, cnt := fs_ink_vertical_span(surf, int(el.bounds.x + 6), int(el.bounds.y + 3), int(el.bounds.x + el.bounds.width - 6), int(el.bounds.y + el.bounds.height - 3), bg)
		testing.expect(t, cnt > 0)
		heights[i] = hi - lo + 1
	}
	testing.expect(t, heights[0] > 0 && heights[0] < heights[1] && heights[1] < heights[2])

	// Focus each masked field: caret X matches bullet advance at its font_size, and hit-testing lands at bullet 3.
	cx_vals: [3]f32
	exp_px := [3]f32{14, 24, 32}
	for i in 0 ..< 3 {
		id := dagda.Object_Id(i + 1)
		el, _ := dagda.find(h.frame, id)
		testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, id, h.app.editable_text_targets))
		cx, _, px := text_edit_caret_pos(&h.text_edit, &h.font, h.frame, el.bounds, el.text, false)
		testing.expect_value(t, px, exp_px[i])
		cx_vals[i] = cx

		// Click after 3 bullets -> offset 3.
		tx, ty, _ := text_edit_layout(h.frame, el.bounds, false, id, &h.font)
		three_bullets_w := font_measure_width(&h.font, "•••", exp_px[i])
		_ = text_edit_click_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, id, tx + three_bullets_w, h.app.editable_text_targets, false, ty + exp_px[i] * 0.5)
		testing.expect_value(t, h.text_edit.session.caret, 3)

		// Select all and render: selection highlight spans caret_h = px + 6.
		dagda.select_all(&h.text_edit.session, el.text)
		host_draw(&h)
		_ = sdl.RenderPresent(h.renderer)
		sel_col := editing_field_palette(host_editing_colors(&h), LABEL_TEXT_COLOR, {34, 41, 56, 255}, {}).selection
		lo, hi, _, cnt := fs_caret_column_span(surf, int(tx + 2), int(tx + three_bullets_w), int(el.bounds.y + 2), int(el.bounds.y + el.bounds.height - 2), sel_col)
		testing.expect(t, cnt > 0)
		testing.expect(t, abs((hi - lo + 1) - int(exp_px[i] + 6)) <= 2)
	}
	testing.expect(t, cx_vals[0] < cx_vals[1] && cx_vals[1] < cx_vals[2])
}

@(test)
test_field_font_size_ime_area_and_driver_op :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	defer sdl.Quit()
	win := sdl.CreateWindow("field-ime", 600, 320, {.HIDDEN})
	if !testing.expect(t, win != nil) {
		return
	}
	defer sdl.DestroyWindow(win)

	a: FS_Test_App
	a.canvas_size = {600, 320}
	a.elements[0] = {info = {id = 1, role = "f.14"}, kind = .Label, text = "Hello", bounds = {24, 20, 400, 36}}
	a.elements[1] = {info = {id = 2, role = "f.24"}, kind = .Label, text = "Hello", bounds = {24, 70, 400, 48}}
	a.elements[2] = {info = {id = 3, role = "f.32"}, kind = .Label, text = "Hello", bounds = {24, 132, 400, 64}}
	a.elements[3] = {info = {id = 4, role = "f.m14"}, kind = .Label, text = "Line1\nLine2", bounds = {24, 210, 400, 80}}
	a.count = 4
	a.editable = {1, 2, 3, 4, 0, 0}
	a.editable_count = 4
	a.multiline = {4, 0}
	a.multiline_count = 1
	a.field_styles[0] = {id = 1, font_size = 14}
	a.field_styles[1] = {id = 3, font_size = 32}
	a.field_styles[2] = {id = 4, font_size = 14}
	a.style_count = 3

	h: Host
	h.viewport = a.canvas_size
	h.window = win
	h.ime_window = win
	h.app = App{
		title                  = "IME Field Size",
		width                  = 600,
		height                 = 320,
		user_data              = &a,
		canvas                 = fs_canvas,
		text_edit              = {enabled = true},
		editable_text_targets  = a.editable[:a.editable_count],
		multiline_text_targets = a.multiline[:a.multiline_count],
		field_styles           = a.field_styles[:a.style_count],
	}
	defer {
		text_edit_destroy(&h.text_edit)
		font_destroy(&h.font)
		host_destroy_window_resources(&h)
	}
	if !font_init(&h.font) {
		return
	}
	testing.expect(t, host_rebuild_frame(&h))

	query_ime_driver :: proc(t: ^testing.T, h: ^Host) -> (active: bool, field_id: int, composing: bool, x, y, w, ht, cursor: int) {
		req, ok := driver.parse_request(`{"op":"ime-area"}`)
		testing.expect(t, ok)
		defer driver.request_destroy(&req)
		reply, applied := host_ime_area_op(h, h.frame, req)
		defer delete(reply)
		testing.expect(t, !applied)
		val, err := json.parse_string(reply)
		testing.expect(t, err == .None)
		defer json.destroy_value(val)
		obj := val.(json.Object)
		testing.expect(t, obj["ok"].(json.Boolean))
		active = obj["active"].(json.Boolean)
		if active {
			field_id = int(obj["field_id"].(json.Float))
			composing = obj["composing"].(json.Boolean)
		}
		x = int(obj["x"].(json.Float))
		y = int(obj["y"].(json.Float))
		w = int(obj["width"].(json.Float))
		ht = int(obj["height"].(json.Float))
		cursor = int(obj["cursor"].(json.Float))
		return
	}

	// Test narrow (Cocoa) IME mode: candidate band height matches px + 6 and x + cursor == round(caret_x).
	prev_override := ime_area_narrow_override
	defer { ime_area_narrow_override = prev_override }
	ime_area_narrow_override = true

	prev_x := 0
	exp_px := [3]f32{14, 24, 32}
	for i in 0 ..< 3 {
		id := dagda.Object_Id(i + 1)
		el, _ := dagda.find(h.frame, id)
		testing.expect(t, text_edit_focus_id(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, id, h.app.editable_text_targets, h.app.multiline_text_targets))
		cx, cy, px := text_edit_caret_pos(&h.text_edit, &h.font, h.frame, el.bounds, el.text, false)
		testing.expect_value(t, px, exp_px[i])
		active, fid, comp, ix, iy, _, ih, ic := query_ime_driver(t, &h)
		testing.expect(t, active && fid == int(id) && !comp)
		testing.expect_value(t, ih, int(exp_px[i] + 6))
		testing.expect(t, abs((ix + ic) - int(math.round(cx))) <= 1)
		testing.expect(t, abs(iy - int(math.floor(cy - 3))) <= 1)
		if i > 0 {
			testing.expect(t, ix + ic > prev_x)
		}
		prev_x = ix + ic
	}

	// Test wide IME mode on multiline 14 px field with active preedit.
	ime_area_narrow_override = false
	el4, _ := dagda.find(h.frame, 4)
	testing.expect(t, text_edit_focus_id(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, 4, h.app.editable_text_targets, h.app.multiline_text_targets))
	_ = dagda.begin_composition(&h.text_edit.session, "ab", 0, 2)
	text_edit_update_ime_area(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets)
	cx4, cy4, px4 := text_edit_caret_pos(&h.text_edit, &h.font, h.frame, el4.bounds, el4.text, true)
	testing.expect_value(t, px4, f32(14))
	active, fid, comp, ix, iy, _, ih, ic := query_ime_driver(t, &h)
	testing.expect(t, active && fid == 4 && comp)
	testing.expect_value(t, ih, 20)
	testing.expect(t, abs((ix + ic) - int(math.round(cx4))) <= 1)
	testing.expect(t, abs(iy - int(math.floor(cy4 - 3))) <= 1)
}

@(test)
test_field_font_size_popover_caret_anchor_and_selectable_labels :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: FS_Test_App
	a.canvas_size = {600, 360}
	a.elements[0] = {info = {id = 1, role = "field.14"}, kind = .Label, text = "Hello @al", bounds = {24, 24, 380, 34}}
	a.elements[1] = {info = {id = 2, role = "field.32"}, kind = .Label, text = "Hello @al", bounds = {24, 72, 380, 56}}
	a.elements[2] = {info = {id = 3, role = "label.sel"}, kind = .Label, text = "Selectable copy", bounds = {24, 144, 380, 36}}
	a.elements[3] = {info = {id = 100, role = "pop.row"}, kind = .Button, text = "Alice", bounds = {0, 0, 140, 28}}
	a.count = 4
	a.editable = {1, 2, 0, 0, 0, 0}
	a.editable_count = 2
	a.field_styles[0] = {id = 1, font_size = 14}
	a.field_styles[1] = {id = 2, font_size = 32}
	a.field_styles[2] = {id = 3, font_size = 40} // must be ignored on read-only selectable label
	a.style_count = 3
	a.selectable = {3, 0}
	a.selectable_count = 1
	a.label_styles = {
		{id = 3, style = {font_size = 16, align = .Left}},
		{},
	}
	a.label_count = 1
	pop_items := [1]dagda.Object_Id{100}
	a.popovers[0] = {
		info      = {id = 90, role = "pop.mentions"},
		anchor    = .Caret,
		anchor_id = 1,
		size      = {160, 44},
		content   = pop_items[:],
		items     = pop_items[:],
	}
	a.popover_count = 1

	on_pop :: proc(_: rawptr, _: Popover_Event) -> bool { return false }
	h: Host
	h.viewport = a.canvas_size
	h.app = App{
		title                   = "Popover and Selectable",
		width                   = 600,
		height                  = 360,
		user_data               = &a,
		canvas                  = fs_canvas,
		text_edit               = {enabled = true},
		editable_text_targets   = a.editable[:a.editable_count],
		field_styles            = a.field_styles[:a.style_count],
		selectable_text_targets = a.selectable[:a.selectable_count],
		label_styles            = a.label_styles[:a.label_count],
		popovers                = a.popovers[:a.popover_count],
		on_popover              = on_pop,
	}
	defer {
		text_edit_destroy(&h.text_edit)
		font_destroy(&h.font)
		host_destroy_window_resources(&h)
	}
	if !font_init(&h.font) {
		return
	}
	testing.expect(t, host_rebuild_frame(&h))

	// Focus the 14 px field and rebuild so the caret popover opens at the 14 px caret band.
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 1, h.app.editable_text_targets))
	testing.expect(t, host_rebuild_frame(&h))
	pop14, ok14 := dagda.popover_of(h.frame, 90)
	testing.expect(t, ok14)
	f1, _ := dagda.find(h.frame, 1)
	cx14, cy14, px14 := text_edit_caret_pos(&h.text_edit, &h.font, h.frame, f1.bounds, f1.text, false)
	testing.expect_value(t, px14, f32(14))
	testing.expect_value(t, pop14.anchor_rect, dagda.Rect{cx14, cy14 - 3, TEXT_EDIT_CARET_WIDTH, 20})
	testing.expect_value(t, pop14.bounds.y, math.round(cy14 - 3 + 20 + POPOVER_GAP))

	// Switch popover anchor to the 32 px field: anchor_rect moves right and grows to height 38.
	a.popovers[0].anchor_id = 2
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 2, h.app.editable_text_targets))
	testing.expect(t, host_rebuild_frame(&h))
	pop32, ok32 := dagda.popover_of(h.frame, 90)
	testing.expect(t, ok32)
	f2, _ := dagda.find(h.frame, 2)
	cx32, cy32, px32 := text_edit_caret_pos(&h.text_edit, &h.font, h.frame, f2.bounds, f2.text, false)
	testing.expect_value(t, px32, f32(32))
	testing.expect_value(t, pop32.anchor_rect, dagda.Rect{cx32, cy32 - 3, TEXT_EDIT_CARET_WIDTH, 38})
	testing.expect(t, pop32.anchor_rect.x > pop14.anchor_rect.x)

	// Selectable read-only label ignores field_styles and keeps its 16 px Label_Style and selection.
	_, has_fs3 := dagda.field_font_size_of(h.frame, 3)
	testing.expect(t, !has_fs3)
	ls3 := dagda.label_style_of(h.frame, 3)
	ls3_sz, has_ls3 := dagda.label_style_font_size(ls3)
	testing.expect(t, has_ls3 && ls3_sz == 16)
	testing.expect_value(t, host_apply_label_selection(&h, 3, 0, 3, 10), Text_Select_Result.Ok)
	sel_text, ok_sel := label_sel_selected_text(&h)
	defer if ok_sel { delete(sel_text) }
	testing.expect(t, ok_sel && sel_text == "Selectable")
}

@(test)
test_field_font_size_audit_and_measure_canvas_element :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: FS_Test_App
	a.canvas_size = {500, 260}
	a.elements[0] = {info = {id = 1, role = "f.14"}, kind = .Label, text = "Compact field", bounds = {20, 20, 400, 36}}
	a.elements[1] = {info = {id = 2, role = "f.24"}, kind = .Label, text = "Compact field", bounds = {20, 68, 400, 48}}
	a.elements[2] = {info = {id = 3, role = "f.32"}, kind = .Label, text = "Compact field", bounds = {20, 128, 400, 64}}
	a.elements[3] = {info = {id = 4, role = "f.masked14"}, kind = .Label, text = "Secret", bounds = {20, 204, 400, 36}}
	a.count = 4
	a.editable = {1, 2, 3, 4, 0, 0}
	a.editable_count = 4
	a.field_styles[0] = {id = 1, font_size = 14}
	a.field_styles[1] = {id = 3, font_size = 32}
	a.field_styles[2] = {id = 4, font_size = 14}
	a.style_count = 3
	a.masked = {{id = 4, revealed = false}, {}, {}}
	a.masked_count = 1
	a.measure_in_build = true

	h: Host
	h.viewport = a.canvas_size
	h.app = App{
		title                 = "Audit and Measure",
		width                 = 500,
		height                = 260,
		user_data             = &a,
		canvas                = fs_canvas,
		text_edit             = {enabled = true},
		editable_text_targets = a.editable[:a.editable_count],
		field_styles          = a.field_styles[:a.style_count],
		masked_fields         = a.masked[:a.masked_count],
	}
	defer {
		text_edit_destroy(&h.text_edit)
		font_destroy(&h.font)
		host_destroy_window_resources(&h)
	}
	if !font_init(&h.font) {
		return
	}
	testing.expect(t, host_rebuild_frame(&h))

	// measure_canvas_element sizes fields according to Field_Style.font_size.
	testing.expect(t, a.measured_sizes[0].width > 0 && a.measured_sizes[0].width < a.measured_sizes[1].width && a.measured_sizes[1].width < a.measured_sizes[2].width)
	testing.expect(t, a.measured_sizes[0].height < a.measured_sizes[1].height && a.measured_sizes[1].height < a.measured_sizes[2].height)

	// host_text_audit (dagda verify) measures each field at its configured font_size.
	clip := dagda.Rect{0, 0, 500, 260}
	exp_px := [4]f32{14, 24, 32, 14}
	audits: [4]Text_Audit
	for i in 0 ..< 4 {
		el, _ := dagda.find(h.frame, dagda.Object_Id(i + 1))
		au, ok := host_text_audit(&h, el, {visible = true, clip = clip})
		testing.expect(t, ok)
		testing.expect_value(t, au.px, exp_px[i])
		testing.expect_value(t, au.text.height, exp_px[i])
		audits[i] = au
	}
	testing.expect(t, audits[0].text.width < audits[1].text.width && audits[1].text.width < audits[2].text.width)
	// Masked 14 px audit measures 6 bullets at 14 px.
	testing.expect(t, abs(audits[3].text.width - font_measure_width(&h.font, "••••••", 14)) < 0.01)
}
