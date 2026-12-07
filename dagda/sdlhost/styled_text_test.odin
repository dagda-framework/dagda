#+test
package sdlhost

import "core:c"
import "core:math"
import "core:mem"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(private = "file")
ST_TEXT :: "Cafe\u0301 Big\nRight"

@(private = "package")
ST_Fixture :: struct {
	text:          string,
	editable:      bool,
	editable_ids:  [1]dagda.Object_Id,
	multiline_ids: [1]dagda.Object_Id,
	spans:         [3]dagda.Text_Style_Span,
	aligns:        [2]dagda.Text_Paragraph_Align,
	styled_list:   [1]dagda.Styled_Text_Entry,
	elements:      [1]dagda.Canvas_Element,
}

@(private = "package")
st_fixture_init :: proc(f: ^ST_Fixture, editable: bool) {
	// "Cafe\u0301" = bytes 0..6 ('C','a','f','e',0xCC,0x81), " Big" = bytes 6..10, '\n' = 10, "Right" = 11..16.
	f^ = {
		text          = ST_TEXT,
		editable      = editable,
		editable_ids  = {1},
		multiline_ids = {1},
		spans         = {
			{start = 0, end = 6, style = {bold = true, underline = true, font_size = 18, color = dagda.Color{255, 210, 90, 255}}},
			{start = 6, end = 10, style = {italic = true, font_size = 34, color = dagda.Color{110, 220, 255, 255}}},
			{start = 11, end = 16, style = {bold = true, italic = true, underline = true, font_size = 20, color = dagda.Color{255, 130, 120, 255}}},
		},
		aligns        = {
			{paragraph = 0, align = .Left},
			{paragraph = 1, align = .Right},
		},
	}
	f.styled_list[0] = {
		id               = 1,
		spans            = f.spans[:],
		paragraph_aligns = f.aligns[:],
	}
}

@(private = "package")
st_fixture_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	f := (^ST_Fixture)(user_data)
	f.elements[0] = {
		info   = {id = 1, role = "doc.body"},
		kind   = .Label,
		text   = f.text,
		bounds = {x = 20, y = 20, width = 440, height = 180},
	}
	return {size = {width = 480, height = 220}, elements = f.elements[:]}
}

@(test)
test_styled_text_resolution_invalid_ranges_and_alloc_failure :: proc(t: ^testing.T) {
	f: ST_Fixture
	st_fixture_init(&f, true)

	// Mix valid and invalid spans (mid-grapheme at 4 and 5, out-of-range, empty, NaN size).
	bad_and_good := [?]dagda.Text_Style_Span{
		{start = 0, end = 4, style = {bold = true}},     // INVALID: splits "e\u0301" (bytes 3..6)
		{start = 4, end = 6, style = {bold = true}},     // INVALID: mid-grapheme start
		{start = 0, end = 5, style = {bold = true}},     // INVALID: mid-UTF8 end
		{start = -1, end = 6, style = {bold = true}},    // INVALID: negative
		{start = 6, end = 6, style = {bold = true}},     // INVALID: empty
		{start = 6, end = 99, style = {bold = true}},    // INVALID: past end
		{start = 0, end = 6, style = {font_size = math.nan_f32()}}, // INVALID: NaN size only
		{start = 0, end = 6, style = {bold = true, font_size = 18}}, // VALID
	}
	aligns := [?]dagda.Text_Paragraph_Align{
		{paragraph = -1, align = .Center}, // INVALID
		{paragraph = 5, align = .Center},  // INVALID
		{paragraph = 1, align = .Right},   // VALID
	}
	f.styled_list[0] = {
		id               = 1,
		spans            = bad_and_good[:],
		paragraph_aligns = aligns[:],
	}

	h := Host{
		app = App{
			title                  = "Styled Resolution",
			width                  = 480,
			height                 = 220,
			user_data              = &f,
			canvas                 = st_fixture_canvas,
			text_edit              = {enabled = true},
			editable_text_targets  = f.editable_ids[:],
			multiline_text_targets = f.multiline_ids[:],
			styled_texts           = f.styled_list[:],
		},
		viewport = {width = 480, height = 220},
	}
	defer {
		delete(h.styled_texts)
		delete(h.styled_text_spans)
		delete(h.styled_text_aligns)
		delete(h.toggle_buttons)
		delete(h.label_styles)
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}

	testing.expect(t, host_rebuild_frame(&h))
	entry, ok := dagda.styled_text_of(h.frame, 1)
	testing.expect(t, ok)
	testing.expect_value(t, len(entry.spans), 1)
	testing.expect_value(t, entry.spans[0].start, 0)
	testing.expect_value(t, entry.spans[0].end, 6)
	testing.expect_value(t, len(entry.paragraph_aligns), 1)
	testing.expect_value(t, entry.paragraph_aligns[0].paragraph, 1)
	testing.expect_value(t, entry.paragraph_aligns[0].align, dagda.Label_H_Align.Right)

	// Allocation failure on styled_text_spans must fail the rebuild cleanly.
	h2 := Host{
		app      = h.app,
		viewport = {width = 480, height = 220},
	}
	h2.styled_text_spans.allocator = mem.nil_allocator()
	defer {
		delete(h2.styled_texts)
		delete(h2.styled_text_aligns)
		delete(h2.toggle_buttons)
		delete(h2.label_styles)
		dagda.frame_destroy(&h2.driver_frame)
		dagda.frame_destroy(&h2.frame)
	}
	testing.expect(t, !host_rebuild_frame(&h2))
	testing.expect(t, h2.frame.styled_texts == nil)
}

