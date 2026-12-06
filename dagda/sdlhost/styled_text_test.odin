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

@(private = "file")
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

@(private = "file")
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

@(private = "file")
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

	// 2. Active IME preedit over a styled selection ("Big" at 7..10) keeps transient
	//    IME decorations separate from document styles and moves caret inside preedit.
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
			testing.expect_value(t, run.style, Font_Style_Face.Regular)
		}
	}
	testing.expect(t, found_preedit)

	pre_cx, pre_cy, _ := text_edit_caret_pos(&h.text_edit, &h.font, h.frame, el.bounds, el.text, true)
	testing.expect(t, pre_cx > el.bounds.x && pre_cy >= el.bounds.y)
}
