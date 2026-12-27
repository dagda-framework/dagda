#+test
package sdlhost

import "core:math"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// #460: rounded, padded, vertically centred text backgrounds (mention chips)
// for Text_Link (including hover_style) and Text_Style highlights, including
// wrapped lines, bidi/mixed runs on one line, and rounded editable fields.

@(private = "file")
CHIP_BG :: dagda.Color{40, 110, 80, 255}

@(private = "file")
CHIP_HOVER_BG :: dagda.Color{60, 150, 110, 255}

@(private = "file")
CHIP_INK :: dagda.Color{220, 250, 235, 255}

@(private = "file")
Chip_Fixture :: struct {
	read_text:    string,
	edit_text:    string,
	read_w:       f32,
	elements:     [2]dagda.Canvas_Element,
	editable:     [1]dagda.Object_Id,
	wrap:         [2]dagda.Object_Id,
	read_spans:   [4]dagda.Text_Style_Span,
	n_read_spans: int,
	edit_spans:   [4]dagda.Text_Style_Span,
	n_edit_spans: int,
	styled:       [2]dagda.Styled_Text_Entry,
	links:        [4]dagda.Text_Link,
	n_links:      int,
	field_styles: [1]dagda.Field_Style,
	n_fstyles:    int,
	label_styles: [1]dagda.Label_Style_Entry,
	n_lstyles:    int,
}

@(private = "file")
chip_canvas :: proc(data: rawptr) -> dagda.Canvas {
	f := (^Chip_Fixture)(data)
	rw := f.read_w > 0 ? f.read_w : 260
	f.elements = {
		{info = {id = 1, role = "msg.read"}, kind = .Label, text = f.read_text, bounds = {10, 10, rw, 140}},
		{info = {id = 2, role = "msg.edit"}, kind = .Label, text = f.edit_text, bounds = {290, 10, 260, 140}},
	}
	f.styled = {
		{id = 1, spans = f.read_spans[:f.n_read_spans]},
		{id = 2, spans = f.edit_spans[:f.n_edit_spans]},
	}
	return {size = {560, 160}, elements = f.elements[:]}
}

@(private = "file")
chip_host :: proc(h: ^Host, f: ^Chip_Fixture, renderer: ^sdl.Renderer) {
	h^ = Host{
		renderer = renderer,
		viewport = {560, 160},
		app = {
			user_data              = f,
			canvas                 = chip_canvas,
			text_edit              = {enabled = true},
			editable_text_targets  = f.editable[:],
			multiline_text_targets = f.editable[:],
			wrap_text_targets      = f.wrap[:],
			styled_texts           = f.styled[:],
			text_links             = f.links[:f.n_links],
			field_styles           = f.field_styles[:f.n_fstyles],
			label_styles           = f.label_styles[:f.n_lstyles],
		},
	}
}

@(private = "file")
chip_host_destroy :: proc(h: ^Host) {
	font_destroy(&h.font)
	text_edit_destroy(&h.text_edit)
	inline_text_destroy(&h.inline_text)
	delete(h.styled_texts)
	delete(h.styled_text_spans)
	delete(h.styled_text_aligns)
	delete(h.paragraph_indents)
	delete(h.paragraph_tabs)
	delete(h.tab_stops)
	delete(h.text_families)
	delete(h.label_styles)
	delete(h.field_styles)
	delete(h.toggle_buttons)
	dagda.frame_destroy(&h.frame)
	dagda.frame_destroy(&h.driver_frame)
}

@(private = "file")
chip_pixel :: proc(s: ^sdl.Surface, x, y: int) -> (c: sdl.Color) {
	assert(sdl.ReadSurfacePixel(s, i32(x), i32(y), &c.r, &c.g, &c.b, &c.a))
	return
}

@(private = "file")
chip_is_color :: proc(c: sdl.Color, target: dagda.Color, tol := 2) -> bool {
	return abs(int(c.r) - int(target.r)) <= tol &&
		abs(int(c.g) - int(target.g)) <= tol &&
		abs(int(c.b) - int(target.b)) <= tol
}

