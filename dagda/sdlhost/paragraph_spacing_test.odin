#+test
package sdlhost

import "core:math"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Paragraph settings (#323): line spacing as a multiple of the line height,
// space before and after a paragraph, and justified alignment, in the shared
// styled layout that editable fields and labels draw, hit-test and place the
// caret with.

@(private = "file")
PS_Field :: struct {
	text:     string,
	elements: [1]dagda.Canvas_Element,
	editable: [1]dagda.Object_Id,
	wrap:     [1]dagda.Object_Id,
	spacings: [3]dagda.Paragraph_Spacing,
	n_space:  int,
	spans:    [1]dagda.Text_Style_Span,
	n_spans:  int,
	aligns:   [2]dagda.Text_Paragraph_Align,
	n_aligns: int,
	styled:   [1]dagda.Styled_Text_Entry,
	wraps:    bool,
	width:    f32,
}

@(private = "file")
ps_canvas :: proc(d: rawptr) -> dagda.Canvas {
	f := (^PS_Field)(d)
	f.styled[0] = {id = 1, spans = f.spans[:f.n_spans], paragraph_aligns = f.aligns[:f.n_aligns]}
	w := f.width > 0 ? f.width : 440
	f.elements[0] = {info = {id = 1, role = "doc.body"}, kind = .Label, text = f.text, bounds = {20, 20, w, 400}}
	return {size = {480, 440}, elements = f.elements[:]}
}

@(private = "file")
ps_host :: proc(t: ^testing.T, f: ^PS_Field, h: ^Host) -> bool {
	f.editable = {1}
	f.wrap = {1}
	h.viewport = {480, 440}
	h.app = App{
		title = "spacing", width = 480, height = 440, user_data = f,
		canvas = ps_canvas,
		text_edit = {enabled = true, on_commit = proc(_: rawptr, _: dagda.Object_Id, _: string) -> bool { return true }},
		editable_text_targets = f.editable[:],
		multiline_text_targets = f.editable[:],
		wrap_text_targets = f.wraps ? f.wrap[:] : nil,
		styled_texts = f.styled[:],
		paragraph_spacings = f.spacings[:f.n_space],
	}
	callback_host = h
	if !font_init(&h.font) {
		testing.expect(t, false, "font_init failed")
		return false
	}
	return host_rebuild_frame(h)
}

@(private = "file")
ps_rebuild :: proc(t: ^testing.T, f: ^PS_Field, h: ^Host) {
	h.app.paragraph_spacings = f.spacings[:f.n_space]
	testing.expect(t, host_rebuild_frame(h))
}

@(private = "file")
ps_destroy :: proc(h: ^Host) {
	callback_host = nil
	text_edit_destroy(&h.text_edit)
	delete(h.styled_texts)
	delete(h.styled_text_spans)
	delete(h.styled_text_aligns)
	delete(h.paragraph_indents)
	delete(h.paragraph_spacings)
	delete(h.toggle_buttons)
	delete(h.label_styles)
	delete(h.focus_scopes)
	delete(h.open_modals)
	dagda.frame_destroy(&h.driver_frame)
	dagda.frame_destroy(&h.frame)
	font_destroy(&h.font)
}

@(private = "file")
ps_layout :: proc(h: ^Host, composing := false, preedit := "", sel := 0) -> Styled_Text_Layout {
	rich, _ := dagda.styled_text_of(h.frame, 1)
	el, _ := dagda.find(h.frame, 1)
	return styled_text_layout_build(&h.font, h.frame, el.bounds, el.text, rich, LABEL_TEXT_COLOR,
		composing, preedit, sel, sel, len(preedit))
}

@(private = "file")
close_to :: proc(a, b: f32, eps: f32 = 0.01) -> bool {
	return math.abs(a - b) <= eps
}

@(test)
test_paragraph_spacing_values :: proc(t: ^testing.T) {
	frame: dagda.Frame
	entries := [?]dagda.Paragraph_Spacing{
		{id = 1, paragraph = 0, line_spacing = 0, space_before = 6},
		{id = 1, paragraph = 1, line_spacing = 30},
		{id = 1, paragraph = 2, line_spacing = 0.1},
		{id = 1, paragraph = 3, line_spacing = -1},
		{id = 1, paragraph = 4, space_after = math.nan_f32()},
		{id = 1, paragraph = 5, line_spacing = 1.15, space_after = 4},
		{id = 1, paragraph = 5, line_spacing = 2},
	}
	frame.paragraph_spacings = entries[:]
	ls, before, after, ok := dagda.paragraph_spacing_of(frame, 1, 0)
	testing.expect(t, ok && ls == 1 && before == 6 && after == 0, "0 means single spacing")
	ls, _, _, _ = dagda.paragraph_spacing_of(frame, 1, 1)
	testing.expect_value(t, ls, dagda.PARAGRAPH_LINE_SPACING_MAX)
	ls, _, _, _ = dagda.paragraph_spacing_of(frame, 1, 2)
	testing.expect_value(t, ls, dagda.PARAGRAPH_LINE_SPACING_MIN)
	_, _, _, ok = dagda.paragraph_spacing_of(frame, 1, 3)
	testing.expect(t, !ok, "negative spacing is invalid")
	_, _, _, ok = dagda.paragraph_spacing_of(frame, 1, 4)
	testing.expect(t, !ok, "non-finite spacing is invalid")
	ls, _, after, ok = dagda.paragraph_spacing_of(frame, 1, 5)
	testing.expect(t, ok && ls == 2 && after == 0, "the later entry wins")
	ls, _, _, ok = dagda.paragraph_spacing_of(frame, 2, 0)
	testing.expect(t, !ok && ls == 1)
	testing.expect(t, dagda.label_h_align_valid(.Justify))
}

@(test)
test_paragraph_line_spacing_geometry :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { return }
	defer sdl.Quit()
	f: PS_Field
	f.text = "First paragraph\nSecond paragraph\nThird"
	h: Host
	defer ps_destroy(&h)
	if !ps_host(t, &f, &h) { return }
	base := ps_layout(&h)
	defer styled_text_layout_destroy(&base)
	testing.expect_value(t, len(base.lines), 3)
	H := base.lines[0].height
	testing.expect(t, base.lines[1].y == H && base.lines[2].y == 2 * H)

	// Double spacing on paragraph 1: the extra line height goes above it.
	f.spacings[0] = {id = 1, paragraph = 1, line_spacing = 2}
	f.n_space = 1
	ps_rebuild(t, &f, &h)
	lay := ps_layout(&h)
	defer styled_text_layout_destroy(&lay)
	testing.expect_value(t, lay.lines[0].y, f32(0))
	testing.expect_value(t, lay.lines[1].y, 2 * H)
	testing.expect_value(t, lay.lines[2].y, 3 * H)
	testing.expect_value(t, lay.total_height, 4 * H)
	testing.expect_value(t, lay.lines[1].height, H)

	// Space before and after, in points, between paragraphs and at the ends.
	f.spacings[0] = {id = 1, paragraph = 0, space_before = 12, space_after = 10}
	f.spacings[1] = {id = 1, paragraph = 1, space_before = 6}
	f.spacings[2] = {id = 1, paragraph = 2, space_after = 8}
	f.n_space = 3
	ps_rebuild(t, &f, &h)
	sp := ps_layout(&h)
	defer styled_text_layout_destroy(&sp)
	testing.expect_value(t, sp.lines[0].y, f32(12))
	testing.expect_value(t, sp.lines[1].y, 12 + H + 10 + 6)
	testing.expect_value(t, sp.lines[2].y, 12 + 2 * H + 16)
	testing.expect_value(t, sp.total_height, 12 + 3 * H + 16 + 8)

	// Caret and hit-testing follow the moved lines: a point in the gap
	// above a paragraph belongs to that paragraph's first line.
	x, y, _, _, li := styled_layout_caret(&sp, &h.font, 16) // start of "Second"
	testing.expect(t, li == 1 && y == sp.lines[1].y && close_to(x, 0, 0.5))
	gap_y := sp.first_line_y + sp.lines[1].y - 5
	hit := styled_layout_hit_test_detail(&sp, &h.font, 0, 0, sp.text_x + 2, gap_y)
	testing.expect_value(t, hit.line_index, 1)
	testing.expect(t, !hit.inside_run, "the gap is not text")
	in_line := styled_layout_hit_test_detail(&sp, &h.font, 0, 0, sp.text_x + 1, sp.first_line_y + sp.lines[2].y + 2)
	testing.expect(t, in_line.line_index == 2 && in_line.offset == 33 && in_line.inside_run)
}