@(test)
test_styled_text_edit_vs_presentation_identical_pixels_1x_and_2x :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)

	for scale in ([?]i32{1, 2}) {
		w := c.int(480 * scale)
		ht := c.int(220 * scale)

		surf_edit := sdl.CreateSurface(w, ht, .RGBA32)
		surf_pres := sdl.CreateSurface(w, ht, .RGBA32)
		if !testing.expect(t, surf_edit != nil && surf_pres != nil) {
			if surf_edit != nil { sdl.DestroySurface(surf_edit) }
			if surf_pres != nil { sdl.DestroySurface(surf_pres) }
			return
		}
		defer sdl.DestroySurface(surf_edit)
		defer sdl.DestroySurface(surf_pres)

		r_edit := sdl.CreateSoftwareRenderer(surf_edit)
		r_pres := sdl.CreateSoftwareRenderer(surf_pres)
		if !testing.expect(t, r_edit != nil && r_pres != nil) {
			if r_edit != nil { sdl.DestroyRenderer(r_edit) }
			if r_pres != nil { sdl.DestroyRenderer(r_pres) }
			return
		}
		defer sdl.DestroyRenderer(r_edit)
		defer sdl.DestroyRenderer(r_pres)

		fe, fp: ST_Fixture
		st_fixture_init(&fe, true)
		st_fixture_init(&fp, false)

		he := Host{
			renderer = r_edit,
			app = App{
				title                  = "Edit",
				width                  = 480,
				height                 = 220,
				user_data              = &fe,
				canvas                 = st_fixture_canvas,
				text_edit              = {enabled = true},
				editable_text_targets  = fe.editable_ids[:],
				multiline_text_targets = fe.multiline_ids[:],
				styled_texts           = fe.styled_list[:],
			},
			viewport = {width = 480, height = 220},
		}
		hp := Host{
			renderer = r_pres,
			app = App{
				title        = "Present",
				width        = 480,
				height       = 220,
				user_data    = &fp,
				canvas       = st_fixture_canvas,
				styled_texts = fp.styled_list[:],
			},
			viewport = {width = 480, height = 220},
		}
		defer {
			font_destroy(&he.font)
			delete(he.styled_texts); delete(he.styled_text_spans); delete(he.styled_text_aligns)
			delete(he.toggle_buttons); delete(he.label_styles)
			text_edit_destroy(&he.text_edit)
			dagda.frame_destroy(&he.driver_frame); dagda.frame_destroy(&he.frame)

			font_destroy(&hp.font)
			delete(hp.styled_texts); delete(hp.styled_text_spans); delete(hp.styled_text_aligns)
			delete(hp.toggle_buttons); delete(hp.label_styles)
			dagda.frame_destroy(&hp.driver_frame); dagda.frame_destroy(&hp.frame)
		}

		if !testing.expect(t, font_init(&he.font) && font_init(&hp.font)) { return }
		testing.expect(t, host_rebuild_frame(&he) && host_rebuild_frame(&hp))

		host_draw(&he)
		sdl.FlushRenderer(r_edit)
		host_draw(&hp)
		sdl.FlushRenderer(r_pres)

		// Every single pixel across the entire 480x220 (at 1x) and 960x440 (at 2x)
		// surface must match bit-for-bit between Edit mode and Presentation mode!
		mismatches := 0
		gold_pixels := 0
		cyan_pixels := 0
		coral_right_pixels := 0
		for y in 0 ..< int(ht) {
			for x in 0 ..< int(w) {
				ce, cp: sdl.Color
				_ = sdl.ReadSurfacePixel(surf_edit, c.int(x), c.int(y), &ce.r, &ce.g, &ce.b, &ce.a)
				_ = sdl.ReadSurfacePixel(surf_pres, c.int(x), c.int(y), &cp.r, &cp.g, &cp.b, &cp.a)
				if ce != cp {
					mismatches += 1
				}
				if ce.r > 200 && ce.g > 170 && ce.b < 130 { gold_pixels += 1 }
				if ce.r < 140 && ce.g > 180 && ce.b > 210 { cyan_pixels += 1 }
				if x > int(w) / 2 && ce.r > 200 && ce.g < 160 && ce.b < 150 { coral_right_pixels += 1 }
			}
		}
		testing.expect_value(t, mismatches, 0)
		testing.expect(t, gold_pixels > 0)
		testing.expect(t, cyan_pixels > 0)
		testing.expect(t, coral_right_pixels > 0)
	}
}