// Rounded corners leave outer corner pixels unpainted, horizontal padding
// extends paint left and right of the run, and vertical centring places the
// chip on the glyphs' ascender/descender box — for both Text_Link and
// Text_Style highlight spans, in read-only labels and editable fields.
@(test)
test_text_chip_rounded_corners_padding_and_vertical_centering :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO})) { return }
	defer sdl.Quit()
	surface := sdl.CreateSurface(560, 160, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	renderer := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, renderer != nil) { return }
	defer sdl.DestroyRenderer(renderer)

	text := "Hello @alice world"
	m_start := strings.index(text, "@alice")
	m_end := m_start + len("@alice")

	f := Chip_Fixture{
		read_text = text,
		edit_text = text,
		editable  = {2},
		wrap      = {1, 2},
		n_links   = 2,
	}
	// Link chip on both read-only label (1) and editable field (2).
	f.links[0] = {
		id          = 1,
		start       = m_start,
		end         = m_end,
		action_id   = 101,
		role        = "msg.mention",
		kind        = .Entity,
		style       = {color = CHIP_INK, background = CHIP_BG, background_radius = 6, background_padding = 5},
		hover_style = {background = CHIP_HOVER_BG},
	}
	f.links[1] = {
		id          = 2,
		start       = m_start,
		end         = m_end,
		action_id   = 102,
		role        = "edit.mention",
		kind        = .Entity,
		style       = {color = CHIP_INK, background = CHIP_BG, background_radius = 6, background_padding = 5},
	}

	h: Host
	chip_host(&h, &f, renderer)
	defer chip_host_destroy(&h)
	if !testing.expect(t, font_init(&h.font) && host_rebuild_frame(&h)) { return }

	host_draw(&h)
	sdl.FlushRenderer(renderer)

	for id in ([?]dagda.Object_Id{1, 2}) {
		el, ok := dagda.find(h.frame, id)
		rich, _ := dagda.styled_text_of(h.frame, id)
		if !testing.expect(t, ok) { return }
		layout := styled_text_layout_build(&h.font, h.frame, el.bounds, el.text, rich, LABEL_TEXT_COLOR,
			el_links = host_element_text_links(&h, id))
		defer styled_text_layout_destroy(&layout)
		if !testing.expect(t, len(layout.lines) >= 1) { return }
		line := layout.lines[0]
		gx0 := layout.text_x + styled_layout_offset_x_in_line(&layout, &h.font, line, m_start)
		gx1 := layout.text_x + styled_layout_offset_x_in_line(&layout, &h.font, line, m_end)
		asc := line.ascender
		desc := font_descender_face(&h.font, line.max_px, {})
		chip_y0 := layout.first_line_y + line.y + line.ascender - asc
		chip_h := asc + desc
		chip_x0 := gx0 - 5
		chip_x1 := gx1 + 5
		mid_y := int(math.floor(chip_y0 + chip_h * 0.5))

		// Background color behind the panel (outside the chip).
		panel_bg := chip_pixel(surface, int(el.bounds.x) + 4, int(el.bounds.y) + 4)

		// 1. Corner pixel (top-left, top-right, bottom-left, bottom-right) of
		//    the chip bounding box is unpainted (equals panel_bg) due to radius=6.
		tl := chip_pixel(surface, int(math.floor(chip_x0)), int(math.floor(chip_y0)))
		tr := chip_pixel(surface, int(math.ceil(chip_x1)) - 1, int(math.floor(chip_y0)))
		bl := chip_pixel(surface, int(math.floor(chip_x0)), int(math.ceil(chip_y0 + chip_h)) - 1)
		br := chip_pixel(surface, int(math.ceil(chip_x1)) - 1, int(math.ceil(chip_y0 + chip_h)) - 1)
		testing.expectf(t, tl == panel_bg, "el %d top-left corner should be unpainted: got %v want %v", id, tl, panel_bg)
		testing.expectf(t, tr == panel_bg, "el %d top-right corner should be unpainted: got %v want %v", id, tr, panel_bg)
		testing.expectf(t, bl == panel_bg, "el %d bottom-left corner should be unpainted: got %v want %v", id, bl, panel_bg)
		testing.expectf(t, br == panel_bg, "el %d bottom-right corner should be unpainted: got %v want %v", id, br, panel_bg)

		// 2. Padding extends chip paint left and right of the glyph run at mid-height.
		pad_left := chip_pixel(surface, int(math.floor(gx0 - 3)), mid_y)
		pad_right := chip_pixel(surface, int(math.floor(gx1 + 3)), mid_y)
		testing.expectf(t, chip_is_color(pad_left, CHIP_BG), "el %d left padding missing: got %v", id, pad_left)
		testing.expectf(t, chip_is_color(pad_right, CHIP_BG), "el %d right padding missing: got %v", id, pad_right)

		// 3. Vertical centring: 2px above the chip top (legacy line.y - 2) is
		//    NOT painted with CHIP_BG, and near bottom (baseline + desc - 1) IS painted.
		above_top := chip_pixel(surface, int((gx0 + gx1) * 0.5), int(math.floor(chip_y0)) - 2)
		testing.expectf(t, above_top == panel_bg, "el %d legacy top overhang should not be painted: got %v", id, above_top)
		near_bot := chip_pixel(surface, int(math.floor(gx0 - 1)), int(math.floor(chip_y0 + chip_h)) - 2)
		testing.expectf(t, chip_is_color(near_bot, CHIP_BG), "el %d descender area should be painted: got %v", id, near_bot)
	}

	// 4. Hovering link 101 switches chip background to CHIP_HOVER_BG while
	//    preserving background_radius=6 and background_padding=5 from link.style.
	h.inline_text.has_hovered = true
	h.inline_text.hovered_action_id = 101
	host_draw(&h)
	sdl.FlushRenderer(renderer)
	{
		el, _ := dagda.find(h.frame, 1)
		rich, _ := dagda.styled_text_of(h.frame, 1)
		layout := styled_text_layout_build(&h.font, h.frame, el.bounds, el.text, rich, LABEL_TEXT_COLOR,
			el_links = host_element_text_links(&h, 1))
		defer styled_text_layout_destroy(&layout)
		line := layout.lines[0]
		gx0 := layout.text_x + styled_layout_offset_x_in_line(&layout, &h.font, line, m_start)
		desc := font_descender_face(&h.font, line.max_px, {})
		chip_y0 := layout.first_line_y + line.y
		mid_y := int(math.floor(chip_y0 + (line.ascender + desc) * 0.5))
		panel_bg := chip_pixel(surface, int(el.bounds.x) + 4, int(el.bounds.y) + 4)
		hov_pad := chip_pixel(surface, int(math.floor(gx0 - 3)), mid_y)
		hov_corner := chip_pixel(surface, int(math.floor(gx0 - 5)), int(math.floor(chip_y0)))
		testing.expectf(t, chip_is_color(hov_pad, CHIP_HOVER_BG), "hover chip left pad should be hover color: got %v", hov_pad)
		testing.expectf(t, hov_corner == panel_bg, "hover chip corner should stay rounded: got %v", hov_corner)
	}

	// 5. Same check for Text_Style highlight spans (no links).
	f.n_links = 0
	f.n_read_spans = 1
	f.read_spans[0] = {
		start = m_start,
		end   = m_end,
		style = {color = CHIP_INK, background = CHIP_BG, background_radius = 50, background_padding = 5}, // huge radius clamps to h/2
	}
	h.app.text_links = nil
	h.inline_text.has_hovered = false
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	host_draw(&h)
	sdl.FlushRenderer(renderer)
	{
		el, _ := dagda.find(h.frame, 1)
		rich, _ := dagda.styled_text_of(h.frame, 1)
		layout := styled_text_layout_build(&h.font, h.frame, el.bounds, el.text, rich, LABEL_TEXT_COLOR)
		defer styled_text_layout_destroy(&layout)
		line := layout.lines[0]
		gx0 := layout.text_x + styled_layout_offset_x_in_line(&layout, &h.font, line, m_start)
		gx1 := layout.text_x + styled_layout_offset_x_in_line(&layout, &h.font, line, m_end)
		desc := font_descender_face(&h.font, line.max_px, {})
		chip_y0 := layout.first_line_y + line.y
		chip_h := line.ascender + desc
		mid_y := int(math.floor(chip_y0 + chip_h * 0.5))
		panel_bg := chip_pixel(surface, int(el.bounds.x) + 4, int(el.bounds.y) + 4)

		tl := chip_pixel(surface, int(math.floor(gx0 - 5)), int(math.floor(chip_y0)))
		pad_l := chip_pixel(surface, int(math.floor(gx0 - 3)), mid_y)
		pad_r := chip_pixel(surface, int(math.floor(gx1 + 3)), mid_y)
		testing.expectf(t, tl == panel_bg, "highlight pill corner should be unpainted: got %v", tl)
		testing.expectf(t, chip_is_color(pad_l, CHIP_BG), "highlight chip left pad missing: got %v", pad_l)
		testing.expectf(t, chip_is_color(pad_r, CHIP_BG), "highlight chip right pad missing: got %v", pad_r)
	}
}

