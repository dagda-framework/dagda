#+test
package sdlhost

import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(private = "file")
HT_Fixture :: struct {
	text:         string,
	editable_ids: [1]dagda.Object_Id,
	wrap_ids:     [1]dagda.Object_Id,
	spans:        [3]dagda.Text_Style_Span,
	aligns:       [2]dagda.Text_Paragraph_Align,
	styled:       [1]dagda.Styled_Text_Entry,
	elements:     [2]dagda.Canvas_Element,
}

@(private = "file")
ht_canvas :: proc(data: rawptr) -> dagda.Canvas {
	f := (^HT_Fixture)(data)
	f.elements = {
		{info = {id = 1, role = "doc.styled"}, kind = .Label, text = f.text, bounds = {20, 20, 440, 180}},
		{info = {id = 2, role = "doc.plain"}, kind = .Label, text = "Plain label", bounds = {20, 210, 440, 40}},
	}
	return {size = {480, 270}, elements = f.elements[:]}
}

@(test)
test_text_hit_test_runs_lines_and_inside_run :: proc(t: ^testing.T) {
	// "See link here\nRight"
	//  0..4  "See "  (run 0)
	//  4..8  "link"  (run 1, bold + underline, 24pt)
	//  8..13 " here" (run 2)
	//  13    '\n'
	//  14..19 "Right" (line 1, right-aligned, run 3)
	f := HT_Fixture{
		text = "See link here\nRight",
		spans = {
			{start = 0, end = 4, style = {font_size = 18}},
			{start = 4, end = 8, style = {bold = true, underline = true, font_size = 24, color = dagda.Color{100, 180, 255, 255}}},
			{start = 8, end = 13, style = {font_size = 18}},
		},
		aligns = {
			{paragraph = 0, align = .Left},
			{paragraph = 1, align = .Right},
		},
	}
	f.styled[0] = {id = 1, spans = f.spans[:], paragraph_aligns = f.aligns[:]}

	h := Host{
		viewport = {480, 270},
		app = App{
			title        = "Hit Test",
			width        = 480,
			height       = 270,
			user_data    = &f,
			canvas       = ht_canvas,
			styled_texts = f.styled[:],
		},
	}
	defer {
		font_destroy(&h.font)
		host_destroy_window_resources(&h)
	}
	if !font_init(&h.font) {
		return
	}
	testing.expect(t, host_rebuild_frame(&h))

	el, found := dagda.find(h.frame, 1)
	testing.expect(t, found)

	style := dagda.label_style_of(h.frame, 1)
	layout := label_build_styled_layout(&h.font, h.frame, el, style, LABEL_TEXT_COLOR)
	defer styled_text_layout_destroy(&layout)

	testing.expect_value(t, len(layout.lines), 2)
	testing.expect(t, len(layout.runs) >= 4)

	// Locate the "link" run (bytes [4, 8)) on line 0.
	link_run_idx := -1
	for run, i in layout.runs[layout.lines[0].run_start:layout.lines[0].run_end] {
		if run.byte_start == 4 && run.byte_end == 8 {
			link_run_idx = layout.lines[0].run_start + i
			break
		}
	}
	testing.expect(t, link_run_idx >= 0)
	if link_run_idx < 0 {
		return
	}
	l0 := layout.lines[0]
	link_run := layout.runs[link_run_idx]
	mid_y0 := layout.first_line_y + l0.y + l0.height * 0.5

	// 1. Center of "link" run: hits run_index == link_run_idx, line 0, inside_run == true.
	link_x0 := layout.text_x + l0.origin_x + link_run.x
	link_mid_x := link_x0 + link_run.width * 0.5
	hit_mid := styled_layout_hit_test_detail(&layout, &h.font, 0, 0, link_mid_x, mid_y0)
	testing.expect_value(t, hit_mid.line_index, 0)
	testing.expect_value(t, hit_mid.run_index, link_run_idx)
	testing.expect(t, hit_mid.inside_run)
	testing.expect(t, hit_mid.offset >= 4 && hit_mid.offset <= 8)
	testing.expect(t, hit_mid.char_offset >= 4 && hit_mid.char_offset < 8)

	// 2. Right half of the LAST character ('k') of "link" (#342 link-click contract):
	//    caret offset rounds to 8 (past the run), while char_offset stays < 8 and
	//    inside_run stays true on link_run_idx.
	near_end_x := link_x0 + link_run.width - 0.5
	hit_end := styled_layout_hit_test_detail(&layout, &h.font, 0, 0, near_end_x, mid_y0)
	testing.expect_value(t, hit_end.line_index, 0)
	testing.expect_value(t, hit_end.run_index, link_run_idx)
	testing.expect(t, hit_end.inside_run)
	testing.expect_value(t, hit_end.offset, 8)
	testing.expect(t, hit_end.char_offset >= 4 && hit_end.char_offset < 8)

	// 3. Exact boundary x between "See " and "link": prefers "link" (half-open [x, x+w)).
	hit_edge := styled_layout_hit_test_detail(&layout, &h.font, 0, 0, link_x0, mid_y0)
	testing.expect_value(t, hit_edge.run_index, link_run_idx)
	testing.expect(t, hit_edge.inside_run)
	testing.expect_value(t, hit_edge.char_offset, 4)

	// 4. Margin past end of line 0: inside_run is false, offset clamps to line 0 end (13).
	hit_margin := styled_layout_hit_test_detail(&layout, &h.font, 0, 0, el.bounds.x + el.bounds.width - 2, mid_y0)
	testing.expect_value(t, hit_margin.line_index, 0)
	testing.expect(t, !hit_margin.inside_run)
	testing.expect_value(t, hit_margin.offset, 13)

	// 5. Above line 0 and below line 1: inside_run is false.
	hit_above := styled_layout_hit_test_detail(&layout, &h.font, 0, 0, link_mid_x, layout.first_line_y - 5)
	testing.expect_value(t, hit_above.line_index, 0)
	testing.expect(t, !hit_above.inside_run)

	l1 := layout.lines[1]
	hit_below := styled_layout_hit_test_detail(&layout, &h.font, 0, 0, link_mid_x, layout.first_line_y + l1.y + l1.height + 10)
	testing.expect_value(t, hit_below.line_index, 1)
	testing.expect(t, !hit_below.inside_run)

	// 6. Right-aligned line 1: clicking inside "Right" hits line 1 and inside_run == true;
	//    clicking in the empty left half of line 1 hits line 1 with inside_run == false.
	mid_y1 := layout.first_line_y + l1.y + l1.height * 0.5
	r1 := layout.runs[l1.run_start]
	r1_mid_x := layout.text_x + l1.origin_x + r1.x + r1.width * 0.5
	hit_r1 := styled_layout_hit_test_detail(&layout, &h.font, 0, 0, r1_mid_x, mid_y1)
	testing.expect_value(t, hit_r1.line_index, 1)
	testing.expect_value(t, hit_r1.run_index, l1.run_start)
	testing.expect(t, hit_r1.inside_run)
	testing.expect(t, hit_r1.char_offset >= 14 && hit_r1.char_offset < 19)

	hit_l1_left := styled_layout_hit_test_detail(&layout, &h.font, 0, 0, layout.text_x + 2, mid_y1)
	testing.expect_value(t, hit_l1_left.line_index, 1)
	testing.expect(t, !hit_l1_left.inside_run)
	testing.expect_value(t, hit_l1_left.offset, 14)

	// 7. text_hit_test_element agrees for both read-only label and editable field,
	//    and is independent of selection state.
	eh1, ok1 := text_hit_test_element(&h.font, h.frame, el, link_mid_x, mid_y0, is_editable = false)
	eh2, ok2 := text_hit_test_element(&h.font, h.frame, el, link_mid_x, mid_y0, is_editable = true, multiline = true)
	testing.expect(t, ok1 && ok2)
	testing.expect_value(t, eh1, hit_mid)
	testing.expect_value(t, eh2, hit_mid)

	// Scroll shift on editable field shifts hit-test coordinates identically.
	eh_scrolled, ok_sc := text_hit_test_element(&h.font, h.frame, el, link_mid_x - 20, mid_y0 - 15, scroll_x = 20, scroll_y = 15, is_editable = true, multiline = true)
	testing.expect(t, ok_sc)
	testing.expect_value(t, eh_scrolled, hit_mid)

	// Setting an active label selection does not alter hit-test results.
	h.label_sel = {active = true, anchor = {1, 0}, focus = {1, 10}}
	eh3, ok3 := text_hit_test_element(&h.font, h.frame, el, link_mid_x, mid_y0, is_editable = false)
	testing.expect(t, ok3)
	testing.expect_value(t, eh3, hit_mid)

	// Plain read-only label (id = 2) also works through text_hit_test_element.
	el2, found2 := dagda.find(h.frame, 2)
	testing.expect(t, found2)
	eh_plain, ok_plain := text_hit_test_element(&h.font, h.frame, el2, el2.bounds.x + el2.bounds.width * 0.5, el2.bounds.y + el2.bounds.height * 0.5)
	testing.expect(t, ok_plain)
	testing.expect_value(t, eh_plain.line_index, 0)
	testing.expect(t, eh_plain.inside_run)
	testing.expect(t, eh_plain.offset > 0 && eh_plain.offset < len(el2.text))
}
