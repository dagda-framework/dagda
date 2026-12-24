#+test
package sdlhost

import "base:runtime"
import "core:math"
import "core:sync"
import "core:testing"
import "core:thread"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

@(private = "file")
TM_INK :: dagda.Color{255, 0, 255, 255}

@(private = "file")
TM_Case :: struct {
	id:      dagda.Object_Id,
	name:    string,
	text:    string,
	base_px: f32,
	wrap_w:  f32, // > 0 means wrapped label with interior width wrap_w
	styled:  bool,
	spans:   []dagda.Text_Style_Span,
	indents: []dagda.Paragraph_Indent,
}

@(private = "file")
TM_App :: struct {
	cases:        []TM_Case,
	elements:     [12]dagda.Canvas_Element,
	label_styles: [12]dagda.Label_Style_Entry,
	styled_list:  [12]dagda.Styled_Text_Entry,
	styled_spans: [24]dagda.Text_Style_Span,
	indents:      [12]dagda.Paragraph_Indent,
	wrap_ids:     [12]dagda.Object_Id,
	measured:     [12]Text_Metrics,
	measured_ok:  [12]bool,
	size_only:    [12]dagda.Size,
	n_elements:   int,
	n_styled:     int,
	n_spans:      int,
	n_indents:    int,
	n_wraps:      int,
	viewport:     dagda.Size,
}

@(private = "file")
tm_canvas :: proc(ud: rawptr) -> dagda.Canvas {
	a := (^TM_App)(ud)
	ts := system_appearance().text_scale
	a.n_elements = 0
	a.n_styled = 0
	a.n_spans = 0
	a.n_indents = 0
	a.n_wraps = 0

	y: f32 = 12
	for c, i in a.cases {
		px := c.base_px * ts
		// Build scaled spans/indents for this case.
		span_start := a.n_spans
		for sp in c.spans {
			s := sp
			if sz, has := dagda.text_style_font_size(s.style); has {
				s.style.font_size = sz * ts
			}
			a.styled_spans[a.n_spans] = s
			a.n_spans += 1
		}
		case_spans := a.styled_spans[span_start:a.n_spans]

		ind_start := a.n_indents
		for ind in c.indents {
			e := ind
			e.id = c.id
			a.indents[a.n_indents] = e
			a.n_indents += 1
		}
		case_indents := a.indents[ind_start:a.n_indents]

		m: Text_Metrics
		ok: bool
		if c.styled || len(case_spans) > 0 || len(case_indents) > 0 {
			entry := dagda.Styled_Text_Entry{id = c.id, spans = case_spans}
			a.styled_list[a.n_styled] = entry
			a.n_styled += 1
			m, ok = measure_styled_text(c.text, px, entry, case_indents, c.wrap_w)
			a.size_only[i] = m.size
		} else {
			m, ok = measure_text_metrics(c.text, px, c.wrap_w)
			a.size_only[i] = measure_text(c.text, px, c.wrap_w)
		}
		a.measured[i] = m
		a.measured_ok[i] = ok

		is_rich_path := c.styled || len(case_spans) > 0 || len(case_indents) > 0 || c.wrap_w > 0
		if c.wrap_w > 0 {
			a.wrap_ids[a.n_wraps] = c.id
			a.n_wraps += 1
		}

		// Size the label box directly from the measurement:
		// - plain single-line labels: box = .None, inset = 0, valign = .Middle -> fits exact m.size.
		// - plain multiline labels with valign = .Top: label_draw applies 12pt vertical pad_y.
		// - styled/wrapped labels: host uses LABEL_INSET horizontal padding and
		//   12pt vertical padding (text_edit_multiline_layout).
		box_w, box_h: f32
		if is_rich_path {
			inner_w := c.wrap_w > 0 ? c.wrap_w : math.ceil(m.size.width)
			box_w = inner_w + 2 * LABEL_INSET
			box_h = m.size.height + 24
			a.label_styles[a.n_elements] = {
				id = c.id,
				style = {box = .None, color = TM_INK, font_size = px, align = .Left, valign = .Top},
			}
		} else {
			box_w = math.ceil(m.size.width)
			box_h = m.size.height + (m.line_count > 1 ? 24 : 0)
			a.label_styles[a.n_elements] = {
				id = c.id,
				style = {box = .None, color = TM_INK, font_size = px, align = .Left, valign = m.line_count > 1 ? .Top : .Middle, inset = 0},
			}
		}

		a.elements[a.n_elements] = {
			info   = {id = c.id, role = c.name},
			kind   = .Label,
			text   = c.text,
			bounds = {x = 16, y = y, width = box_w, height = box_h},
		}
		a.n_elements += 1
		y += box_h + 12
	}
	return {size = a.viewport, elements = a.elements[:a.n_elements]}
}