@(test)
test_paragraph_line_spacing_wrapped_and_tight :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { return }
	defer sdl.Quit()
	f: PS_Field
	f.text = "one two three four five six seven eight nine ten eleven twelve thirteen"
	f.width = 200
	f.wraps = true
	f.spacings[0] = {id = 1, paragraph = 0, line_spacing = 1.5}
	f.n_space = 1
	h: Host
	defer ps_destroy(&h)
	if !ps_host(t, &f, &h) { return }
	lay := ps_layout(&h)
	defer styled_text_layout_destroy(&lay)
	testing.expect(t, len(lay.lines) >= 3, "the paragraph wraps")
	H := lay.lines[0].height
	lead := math.round(H * 0.5)
	testing.expect_value(t, lay.lines[0].y, lead)
	for i in 1 ..< len(lay.lines) {
		testing.expect_value(t, lay.lines[i].y - lay.lines[i - 1].y, H + lead)
	}
	// Below 1 the lines tighten, but the first never rises above the top.
	f.spacings[0].line_spacing = 0.8
	ps_rebuild(t, &f, &h)
	tight := ps_layout(&h)
	defer styled_text_layout_destroy(&tight)
	testing.expect_value(t, tight.lines[0].y, f32(0))
	testing.expect_value(t, tight.lines[1].y - tight.lines[0].y, H + math.round(H * -0.2))
	// Every caret on every wrapped line hit-tests back to itself.
	for li in 0 ..< len(tight.lines) {
		ln := tight.lines[li]
		x, y, _, _, cl := styled_layout_caret(&tight, &h.font, ln.byte_start)
		testing.expect(t, cl == li && y == ln.y)
		hit := styled_layout_hit_test_detail(&tight, &h.font, 0, 0, tight.text_x + x + 0.5, tight.first_line_y + y + ln.max_px * 0.5)
		testing.expectf(t, hit.offset == ln.byte_start, "line %d: hit %d, want %d", li, hit.offset, ln.byte_start)
	}
	// Measuring includes the spacing.
	plain, ok1 := measure_styled_text_with_font(&h.font, f.text, 16, {id = 1}, nil, 180)
	spaced_entries := [1]dagda.Paragraph_Spacing{{id = 1, paragraph = 0, line_spacing = 2, space_after = 10}}
	spaced, ok2 := measure_styled_text_with_font(&h.font, f.text, 16, {id = 1}, nil, 180, spacings = spaced_entries[:])
	if ok1 && ok2 {
		testing.expect_value(t, spaced.line_count, plain.line_count)
		testing.expect(t, spaced.size.height > plain.size.height * 1.9 + 9, "measured height includes line and paragraph spacing")
	}
}

