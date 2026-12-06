package sdlhost

import "core:mem"
import "core:os"
import "core:testing"
import "core:unicode/utf8"
import "dagda:dagda"

// Shaped text (#183) on real fonts: Liberation Sans (Latin), Noto Sans
// Arabic, Noto Sans CJK. CI installs them; set DAGDA_REQUIRE_SHAPING_FONTS=1
// to fail rather than skip when one is missing.

@(private = "file")
SHAPE_LATIN := [?]string{
	"/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf",
	"/usr/share/fonts/liberation/LiberationSans-Regular.ttf",
}
@(private = "file")
SHAPE_FALLBACKS := [?]string{
	"/usr/share/fonts/truetype/noto/NotoSansArabic-Regular.ttf",
	"/usr/share/fonts/noto/NotoSansArabic-Regular.ttf",
	"/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
	"/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc",
}

@(private = "file")
shape_test_font :: proc(t: ^testing.T, font: ^Font) -> bool {
	latin := ""
	for p in SHAPE_LATIN {
		if os.exists(p) {
			latin = p
			break
		}
	}
	fallbacks := make([dynamic]string, 0, 4)
	defer delete(fallbacks)
	arabic, cjk := false, false
	for p in SHAPE_FALLBACKS {
		if os.exists(p) {
			append(&fallbacks, p)
			arabic ||= len(p) > 0 && contains(p, "Arabic")
			cjk ||= contains(p, "CJK")
		}
	}
	if latin == "" || !arabic || !cjk {
		required := os.get_env("DAGDA_REQUIRE_SHAPING_FONTS", context.temp_allocator) == "1"
		testing.expect(t, !required, "shaping fonts missing (install fonts-liberation fonts-noto-core fonts-noto-cjk)")
		return false
	}
	if !testing.expect(t, font_init_with_paths(font, latin, fallbacks[:])) {
		return false
	}
	return testing.expect(t, shaper_get(font) != nil, "kb_text_shape parsed the primary font")
}

@(private = "file")
contains :: proc(s, sub: string) -> bool {
	for i in 0 ..= len(s) - len(sub) {
		if len(sub) <= len(s) && s[i:i + len(sub)] == sub {
			return true
		}
	}
	return false
}

// The issue's line: Latin, Arabic, a combining mark and CJK.
@(private = "file")
MIXED :: "Hi مرحبا é 漢字"

@(test)
test_shape_clusters_marks_and_joining :: proc(t: ^testing.T) {
	font: Font
	if !shape_test_font(t, &font) {
		return
	}
	defer font_destroy(&font)
	line := shape_line(&font, MIXED, 20, .Regular)
	if !testing.expect(t, line != nil) {
		return
	}
	// Clusters are grapheme clusters: e + U+0301 is one cluster of 3 bytes.
	n := 0
	it := utf8.decode_grapheme_iterator_make(MIXED)
	for {
		_, _, ok := utf8.decode_grapheme_iterate(&it)
		if !ok {
			break
		}
		n += 1
	}
	testing.expect_value(t, len(line.clusters), n)
	e_at := len("Hi مرحبا ")
	ci := -1
	for c, i in line.clusters {
		if c.start == e_at {
			ci = i
		}
		testing.expect(t, c.x1 >= c.x0, "extent is ordered")
	}
	if testing.expect(t, ci >= 0) {
		testing.expect_value(t, line.clusters[ci].end, e_at + 3)
	}
	// Arabic letters are RTL clusters and use joined (contextual) glyphs: the
	// shaped meem differs from the isolated meem.
	meem := len("Hi ")
	alone := shape_line(&font, "م", 20, .Regular)
	alone_id := alone.glyphs[0].id
	line = shape_line(&font, MIXED, 20, .Regular)
	joined_id: u16
	for g in line.glyphs {
		if line.clusters[g.cluster].start == meem {
			joined_id = g.id
		}
	}
	testing.expect(t, joined_id != 0 && joined_id != alone_id, "initial form differs from isolated")
	for c in line.clusters {
		if c.start >= meem && c.start < len("Hi مرحبا") {
			testing.expect(t, c.rtl)
		}
	}
	// CJK came from the fallback face; widths are positive.
	kan := len("Hi مرحبا é ")
	for c in line.clusters {
		if c.start == kan {
			testing.expect(t, c.x1 - c.x0 > 10)
		}
	}
}