// tm_ink_outside counts magenta ink pixels in a margin around rect_px that fall
// outside rect_px, and checks that at least one ink pixel was painted inside.
@(private = "file")
tm_ink_check :: proc(surface: ^sdl.Surface, rect: dagda.Rect, scale: i32) -> (inside: int, outside: int) {
	margin := i32(6 * scale)
	x0 := i32(math.floor(rect.x * f32(scale)))
	y0 := i32(math.floor(rect.y * f32(scale)))
	x1 := i32(math.ceil((rect.x + rect.width) * f32(scale)))
	y1 := i32(math.ceil((rect.y + rect.height) * f32(scale)))
	for y in max(y0 - margin, 0) ..< min(y1 + margin, surface.h) {
		for x in max(x0 - margin, 0) ..< min(x1 + margin, surface.w) {
			r, g, b, al: u8
			_ = sdl.ReadSurfacePixel(surface, x, y, &r, &g, &b, &al)
			if !(r > 100 && b > 100 && g < 80) {
				continue
			}
			if x < x0 || x >= x1 || y < y0 || y >= y1 {
				outside += 1
			} else {
				inside += 1
			}
		}
	}
	return
}

// Verifies that measured sizes equal the painted bounds of the same text in a
// label for plain, styled, wrapped, RTL, and emoji text, at 1x and 2x display
// density and at text scale 1.0 and 1.5 (including fractional scaled sizes).
@(test)
test_text_measure_matches_painted_labels_all_kinds_and_scales :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO}), "SDL_Init(VIDEO)") {
		return
	}
	defer sdl.Quit()

	styled_text := "Bold lead and big headline with italic tail"
	styled_spans := [?]dagda.Text_Style_Span{
		{start = 0, end = 9, style = {bold = true}},
		{start = 14, end = 26, style = {font_size = 24, bold = true}},
		{start = 32, end = 43, style = {italic = true}},
	}
	wrapped_styled_text := "Author: This is a styled message bubble that wraps neatly across multiple lines with a larger emphasis word."
	wrapped_styled_spans := [?]dagda.Text_Style_Span{
		{start = 0, end = 7, style = {bold = true}},
		{start = 87, end = 102, style = {font_size = 20, italic = true}},
	}
	indented_text := "- Hanging bullet paragraph that wraps onto continuation lines cleanly.\nSecond paragraph with its own indent."
	indented_list := [?]dagda.Paragraph_Indent{
		{paragraph = 0, left = 28, first_line = -14},
		{paragraph = 1, left = 16, first_line = 12},
	}

	cases := [?]TM_Case{
		{id = 1, name = "plain.single", text = "Hello, Dagda measurement!", base_px = 16},
		{id = 2, name = "plain.multi", text = "First line\nSecond longer line\nThird", base_px = 15},
		{id = 3, name = "plain.wrapped", text = "The quick brown fox jumps over the lazy dog again and again to wrap.", base_px = 15, wrap_w = 180},
		{id = 4, name = "styled.single", text = styled_text, base_px = 14, styled = true, spans = styled_spans[:]},
		{id = 5, name = "styled.wrapped", text = wrapped_styled_text, base_px = 14, wrap_w = 220, styled = true, spans = wrapped_styled_spans[:]},
		{id = 6, name = "styled.indented", text = indented_text, base_px = 14, wrap_w = 220, styled = true, indents = indented_list[:]},
		{id = 7, name = "rtl.single", text = "مرحبا بالعالم", base_px = 16, styled = true},
		{id = 8, name = "rtl.wrapped", text = "مرحبا بالعالم هذا نص عربي طويل يلتف على عدة أسطر متتالية", base_px = 16, wrap_w = 160},
		{id = 9, name = "emoji.single", text = "Status: ok 😀🚀🌍 done", base_px = 16, styled = true},
		{id = 10, name = "emoji.wrapped", text = "Reactions 😀🚀🌍 and a woman technologist 👩‍💻 wrapping across lines cleanly", base_px = 16, wrap_w = 180},
	}

	Config :: struct {
		pixel_scale: i32,
		text_scale:  f32,
		label:       string,
	}
	configs := [?]Config{
		{1, 1.0, "1x ts=1.0"},
		{2, 1.0, "2x ts=1.0"},
		{1, 1.5, "1x ts=1.5"},
		{2, 1.5, "2x ts=1.5"},
	}

	// Tall enough for every case stacked at text scale 1.5 (about 1,620 pt);
	// the fixture check below fails first if a case no longer fits.
	vp := dagda.Size{width = 760, height = 2000}
	metrics_1x_ts1: [len(cases)]Text_Metrics
	metrics_1x_ts15: [len(cases)]Text_Metrics

	for cfg in configs {
		surf := sdl.CreateSurface(i32(vp.width) * cfg.pixel_scale, i32(vp.height) * cfg.pixel_scale, .RGBA32)
		if !testing.expectf(t, surf != nil, "%s: CreateSurface", cfg.label) { return }
		defer sdl.DestroySurface(surf)
		renderer := sdl.CreateSoftwareRenderer(surf)
		if !testing.expectf(t, renderer != nil, "%s: CreateSoftwareRenderer", cfg.label) { return }
		defer sdl.DestroyRenderer(renderer)

		app_state := TM_App{
			cases    = cases[:],
			viewport = vp,
		}
		h: Host
		h.viewport = vp
		h.renderer = renderer
		h.menu.highlighted = -1
		h.appearance.initialized = true
		h.appearance.current = dagda.appearance_default()
		h.appearance.current.text_scale = cfg.text_scale
		h.app = App{
			title             = "Text Measure Parity",
			width             = i32(vp.width),
			height            = i32(vp.height),
			user_data         = &app_state,
			canvas            = tm_canvas,
			label_styles      = app_state.label_styles[:],
			styled_texts      = app_state.styled_list[:],
			paragraph_indents = app_state.indents[:],
			wrap_text_targets = app_state.wrap_ids[:],
		}
		if !testing.expectf(t, font_init(&h.font), "%s: font_init", cfg.label) { return }
		defer {
			font_destroy_textures(&h.font)
			font_destroy(&h.font)
			text_edit_destroy(&h.text_edit)
			dagda.frame_destroy(&h.driver_frame)
			dagda.frame_destroy(&h.frame)
			delete(h.label_styles)
			delete(h.styled_texts)
			delete(h.styled_text_spans)
			delete(h.styled_text_aligns)
			delete(h.paragraph_indents)
			delete(h.paragraph_tabs)
			delete(h.tab_stops)
			delete(h.text_families)
		}

		// Two rebuilds: first populates the measurement cache (cold), second
		// hits it (warm) and refreshes App table slice lengths after build.
		if !testing.expectf(t, host_rebuild_frame(&h), "%s: rebuild 1", cfg.label) { return }
		h.app.label_styles = app_state.label_styles[:app_state.n_elements]
		h.app.styled_texts = app_state.styled_list[:app_state.n_styled]
		h.app.paragraph_indents = app_state.indents[:app_state.n_indents]
		h.app.wrap_text_targets = app_state.wrap_ids[:app_state.n_wraps]
		if !testing.expectf(t, host_rebuild_frame(&h), "%s: rebuild 2", cfg.label) { return }
		for e in h.frame.elements {
			testing.expectf(t, e.bounds.y + e.bounds.height <= f32(vp.height),
				"%s: fixture: case %s ends at %v, below the %v pt viewport; make the viewport taller",
				cfg.label, e.info.role, e.bounds.y + e.bounds.height, vp.height)
		}

		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))

		scale_x, scale_y := host_render_scale(&h)
		testing.expectf(t, abs(scale_x - f32(cfg.pixel_scale)) < 0.01, "%s: scale_x %v", cfg.label, scale_x)
		testing.expectf(t, abs(scale_y - f32(cfg.pixel_scale)) < 0.01, "%s: scale_y %v", cfg.label, scale_y)

		info, info_ok := host_view_info(&h)
		if !testing.expect(t, info_ok) { return }

		for c, i in cases {
			testing.expectf(t, app_state.measured_ok[i], "%s/%s: measure ok", cfg.label, c.name)
			m := app_state.measured[i]
			testing.expectf(t, app_state.size_only[i] == m.size, "%s/%s: measure_text == metrics.size", cfg.label, c.name)
			testing.expectf(t, m.size.width > 0 && m.size.height > 0 && m.line_count >= 1 && m.baseline > 0,
				"%s/%s: non-empty metrics got %v", cfg.label, c.name, m)
			if c.wrap_w > 0 {
				testing.expectf(t, m.line_count >= 2, "%s/%s: expected wrapping (>=2 lines), got %d", cfg.label, c.name, m.line_count)
			}

			el, found := dagda.find(h.frame, c.id)
			if !testing.expectf(t, found, "%s/%s: element found", cfg.label, c.name) { continue }
			view := driver.element_view(h.frame, info, el)
			audit, a_ok := host_text_audit(&h, el, view)
			if !testing.expectf(t, a_ok, "%s/%s: audit ok", cfg.label, c.name) { continue }

			// 1. Exact agreement with painted text geometry in host_text_audit.
			testing.expectf(t, abs(m.size.width - audit.text.width) < 0.01,
				"%s/%s: width measured=%v painted=%v", cfg.label, c.name, m.size.width, audit.text.width)
			testing.expectf(t, m.line_count == audit.lines,
				"%s/%s: lines measured=%d painted=%d", cfg.label, c.name, m.line_count, audit.lines)

			rich, has_rich := dagda.styled_text_of(h.frame, c.id)
			if has_rich {
				testing.expectf(t, abs(m.size.height - audit.text.height) < 0.01,
					"%s/%s: height measured=%v painted=%v", cfg.label, c.name, m.size.height, audit.text.height)
				style := dagda.label_style_of(h.frame, c.id)
				default_px, _ := dagda.label_style_font_size(style)
				layout := styled_text_layout_build(&h.font, h.frame, el.bounds, el.text, rich, {},
					default_px = default_px, default_align = .Left, default_valign = .Top)
				defer styled_text_layout_destroy(&layout)
				testing.expectf(t, len(layout.lines) == m.line_count, "%s/%s: layout lines %d vs %d", cfg.label, c.name, len(layout.lines), m.line_count)
				if len(layout.lines) > 0 {
					testing.expectf(t, abs(m.baseline - layout.lines[0].ascender) < 0.01,
						"%s/%s: baseline measured=%v painted=%v", cfg.label, c.name, m.baseline, layout.lines[0].ascender)
				}
			} else {
				px := c.base_px * cfg.text_scale
				want_h := f32(audit.lines) * math.ceil(px * 1.35)
				testing.expectf(t, abs(m.size.height - want_h) < 0.01,
					"%s/%s: plain height measured=%v want=%v", cfg.label, c.name, m.size.height, want_h)
				want_base := font_ascender(&h.font, px)
				testing.expectf(t, abs(m.baseline - want_base) < 0.01,
					"%s/%s: plain baseline measured=%v want=%v", cfg.label, c.name, m.baseline, want_base)
			}

			// 2. Zero overflow in audit when sized from measurement.
			overflow := max(audit.left, audit.right, audit.top, audit.bottom)
			testing.expectf(t, overflow <= AUDIT_EPSILON,
				"%s/%s: overflow=%v (text=%v box=%v)", cfg.label, c.name, overflow, audit.text, audit.box)

			// 3. Pixels painted inside the element's box, with zero ink outside.
			inside, outside := tm_ink_check(surf, el.bounds, cfg.pixel_scale)
			testing.expectf(t, inside > 0, "%s/%s: expected painted ink pixels inside %v", cfg.label, c.name, el.bounds)
			testing.expectf(t, outside == 0, "%s/%s: found %d ink pixels outside %v", cfg.label, c.name, outside, el.bounds)
		}

		if cfg.pixel_scale == 1 && cfg.text_scale == 1.0 {
			for i in 0 ..< len(cases) {
				metrics_1x_ts1[i] = app_state.measured[i]
			}
		} else if cfg.pixel_scale == 2 && cfg.text_scale == 1.0 {
			// Logical metrics must be identical at 1x and 2x display density.
			for i in 0 ..< len(cases) {
				testing.expectf(t, app_state.measured[i] == metrics_1x_ts1[i],
					"%s: 2x metrics %v != 1x metrics %v", cases[i].name, app_state.measured[i], metrics_1x_ts1[i])
			}
		} else if cfg.pixel_scale == 1 && cfg.text_scale == 1.5 {
			for i in 0 ..< len(cases) {
				metrics_1x_ts15[i] = app_state.measured[i]
				// At text_scale 1.5, height and baseline strictly grow.
				testing.expectf(t, metrics_1x_ts15[i].size.height > metrics_1x_ts1[i].size.height,
					"%s: ts=1.5 height %v <= ts=1.0 %v", cases[i].name, metrics_1x_ts15[i].size.height, metrics_1x_ts1[i].size.height)
				testing.expectf(t, metrics_1x_ts15[i].baseline > metrics_1x_ts1[i].baseline,
					"%s: ts=1.5 baseline %v <= ts=1.0 %v", cases[i].name, metrics_1x_ts15[i].baseline, metrics_1x_ts1[i].baseline)
			}
		} else if cfg.pixel_scale == 2 && cfg.text_scale == 1.5 {
			for i in 0 ..< len(cases) {
				testing.expectf(t, app_state.measured[i] == metrics_1x_ts15[i],
					"%s: 2x ts=1.5 metrics %v != 1x ts=1.5 metrics %v", cases[i].name, app_state.measured[i], metrics_1x_ts15[i])
			}
		}
	}
}