@(test)
test_styled_text_hit_test_caret_selection_and_ime :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	f: ST_Fixture
	st_fixture_init(&f, true)

	h := Host{
		app = App{
			title                  = "Styled Interaction",
			width                  = 480,
			height                 = 220,
			user_data              = &f,
			canvas                 = st_fixture_canvas,
			text_edit              = {enabled = true},
			editable_text_targets  = f.editable_ids[:],
			multiline_text_targets = f.multiline_ids[:],
			styled_texts           = f.styled_list[:],
		},
		viewport = {width = 480, height = 220},
	}
	defer {
		font_destroy(&h.font)
		delete(h.styled_texts); delete(h.styled_text_spans); delete(h.styled_text_aligns)
		delete(h.toggle_buttons); delete(h.label_styles)
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame); dagda.frame_destroy(&h.frame)
	}
	if !testing.expect(t, font_init(&h.font)) { return }
	testing.expect(t, host_rebuild_frame(&h))

	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 1, h.app.editable_text_targets, h.app.multiline_text_targets))
	el, found := dagda.find(h.frame, 1)
	testing.expect(t, found)

	// 1. Caret geometry & click hit-test round-trip at every grapheme boundary,
	//    including before (3) and after (6) the decomposed "e\u0301" at the style boundary
	//    and on the right-aligned paragraph 1 (11..16).
	boundaries := [?]int{0, 1, 2, 3, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}
	prev_x: f32 = -1
	for off in boundaries {
		dagda.set_caret(&h.text_edit.session, el.text, off, false)
		cx, cy, cpx := text_edit_caret_pos(&h.text_edit, &h.font, h.frame, el.bounds, el.text, true)
		if off > 0 && off != 11 {
			testing.expect(t, cx > prev_x)
		}
		if off == 11 {
			// Paragraph 1 is Right-aligned, so its start X must be well to the right of paragraph 0's start X.
			testing.expect(t, cx > el.bounds.x + el.bounds.width * 0.5)
		}
		prev_x = cx
		// Click right at the caret position -> must hit this exact grapheme boundary!
		_ = text_edit_click_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 1, cx, h.app.editable_text_targets, false, cy + cpx * 0.5, h.app.multiline_text_targets)
		testing.expect_value(t, h.text_edit.session.caret, off)
	}

	// 2. Active IME preedit over a styled selection ("Big" at 7..10, Italic)
	//    inherits the insertion style at sel_start (#145) while keeping transient
	//    IME decorations (run.is_preedit) and moving the caret inside preedit.
	dagda.set_caret(&h.text_edit.session, el.text, 7, false)
	dagda.set_caret(&h.text_edit.session, el.text, 10, true)
	testing.expect_value(t, dagda.begin_composition(&h.text_edit.session, "kanji", 0, 5), dagda.Edit_Error.None)
	rich, has_rich := dagda.styled_text_of(h.frame, 1)
	testing.expect(t, has_rich)
	sel_s, sel_e := dagda.selection_bounds(&h.text_edit.session)
	layout := styled_text_layout_build(&h.font, h.frame, el.bounds, el.text, rich, LABEL_TEXT_COLOR, true, h.text_edit.session.preedit, sel_s, sel_e, text_edit_preedit_caret_bytes(&h.text_edit.session))
	defer styled_text_layout_destroy(&layout)

	found_preedit := false
	for run in layout.runs {
		if run.is_preedit {
			found_preedit = true
			testing.expect(t, !run.underline)
			testing.expect_value(t, run.style, Run_Face{style = .Italic})
		}
	}
	testing.expect(t, found_preedit)

	pre_cx, pre_cy, _ := text_edit_caret_pos(&h.text_edit, &h.font, h.frame, el.bounds, el.text, true)
	testing.expect(t, pre_cx > el.bounds.x && pre_cy >= el.bounds.y)
}