// Layout, wrapping, hit-testing, and Resolved_Text_Link bounds are completely
// unchanged when background_radius and background_padding are set.
@(test)
test_text_chip_does_not_change_layout_or_hit_testing :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	text := "Ping @alice in #design about the quarterly roadmap update"
	a_start := strings.index(text, "@alice")
	a_end := a_start + len("@alice")
	d_start := strings.index(text, "#design")
	d_end := d_start + len("#design")

	f_plain := Chip_Fixture{read_text = text, edit_text = text, read_w = 210, editable = {2}, wrap = {1, 2}, n_links = 1, n_read_spans = 1}
	f_plain.links[0] = {id = 1, start = a_start, end = a_end, action_id = 101, role = "msg.alice", kind = .Entity, style = {background = CHIP_BG}}
	f_plain.read_spans[0] = {start = d_start, end = d_end, style = {background = CHIP_BG}}

	f_chip := f_plain
	f_chip.links[0].style.background_radius = 6
	f_chip.links[0].style.background_padding = 5
	f_chip.read_spans[0].style.background_radius = 6
	f_chip.read_spans[0].style.background_padding = 5

	h_plain: Host
	chip_host(&h_plain, &f_plain, nil)
	defer chip_host_destroy(&h_plain)
	h_chip: Host
	chip_host(&h_chip, &f_chip, nil)
	defer chip_host_destroy(&h_chip)
	if !testing.expect(t, font_init(&h_plain.font) && host_rebuild_frame(&h_plain)) { return }
	if !testing.expect(t, font_init(&h_chip.font) && host_rebuild_frame(&h_chip)) { return }

	// Resolved_Text_Link bounds and per-line rects must be identical.
	if !testing.expect_value(t, len(h_plain.frame.text_links), 1) { return }
	if !testing.expect_value(t, len(h_chip.frame.text_links), 1) { return }
	lp := h_plain.frame.text_links[0]
	lc := h_chip.frame.text_links[0]
	testing.expect_value(t, lc.bounds, lp.bounds)
	if testing.expect_value(t, len(lc.rects), len(lp.rects)) {
		for r, i in lp.rects {
			testing.expect_value(t, lc.rects[i], r)
		}
	}

	// Layout lines, runs, and hit-test offsets must be identical.
	el_p, _ := dagda.find(h_plain.frame, 1)
	el_c, _ := dagda.find(h_chip.frame, 1)
	rich_p, _ := dagda.styled_text_of(h_plain.frame, 1)
	rich_c, _ := dagda.styled_text_of(h_chip.frame, 1)
	lay_p := styled_text_layout_build(&h_plain.font, h_plain.frame, el_p.bounds, el_p.text, rich_p, LABEL_TEXT_COLOR, el_links = host_element_text_links(&h_plain, 1))
	defer styled_text_layout_destroy(&lay_p)
	lay_c := styled_text_layout_build(&h_chip.font, h_chip.frame, el_c.bounds, el_c.text, rich_c, LABEL_TEXT_COLOR, el_links = host_element_text_links(&h_chip, 1))
	defer styled_text_layout_destroy(&lay_c)

	if !testing.expect_value(t, len(lay_c.lines), len(lay_p.lines)) { return }
	for ln, i in lay_p.lines {
		c := lay_c.lines[i]
		testing.expectf(t, ln.byte_start == c.byte_start && ln.byte_end == c.byte_end && ln.y == c.y && ln.width == c.width, "line %d changed", i)
	}
	if !testing.expect_value(t, len(lay_c.runs), len(lay_p.runs)) { return }
	for rn, i in lay_p.runs {
		c := lay_c.runs[i]
		testing.expectf(t, rn.byte_start == c.byte_start && rn.byte_end == c.byte_end && rn.x == c.x && rn.width == c.width, "run %d changed", i)
	}
	// Sample hit-testing across the whole box.
	for y := el_p.bounds.y + 8; y < el_p.bounds.y + 100; y += 12 {
		for x := el_p.bounds.x + 8; x < el_p.bounds.x + el_p.bounds.width - 8; x += 15 {
			hp := styled_layout_hit_test(&lay_p, &h_plain.font, 0, 0, x, y)
			hc := styled_layout_hit_test(&lay_c, &h_chip.font, 0, 0, x, y)
			if !testing.expectf(t, hp == hc, "hit-test differed at (%v,%v): plain=%d chip=%d", x, y, hp, hc) { return }
		}
	}
}