@(test)
test_text_measure_indents_tabs_and_id_filtering :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	font: Font
	if !testing.expect(t, font_init(&font)) { return }
	defer font_destroy(&font)

	text := "Hello world\nSecond paragraph"
	plain_m, ok0 := measure_text_metrics_with_font(&font, text, 16)
	testing.expect(t, ok0)

	// Shared indent table with two IDs; only id=42 should apply.
	indents := [?]dagda.Paragraph_Indent{
		{id = 99, paragraph = 0, left = 200, first_line = 0},
		{id = 42, paragraph = 0, left = 20, first_line = 12},
		{id = 42, paragraph = 1, left = 36, first_line = -18},
		{id = 42, paragraph = -1, left = 50, first_line = 0}, // invalid: ignored
	}
	m, ok1 := measure_styled_text_with_font(&font, text, 16, {id = 42}, indents[:])
	testing.expect(t, ok1)
	testing.expect_value(t, m.line_count, 2)
	// Line 0 has indent 32, line 1 has indent 18; width must exceed plain_m.size.width.
	testing.expect(t, m.size.width > plain_m.size.width)
	// Ensure ID 99's 200pt indent was NOT applied.
	testing.expect(t, m.size.width < plain_m.size.width + 60)

	// Clamped negative first-line total (10 + -30 -> 0) matches unindented width.
	neg_ind := [?]dagda.Paragraph_Indent{{id = 0, paragraph = 0, left = 10, first_line = -30}}
	m_neg, ok_neg := measure_styled_text_with_font(&font, "Alpha", 16, {}, neg_ind[:])
	m_plain, _ := measure_text_metrics_with_font(&font, "Alpha", 16)
	testing.expect(t, ok_neg && abs(m_neg.size.width - m_plain.size.width) < 0.01)

	// Tab stops: right-aligned stop at 240 pushes the second column to end at 240.
	stops := [?]dagda.Tab_Stop{{position = 240, align = .Right}}
	tabs := [?]dagda.Paragraph_Tabs{{id = 7, paragraph = 0, stops = stops[:]}}
	m_tab, ok_tab := measure_styled_text_with_font(&font, "Item\t$42.00", 16, {id = 7}, nil, 0, "", tabs[:])
	testing.expect(t, ok_tab)
	testing.expectf(t, abs(m_tab.size.width - 240) < 0.5, "tabbed width=%v want ~240", m_tab.size.width)
}

