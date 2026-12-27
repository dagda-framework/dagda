#+test
package sdlhost

import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// #291: per-run background colours (highlights) in read-only and editable
// styled text.

@(private = "file")
HL_TEXT :: "find the needle in the haystack and then find the needle again here"

@(private = "file")
HL_YELLOW :: dagda.Color{255, 220, 0, 255}

@(private = "file")
HL_Fixture :: struct {
	text:      string,
	spans:     [4]dagda.Text_Style_Span,
	nspans:    int,
	styled:    [2]dagda.Styled_Text_Entry,
	elements:  [2]dagda.Canvas_Element,
	editable:  [1]dagda.Object_Id,
	wrap:      [2]dagda.Object_Id,
}

@(private = "file")
hl_canvas :: proc(data: rawptr) -> dagda.Canvas {
	f := (^HL_Fixture)(data)
	f.elements = {
		{info = {id = 1, role = "doc.read"}, kind = .Label, text = f.text, bounds = {10, 10, 220, 160}},
		{info = {id = 2, role = "doc.edit"}, kind = .Label, text = f.text, bounds = {250, 10, 220, 160}},
	}
	f.styled = {
		{id = 1, spans = f.spans[:f.nspans]},
		{id = 2, spans = f.spans[:f.nspans]},
	}
	return {size = {480, 180}, elements = f.elements[:]}
}

@(private = "file")
hl_host :: proc(h: ^Host, f: ^HL_Fixture, renderer: ^sdl.Renderer) {
	h^ = Host{
		renderer = renderer,
		viewport = {480, 180},
		app = {
			user_data              = f,
			canvas                 = hl_canvas,
			text_edit              = {enabled = true},
			editable_text_targets  = f.editable[:],
			multiline_text_targets = f.editable[:],
			wrap_text_targets      = f.wrap[:],
			styled_texts           = f.styled[:],
		},
	}
}

@(private = "file")
hl_host_destroy :: proc(h: ^Host) {
	font_destroy(&h.font)
	text_edit_destroy(&h.text_edit)
	delete(h.styled_texts)
	delete(h.styled_text_spans)
	delete(h.styled_text_aligns)
	delete(h.paragraph_indents)
	delete(h.paragraph_tabs)
	delete(h.tab_stops)
	delete(h.text_families)
	delete(h.label_styles)
	delete(h.toggle_buttons)
	dagda.frame_destroy(&h.frame)
	dagda.frame_destroy(&h.driver_frame)
}

@(private = "file")
hl_fixture :: proc() -> HL_Fixture {
	text := HL_TEXT
	first := strings.index(text, "needle")
	last := strings.last_index(text, "needle")
	// Two find matches, and one long highlighter-pen range that crosses a
	// soft wrap ("in the haystack and then").
	pen_start := strings.index(text, "in the")
	pen_end := strings.index(text, "then") + len("then")
	f := HL_Fixture{text = text, editable = {2}, wrap = {1, 2}, nspans = 3}
	f.spans[0] = {start = first, end = first + len("needle"), style = {background = HL_YELLOW}}
	f.spans[1] = {start = last, end = last + len("needle"), style = {background = HL_YELLOW}}
	f.spans[2] = {start = pen_start, end = pen_end, style = {background = HL_YELLOW}}
	return f
}

