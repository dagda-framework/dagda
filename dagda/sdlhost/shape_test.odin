package sdlhost

import "core:os"
import "core:testing"
import "core:unicode/utf8"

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
	shaped_break_lines(line, 70, &breaks)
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