@(test)
test_text_measure_cache_hits_zero_alloc_rollover_and_invalidation :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	font: Font
	if !testing.expect(t, font_init(&font)) { return }
	defer font_destroy(&font)

	Alloc_Counter :: struct {
		backing: runtime.Allocator,
		allocs:  int,
	}
	count_alloc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
		c := (^Alloc_Counter)(data)
		buf, err := c.backing.procedure(c.backing.data, mode, size, alignment, old, old_size, loc)
		if err == nil && size > 0 && mode in (bit_set[runtime.Allocator_Mode]{.Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed}) {
			c.allocs += 1
		}
		return buf, err
	}

	// 1. Plain cache miss then hit with zero allocations.
	text := "Cached wrapped paragraph with several words to measure cleanly."
	m1, ok1 := measure_text_metrics_with_font(&font, text, 16, 160)
	testing.expect(t, ok1)
	testing.expect_value(t, font.measure_cache.misses, u64(1))
	testing.expect_value(t, font.measure_cache.hits, u64(0))

	counter := Alloc_Counter{backing = context.allocator}
	saved_alloc := context.allocator
	context.allocator = {count_alloc, &counter}
	m2, ok2 := measure_text_metrics_with_font(&font, text, 16, 160)
	context.allocator = saved_alloc
	testing.expect(t, ok2 && m1 == m2)
	testing.expect_value(t, font.measure_cache.hits, u64(1))
	testing.expect_value(t, font.measure_cache.misses, u64(1))
	testing.expect_value(t, counter.allocs, 0)

	// 2. Styled cache hit with zero allocations, and background-only spans do
	// not miss or alter layout metrics.
	spans := [?]dagda.Text_Style_Span{
		{start = 0, end = 6, style = {bold = true}},
	}
	spans_with_bg := [?]dagda.Text_Style_Span{
		{start = 0, end = 6, style = {bold = true}},
		{start = 7, end = 14, style = {background = dagda.Color{255, 220, 80, 255}}},
	}
	s1, sok1 := measure_styled_text_with_font(&font, text, 16, {spans = spans[:]}, nil, 160)
	testing.expect(t, sok1)
	prev_hits := font.measure_cache.hits
	counter.allocs = 0
	context.allocator = {count_alloc, &counter}
	s2, sok2 := measure_styled_text_with_font(&font, text, 16, {spans = spans_with_bg[:]}, nil, 160)
	context.allocator = saved_alloc
	testing.expect(t, sok2 && s1 == s2)
	testing.expect_value(t, font.measure_cache.hits, prev_hits + 1)
	testing.expect_value(t, counter.allocs, 0)

	// 3. Generation rollover past TEXT_MEASURE_GEN_LIMIT promotes hot entries
	// without thrashing and keeps memory bounded.
	buf: [32]u8
	for i in 0 ..< TEXT_MEASURE_GEN_LIMIT + 100 {
		// Use distinct widths to avoid repeating strings cleanly.
		s := measure_text_with_font(&font, text, 14, f32(100 + i))
		testing.expect(t, s.width > 0 && s.height > 0)
	}
	_ = buf
	testing.expect(t, len(font.measure_cache.plain_prev) == TEXT_MEASURE_GEN_LIMIT)
	testing.expect(t, len(font.measure_cache.plain_curr) <= TEXT_MEASURE_GEN_LIMIT)

	// A hot entry now in plain_prev still hits and gets promoted into plain_curr.
	hits_before := font.measure_cache.hits
	m_hot, ok_hot := measure_text_metrics_with_font(&font, text, 16, 160)
	testing.expect(t, ok_hot && m_hot == m1)
	testing.expect_value(t, font.measure_cache.hits, hits_before + 1)

	// 4. font_clear_metrics invalidates and frees the entire cache.
	font_clear_metrics(&font)
	testing.expect_value(t, len(font.measure_cache.plain_curr), 0)
	testing.expect_value(t, len(font.measure_cache.plain_prev), 0)
	testing.expect_value(t, len(font.measure_cache.styled_curr), 0)
	testing.expect_value(t, len(font.measure_cache.styled_prev), 0)
	testing.expect_value(t, font.measure_cache.hits, u64(0))
	testing.expect_value(t, font.measure_cache.misses, u64(0))
}