// A highlight changes no geometry, follows the soft wrap in the selection's
// line boxes, and the point at the middle of each painted piece hit-tests
// into the bytes it paints behind.
@(test)
test_text_highlight_layout_wrap_and_hit_test :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	f := hl_fixture()
	h: Host
	hl_host(&h, &f, nil)
	defer hl_host_destroy(&h)
	if !testing.expect(t, font_init(&h.font) && host_rebuild_frame(&h)) { return }

	plain_spans := [1]dagda.Text_Style_Span{}
	for id in ([?]dagda.Object_Id{1, 2}) {
		el, found := dagda.find(h.frame, id)
		rich, has_rich := dagda.styled_text_of(h.frame, id)
		if !testing.expect(t, found && has_rich && len(rich.spans) == 3) { return }
		layout := styled_text_layout_build(&h.font, h.frame, el.bounds, el.text, rich, LABEL_TEXT_COLOR)
		defer styled_text_layout_destroy(&layout)
		plain := rich
		plain.spans = plain_spans[:0]
		ref := styled_text_layout_build(&h.font, h.frame, el.bounds, el.text, plain, LABEL_TEXT_COLOR)
		defer styled_text_layout_destroy(&ref)

		// Identical lines and runs with and without highlights.
		testing.expect(t, len(layout.lines) >= 3, "the text soft-wraps")
		if !testing.expect_value(t, len(layout.lines), len(ref.lines)) { return }
		for line, i in layout.lines {
			r := ref.lines[i]
			testing.expectf(t, line.byte_start == r.byte_start && line.byte_end == r.byte_end && line.y == r.y && line.origin_x == r.origin_x, "line %d differs", i)
		}
		if !testing.expect_value(t, len(layout.runs), len(ref.runs)) { return }
		for run, i in layout.runs {
			r := ref.runs[i]
			testing.expectf(t, run.byte_start == r.byte_start && run.byte_end == r.byte_end && run.x == r.x && run.width == r.width, "run %d differs", i)
		}

		hls: [dynamic]dagda.Text_Highlight
		defer delete(hls)
		dagda.text_highlights_resolve(rich.spans, &hls)
		testing.expect_value(t, len(hls), 3)

		rects: [dynamic]Highlight_Rect
		defer delete(rects)
		pen := f.spans[2]
		pen_lines := 0
		for line in layout.lines {
			before := len(rects)
			styled_line_highlight_rects(&layout, &h.font, line, hls[:], &rects)
			for rc in rects[before:] {
				// The selection's line box.
				testing.expect_value(t, rc.y, line.y - 3)
				testing.expect_value(t, rc.height, line.max_px + 6)
				testing.expect(t, rc.start >= line.byte_start && rc.end <= line.byte_end)
				testing.expect_value(t, rc.color, HL_YELLOW)
				// Painted where the glyphs of those bytes are.
				x0 := styled_layout_offset_x_in_line(&layout, &h.font, line, rc.start)
				x1 := styled_layout_offset_x_in_line(&layout, &h.font, line, rc.end)
				testing.expectf(t, abs(rc.x - x0) < 0.01 && abs(rc.x + rc.width - x1) < 0.01, "piece [%d,%d) at %v..%v, glyphs at %v..%v", rc.start, rc.end, rc.x, rc.x + rc.width, x0, x1)
				mid := styled_layout_hit_test(&layout, &h.font, 0, 0, layout.text_x + rc.x + rc.width / 2, layout.first_line_y + rc.y + rc.height / 2)
				testing.expectf(t, mid >= rc.start && mid <= rc.end, "hit-test %d outside piece [%d,%d)", mid, rc.start, rc.end)
				if rc.start >= pen.start && rc.end <= pen.end {
					pen_lines += 1
				}
			}
		}
		testing.expectf(t, pen_lines >= 2, "the pen highlight follows the wrap onto %d lines", pen_lines)
	}
}