// A wrapped link gets one rounded shape per visual line.
@(test)
test_text_chip_wrapped_link_one_shape_per_line :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO})) { return }
	defer sdl.Quit()
	surface := sdl.CreateSurface(560, 160, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	renderer := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, renderer != nil) { return }
	defer sdl.DestroyRenderer(renderer)

	text := "See the quarterly engineering roadmap document here"
	l_start := strings.index(text, "quarterly")
	l_end := strings.index(text, "roadmap") + len("roadmap")

	f := Chip_Fixture{read_text = text, edit_text = "", read_w = 210, editable = {2}, wrap = {1, 2}, n_links = 1}
	f.links[0] = {
		id        = 1,
		start     = l_start,
		end       = l_end,
		action_id = 101,
		role      = "msg.link",
		kind      = .Link,
		style     = {color = CHIP_INK, background = CHIP_BG, background_radius = 6, background_padding = 4},
	}

	h: Host
	chip_host(&h, &f, renderer)
	defer chip_host_destroy(&h)
	if !testing.expect(t, font_init(&h.font) && host_rebuild_frame(&h)) { return }
	host_draw(&h)
	sdl.FlushRenderer(renderer)

	if !testing.expect(t, len(h.frame.text_links) == 1 && len(h.frame.text_links[0].rects) >= 2, "link must wrap across at least 2 lines") { return }
	el, _ := dagda.find(h.frame, 1)
	rich, _ := dagda.styled_text_of(h.frame, 1)
	layout := styled_text_layout_build(&h.font, h.frame, el.bounds, el.text, rich, LABEL_TEXT_COLOR, el_links = host_element_text_links(&h, 1))
	defer styled_text_layout_destroy(&layout)
	panel_bg := chip_pixel(surface, int(el.bounds.x) + 4, int(el.bounds.y) + 4)

	lines_checked := 0
	for line in layout.lines {
		if l_end <= line.byte_start || l_start >= line.byte_end { continue }
		a := max(l_start, line.byte_start)
		b := min(l_end, line.byte_end)
		gx0 := layout.text_x + styled_layout_offset_x_in_line(&layout, &h.font, line, a)
		gx1 := layout.text_x + styled_layout_offset_x_in_line(&layout, &h.font, line, b)
		if gx1 <= gx0 { continue }
		desc := font_descender_face(&h.font, line.max_px, {})
		chip_y0 := layout.first_line_y + line.y
		chip_h := line.ascender + desc
		mid_y := int(math.floor(chip_y0 + chip_h * 0.5))

		// Each wrapped line's piece has rounded unpainted corners and painted padding.
		tl := chip_pixel(surface, int(math.floor(gx0 - 4)), int(math.floor(chip_y0)))
		tr := chip_pixel(surface, int(math.ceil(gx1 + 4)) - 1, int(math.floor(chip_y0)))
		pad_l := chip_pixel(surface, int(math.floor(gx0 - 2)), mid_y)
		pad_r := chip_pixel(surface, int(math.floor(gx1 + 2)), mid_y)
		testing.expectf(t, tl == panel_bg && tr == panel_bg, "wrapped line %d corners should be rounded: tl=%v tr=%v", lines_checked, tl, tr)
		testing.expectf(t, chip_is_color(pad_l, CHIP_BG) && chip_is_color(pad_r, CHIP_BG), "wrapped line %d padding should be painted: l=%v r=%v", lines_checked, pad_l, pad_r)
		lines_checked += 1
	}
	testing.expect(t, lines_checked >= 2, "checked at least 2 wrapped lines")
}