@(test)
test_text_measure_edge_cases_and_builder_guard :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)

	// Outside a builder, host-scoped helpers return zero / false.
	testing.expect_value(t, measure_text("Hi", 16), dagda.Size{})
	_, ok_m := measure_text_metrics("Hi", 16)
	testing.expect(t, !ok_m)
	_, ok_s := measure_styled_text("Hi", 16)
	testing.expect(t, !ok_s)

	// Nil or unloaded font returns zero / false.
	unloaded: Font
	_, ok_nil := measure_text_metrics_with_font(nil, "Hi", 16)
	testing.expect(t, !ok_nil)
	_, ok_un := measure_text_metrics_with_font(&unloaded, "Hi", 16)
	testing.expect(t, !ok_un)

	font: Font
	if !testing.expect(t, font_init(&font)) { return }
	defer font_destroy(&font)

	// Invalid font sizes return false.
	for bad_px in ([?]f32{0, -1, math.nan_f32(), math.inf_f32(1), math.inf_f32(-1)}) {
		_, ok := measure_text_metrics_with_font(&font, "Hi", bad_px)
		testing.expectf(t, !ok, "font_size=%v should fail", bad_px)
	}

	// Non-positive / non-finite max_width is treated as unconstrained (0).
	base_m, ok_base := measure_text_metrics_with_font(&font, "Hello world", 16, 0)
	testing.expect(t, ok_base)
	for bad_mw in ([?]f32{-10, math.nan_f32(), math.inf_f32(1), math.inf_f32(-1)}) {
		m, ok := measure_text_metrics_with_font(&font, "Hello world", 16, bad_mw)
		testing.expectf(t, ok && m == base_m, "max_width=%v got %v want %v", bad_mw, m, base_m)
	}

	// Empty string: width 0, 1 line, line height ceil(px*1.35), valid baseline.
	empty_m, ok_empty := measure_text_metrics_with_font(&font, "", 16)
	testing.expect(t, ok_empty)
	testing.expect_value(t, empty_m.size.width, f32(0))
	testing.expect_value(t, empty_m.size.height, math.ceil(f32(16) * 1.35))
	testing.expect_value(t, empty_m.line_count, 1)
	testing.expect(t, empty_m.baseline > 0)

	// Empty wrapped string matches empty unconstrained string.
	empty_wrap, ok_ew := measure_text_metrics_with_font(&font, "", 16, 120)
	testing.expect(t, ok_ew && empty_wrap == empty_m)

	// Trailing newline adds an empty second line.
	trail_m, ok_trail := measure_text_metrics_with_font(&font, "Hi\n", 16)
	testing.expect(t, ok_trail)
	testing.expect_value(t, trail_m.line_count, 2)
	testing.expect_value(t, trail_m.size.height, 2 * math.ceil(f32(16) * 1.35))

	// Invalid spans (out of range, reversed, mid-grapheme on e + U+0301) are
	// ignored deterministically and match plain measurement.
	decomposed := "cafe\u0301"
	bad_spans := [?]dagda.Text_Style_Span{
		{start = -1, end = 2, style = {bold = true}},
		{start = 3, end = 3, style = {bold = true}},
		{start = 4, end = 2, style = {bold = true}},
		{start = 0, end = 99, style = {bold = true}},
		{start = 3, end = 4, style = {bold = true}}, // splits 'e' + U+0301
	}
	m_bad, ok_bad := measure_styled_text_with_font(&font, decomposed, 16, {spans = bad_spans[:]})
	m_dec, _ := measure_text_metrics_with_font(&font, decomposed, 16)
	testing.expect(t, ok_bad && m_bad == m_dec)
}