@(test)
test_styled_text_overflowing_aligned_scroll_home_end_hit_test_and_ime :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		testing.fail_now(t, "SDL_Init failed")
	}
	defer sdl.Quit()

	window := sdl.CreateWindow("Overflow Aligned Scroll", 480, 220, {})
	if window == nil {
		testing.fail_now(t, "SDL_CreateWindow failed")
	}
	defer sdl.DestroyWindow(window)

	// 100 'W' chars (~2200pt wide) in a 440pt field, plus a short second paragraph "hi".
	long_w: [103]u8
	for i in 0 ..< 100 { long_w[i] = 'W' }
	long_w[100] = '\n'
	long_w[101] = 'h'
	long_w[102] = 'i'
	text := string(long_w[:])

	for align in ([?]dagda.Label_H_Align{.Right, .Center}) {
		f: ST_Fixture
		st_fixture_init(&f, true)
		f.text = text
		f.aligns = {
			{paragraph = 0, align = align},
			{paragraph = 1, align = align},
		}
		f.styled_list[0] = {
			id               = 1,
			spans            = nil,
			paragraph_aligns = f.aligns[:],
		}

		h := Host{
			window     = window,
			ime_window = window,
			app = App{
				title                  = "Overflow Aligned",
				width                  = 480,
				height                 = 220,
				user_data              = &f,
				canvas                 = st_fixture_canvas,
				text_edit              = {enabled = true},
				editable_text_targets  = f.editable_ids[:],
				multiline_text_targets = f.multiline_ids[:],
				styled_texts           = f.styled_list[:],
			},
			viewport = {width = 480, height = 220},
		}
		defer {
			font_destroy(&h.font)
			delete(h.styled_texts); delete(h.styled_text_spans); delete(h.styled_text_aligns)
			delete(h.toggle_buttons); delete(h.label_styles)
			text_edit_destroy(&h.text_edit)
			dagda.frame_destroy(&h.driver_frame); dagda.frame_destroy(&h.frame)
		}
		if !testing.expect(t, font_init(&h.font)) { return }
		testing.expect(t, host_rebuild_frame(&h))
		testing.expect(t, text_edit_focus_id(&h.text_edit, window, &h.font, h.frame, h.app.text_edit, 1, h.app.editable_text_targets, h.app.multiline_text_targets))

		el, found := dagda.find(h.frame, 1)
		testing.expect(t, found)
		tx, _, _, _, view_w, _ := text_edit_multiline_layout(h.frame, el.bounds)

		// Check Home (0), End (100) of overflowing paragraph 0, and Home (101), End (103) of short paragraph 1.
		for target_off in ([?]int{0, 100, 101, 103}) {
			dagda.set_caret(&h.text_edit.session, el.text, target_off, false)
			text_edit_update_ime_area(&h.text_edit, window, &h.font, h.frame, h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets)
			cx, cy, cpx := text_edit_caret_pos(&h.text_edit, &h.font, h.frame, el.bounds, el.text, true)
			testing.expect(t, cx >= tx - 1 && cx <= tx + view_w + 1)

			// IME candidate area cursor must also lie inside the field width.
			area: sdl.Rect
			cursor: c.int
			testing.expect(t, sdl.GetTextInputArea(window, &area, &cursor))
			testing.expect(t, cursor >= 0 && cursor <= area.w)

			// Click hit-testing at the scrolled caret must land back on target_off!
			_ = text_edit_click_id(&h.text_edit, window, &h.font, h.frame, h.app.text_edit, 1, cx, h.app.editable_text_targets, false, cy + cpx * 0.5, h.app.multiline_text_targets)
			testing.expect_value(t, h.text_edit.session.caret, target_off)
		}
	}
}