// Highlights paint behind the glyphs in read-only and unfocused editable
// fields, and a selection paints on top of them.
@(test)
test_text_highlight_paint_under_selection :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO})) { return }
	defer sdl.Quit()
	surface := sdl.CreateSurface(480, 180, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	renderer := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, renderer != nil) { return }
	defer sdl.DestroyRenderer(renderer)

	pixel :: proc(s: ^sdl.Surface, x, y: f32) -> (c: sdl.Color) {
		assert(sdl.ReadSurfacePixel(s, i32(x), i32(y), &c.r, &c.g, &c.b, &c.a))
		return
	}
	yellow := sdl.Color{HL_YELLOW.r, HL_YELLOW.g, HL_YELLOW.b, 255}

	f := hl_fixture()
	h: Host
	hl_host(&h, &f, renderer)
	defer hl_host_destroy(&h)
	if !testing.expect(t, font_init(&h.font) && host_rebuild_frame(&h)) { return }

	// The first piece of the first match, in window points, for element id.
	piece :: proc(h: ^Host, id: dagda.Object_Id) -> (x, y, w: f32, start, end: int, ok: bool) {
		el, _ := dagda.find(h.frame, id)
		rich, _ := dagda.styled_text_of(h.frame, id)
		layout := styled_text_layout_build(&h.font, h.frame, el.bounds, el.text, rich, LABEL_TEXT_COLOR)
		defer styled_text_layout_destroy(&layout)
		hls: [dynamic]dagda.Text_Highlight
		defer delete(hls)
		dagda.text_highlights_resolve(rich.spans, &hls)
		rects: [dynamic]Highlight_Rect
		defer delete(rects)
		for line in layout.lines {
			styled_line_highlight_rects(&layout, &h.font, line, hls[:], &rects)
			if len(rects) > 0 {
				rc := rects[0]
				return layout.text_x + rc.x, layout.first_line_y + rc.y, rc.width, rc.start, rc.end, true
			}
		}
		return
	}

	host_draw(&h)
	sdl.FlushRenderer(renderer)
	for id in ([?]dagda.Object_Id{1, 2}) {
		x, y, w, _, _, ok := piece(&h, id)
		if !testing.expect(t, ok) { return }
		// The top of the line box is above the glyphs: pure highlight.
		testing.expect_value(t, pixel(surface, x + 1, y + 1), yellow)
		testing.expect_value(t, pixel(surface, x + w - 1, y + 1), yellow)
		// Left of it, the field or label background.
		testing.expect(t, pixel(surface, x - 3, y + 1) != yellow)
		// Glyph ink inside the highlight: not every pixel is yellow.
		ink := false
		for yy := y + 4; yy < y + 26 && !ink; yy += 1 {
			for xx := x + 1; xx < x + w - 1; xx += 1 {
				if pixel(surface, xx, yy) != yellow { ink = true; break }
			}
		}
		testing.expect(t, ink, "glyphs paint over the highlight")
	}

	// Focus the editable field and select the second half of its first
	// match: the selection paints over the highlight there.
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 2, f.editable[:], f.editable[:]))
	x, y, w, start, end, _ := piece(&h, 2)
	mid := start + 3
	dagda.set_caret(&h.text_edit.session, f.text, mid, false)
	dagda.set_caret(&h.text_edit.session, f.text, end, true)
	h.caret_blink.hidden = true
	host_draw(&h)
	sdl.FlushRenderer(renderer)
	el, _ := dagda.find(h.frame, 2)
	rich, _ := dagda.styled_text_of(h.frame, 2)
	layout := styled_text_layout_build(&h.font, h.frame, el.bounds, el.text, rich, LABEL_TEXT_COLOR)
	defer styled_text_layout_destroy(&layout)
	sel_x := layout.text_x + styled_layout_offset_x_in_line(&layout, &h.font, layout.lines[0], mid)
	if !testing.expect(t, layout.lines[0].byte_end >= end) { return }
	testing.expect_value(t, pixel(surface, x + 1, y + 1), yellow)
	over := pixel(surface, (sel_x + x + w) / 2, y + 1)
	testing.expectf(t, over != yellow, "the selection paints over the highlight (got %v)", over)
}

// The audit reports each highlight piece's contrast between its text colour
// and the highlight as painted (translucent highlights composited over the
// element's backdrop), with the WCAG AA ratio its size asks for.
@(test)
test_text_highlight_audit_contrast :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	text := "dark text, light text, big"
	f := HL_Fixture{text = text, editable = {2}, wrap = {1, 2}, nspans = 4}
	f.spans[0] = {start = 0, end = 4, style = {background = HL_YELLOW, color = dagda.Color{0, 0, 0, 255}}}
	f.spans[1] = {start = 11, end = 16, style = {background = HL_YELLOW, color = dagda.Color{250, 250, 250, 255}, font_size = 14}}
	f.spans[2] = {start = 23, end = 26, style = {background = HL_YELLOW, color = dagda.Color{250, 250, 250, 255}, bold = true, font_size = 30}}
	f.spans[3] = {start = 17, end = 21, style = {background = dagda.Color{255, 255, 255, 128}}}
	h: Host
	hl_host(&h, &f, nil)
	defer hl_host_destroy(&h)
	if !testing.expect(t, font_init(&h.font) && host_rebuild_frame(&h)) { return }

	el, _ := dagda.find(h.frame, 1)
	pieces: [dynamic]Highlight_Audit
	defer delete(pieces)
	host_highlight_audit(&h, el, &pieces)
	if !testing.expect_value(t, len(pieces), 4) { return }
	black_on_yellow := pieces[0]
	testing.expect(t, black_on_yellow.start == 0 && black_on_yellow.end == 4)
	// The default 24-point text is WCAG large text: 3:1.
	testing.expectf(t, black_on_yellow.contrast > 15 && black_on_yellow.required == 3, "%v", black_on_yellow)
	white_on_yellow := pieces[1]
	// 14-point text: 4.5:1.
	testing.expectf(t, white_on_yellow.contrast < 2 && white_on_yellow.required == 4.5, "%v", white_on_yellow)
	// Translucent white over the label's dark fill {31,36,47}.
	translucent := pieces[2]
	testing.expect(t, translucent.start == 17 && translucent.end == 21)
	testing.expect_value(t, translucent.background, sdl.Color{143, 146, 151, 255})
	big := pieces[3]
	testing.expectf(t, big.start == 23 && big.required == 3, "large bold text needs 3:1 (%v)", big)

	// Same colours in the editable field: its default text is the field's.
	fld, _ := dagda.find(h.frame, 2)
	clear(&pieces)
	host_highlight_audit(&h, fld, &pieces)
	testing.expect_value(t, len(pieces), 4)
	testing.expectf(t, abs(contrast_ratio({0, 0, 0, 255}, {255, 255, 255, 255}) - 21) < 0.01, "black on white is 21:1")
}