@(test)
test_text_measure_registered_font_family_on_first_build :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	font: Font
	if !testing.expect(t, font_init(&font)) { return }
	primary := font.font_path
	// Register a family pointing to the host's primary font file so this test
	// works deterministically on every machine without assuming extra fonts.
	reg_families := [1]Font_Family{{name = "AppSans", regular = primary}}

	FAM_App :: struct {
		el:       [1]dagda.Canvas_Element,
		measured: Text_Metrics,
		ok:       bool,
	}
	fam_canvas :: proc(ud: rawptr) -> dagda.Canvas {
		a := (^FAM_App)(ud)
		a.measured, a.ok = measure_text_metrics("Hello family", 18, 0, "AppSans")
		a.el[0] = {info = {id = 1, role = "fam"}, kind = .Label, text = "Hello family", bounds = {0, 0, 200, 40}}
		return {size = {300, 100}, elements = a.el[:]}
	}

	app_state: FAM_App
	h: Host
	h.viewport = {300, 100}
	h.menu.highlighted = -1
	h.app = App{
		title         = "Family Measure",
		width         = 300,
		height        = 100,
		user_data     = &app_state,
		canvas        = fam_canvas,
		font_families = reg_families[:],
	}
	h.font = font
	defer {
		font_destroy(&h.font)
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		delete(h.text_families)
	}

	// Frame 1: measure_text_metrics must see App.font_families before
	// host_resolve_styled_texts has ever run.
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, app_state.ok)
	testing.expect(t, len(h.font.families) == 1)
	testing.expect(t, app_state.measured.size.width > 0)
}