// A bidi link (LTR + RTL runs) on one visual line joins into ONE continuous
// rounded shape with no rounded seam between runs.
@(test)
test_text_chip_bidi_and_mixed_runs_single_shape :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO})) { return }
	defer sdl.Quit()
	surface := sdl.CreateSurface(560, 160, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	renderer := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, renderer != nil) { return }
	defer sdl.DestroyRenderer(renderer)

	// Mix LTR "@" + "hi " and RTL Hebrew "שלום" inside one link on one line.
	text := "ping @hi שלום ok"
	l_start := strings.index(text, "@hi")
	l_end := strings.index(text, " ok")
	rtl_start := strings.index(text, "שלום")

	f := Chip_Fixture{read_text = text, edit_text = "", read_w = 500, editable = {2}, wrap = {1, 2}, n_links = 1, n_read_spans = 1}
	f.links[0] = {
		id        = 1,
		start     = l_start,
		end       = l_end,
		action_id = 101,
		role      = "msg.bidi",
		kind      = .Entity,
		style     = {color = CHIP_INK, background = CHIP_BG, background_radius = 7, background_padding = 4},
	}
	// Also split with a bold span on the first half so even without a Hebrew
	// font fallback there are multiple runs inside the link.
	f.read_spans[0] = {start = l_start, end = rtl_start, style = {bold = true}}

	h: Host
	chip_host(&h, &f, renderer)
	defer chip_host_destroy(&h)
	if !testing.expect(t, font_init(&h.font) && host_rebuild_frame(&h)) { return }
	host_draw(&h)
	sdl.FlushRenderer(renderer)

	el, _ := dagda.find(h.frame, 1)
	rich, _ := dagda.styled_text_of(h.frame, 1)
	layout := styled_text_layout_build(&h.font, h.frame, el.bounds, el.text, rich, LABEL_TEXT_COLOR, el_links = host_element_text_links(&h, 1))
	defer styled_text_layout_destroy(&layout)
	if !testing.expect_value(t, len(layout.lines), 1) { return }
	line := layout.lines[0]

	// Confirm the link spans multiple runs on line 0.
	run_count := 0
	seam_x: f32 = 0
	min_x := max(f32)
	max_x := min(f32)
	for run in layout.runs[line.run_start:line.run_end] {
		if run.is_preedit || l_end <= run.byte_start || l_start >= run.byte_end { continue }
		run_count += 1
		rx0 := layout.text_x + line.origin_x + run.x
		rx1 := rx0 + run.width
		if run_count == 1 { seam_x = rx1 }
		min_x = min(min_x, rx0)
		max_x = max(max_x, rx1)
	}
	testing.expect(t, run_count >= 2, "link must span >= 2 runs (bidi/style split)")

	panel_bg := chip_pixel(surface, int(el.bounds.x) + 4, int(el.bounds.y) + 4)
	chip_y0 := int(math.floor(layout.first_line_y + line.y))
	// Outer corners of the joined chip are rounded (unpainted).
	testing.expect_value(t, chip_pixel(surface, int(math.floor(min_x - 4)), chip_y0), panel_bg)
	testing.expect_value(t, chip_pixel(surface, int(math.ceil(max_x + 4)) - 1, chip_y0), panel_bg)
	// At the internal run boundary (seam_x), the very top row of the chip
	// must be solidly painted with CHIP_BG — NO rounded notch/seam!
	for dx in -2 ..= 2 {
		px := chip_pixel(surface, int(math.round(seam_x)) + dx, chip_y0 + 1)
		testing.expectf(t, chip_is_color(px, CHIP_BG), "seam notch at x=%d (dx=%d): got %v", int(math.round(seam_x)) + dx, dx, px)
	}
}