@(test)
test_styled_text_preserves_label_style_defaults_on_partial_span :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	w, ht := c.int(480), c.int(220)
	surf_plain := sdl.CreateSurface(w, ht, .RGBA32)
	surf_under := sdl.CreateSurface(w, ht, .RGBA32)
	if !testing.expect(t, surf_plain != nil && surf_under != nil) {
		if surf_plain != nil { sdl.DestroySurface(surf_plain) }
		if surf_under != nil { sdl.DestroySurface(surf_under) }
		return
	}
	defer sdl.DestroySurface(surf_plain)
	defer sdl.DestroySurface(surf_under)

	r_plain := sdl.CreateSoftwareRenderer(surf_plain)
	r_under := sdl.CreateSoftwareRenderer(surf_under)
	if !testing.expect(t, r_plain != nil && r_under != nil) {
		if r_plain != nil { sdl.DestroyRenderer(r_plain) }
		if r_under != nil { sdl.DestroyRenderer(r_under) }
		return
	}
	defer sdl.DestroyRenderer(r_plain)
	defer sdl.DestroyRenderer(r_under)

	Label_Case :: struct {
		el:     [1]dagda.Canvas_Element,
		styles: [1]dagda.Label_Style_Entry,
		spans:  [1]dagda.Text_Style_Span,
		rich:   [1]dagda.Styled_Text_Entry,
	}
	make_canvas :: proc(ud: rawptr) -> dagda.Canvas {
		lc := (^Label_Case)(ud)
		lc.el[0] = {info = {id = 1, role = "title"}, kind = .Label, text = "TITLE", bounds = {x = 20, y = 20, width = 440, height = 180}}
		return {size = {width = 480, height = 220}, elements = lc.el[:]}
	}

	lc := Label_Case{
		styles = {{id = 1, style = {font_size = 48, align = .Center, valign = .Middle}}},
		spans  = {{start = 0, end = 1, style = {underline = true}}},
	}
	lc.rich[0] = {id = 1, spans = lc.spans[:]}

	hp := Host{
		renderer = r_plain,
		app = App{
			title        = "Plain 48pt Title",
			width        = 480,
			height       = 220,
			user_data    = &lc,
			canvas       = make_canvas,
			label_styles = lc.styles[:],
		},
		viewport = {width = 480, height = 220},
	}
	hu := Host{
		renderer = r_under,
		app = App{
			title        = "Underlined 48pt Title",
			width        = 480,
			height       = 220,
			user_data    = &lc,
			canvas       = make_canvas,
			label_styles = lc.styles[:],
			styled_texts = lc.rich[:],
		},
		viewport = {width = 480, height = 220},
	}
	defer {
		font_destroy(&hp.font)
		delete(hp.label_styles); delete(hp.toggle_buttons); delete(hp.styled_texts); delete(hp.styled_text_spans); delete(hp.styled_text_aligns)
		dagda.frame_destroy(&hp.driver_frame); dagda.frame_destroy(&hp.frame)

		font_destroy(&hu.font)
		delete(hu.label_styles); delete(hu.toggle_buttons); delete(hu.styled_texts); delete(hu.styled_text_spans); delete(hu.styled_text_aligns)
		dagda.frame_destroy(&hu.driver_frame); dagda.frame_destroy(&hu.frame)
	}
	if !testing.expect(t, font_init(&hp.font) && font_init(&hu.font)) { return }
	testing.expect(t, host_rebuild_frame(&hp) && host_rebuild_frame(&hu))
	host_draw(&hp); sdl.FlushRenderer(r_plain)
	host_draw(&hu); sdl.FlushRenderer(r_under)

	// Measure ink bounding box inside the label interior (x=24..456, y=24..y_limit).
	// Background fill is {31, 36, 47, 255}.
	ink_bounds :: proc(s: ^sdl.Surface, y_limit := 196) -> (x0, y0, x1, y1: int) {
		x0, y0, x1, y1 = 9999, 9999, -1, -1
		for y in 24 ..< y_limit {
			for x in 24 ..< 456 {
				px: sdl.Color
				_ = sdl.ReadSurfacePixel(s, c.int(x), c.int(y), &px.r, &px.g, &px.b, &px.a)
				if px.r > 60 || px.g > 65 || px.b > 80 {
					if x < x0 { x0 = x }
					if y < y0 { y0 = y }
					if x > x1 { x1 = x }
					if y > y1 { y1 = y }
				}
			}
		}
		return
	}

	px0, py0, px1, py1 := ink_bounds(surf_plain)
	// Glyph ink bounds (above the underline band) must match the unstyled 48pt centered TITLE bit-for-bit!
	gx0, gy0, gx1, gy1 := ink_bounds(surf_under, py1 + 1)
	_, _, _, uy1 := ink_bounds(surf_under)

	testing.expect(t, px0 > 140 && py0 > 70)
	testing.expect_value(t, gx0, px0)
	testing.expect_value(t, gy0, py0)
	testing.expect_value(t, gx1, px1)
	testing.expect_value(t, gy1, py1)
	testing.expect(t, uy1 > py1) // underline painted below baseline under 'T'
}