// Content right edge of a laid-out line: the furthest piece end, leaving out
// the trailing whitespace that hangs past a wrapped line.
@(private = "file")
ps_content_x1 :: proc(lay: ^Styled_Text_Layout, ln: Styled_Line) -> f32 {
	x1: f32 = -1
	for run in lay.runs[ln.run_start:ln.run_end] {
		txt := lay.committed[run.byte_start:run.byte_end]
		if len(strings.trim_space(txt)) == 0 && run.byte_end == ln.byte_end {
			continue
		}
		x1 = max(x1, ln.origin_x + run.x + run.width)
	}
	return x1
}

@(test)
test_paragraph_justify_fills_wrapped_lines :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { return }
	defer sdl.Quit()
	f: PS_Field
	f.text = "Justified text stretches every wrapped line to the full width of its box except the last\nShort"
	f.width = 260
	f.wraps = true
	f.aligns[0] = {paragraph = 0, align = .Justify}
	f.aligns[1] = {paragraph = 1, align = .Justify}
	f.n_aligns = 2
	// A bold run in the middle: justification works across mixed runs.
	f.spans[0] = {start = 10, end = 25, style = {bold = true}}
	f.n_spans = 1
	h: Host
	defer ps_destroy(&h)
	if !ps_host(t, &f, &h) { return }
	lay := ps_layout(&h)
	defer styled_text_layout_destroy(&lay)
	testing.expect(t, len(lay.lines) >= 4, "the first paragraph wraps")
	for ln, li in lay.lines {
		last := !ln.soft_end
		testing.expect(t, close_to(ln.origin_x, 0), "every justified line starts at the left edge")
		x1 := ps_content_x1(&lay, ln)
		if last {
			testing.expectf(t, x1 < lay.view_w - 20, "line %d (a paragraph's last) is not stretched: %v", li, x1)
			continue
		}
		testing.expectf(t, close_to(x1, lay.view_w, 0.05), "line %d ends at %v, not the edge %v", li, x1, lay.view_w)
		// The free space is shared equally by the line's spaces.
		gap_w: f32 = -1
		for run in lay.runs[ln.run_start:ln.run_end] {
			if !run.stretched { continue }
			if gap_w < 0 { gap_w = run.width }
			testing.expect(t, close_to(run.width, gap_w, 0.01))
		}
		testing.expect(t, gap_w > 0, "a justified line has widened spaces")
	}

	// Caret, hit-testing and selection across a widened space.
	ln := lay.lines[0]
	gap := -1
	for run, i in lay.runs[ln.run_start:ln.run_end] {
		if run.stretched { gap = ln.run_start + i; break }
	}
	testing.expect(t, gap >= 0)
	if gap < 0 { return }
	g := lay.runs[gap]
	before, _, _, _, _ := styled_layout_caret(&lay, &h.font, g.byte_start)
	after, _, _, _, _ := styled_layout_caret(&lay, &h.font, g.byte_end)
	testing.expect(t, close_to(before, ln.origin_x + g.x, 0.5), "the caret before the space is at the gap's left")
	testing.expect(t, close_to(after, ln.origin_x + g.x + g.width, 0.5), "the caret after the space is at the next word")
	mid_y := lay.first_line_y + ln.y + ln.max_px * 0.5
	left := styled_layout_hit_test_detail(&lay, &h.font, 0, 0, lay.text_x + ln.origin_x + g.x + g.width * 0.25, mid_y)
	right := styled_layout_hit_test_detail(&lay, &h.font, 0, 0, lay.text_x + ln.origin_x + g.x + g.width * 0.75, mid_y)
	testing.expect_value(t, left.offset, g.byte_start)
	testing.expect_value(t, right.offset, g.byte_end)
	sl := styled_run_line(&h.font, ln, g)
	testing.expect(t, sl != nil)
	if sl != nil {
		spans: [dynamic]Shaped_Span
		defer delete(spans)
		shaped_selection_spans(sl, 0, g.byte_end - g.byte_start, &spans)
		testing.expect(t, len(spans) == 1 && close_to(spans[0].x0, 0) && close_to(spans[0].x1, g.width, 0.01),
			"a selected space highlights all of its widened advance")
	}

	// A composition on a justified line keeps the preedit whole, and the
	// line still fills the box.
	comp := ps_layout(&h, true, "xyz", 5)
	defer styled_text_layout_destroy(&comp)
	pre_lines := 0
	for cl in comp.lines {
		if cl.has_preedit {
			pre_lines += 1
			n_pre := 0
			for run in comp.runs[cl.run_start:cl.run_end] {
				if run.is_preedit { n_pre += 1 }
			}
			testing.expect_value(t, n_pre, 1)
			if cl.soft_end {
				testing.expect(t, close_to(ps_content_x1(&comp, cl), comp.view_w, 0.05))
			}
			cx, _, _, _, _ := styled_layout_caret(&comp, &h.font, 5)
			for run in comp.runs[cl.run_start:cl.run_end] {
				if run.is_preedit {
					testing.expect(t, close_to(cx, cl.origin_x + run.x + run.width, 0.5), "the caret ends the preedit")
				}
			}
		}
	}
	testing.expect_value(t, pre_lines, 1)
}