// Changing only highlights remeasures nothing: with the paragraph's
// measurements cached, runs are rebuilt from the cache.
@(test)
test_text_highlight_change_does_not_remeasure :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	font: Font
	if !testing.expect(t, font_init(&font)) { return }
	defer font_destroy(&font)
	text := HL_TEXT
	field := paragraph_cache_field(&font.paragraph_cache, 99, font.allocator)
	cached := paragraph_cache_clusters(field, 0, text)
	if !testing.expect(t, len(cached) > 0) { return }
	a := [?]dagda.Text_Style_Span{{start = 5, end = 8, style = {background = HL_YELLOW}}}
	b := [?]dagda.Text_Style_Span{
		{start = 0, end = 4, style = {background = dagda.Color{255, 150, 50, 255}}},
		{start = 40, end = 50, style = {background = HL_YELLOW}},
	}
	layout: Styled_Text_Layout
	defer styled_text_layout_destroy(&layout)
	pen, max_px, max_asc: f32
	first := styled_append_committed_runs(&layout, &font, text, 0, len(text), a[:], 24, 1, LABEL_TEXT_COLOR, &pen, &max_px, &max_asc, cached)
	width := pen
	testing.expect(t, first, "the first layout measures")
	clear(&layout.runs)
	pen = 0
	again := styled_append_committed_runs(&layout, &font, text, 0, len(text), b[:], 24, 1, LABEL_TEXT_COLOR, &pen, &max_px, &max_asc, cached)
	testing.expect(t, !again, "new highlights reuse every cached measurement")
	testing.expect_value(t, pen, width)
	testing.expect_value(t, len(layout.runs), 1) // backgrounds never split a run
}