@(test)
test_text_measure_worker_thread_with_own_font :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	host_font: Font
	if !testing.expect(t, font_init(&host_font)) { return }
	defer font_destroy(&host_font)

	samples := [?]string{
		"Short single line",
		"A wrapped paragraph with enough words to break onto multiple lines cleanly.",
		"مرحبا بالعالم هذا نص عربي",
		"Emoji row 😀🚀🌍 wrapping across a narrow bubble width cleanly.",
	}
	expected: [len(samples)]Text_Metrics
	for s, i in samples {
		m, ok := measure_text_metrics_with_font(&host_font, s, 15, 160)
		testing.expect(t, ok)
		expected[i] = m
	}

	Worker_Data :: struct {
		font_path: string,
		inputs:    []string,
		results:   [4]Text_Metrics,
		ok:        bool,
	}
	worker_proc :: proc(th: ^thread.Thread) {
		wd := (^Worker_Data)(th.data)
		wf: Font
		if !font_init_with_paths(&wf, wd.font_path) {
			return
		}
		defer font_destroy(&wf)
		for _ in 0 ..< 5 {
			for s, i in wd.inputs {
				m, ok := measure_text_metrics_with_font(&wf, s, 15, 160)
				if !ok {
					return
				}
				wd.results[i] = m
			}
		}
		wd.ok = true
	}

	// Only pass primary path (and no fallbacks) vs default font: build a
	// reference font initialized the exact same way for bit-identical parity.
	ref_font: Font
	if !testing.expect(t, font_init_with_paths(&ref_font, host_font.font_path)) { return }
	defer font_destroy(&ref_font)
	for s, i in samples {
		expected[i], _ = measure_text_metrics_with_font(&ref_font, s, 15, 160)
	}

	w1 := Worker_Data{font_path = host_font.font_path, inputs = samples[:]}
	w2 := Worker_Data{font_path = host_font.font_path, inputs = samples[:]}
	t1 := thread.create(worker_proc)
	t2 := thread.create(worker_proc)
	t1.data = &w1
	t2.data = &w2
	thread.start(t1)
	thread.start(t2)
	thread.join(t1)
	thread.join(t2)
	thread.destroy(t1)
	thread.destroy(t2)

	testing.expect(t, w1.ok && w2.ok)
	for i in 0 ..< len(samples) {
		testing.expect_value(t, w1.results[i], expected[i])
		testing.expect_value(t, w2.results[i], expected[i])
	}
}