// Inside an editable field with rounded corners, rounded highlight and link
// chips clip cleanly to the field's rounded inner region (no chip pixels leak
// outside the rounded field corner).
@(test)
test_text_chip_clipped_inside_rounded_field :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO})) { return }
	defer sdl.Quit()
	surface := sdl.CreateSurface(560, 160, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	renderer := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, renderer != nil) { return }
	defer sdl.DestroyRenderer(renderer)

	// Put a rounded highlight chip right at the start of a small, heavily
	// rounded field so the chip's padded left edge enters the field's top-left
	// corner cap.
	text := "@alice and @bob"
	f := Chip_Fixture{
		read_text    = "",
		edit_text    = text,
		editable     = {2},
		wrap         = {1, 2},
		n_edit_spans = 1,
		n_links      = 1,
		n_fstyles    = 1,
	}
	f.edit_spans[0] = {
		start = 0,
		end   = len("@alice"),
		style = {color = CHIP_INK, background = CHIP_BG, background_radius = 5, background_padding = 14},
	}
	f.links[0] = {
		id        = 2,
		start     = strings.index(text, "@bob"),
		end       = len(text),
		action_id = 102,
		role      = "edit.bob",
		kind      = .Entity,
		style     = {color = CHIP_INK, background = CHIP_HOVER_BG, background_radius = 5, background_padding = 4},
	}
	f.field_styles[0] = {id = 2, corner_radius = 24}

	h: Host
	chip_host(&h, &f, renderer)
	defer chip_host_destroy(&h)
	if !testing.expect(t, font_init(&h.font) && host_rebuild_frame(&h)) { return }
	host_draw(&h)
	sdl.FlushRenderer(renderer)

	el, _ := dagda.find(h.frame, 2)
	// Outside the field's rounded top-left corner (e.g. (x+2, y+2)), the pixel
	// must be the window backdrop, NEVER the chip colour.
	backdrop := chip_pixel(surface, 2, 2)
	corner := chip_pixel(surface, int(el.bounds.x) + 2, int(el.bounds.y) + 2)
	testing.expectf(t, corner == backdrop, "chip leaked outside rounded field top-left corner: got %v want %v", corner, backdrop)

	// Inside the field, both the highlight chip and the link chip actually painted.
	found_hl, found_link := false, false
	for y in int(el.bounds.y) + 4 ..< int(el.bounds.y + 60) {
		for x in int(el.bounds.x) + 4 ..< int(el.bounds.x + el.bounds.width) - 4 {
			c := chip_pixel(surface, x, y)
			if chip_is_color(c, CHIP_BG) { found_hl = true }
			if chip_is_color(c, CHIP_HOVER_BG) { found_link = true }
		}
	}
	testing.expect(t, found_hl, "highlight chip painted inside rounded field")
	testing.expect(t, found_link, "link chip painted inside rounded field")
}