// Background-only spans are not glyph-style boundaries (find highlights add
// no work to the layout walk), while spans that also style glyphs keep the
// existing precedence; moving the matches changes no run, metric or shaping.
@(test)
test_text_highlight_background_only_spans_skip_glyph_layout :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	base := sdl.Color{200, 200, 200, 255}
	red := dagda.Color{220, 30, 30, 255}

	// 1000 disjoint background-only matches: no style boundary at all.
	many := make([dynamic]dagda.Text_Style_Span, 0, 1000)
	defer delete(many)
	for i in 0 ..< 1000 {
		append(&many, dagda.Text_Style_Span{start = i * 8, end = i * 8 + 3, style = {background = HL_YELLOW}})
	}
	st, next := styled_resolve_byte_style(many[:], 0, 24, 1, base)
	testing.expect_value(t, next, max(int))
	testing.expect(t, st.color == base && !st.has_color && st.px == 24)

	// Precedence among glyph styles is unchanged around a background span.
	mixed := [?]dagda.Text_Style_Span{
		{start = 0, end = 10, style = {color = red}},
		{start = 2, end = 4, style = {background = HL_YELLOW}},
		{start = 3, end = 5, style = {bold = true}},
		{start = 6, end = 8, style = {background = HL_YELLOW, color = dagda.Color{0, 0, 0, 255}}},
	}
	st, next = styled_resolve_byte_style(mixed[:], 3, 24, 1, base)
	testing.expect(t, st.color == sdl.Color{red.r, red.g, red.b, red.a} && st.style.style == .Bold)
	testing.expect_value(t, next, 5) // the bold span's end, not the highlight's (4)
	st, next = styled_resolve_byte_style(mixed[:], 0, 24, 1, base)
	testing.expect_value(t, next, 3)
	// A highlight that also sets a colour still styles its glyphs.
	st, next = styled_resolve_byte_style(mixed[:], 6, 24, 1, base)
	testing.expect(t, st.color == sdl.Color{0, 0, 0, 255})
	testing.expect_value(t, next, 8)

	// Matches at different positions: identical runs, metrics and shaping.
	f := hl_fixture()
	h: Host
	hl_host(&h, &f, nil)
	defer hl_host_destroy(&h)
	if !testing.expect(t, font_init(&h.font) && host_rebuild_frame(&h)) { return }
	el, _ := dagda.find(h.frame, 1)
	entry := dagda.Styled_Text_Entry{id = 1}
	layout_with :: proc(h: ^Host, el: dagda.Resolved_Element, entry: dagda.Styled_Text_Entry) -> Styled_Text_Layout {
		return styled_text_layout_build(&h.font, h.frame, el.bounds, el.text, entry, LABEL_TEXT_COLOR)
	}
	ref := layout_with(&h, el, entry)
	defer styled_text_layout_destroy(&ref)
	shaped_before := -1
	if s := shaper_get(&h.font); s != nil { shaped_before = len(s.lines) }
	positions := [?]int{0, 5, 9, 17, 30}
	for p in positions {
		moved := [?]dagda.Text_Style_Span{
			{start = p, end = p + 3, style = {background = HL_YELLOW}},
			{start = p + 20, end = p + 26, style = {background = dagda.Color{255, 150, 50, 255}}},
		}
		entry.spans = moved[:]
		lay := layout_with(&h, el, entry)
		defer styled_text_layout_destroy(&lay)
		same := len(lay.lines) == len(ref.lines) && len(lay.runs) == len(ref.runs) && lay.max_x == ref.max_x && lay.total_height == ref.total_height
		if same {
			for r, i in lay.runs {
				q := ref.runs[i]
				same &&= r.byte_start == q.byte_start && r.byte_end == q.byte_end && r.disp_start == q.disp_start && r.disp_end == q.disp_end &&
					r.x == q.x && r.width == q.width && r.px == q.px && r.style == q.style && r.ascender == q.ascender
			}
			for l, i in lay.lines {
				q := ref.lines[i]
				same &&= l.y == q.y && l.height == q.height && l.max_px == q.max_px && l.width == q.width
			}
		}
		testing.expectf(t, same, "matches at %d change the layout", p)
	}
	if s := shaper_get(&h.font); s != nil {
		testing.expect_value(t, len(s.lines), shaped_before) // no new shaping
	}
}

// A read-only label's highlights are judged at the label's own size
// (Label_Style.font_size, as label_draw lays it out): text at 3.36:1 fails
// at 12 points (4.5:1 required) and passes at 26 (3:1), with a
// background-only span that inherits both size and colour from the label.
@(test)
test_text_highlight_audit_uses_label_size :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	grey := dagda.Color{140, 140, 140, 255}
	white := dagda.Color{255, 255, 255, 255}
	for size in ([?]f32{12, 26}) {
		f := HL_Fixture{text = "small or large", editable = {2}, wrap = {1, 2}, nspans = 1}
		f.spans[0] = {start = 0, end = 5, style = {background = white}}
		styles := [?]dagda.Label_Style_Entry{{id = 1, style = {font_size = size, color = grey}}}
		h: Host
		hl_host(&h, &f, nil)
		h.app.label_styles = styles[:]
		defer hl_host_destroy(&h)
		if !testing.expect(t, font_init(&h.font) && host_rebuild_frame(&h)) { return }
		el, _ := dagda.find(h.frame, 1)
		pieces: [dynamic]Highlight_Audit
		defer delete(pieces)
		host_highlight_audit(&h, el, &pieces)
		if !testing.expect_value(t, len(pieces), 1) { return }
		p := pieces[0]
		testing.expectf(t, p.contrast > 3 && p.contrast < 4.5, "grey on white is between 3 and 4.5 (%v)", p.contrast)
		testing.expect_value(t, p.color, sdl.Color{140, 140, 140, 255})
		testing.expectf(t, p.required == (size < 24 ? 4.5 : 3), "%vpt label requires %v", size, p.required)
	}
}