@(test)
test_shape_caret_hit_round_trip_on_cluster_boundaries :: proc(t: ^testing.T) {
	font: Font
	if !shape_test_font(t, &font) {
		return
	}
	defer font_destroy(&font)
	line := shape_line(&font, MIXED, 20, .Regular)
	if !testing.expect(t, line != nil) {
		return
	}
	// Every caret position is a cluster boundary; hitting its x returns an
	// offset whose caret is at the same x.
	boundaries := make([dynamic]int)
	defer delete(boundaries)
	for c in line.clusters {
		append(&boundaries, c.start)
	}
	append(&boundaries, len(MIXED))
	for o in boundaries {
		for aff in Caret_Affinity {
			x := shaped_caret_x(line, o, aff)
			hit, hit_aff := shaped_hit_test(line, x)
			testing.expectf(t, abs(shaped_caret_x(line, hit, hit_aff) - x) < 0.01, "offset %d %v x %v hit %d %v", o, aff, x, hit, hit_aff)
		}
	}
	// A hit anywhere never lands inside a cluster (never between e and the mark).
	mark := len("Hi مرحبا e")
	for x := f32(-5); x < line.width + 5; x += 0.5 {
		hit, _ := shaped_hit_test(line, x)
		testing.expect(t, hit != mark && hit != mark + 1, "hit inside e+U+0301")
		found := hit == len(MIXED)
		for c in line.clusters {
			found ||= c.start == hit
		}
		testing.expectf(t, found, "hit %d at x %v is a cluster boundary", hit, x)
	}
	// Inside the Arabic word the caret moves right-to-left as the offset grows.
	a0 := len("Hi ")
	prev := shaped_caret_x(line, a0 + 2, .Backward)
	for o := a0 + 4; o <= len("Hi مرحبا"); o += 2 {
		x := shaped_caret_x(line, o, .Backward)
		testing.expectf(t, x < prev, "offset %d at %v left of %v", o, x, prev)
		prev = x
	}
}

@(test)
test_shape_selection_spans_and_visual_moves :: proc(t: ^testing.T) {
	font: Font
	if !shape_test_font(t, &font) {
		return
	}
	defer font_destroy(&font)
	line := shape_line(&font, MIXED, 20, .Regular)
	if !testing.expect(t, line != nil) {
		return
	}
	// Selecting "i مر" (Latin then the first two Arabic letters) is one
	// logical range but two visual spans: the Arabic word is reversed.
	spans := make([dynamic]Shaped_Span)
	defer delete(spans)
	shaped_selection_spans(line, 1, len("Hi مر"), &spans)
	testing.expect_value(t, len(spans), 2)
	// Visual Right from the start visits every cluster boundary position
	// left to right with strictly increasing x until the right edge.
	o, aff := 0, Caret_Affinity.Auto
	x := shaped_caret_x(line, 0)
	steps := 0
	for steps < 64 {
		next, next_aff := shaped_visual_move(line, o, aff, 1)
		nx := shaped_caret_x(line, next, next_aff)
		if next == o && abs(nx - x) < 0.01 {
			break
		}
		testing.expectf(t, nx > x, "Right did not move right: %d (%v) -> %d (%v)", o, x, next, nx)
		o, aff, x = next, next_aff, nx
		steps += 1
	}
	// And back: Left from the right edge returns to x = 0.
	for _ in 0 ..< 64 {
		prev, prev_aff := shaped_visual_move(line, o, aff, -1)
		px := shaped_caret_x(line, prev, prev_aff)
		if prev == o && abs(px - x) < 0.01 {
			break
		}
		testing.expectf(t, px < x, "Left did not move left: %d (%v) -> %d (%v)", o, x, prev, px)
		o, aff, x = prev, prev_aff, px
	}
	testing.expect(t, abs(x) < 0.01, "Left returns to the left edge")
	x = shaped_caret_x(line, len(MIXED))
	testing.expect(t, abs(x - line.width) < 0.5 || abs(x - shaped_caret_x(line, len(MIXED))) < 0.01, "reached the right edge")
	testing.expect(t, steps >= len(line.clusters) - 1, "visited every cluster")
	// Logical Right through Arabic is visual Left.
	a := len("Hi م")
	testing.expect(t, shaped_caret_x(line, a + 2) < shaped_caret_x(line, a))
}

@(test)
test_shape_line_breaks_keep_clusters :: proc(t: ^testing.T) {
	font: Font
	if !shape_test_font(t, &font) {
		return
	}
	defer font_destroy(&font)
	text := "Alpha مرحبا بالعالم ééé 漢字漢字漢字 omega"
	line := shape_line(&font, text, 20, .Regular)
	if !testing.expect(t, line != nil) {
		return
	}
	breaks := make([dynamic]int)
	defer delete(breaks)
	testing.expect(t, shaped_break_lines(line, 70, &breaks))
	testing.expect(t, len(breaks) >= 3, "wraps into several lines")
	starts := make(map[int]bool)
	defer delete(starts)
	for c in line.clusters {
		starts[c.start] = true
	}
	for b in breaks {
		testing.expectf(t, starts[b], "break %d is a cluster boundary", b)
	}
}