@(test)
test_measure_canvas_element_reuses_wrapped_styled_engine :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	WRAP_ID :: dagda.Object_Id(10)
	WRAP_TEXT :: "Measured through measure_canvas_element with wrapping and styled spans."

	MCE_App :: struct {
		el:        [1]dagda.Canvas_Element,
		styles:    [1]dagda.Label_Style_Entry,
		spans:     [1]dagda.Text_Style_Span,
		rich:      [1]dagda.Styled_Text_Entry,
		wraps:     [1]dagda.Object_Id,
		el_size:   dagda.Size,
		text_m:    Text_Metrics,
		ok:        bool,
	}
	mce_canvas :: proc(ud: rawptr) -> dagda.Canvas {
		a := (^MCE_App)(ud)
		el := dagda.Canvas_Element{info = {id = WRAP_ID, role = "bubble"}, kind = .Label, text = WRAP_TEXT}
		sz, ok1 := measure_canvas_element(el, 220)
		m, ok2 := measure_styled_text(WRAP_TEXT, 16, a.rich[0], nil, 220 - 2 * LABEL_INSET)
		a.el_size = sz
		a.text_m = m
		a.ok = ok1 && ok2
		el.bounds = {12, 12, sz.width, sz.height}
		a.el[0] = el
		return {size = {400, 240}, elements = a.el[:]}
	}

	a: MCE_App
	a.styles[0] = {id = WRAP_ID, style = {font_size = 16, align = .Left, valign = .Top}}
	a.spans[0] = {start = 0, end = 8, style = {bold = true, font_size = 20}}
	a.rich[0] = {id = WRAP_ID, spans = a.spans[:]}
	a.wraps[0] = WRAP_ID

	h: Host
	h.viewport = {400, 240}
	h.menu.highlighted = -1
	h.app = App{
		title             = "MCE Wrapped",
		width             = 400,
		height            = 240,
		user_data         = &a,
		canvas            = mce_canvas,
		label_styles      = a.styles[:],
		styled_texts      = a.rich[:],
		wrap_text_targets = a.wraps[:],
	}
	if !testing.expect(t, font_init(&h.font)) { return }
	defer {
		font_destroy(&h.font)
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		delete(h.label_styles)
		delete(h.styled_texts)
		delete(h.styled_text_spans)
		delete(h.styled_text_aligns)
		delete(h.text_families)
	}
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	testing.expect(t, a.ok)
	testing.expect(t, a.text_m.line_count >= 2)
	testing.expect_value(t, a.el_size.width, math.ceil(a.text_m.size.width) + 2 * LABEL_INSET)
	testing.expect_value(t, a.el_size.height, math.ceil(a.text_m.size.height) + 24)
}