@(test)
test_paragraph_justify_rtl :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { return }
	defer sdl.Quit()
	f: PS_Field
	f.text = "\u0645\u0631\u062d\u0628\u0627 \u0628\u0627\u0644\u0639\u0627\u0644\u0645 \u0647\u0630\u0627 \u0646\u0635 \u0639\u0631\u0628\u064a \u0637\u0648\u064a\u0644 \u0644\u0644\u0641\u0642\u0631\u0629 \u0627\u0644\u0623\u0648\u0644\u0649 \u0645\u0639 \u0627\u0644\u062a\u0641\u0627\u0641"
	f.width = 200
	f.wraps = true
	f.aligns[0] = {paragraph = 0, align = .Justify}
	f.n_aligns = 1
	h: Host
	defer ps_destroy(&h)
	if !ps_host(t, &f, &h) { return }
	lay := ps_layout(&h)
	defer styled_text_layout_destroy(&lay)
	testing.expect(t, len(lay.lines) >= 2)
	justified := 0
	for ln, li in lay.lines {
		// Content spans the box from the right (start) edge; the trailing
		// space of a wrapped line hangs left of the box; the last line sits
		// right.
		x0 := max(f32)
		x1: f32 = -1
		stretched := false
		for run in lay.runs[ln.run_start:ln.run_end] {
			stretched ||= run.stretched
			txt := lay.committed[run.byte_start:run.byte_end]
			if len(strings.trim_space(txt)) == 0 && run.byte_end == ln.byte_end {
				testing.expectf(t, ln.origin_x + run.x + run.width <= 0.05, "line %d: the trailing space hangs left of the box", li)
				continue
			}
			x0 = min(x0, ln.origin_x + run.x)
			x1 = max(x1, ln.origin_x + run.x + run.width)
		}
		testing.expectf(t, close_to(x1, lay.view_w, 0.05), "line %d: RTL lines end at the right (start) edge, not %v", li, x1)
		if !ln.soft_end {
			testing.expect(t, x0 > 10, "the last RTL line is not stretched")
		} else if stretched {
			justified += 1
			testing.expectf(t, close_to(x0, 0, 0.05), "line %d: a justified RTL line reaches the left edge, not %v", li, x0)
		}
	}
	testing.expect(t, justified >= 1, "at least one RTL line is justified")
}

@(test)
test_paragraph_spacing_moves_accessibility_link_bounds :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: IL_Test_App
	h: Host
	il_test_setup(&h, &a)
	m: A11y_Model
	spacing: [1]dagda.Paragraph_Spacing
	defer {
		a11y_model_destroy(&m)
		il_test_cleanup(&h, &a)
	}
	if !font_init(&h.font) { return }
	testing.expect(t, host_rebuild_frame(&h))
	_ = a11y_model_update(&h, &m)
	link := a11y_model_find(&m, {101, .Text_Link})
	testing.expect(t, link != nil)
	if link == nil { return }
	y0 := link.bounds.y
	// 20pt before the message paragraph moves its link's node down by 20.
	spacing[0] = {id = 10, paragraph = 0, space_before = 20}
	h.app.paragraph_spacings = spacing[:]
	testing.expect(t, host_rebuild_frame(&h))
	_ = a11y_model_update(&h, &m)
	link = a11y_model_find(&m, {101, .Text_Link})
	testing.expect(t, link != nil)
	if link == nil { return }
	testing.expectf(t, close_to(link.bounds.y, y0 + 20, 0.5), "link y %v, was %v", link.bounds.y, y0)
}