// A wrapper allocator that fails exactly the fail_at-th allocation or resize
// and passes everything else to a tracking allocator.
@(private = "file")
Fail_Nth :: struct {
	backing: mem.Allocator,
	count:   int,
	fail_at: int,
	failed:  bool,
}

@(private = "file")
fail_nth_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	st := (^Fail_Nth)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		st.count += 1
		if st.count == st.fail_at {
			st.failed = true
			return nil, .Out_Of_Memory
		}
	}
	return st.backing.procedure(st.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// Every allocation the shaping path makes (font parsing, fallback loading,
// contexts, bidi scratch, the line cache, glyph cache, selection, visual
// moves, line breaking, preedit splicing) is failed in turn. Each run must
// either produce a consistent layout or report no layout, never index a
// missing buffer, and leave nothing allocated once the shaper is destroyed.
@(test)
test_shape_allocation_failures_release_partial_state :: proc(t: ^testing.T) {
	font: Font
	if !shape_test_font(t, &font) {
		return
	}
	defer font_destroy(&font)
	text := "Hi ⁧مرحبا (12)⁩ é 漢字"
	// Warm the Font's own unshaped caches (fallback faces and per-code-point
	// glyphs, persistent Font storage) with the normal allocator, so the
	// failing allocator sees only the shaping path and its fallbacks.
	{
		off := Shaper{failed = true}
		font_shaper_destroy(&font)
		font.shaper = &off
		_ = font_measure_width_styled(&font, text, 20, .Regular)
		font.shaper = nil
	}
	completed := false
	runs := 0
	for fail_at in 1 ..= 4000 {
		font_shaper_destroy(&font)
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		st := Fail_Nth{backing = mem.tracking_allocator(&track), fail_at = fail_at}
		failing := mem.Allocator{procedure = fail_nth_proc, data = &st}
		// kb_text_shape's own allocations: tracked, never failed (see
		// shape_kbts_allocator_override).
		kb_alloc := mem.tracking_allocator(&track)
		shape_kbts_allocator_override = &kb_alloc
		saved := font.allocator
		font.allocator = failing
		{
			context.allocator = failing
			line := shape_line(&font, text, 20, .Regular)
			if line != nil {
				testing.expect(t, len(line.clusters) > 0 && len(line.glyphs) > 0)
				for c in line.clusters {
					testing.expect(t, c.x0 >= 0 && c.x1 >= c.x0)
				}
				_ = shaped_caret_x(line, len("Hi "), .Forward)
				_, _ = shaped_hit_test(line, line.width / 2)
				spans := make([dynamic]Shaped_Span, failing)
				shaped_selection_spans(line, 1, len(text) - 1, &spans)
				delete(spans)
				_, _ = shaped_visual_move(line, len(text), .Auto, -1)
				breaks := make([dynamic]int, failing)
				_ = shaped_break_lines(line, 60, &breaks)
				delete(breaks)
				// Wrapped continuation of the same paragraph.
				_ = shape_line_range(&font, text, len("Hi "), len(text), 20, .Regular)
			}
			display, owned := splice_preedit(text, 4, 4, "にほ")
			testing.expect(t, owned || display == text)
			if owned {
				delete(display)
			}
			_ = text_caret_x(&font, text, 20, .Regular, len(text))
		}
		font_shaper_destroy(&font)
		shape_kbts_allocator_override = nil
		font.allocator = saved
		leaks := len(track.allocation_map)
		bad := len(track.bad_free_array)
		mem.tracking_allocator_destroy(&track)
		testing.expectf(t, leaks == 0, "fail_at %d: %d allocations leaked", fail_at, leaks)
		testing.expectf(t, bad == 0, "fail_at %d: %d bad frees", fail_at, bad)
		runs += 1
		if !st.failed {
			completed = true
			break
		}
		if leaks != 0 || bad != 0 {
			break
		}
	}
	testing.expectf(t, completed, "a run without failures completed (after %d runs)", runs)
	testing.expect(t, runs > 20, "the path makes many allocations, each failed once")
}

// Bidi across a style boundary: a larger font size covers the second half of
// an Arabic word. The word still reads right to left as one unit: its
// logically later (styled) half is placed to the left, and caret, hit test
// and selection agree across the boundary.
@(test)
test_styled_bidi_across_style_boundary :: proc(t: ^testing.T) {
	font: Font
	if !shape_test_font(t, &font) {
		return
	}
	defer font_destroy(&font)
	text := "ab مرحبا cd"
	split := len("ab مر")
	word_end := len("ab مرحبا")
	spans := [1]dagda.Text_Style_Span{{start = split, end = word_end, style = {font_size = 30}}}
	styled := dagda.Styled_Text_Entry{id = 7, spans = spans[:]}
	layout := styled_text_layout_build(&font, {}, {0, 0, 600, 80}, text, styled, LABEL_TEXT_COLOR)
	defer styled_text_layout_destroy(&layout)
	if !testing.expect_value(t, len(layout.lines), 1) {
		return
	}
	line := layout.lines[0]
	x_of_run :: proc(layout: ^Styled_Text_Layout, line: Styled_Line, byte: int) -> (f32, bool) {
		for run in layout.runs[line.run_start:line.run_end] {
			if !run.is_preedit && byte >= run.byte_start && byte < run.byte_end {
				return run.x, run.level % 2 == 1
			}
		}
		return -1, false
	}
	first_x, first_rtl := x_of_run(&layout, line, len("ab "))
	second_x, second_rtl := x_of_run(&layout, line, split)
	testing.expect(t, first_rtl && second_rtl, "both halves are right-to-left runs")
	testing.expectf(t, second_x < first_x, "styled second half (x=%v) is left of the first (x=%v)", second_x, first_x)
	// Caret x decreases strictly through the word, across the style boundary.
	prev := styled_layout_offset_x_in_line(&layout, &font, line, len("ab م"))
	for o := len("ab م") + 2; o < word_end; o += 2 {
		x := styled_layout_offset_x_in_line(&layout, &font, line, o)
		testing.expectf(t, x < prev, "offset %d at %v is left of %v", o, x, prev)
		prev = x
	}
	// Hit testing each interior caret position returns that offset.
	for o := len("ab م"); o < word_end; o += 2 {
		x := styled_layout_offset_x_in_line(&layout, &font, line, o)
		hit := styled_layout_hit_test_line_x(&layout, &font, 0, x)
		hx := styled_layout_offset_x_in_line(&layout, &font, line, hit)
		testing.expectf(t, abs(hx - x) < 0.5, "offset %d (x %v) hit %d (x %v)", o, x, hit, hx)
	}
	// Latin after the word is to its right; Latin before it to its left.
	ab_x := styled_layout_offset_x_in_line(&layout, &font, line, 1)
	cd_x := styled_layout_offset_x_in_line(&layout, &font, line, len(text) - 1)
	testing.expect(t, ab_x < second_x && cd_x > first_x)
}

// A paragraph listed in Frame.wrap_text_targets breaks into visual lines that
// tile it, each after a space (so the lam-alef ligature and e + U+0301 stay
// whole), with the Arabic word that starts a continuation line still placed
// right-to-left inside the paragraph's left-to-right line. The caret at a
// soft break belongs to the next line; a hit right of a wrapped line stays on
// it. Without the opt-in the same paragraph is one line.
@(test)
test_styled_soft_wrap_layout :: proc(t: ^testing.T) {
	font: Font
	if !shape_test_font(t, &font) {
		return
	}
	defer font_destroy(&font)
	text := "Hi there مرحبا office السلام é café ok"
	styled := dagda.Styled_Text_Entry{id = 3}
	bounds := dagda.Rect{0, 0, 300, 200}

	plain := styled_text_layout_build(&font, {}, bounds, text, styled, LABEL_TEXT_COLOR)
	defer styled_text_layout_destroy(&plain)
	testing.expect_value(t, len(plain.lines), 1)

	ids := [1]dagda.Object_Id{3}
	frame := dagda.Frame{wrap_text_targets = ids[:]}
	layout := styled_text_layout_build(&font, frame, bounds, text, styled, LABEL_TEXT_COLOR)
	defer styled_text_layout_destroy(&layout)
	if !testing.expect(t, len(layout.lines) >= 2) {
		return
	}
	testing.expect_value(t, layout.lines[0].byte_start, 0)
	testing.expect_value(t, layout.lines[len(layout.lines) - 1].byte_end, len(text))
	for i in 1 ..< len(layout.lines) {
		prev, cur := layout.lines[i - 1], layout.lines[i]
		testing.expect(t, prev.soft_end && prev.byte_end == cur.byte_start)
		testing.expect_value(t, cur.paragraph, 0)
		testing.expect_value(t, text[cur.byte_start - 1], ' ')
		testing.expect(t, cur.y > prev.y)
	}
	testing.expect(t, !layout.lines[len(layout.lines) - 1].soft_end)
	for ln in layout.lines {
		testing.expect(t, ln.width <= layout.view_w + 0.5)
	}

	// The continuation line that starts with السلام.
	word := len("Hi there مرحبا office ")
	word_end := len("Hi there مرحبا office السلام")
	k := -1
	for ln, i in layout.lines {
		if ln.byte_start == word {
			k = i
		}
	}
	if !testing.expect(t, k > 0) {
		return
	}
	ln := layout.lines[k]
	x_in :: proc(l: ^Styled_Text_Layout, f: ^Font, ln: Styled_Line, off: int) -> f32 {
		return styled_layout_offset_x_in_line(l, f, ln, off)
	}
	// Right-to-left inside the word, and the whole word left of the Latin.
	testing.expect(t, x_in(&layout, &font, ln, word + 2) > x_in(&layout, &font, ln, word + 4))
	testing.expect(t, x_in(&layout, &font, ln, word + 2) < x_in(&layout, &font, ln, word_end + 2))

	// Caret at the break: start of the next line.
	_, _, _, _, caret_line := styled_layout_caret(&layout, &font, layout.lines[1].byte_start)
	testing.expect_value(t, caret_line, 1)
	// A hit right of the first line stays on it, before its hanging space.
	hit := styled_layout_hit_test_line_x(&layout, &font, 0, layout.view_w + 50)
	testing.expect(t, hit < layout.lines[0].byte_end)
	_, _, _, _, hit_line := styled_layout_caret(&layout, &font, hit)
	testing.expect_value(t, hit_line, 0)
}

// Every allocation the wrapped layout path makes (layout storage, context
// and temp scratch) fails once in turn, with the shaper itself warm (its own
// failures are test_shape_allocation_failures_release_partial_state's): the
// build returns a usable layout, wrapped or with the paragraph on one line,
// and nothing leaks or is freed twice. A run with no failure wraps.
@(test)
test_styled_soft_wrap_allocation_failures :: proc(t: ^testing.T) {
	font: Font
	if !shape_test_font(t, &font) {
		return
	}
	defer font_destroy(&font)
	text := "Hi السلام e\u0301 ok"
	ids := [1]dagda.Object_Id{3}
	frame := dagda.Frame{wrap_text_targets = ids[:]}
	styled := dagda.Styled_Text_Entry{id = 3}
	bounds := dagda.Rect{0, 0, 120, 200}
	{
		warm := styled_text_layout_build(&font, frame, bounds, text, styled, LABEL_TEXT_COLOR)
		testing.expect(t, len(warm.lines) >= 2)
		styled_text_layout_destroy(&warm)
	}
	completed := false
	runs := 0
	for fail_at in 1 ..= 4000 {
		// Shaped lines stay cached from the warm build (shaper storage);
		// everything else is rebuilt under the failing allocator.
		paragraph_cache_clear(&font.paragraph_cache)
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		st := Fail_Nth{backing = mem.tracking_allocator(&track), fail_at = fail_at}
		failing := mem.Allocator{procedure = fail_nth_proc, data = &st}
		lines := 0
		{
			context.allocator = failing
			context.temp_allocator = failing
			layout := styled_text_layout_build(&font, frame, bounds, text, styled, LABEL_TEXT_COLOR, allocator = failing)
			lines = len(layout.lines)
			for ln in layout.lines {
				testing.expect(t, ln.run_start <= ln.run_end && ln.run_end <= len(layout.runs))
			}
			if lines > 0 {
				_, _, _, _, _ = styled_layout_caret(&layout, &font, len(text))
				_ = styled_layout_hit_test(&layout, &font, 0, 0, 60, 40)
			}
			styled_text_layout_destroy(&layout)
		}
		leaks := len(track.allocation_map)
		bad := len(track.bad_free_array)
		mem.tracking_allocator_destroy(&track)
		testing.expectf(t, leaks == 0, "fail_at %d: %d allocations leaked", fail_at, leaks)
		testing.expectf(t, bad == 0, "fail_at %d: %d bad frees", fail_at, bad)
		runs += 1
		if !st.failed {
			testing.expectf(t, lines >= 2, "the run without failures wraps (%d lines)", lines)
			completed = true
			break
		}
		if leaks != 0 || bad != 0 {
			break
		}
	}
	paragraph_cache_clear(&font.paragraph_cache)
	testing.expectf(t, completed, "a run without failures completed (after %d runs)", runs)
	testing.expect(t, runs > 10, "the path makes many allocations, each failed once")
}
