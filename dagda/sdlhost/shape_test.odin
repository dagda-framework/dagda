#+test
package sdlhost

import "core:c"
import "core:math"
import "core:sync"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Shaped text (#183) on real fonts: Liberation Sans (Latin), Noto Sans
// Arabic, Noto Sans CJK. CI installs them; set DAGDA_REQUIRE_SHAPING_FONTS=1
// to fail rather than skip when one is missing.

@(private = "file")
SHAPE_LATIN := [?]string{
	"/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf",
	"/usr/share/fonts/liberation/LiberationSans-Regular.ttf",
	"C:/Windows/Fonts/arial.ttf",
	"/System/Library/Fonts/Supplemental/Arial.ttf",
}
@(private = "file")
Shape_Fallback :: struct {
	path:   string,
	script: enum {Arabic, CJK},
}
// The first present font per script is used.
@(private = "file")
SHAPE_FALLBACKS := [?]Shape_Fallback{
	{"/usr/share/fonts/truetype/noto/NotoSansArabic-Regular.ttf", .Arabic},
	{"/usr/share/fonts/noto/NotoSansArabic-Regular.ttf", .Arabic},
	{"C:/Windows/Fonts/segoeui.ttf", .Arabic},
	{"/System/Library/Fonts/GeezaPro.ttc", .Arabic},
	{"/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc", .CJK},
	{"/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc", .CJK},
	{"C:/Windows/Fonts/YuGothM.ttc", .CJK},
	{"C:/Windows/Fonts/msgothic.ttc", .CJK},
	{"/System/Library/Fonts/Hiragino Sans GB.ttc", .CJK},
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
	for f in SHAPE_FALLBACKS {
		have := f.script == .Arabic ? &arabic : &cjk
		if !have^ && os.exists(f.path) {
			append(&fallbacks, f.path)
			have^ = true
		}
	}
	if latin == "" || !arabic || !cjk {
		required := os.get_env("DAGDA_REQUIRE_SHAPING_FONTS", context.temp_allocator) == "1"
		testing.expect(t, !required, "shaping fonts missing (Linux: install fonts-liberation fonts-noto-core fonts-noto-cjk)")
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
	line := shape_line(&font, MIXED, 20, {})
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
	alone := shape_line(&font, "م", 20, {})
	alone_id := alone.glyphs[0].id
	line = shape_line(&font, MIXED, 20, {})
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
	line := shape_line(&font, MIXED, 20, {})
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
	line := shape_line(&font, MIXED, 20, {})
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
	line := shape_line(&font, text, 20, {})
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
		_ = font_measure_width_face(&font, text, 20, {})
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
			line := shape_line(&font, text, 20, {})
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
				_ = shape_line_range(&font, text, len("Hi "), len(text), 20, {})
			}
			display, owned := splice_preedit(text, 4, 4, "にほ")
			testing.expect(t, owned || display == text)
			if owned {
				delete(display)
			}
			_ = text_caret_x(&font, text, 20, {}, len(text))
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

// IME rect shape (#183, Cocoa candidate panel). The pure rule: a narrow
// rect starts at the active clause and spans it; the cursor offset still
// points at the caret. Without narrowing, the field-wide rect is unchanged.
@(test)
test_ime_area_rect_narrow_at_active_clause :: proc(t: ^testing.T) {
	vis := dagda.Rect{x = 60, y = 120, width = 840, height = 72}
	area, cursor := ime_area_rect(vis, 322.6, 140, 26, false, true, 239.6, 322.6)
	testing.expect_value(t, area.x, i32(239))
	testing.expect(t, area.w >= 83 && area.w <= 85, "spans the clause")
	testing.expect_value(t, area.y, i32(140))
	testing.expect_value(t, area.h, i32(26))
	testing.expect_value(t, cursor, i32(323 - 239))
	// No clause: a narrow rect at the caret.
	area, cursor = ime_area_rect(vis, 251.2, 140, 26, false, true, 251.2, 251.2)
	testing.expect_value(t, area.x, i32(251))
	testing.expect_value(t, area.w, i32(1))
	testing.expect_value(t, cursor, i32(0))
	// Clause outside the visible field is clamped into it.
	area, _ = ime_area_rect(vis, 30, 140, 26, false, true, 10, 30)
	testing.expect_value(t, area.x, i32(60))
	// Other backends: the field-wide rect and the caret offset, as before.
	area, cursor = ime_area_rect(vis, 322.6, 140, 26, false, false, 239.6, 322.6)
	testing.expect_value(t, area, sdl.Rect{60, 120, 840, 72})
	testing.expect_value(t, cursor, i32(323 - 60))
}

// The full path on a real (hidden) window: a preedit whose IME-selected
// clause is the whole of 日本語版 (as Kotoeri reports after Space) must put
// SDL's text-input rect at the clause's left edge under Cocoa narrowing,
// matching the painted clause geometry; without narrowing the rect stays the
// field. SDL_GetTextInputArea is what SDL's Cocoa backend returns from
// firstRectForCharacterRange.
@(test)
test_ime_area_cocoa_narrow_rect_follows_selected_clause :: proc(t: ^testing.T) {
	font: Font
	if !shape_test_font(t, &font) {
		return
	}
	defer font_destroy(&font)
	sync.mutex_guard(&sdl_test_mu)
	// Own the SDL video lifetime: CreateWindow would otherwise initialize
	// VIDEO implicitly and leave it running for later tests (capture_test's
	// failed-startup check then sees a live video driver).
	if !testing.expect(t, sdl.Init({.VIDEO}), "SDL_Init(VIDEO)") {
		return
	}
	defer sdl.Quit()
	// Runs after the window is destroyed and before the lock is released, so
	// its window and text-input events don't reach the next SDL test's queue.
	defer sdl.FlushEvents(.FIRST, .LAST)
	window := sdl.CreateWindow("ime-narrow", 960, 400, {.HIDDEN})
	if !testing.expect(t, window != nil) {
		return
	}
	defer sdl.DestroyWindow(window)
	text := "Hi مرحبا é "
	elements := [1]dagda.Canvas_Element{{info = {id = 1, role = "f"}, kind = .Label, text = text, bounds = {x = 60, y = 120, width = 840, height = 72}}}
	frame, ok := dagda.resolve_canvas({size = {width = 960, height = 400}, elements = elements[:]}, {width = 960, height = 400})
	if !testing.expect(t, ok) {
		return
	}
	defer dagda.frame_destroy(&frame)
	ids := [1]dagda.Object_Id{1}
	cfg := Editable_Text_Config{enabled = true}
	te: Text_Edit_State
	defer text_edit_destroy(&te)
	te.session.allocator = context.allocator
	testing.expect(t, text_edit_focus_id(&te, window, &font, frame, cfg, 1, ids[:]))
	dagda.set_caret(&te.session, text, len(text), false)
	testing.expect_value(t, dagda.begin_composition(&te.session, "日本語版", 0, 4), dagda.Edit_Error.None)
	defer ime_area_narrow_override = nil

	ime_area_narrow_override = true
	text_edit_update_ime_area(&te, window, &font, frame, cfg, ids[:])
	area: sdl.Rect
	cursor: c.int
	testing.expect(t, sdl.GetTextInputArea(window, &area, &cursor))
	el, _ := dagda.find(frame, 1)
	caret_x := text_edit_caret_x(&te, &font, frame, el.bounds, text)
	x0, x1, has := text_edit_active_clause_x(&te, &font, frame, el.bounds, text, caret_x)
	testing.expect(t, has, "the selected clause has geometry")
	testing.expectf(t, abs(f32(area.x) - math.floor(x0)) < 0.5, "rect x %d at clause start %v", area.x, x0)
	testing.expectf(t, abs(f32(area.x + area.w) - x1) <= 1.0, "rect spans the clause to %v (w %d)", x1, area.w)
	testing.expect(t, f32(area.x) > el.bounds.x + 100, "not the field's left edge")
	testing.expectf(t, abs(f32(area.x + cursor) - caret_x) <= 1.0, "cursor still at the caret %v", caret_x)
	testing.expect(t, area.h < i32(el.bounds.height), "the caret line band, not the field height")

	// No IME selection (live typing): the rect starts at the caret.
	_ = dagda.begin_composition(&te.session, "にほ", 2, 0)
	text_edit_update_ime_area(&te, window, &font, frame, cfg, ids[:])
	testing.expect(t, sdl.GetTextInputArea(window, &area, &cursor))
	caret_x = text_edit_caret_x(&te, &font, frame, el.bounds, text)
	testing.expectf(t, abs(f32(area.x) - caret_x) <= 1.0 && cursor <= 1, "rect at the caret %v: %v cursor %d", caret_x, area, cursor)

	// Other backends: unchanged field-wide rect with the caret offset.
	ime_area_narrow_override = false
	_ = dagda.begin_composition(&te.session, "日本語版", 0, 4)
	text_edit_update_ime_area(&te, window, &font, frame, cfg, ids[:])
	testing.expect(t, sdl.GetTextInputArea(window, &area, &cursor))
	testing.expect_value(t, area, sdl.Rect{60, 120, 840, 72})
	caret_x = text_edit_caret_x(&te, &font, frame, el.bounds, text)
	testing.expect(t, abs(f32(area.x + cursor) - caret_x) <= 1.0)
}

// Cocoa narrow IME rect in a soft-wrapped field: with the caret on a
// continuation line, the IME-selected clause (語版 of 日本語版) gives the
// text-input rect its x at the clause start as painted on that visual line,
// and its y and height are that line's caret band, not the first line's.
@(test)
test_ime_area_cocoa_narrow_rect_in_wrapped_field :: proc(t: ^testing.T) {
	font: Font
	if !shape_test_font(t, &font) {
		return
	}
	defer font_destroy(&font)
	sync.mutex_guard(&sdl_test_mu)
	// Own the SDL video lifetime: CreateWindow would otherwise initialize
	// VIDEO implicitly and leave it running for later tests (capture_test's
	// failed-startup check then sees a live video driver).
	if !testing.expect(t, sdl.Init({.VIDEO}), "SDL_Init(VIDEO)") {
		return
	}
	defer sdl.Quit()
	// Runs after the window is destroyed and before the lock is released.
	defer sdl.FlushEvents(.FIRST, .LAST)
	window := sdl.CreateWindow("ime-wrap", 960, 560, {.HIDDEN})
	if !testing.expect(t, window != nil) {
		return
	}
	defer sdl.DestroyWindow(window)
	text := "Hi there مرحبا office السلام e\u0301 café ok"
	// Wide enough for line 0 to end before السلام under this machine's fonts.
	bounds, measured := wrap_bounds_breaking_before(t, &font, {x = 60, y = 320, width = 2000, height = 200}, text, {id = 1},
		len("Hi there مرحبا office "), len("Hi there مرحبا office السلام"))
	if !measured {
		return
	}
	elements := [1]dagda.Canvas_Element{{info = {id = 1, role = "w"}, kind = .Label, text = text, bounds = bounds}}
	frame, ok := dagda.resolve_canvas({size = {width = 960, height = 560}, elements = elements[:]}, {width = 960, height = 560})
	if !testing.expect(t, ok) {
		return
	}
	defer dagda.frame_destroy(&frame)
	ids := [1]dagda.Object_Id{1}
	styled := [1]dagda.Styled_Text_Entry{{id = 1}}
	frame.styled_texts = styled[:]
	frame.wrap_text_targets = ids[:]
	cfg := Editable_Text_Config{enabled = true}
	te: Text_Edit_State
	defer text_edit_destroy(&te)
	te.session.allocator = context.allocator
	testing.expect(t, text_edit_focus_id(&te, window, &font, frame, cfg, 1, ids[:]))
	dagda.set_caret(&te.session, text, len(text), false)
	preedit := "日本語版"
	testing.expect_value(t, dagda.begin_composition(&te.session, preedit, 2, 2), dagda.Edit_Error.None)
	defer ime_area_narrow_override = nil
	ime_area_narrow_override = true
	text_edit_update_ime_area(&te, window, &font, frame, cfg, ids[:])
	area: sdl.Rect
	cursor: c.int
	testing.expect(t, sdl.GetTextInputArea(window, &area, &cursor))

	// The painted layout: the preedit sits on a continuation line.
	sel_s, sel_e := dagda.selection_bounds(&te.session)
	layout := styled_text_layout_build(&font, frame, bounds, text, styled[0], LABEL_TEXT_COLOR, true, preedit, sel_s, sel_e, text_edit_preedit_caret_bytes(&te.session))
	defer styled_text_layout_destroy(&layout)
	sx, sy := styled_layout_clamped_scroll(&layout, &te, 1)
	k := -1
	for ln, i in layout.lines {
		if ln.has_preedit {
			k = i
		}
	}
	if !testing.expectf(t, k > 0, "preedit on a continuation line (line %d of %d)", k, len(layout.lines)) {
		return
	}
	ln := layout.lines[k]
	clause_x: f32 = -1
	for run in layout.runs[ln.run_start:ln.run_end] {
		if run.is_preedit {
			if sl := styled_run_line(&font, ln, run); sl != nil {
				clause_x = layout.text_x - sx + ln.origin_x + run.x + shaped_caret_x(sl, len("日本"), .Forward)
			}
		}
	}
	if !testing.expect(t, clause_x > bounds.x) {
		return
	}
	testing.expectf(t, abs(f32(area.x) - math.floor(clause_x)) < 0.5, "rect x %d at the painted clause start %v", area.x, clause_x)
	band_y := layout.first_line_y - sy + ln.y - 3
	testing.expectf(t, abs(f32(area.y) - math.floor(band_y)) < 0.5, "rect y %d is line %d's band at %v", area.y, k, band_y)
	testing.expectf(t, abs(f32(area.h) - math.ceil(ln.max_px + 6)) <= 1, "rect height %d is the caret band", area.h)
	first_band := layout.first_line_y - sy + layout.lines[0].y - 3
	testing.expect(t, f32(area.y) > first_band + 1, "below the first line")
	caret_x, _, _ := text_edit_caret_pos(&te, &font, frame, bounds, text, true)
	testing.expectf(t, abs(f32(area.x + cursor) - caret_x) <= 1.0, "cursor still at the caret %v", caret_x)
}

// A mixed-direction preedit is split by bidi into runs at level changes; the
// IME clause extent is the union over every piece it covers, measured in
// that piece's own bytes, not only the first piece.
@(test)
test_styled_preedit_extent_spans_bidi_split_preedit :: proc(t: ^testing.T) {
	font: Font
	if !shape_test_font(t, &font) {
		return
	}
	defer font_destroy(&font)
	text := "Hi "
	preedit := "ab مرحبا cd"
	layout := styled_text_layout_build(&font, {}, {0, 0, 600, 60}, text, {id = 1}, LABEL_TEXT_COLOR, true, preedit, len(text), len(text), len(preedit))
	defer styled_text_layout_destroy(&layout)
	if !testing.expect_value(t, len(layout.lines), 1) {
		return
	}
	ln := layout.lines[0]
	lo, hi := max(f32), min(f32)
	pieces := 0
	arabic_lo, arabic_hi: f32
	for run in layout.runs[ln.run_start:ln.run_end] {
		if run.is_preedit {
			pieces += 1
			x := layout.text_x + ln.origin_x + run.x
			lo, hi = min(lo, x), max(hi, x + run.width)
			if run.level % 2 == 1 {
				arabic_lo, arabic_hi = x, x + run.width
			}
		}
	}
	if !testing.expectf(t, pieces >= 3, "the preedit is split into %d runs", pieces) {
		return
	}
	// The whole preedit: every piece.
	x0, x1, ok := styled_layout_preedit_extent(&layout, &font, 0, 0, len(preedit))
	testing.expect(t, ok)
	testing.expectf(t, abs(x0 - lo) < 0.5 && abs(x1 - hi) < 0.5, "extent %v..%v vs pieces %v..%v", x0, x1, lo, hi)
	// A clause inside the Arabic piece only: inside that piece, not at its
	// first byte's Latin neighbour.
	a := len("ab ")
	x0, x1, ok = styled_layout_preedit_extent(&layout, &font, 0, a, a + len("مرحبا"))
	testing.expect(t, ok)
	testing.expectf(t, x0 >= arabic_lo - 0.5 && x1 <= arabic_hi + 0.5 && x1 - x0 > (arabic_hi - arabic_lo) / 2,
		"clause %v..%v inside the Arabic piece %v..%v", x0, x1, arabic_lo, arabic_hi)
}

// wrap_bounds_breaking_before returns bounds (x, y and height from base) whose
// text area ends halfway through the word [word, word_end) of the paragraph,
// measured with the fonts this machine has: greedy filling then always breaks
// right before the word, whatever the platform's glyph advances. Advances
// come from an unwrapped layout of the same styled entry (paragraph-context
// shaping, styles applied), whose bidi runs split at both ends of the word.
@(private = "file")
wrap_bounds_breaking_before :: proc(
	t: ^testing.T, font: ^Font, base: dagda.Rect, text: string, styled: dagda.Styled_Text_Entry, word, word_end: int,
) -> (bounds: dagda.Rect, ok: bool) {
	flat := styled_text_layout_build(font, {}, base, text, styled, LABEL_TEXT_COLOR)
	defer styled_text_layout_destroy(&flat)
	if !testing.expect_value(t, len(flat.lines), 1) {
		return
	}
	before, through: f32
	cut_start, cut_end := false, false
	for run in flat.runs {
		cut_start ||= run.byte_start == word
		cut_end ||= run.byte_end == word_end
		if run.byte_end <= word {
			before += run.width
		}
		if run.byte_end <= word_end {
			through += run.width
		}
	}
	if !testing.expectf(t, cut_start && cut_end, "runs split at both ends of the word [%d, %d)", word, word_end) {
		return
	}
	if !testing.expectf(t, through - before > 4, "the word has width (%v..%v)", before, through) {
		return
	}
	bounds = base
	bounds.width = base.width - flat.view_w + (before + through) / 2
	return bounds, true
}

// A paragraph listed in Frame.wrap_text_targets breaks into visual lines that
// tile it, each after a space (so the lam-alef ligature and e + U+0301 stay
// whole). The field width is measured so the first break falls right before
// السلام on every platform; the continuation line that word starts keeps the
// paragraph's left-to-right order with the word itself right-to-left. A bold
// span crossing that break is cut into a run on each line. The caret at a
// soft break belongs to the next line; a hit right of a wrapped line stays on
// it. Without the opt-in the same paragraph is one line.
@(test)
test_styled_soft_wrap_layout :: proc(t: ^testing.T) {
	font: Font
	if !shape_test_font(t, &font) {
		return
	}
	defer font_destroy(&font)
	text := "Hi there مرحبا office السلام e\u0301 café ok"
	word := len("Hi there مرحبا office ")
	word_end := len("Hi there مرحبا office السلام")
	acute := len("Hi there مرحبا office السلام ")
	spans := [1]dagda.Text_Style_Span{{start = len("Hi there مرحبا "), end = acute + len("e\u0301"), style = {bold = true}}}
	styled := dagda.Styled_Text_Entry{id = 3, spans = spans[:]}
	bounds, measured := wrap_bounds_breaking_before(t, &font, {0, 0, 2000, 200}, text, styled, word, word_end)
	if !measured {
		return
	}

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
	// Lines tile the paragraph, stack downwards, fit, and break after spaces
	// on grapheme boundaries: never inside السلام (lam-alef) or e + U+0301.
	testing.expect_value(t, layout.lines[0].byte_start, 0)
	testing.expect_value(t, layout.lines[0].byte_end, word)
	testing.expect_value(t, layout.lines[len(layout.lines) - 1].byte_end, len(text))
	for i in 1 ..< len(layout.lines) {
		prev, cur := layout.lines[i - 1], layout.lines[i]
		testing.expect(t, prev.soft_end && prev.byte_end == cur.byte_start)
		testing.expect_value(t, cur.paragraph, 0)
		testing.expect_value(t, text[cur.byte_start - 1], ' ')
		testing.expect(t, dagda.prev_grapheme_boundary(text, cur.byte_start + 1) == cur.byte_start)
		testing.expect(t, !(cur.byte_start > word && cur.byte_start < word_end))
		testing.expect(t, cur.byte_start != acute + 1)
		testing.expect(t, cur.y > prev.y)
	}
	testing.expect(t, !layout.lines[len(layout.lines) - 1].soft_end)
	for ln in layout.lines {
		// Ink fits the text area; a soft line's trailing space hangs past it
		// (Styled_Line.width includes it).
		hang: f32
		for run in layout.runs[ln.run_start:ln.run_end] {
			if ln.soft_end && run.byte_end == ln.byte_end && text[ln.byte_end - 1] == ' ' {
				hang = font_measure_width_face(&font, " ", run.px, run.style)
			}
		}
		testing.expectf(t, ln.width - hang <= layout.view_w + 0.5, "line [%d, %d): width %v, hanging %v, view %v",
			ln.byte_start, ln.byte_end, ln.width, hang, layout.view_w)
		// Every run lies inside its own line.
		for run in layout.runs[ln.run_start:ln.run_end] {
			testing.expectf(t, run.byte_start >= ln.byte_start && run.byte_end <= ln.byte_end,
				"run [%d, %d) inside line [%d, %d)", run.byte_start, run.byte_end, ln.byte_start, ln.byte_end)
		}
	}

	// The bold span crosses the break: bold runs end line 0 at the break and
	// start line 1 at it.
	l0, l1 := layout.lines[0], layout.lines[1]
	bold_end0, bold_start1 := false, false
	for run in layout.runs[l0.run_start:l0.run_end] {
		bold_end0 ||= run.style.style == .Bold && run.byte_end == word
	}
	for run in layout.runs[l1.run_start:l1.run_end] {
		bold_start1 ||= run.style.style == .Bold && run.byte_start == word
	}
	testing.expect(t, bold_end0 && bold_start1, "the bold span is cut at the soft break")

	// The continuation line keeps the paragraph's LTR order: السلام runs
	// right-to-left and sits left of the Latin after it.
	x_in :: proc(l: ^Styled_Text_Layout, f: ^Font, ln: Styled_Line, off: int) -> f32 {
		return styled_layout_offset_x_in_line(l, f, ln, off)
	}
	testing.expect(t, x_in(&layout, &font, l1, word + 2) > x_in(&layout, &font, l1, word + 4))
	testing.expect(t, x_in(&layout, &font, l1, word + 2) < x_in(&layout, &font, l1, word_end + 2))

	// Caret at the break: start of the next line.
	_, _, _, _, caret_line := styled_layout_caret(&layout, &font, l1.byte_start)
	testing.expect_value(t, caret_line, 1)
	// A hit right of the first line stays on it, before its hanging space.
	hit := styled_layout_hit_test_line_x(&layout, &font, 0, layout.view_w + 50)
	testing.expect(t, hit < l0.byte_end)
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
	bounds, measured := wrap_bounds_breaking_before(t, &font, {0, 0, 2000, 200}, text, styled, len("Hi "), len("Hi السلام"))
	if !measured {
		return
	}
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

// visual_sweep presses dir from caret until it stops moving and returns the
// offsets visited (start included); fails after limit presses.
@(private = "file")
visual_sweep :: proc(t: ^testing.T, layout: ^Styled_Text_Layout, font: ^Font, caret, dir, limit: int) -> (seq: [dynamic]int) {
	seq = make([dynamic]int, 0, limit + 1, context.temp_allocator)
	c := caret
	append(&seq, c)
	for _ in 0 ..< limit {
		next, ok := styled_layout_visual_move(layout, font, c, dir)
		if !testing.expect(t, ok) || next == c {
			return
		}
		c = next
		append(&seq, c)
	}
	testing.expectf(t, false, "sweep did not stop after %d presses", limit)
	return
}

// Visual Left/Right in a soft-wrapped styled field (#183) step between the
// painted caret stops of the current visual line, left to right in screen
// order, and off a line's edge continue on the logically adjacent visual line
// at its opposite edge. For a left-to-right paragraph whose Arabic run
// straddles the wraps, and a right-to-left one whose Latin run does, at
// several measured widths: Right from the document's visual start and Left
// back visit every stop of every line exactly once, in screen order line by
// line, end at the document edges and stay there.
@(test)
test_styled_visual_move_across_soft_wraps :: proc(t: ^testing.T) {
	font: Font
	if !shape_test_font(t, &font) {
		return
	}
	defer font_destroy(&font)
	Case :: struct {
		text:         string,
		run_lo, run_hi: string, // the opposite-direction run straddling wraps
		rtl:          bool,
	}
	cases := [2]Case{
		{"Hi there مرحبا بكم في المكتب الجديد يا صديقي today ok fine", "مرحبا", "صديقي", false},
		{"مرحبا بكم hello there big world of text today في المكتب الجديد", "hello", "today", true},
	}
	ids := [1]dagda.Object_Id{1}
	frame := dagda.Frame{wrap_text_targets = ids[:]}
	straddled, three := false, false
	for cs in cases {
		lo := len(cs.text[:strings.index(cs.text, cs.run_lo)])
		hi := len(cs.text[:strings.index(cs.text, cs.run_hi)]) + len(cs.run_hi)
		flat := styled_text_layout_build(&font, {}, {0, 0, 4000, 400}, cs.text, {id = 1}, LABEL_TEXT_COLOR)
		pad := 4000 - flat.view_w
		full := flat.lines[0].width
		styled_text_layout_destroy(&flat)
		for k in 0 ..< 12 {
			bounds := dagda.Rect{0, 0, pad + full * (0.24 + 0.05 * f32(k)), 400}
			layout := styled_text_layout_build(&font, frame, bounds, cs.text, {id = 1}, LABEL_TEXT_COLOR)
			defer styled_text_layout_destroy(&layout)
			n := len(layout.lines)
			if n < 2 {
				continue
			}
			three ||= n >= 3
			for ln in layout.lines[1:] {
				straddled ||= ln.byte_start > lo && ln.byte_start < hi
			}
			// Expected screen order: lines in logical order, each left to
			// right for Right in an LTR paragraph; reversed for RTL.
			want := make([dynamic]int, 0, 128, context.temp_allocator)
			stops := make([dynamic]Styled_Caret_Stop, 0, 64, context.temp_allocator)
			for li in 0 ..< n {
				testing.expect(t, styled_line_caret_stops(&layout, &font, li, &stops))
				testing.expect_value(t, styled_line_rtl(&layout, &font, li), cs.rtl)
				for st, j in stops {
					if j > 0 {
						testing.expectf(t, st.x >= stops[j - 1].x, "stops sorted on line %d", li)
					}
					// Independent of the stop builder: where the caret is
					// painted for this offset.
					px_x, _, _, _, px_line := styled_layout_caret(&layout, &font, st.offset)
					testing.expectf(t, px_line == li && abs(px_x - st.x) < 0.01,
						"stop %d on line %d at x %v; painted on line %d at x %v", st.offset, li, st.x, px_line, px_x)
				}
				line_order := make([dynamic]int, 0, len(stops), context.temp_allocator)
				for st in stops {
					append(&line_order, st.offset)
				}
				if cs.rtl {
					slice.reverse(line_order[:])
				}
				append(&want, ..line_order[:])
			}
			// The stops are exactly the committed grapheme boundaries,
			// enumerated independently.
			graphemes := make([dynamic]int, 0, 128, context.temp_allocator)
			for off := 0; ; off = dagda.next_grapheme_boundary(cs.text, off) {
				append(&graphemes, off)
				if off >= len(cs.text) {
					break
				}
			}
			all := slice.clone(want[:], context.temp_allocator)
			slice.sort(all)
			testing.expectf(t, slice.equal(all, graphemes[:]), "%q width %v: stops %v, grapheme boundaries %v", cs.text, bounds.width, all, graphemes[:])
			// LTR: Right walks want; RTL: Left walks want.
			fwd := cs.rtl ? -1 : 1
			got := visual_sweep(t, &layout, &font, want[0], fwd, len(want) + 4)
			testing.expectf(t, slice.equal(got[:], want[:]), "%q width %v: forward sweep %v, painted order %v", cs.text, bounds.width, got[:], want[:])
			back := visual_sweep(t, &layout, &font, want[len(want) - 1], -fwd, len(want) + 4)
			slice.reverse(back[:])
			testing.expectf(t, slice.equal(back[:], want[:]), "%q width %v: backward sweep is the exact reverse", cs.text, bounds.width)
			// Document edges hold.
			e0, _ := styled_layout_visual_move(&layout, &font, want[0], -fwd)
			e1, _ := styled_layout_visual_move(&layout, &font, want[len(want) - 1], fwd)
			testing.expect_value(t, e0, want[0])
			testing.expect_value(t, e1, want[len(want) - 1])
			// Every boundary offset is reachable: the document's ends included.
			testing.expect(t, slice.contains(want[:], 0) && slice.contains(want[:], len(cs.text)))
		}
	}
	testing.expect(t, straddled, "some width puts a wrap inside the opposite-direction run")
	testing.expect(t, three, "some width gives three or more lines")
}

// The key path: Left/Right in a wrapped field move visually (inside السلام,
// Right moves the caret right on screen, where logical movement would move it
// left); Shift extends from the anchor; without Shift a selection collapses
// to its visual end; .Logical, composition and allocation failure fall back
// to logical movement.
@(test)
test_styled_visual_move_key_path :: proc(t: ^testing.T) {
	font: Font
	if !shape_test_font(t, &font) {
		return
	}
	defer font_destroy(&font)
	text := "Hi there مرحبا office السلام e\u0301 café ok"
	bounds, measured := wrap_bounds_breaking_before(t, &font, {x = 60, y = 320, width = 2000, height = 200}, text, {id = 1},
		len("Hi there مرحبا office "), len("Hi there مرحبا office السلام"))
	if !measured {
		return
	}
	elements := [1]dagda.Canvas_Element{{info = {id = 1, role = "w"}, kind = .Label, text = text, bounds = bounds}}
	frame, ok := dagda.resolve_canvas({size = {width = 960, height = 560}, elements = elements[:]}, {width = 960, height = 560})
	if !testing.expect(t, ok) {
		return
	}
	defer dagda.frame_destroy(&frame)
	ids := [1]dagda.Object_Id{1}
	styled := [1]dagda.Styled_Text_Entry{{id = 1}}
	frame.styled_texts = styled[:]
	frame.wrap_text_targets = ids[:]
	el, _ := dagda.find(frame, 1)
	te: Text_Edit_State
	defer text_edit_destroy(&te)
	te.session.allocator = context.allocator
	te.active_id = 1
	layout := styled_text_layout_build(&font, frame, el.bounds, text, styled[0], LABEL_TEXT_COLOR)
	defer styled_text_layout_destroy(&layout)
	x_of :: proc(l: ^Styled_Text_Layout, f: ^Font, off: int) -> f32 {
		x, _, _, _, _ := styled_layout_caret(l, f, off)
		return x
	}
	w := len("Hi there مرحبا office ")
	start := w + len("السلا") // inside the RTL word
	dagda.set_caret(&te.session, text, start, false)
	testing.expect(t, text_edit_move_visual(&te, &font, frame, el, false, 1, false))
	testing.expectf(t, x_of(&layout, &font, te.session.caret) > x_of(&layout, &font, start), "Right moves right on screen (%d -> %d)", start, te.session.caret)
	testing.expect(t, te.session.caret < start, "inside RTL text that is logically backwards")
	testing.expect_value(t, te.session.anchor, te.session.caret)

	// Shift extends from the anchor (inside café, away from line edges).
	start = len("Hi there مرحبا office السلام e\u0301 caf")
	dagda.set_caret(&te.session, text, start, false)
	testing.expect(t, text_edit_move_visual(&te, &font, frame, el, false, -1, true))
	testing.expect_value(t, te.session.anchor, start)
	testing.expect(t, te.session.caret != start)
	testing.expect(t, text_edit_move_visual(&te, &font, frame, el, false, -1, true))
	testing.expect_value(t, te.session.anchor, start)
	// Without Shift the selection collapses to its visually left end.
	a, b := dagda.selection_bounds(&te.session)
	testing.expect(t, text_edit_move_visual(&te, &font, frame, el, false, -1, false))
	testing.expect(t, !dagda.has_selection(&te.session))
	testing.expectf(t, abs(x_of(&layout, &font, te.session.caret) - min(x_of(&layout, &font, a), x_of(&layout, &font, b))) < 0.5,
		"collapsed to the left end of [%d, %d)", a, b)

	// .Logical opts out; so does composition.
	te.logical_arrows = true
	testing.expect(t, !text_edit_move_visual(&te, &font, frame, el, false, 1, false))
	te.logical_arrows = false
	dagda.set_caret(&te.session, text, start, false)
	testing.expect_value(t, dagda.begin_composition(&te.session, "にほ", 2, 0), dagda.Edit_Error.None)
	testing.expect(t, !text_edit_move_visual(&te, &font, frame, el, false, 1, false))
	dagda.cancel_composition(&te.session)

	// Without memory for the stops the move reports failure (logical fallback)
	// and leaves the caret alone.
	{
		context.temp_allocator = mem.nil_allocator()
		next, moved := styled_layout_visual_move(&layout, &font, start, 1)
		testing.expect(t, !moved)
		testing.expect_value(t, next, start)
	}
}

// Without Shift, a selection spanning two visual lines of one paragraph
// collapses to the end that lies in the arrow's direction in reading order,
// without a further move: in a right-to-left paragraph Left collapses to the
// later end and Right to the earlier; a left-to-right paragraph the
// opposite.
@(test)
test_styled_visual_collapse_across_wrapped_lines :: proc(t: ^testing.T) {
	font: Font
	if !shape_test_font(t, &font) {
		return
	}
	defer font_destroy(&font)
	Case :: struct {
		text: string,
		rtl:  bool,
	}
	cases := [2]Case{
		{"مرحبا بكم في المكتب الجديد يا صديقي العزيز", true},
		{"Hello there my dear friend and welcome to the office", false},
	}
	for cs in cases {
		flat := styled_text_layout_build(&font, {}, {0, 0, 4000, 400}, cs.text, {id = 1}, LABEL_TEXT_COLOR)
		pad, full := 4000 - flat.view_w, flat.lines[0].width
		styled_text_layout_destroy(&flat)
		bounds := dagda.Rect{x = 60, y = 40, width = pad + full * 0.6, height = 300}
		elements := [1]dagda.Canvas_Element{{info = {id = 1, role = "w"}, kind = .Label, text = cs.text, bounds = bounds}}
		frame, ok := dagda.resolve_canvas({size = {width = 960, height = 560}, elements = elements[:]}, {width = 960, height = 560})
		if !testing.expect(t, ok) {
			return
		}
		defer dagda.frame_destroy(&frame)
		ids := [1]dagda.Object_Id{1}
		styled := [1]dagda.Styled_Text_Entry{{id = 1}}
		frame.styled_texts = styled[:]
		frame.wrap_text_targets = ids[:]
		el, _ := dagda.find(frame, 1)
		layout := styled_text_layout_build(&font, frame, el.bounds, cs.text, styled[0], LABEL_TEXT_COLOR)
		defer styled_text_layout_destroy(&layout)
		if !testing.expectf(t, len(layout.lines) >= 2, "%q wraps", cs.text) {
			continue
		}
		testing.expect_value(t, styled_line_rtl(&layout, &font, 0), cs.rtl)
		// From the start of the paragraph to its end: lines 0 and last.
		a, b := 0, len(cs.text)
		for dir in ([2]int{-1, 1}) {
			te: Text_Edit_State
			defer text_edit_destroy(&te)
			te.session.allocator = context.allocator
			te.active_id = 1
			dagda.set_caret(&te.session, cs.text, a, false)
			dagda.set_caret(&te.session, cs.text, b, true)
			testing.expect(t, dagda.has_selection(&te.session))
			testing.expect(t, text_edit_move_visual(&te, &font, frame, el, false, dir, false))
			later := (dir < 0) == cs.rtl
			want := later ? b : a
			testing.expectf(t, te.session.caret == want && te.session.anchor == want,
				"%s paragraph, %s: collapsed to %d (anchor %d), want %d", cs.rtl ? "RTL" : "LTR", dir < 0 ? "Left" : "Right",
				te.session.caret, te.session.anchor, want)
		}
	}
}

// A screen with more distinct lines than SHAPE_CACHE_LINES must not reshape
// every line every frame: lines drawn in this or the previous frame survive
// eviction, older ones go, and the cache stays bounded.
@(test)
test_shape_line_cache_keeps_lines_in_use :: proc(t: ^testing.T) {
	path := ""
	when DAGDA_BUNDLED_FONT {
		path = BUNDLED_UI_FONT_PATH
	} else {
		for p in SHAPE_LATIN {
			if os.exists(p) {
				path = p
				break
			}
		}
	}
	if path == "" {
		return
	}
	font: Font
	if !testing.expect(t, font_init_with_paths(&font, path)) {
		return
	}
	defer font_destroy(&font)
	s := shaper_get(&font)
	if !testing.expect(t, s != nil) {
		return
	}
	N :: SHAPE_CACHE_LINES + SHAPE_CACHE_LINES / 4
	texts := make([]string, SHAPE_CACHE_LINES_MAX + N)
	defer {
		for x in texts { delete(x) }
		delete(texts)
	}
	for &x, i in texts {
		x = strings.clone(fmt_line(i))
	}
	// Frames 0 to 3 draw the same N lines: after the first frame every
	// lookup hits, so the layouts are the same objects.
	first := make([]^Shaped_Line, N)
	defer delete(first)
	for frame in 0 ..< 4 {
		font.atlas.frame = u64(frame)
		for i in 0 ..< N {
			line := shape_line(&font, texts[i], 14, {})
			if !testing.expect(t, line != nil) {
				return
			}
			if frame == 0 {
				first[i] = line
			} else if line != first[i] {
				testing.expectf(t, false, "frame %d reshaped line %d", frame, i)
				return
			}
		}
		testing.expect_value(t, len(s.lines), N)
	}
	// A new screen two frames later: the old lines are evicted, not kept
	// alongside the new ones.
	font.atlas.frame = 6
	for i in N ..< 2 * N {
		_ = shape_line(&font, texts[i], 14, {})
	}
	testing.expect(t, len(s.lines) <= N + SHAPE_CACHE_LINES, "stale lines were evicted")
	_, kept := s.lines[{text = texts[0], start = 0, end = len(texts[0]), px = 14}]
	testing.expect(t, !kept, "a line unused for two frames was evicted")
	// One frame drawing more than SHAPE_CACHE_LINES_MAX lines stays bounded.
	font.atlas.frame = 7
	for _ in 0 ..< 2 {
		for x in texts {
			_ = shape_line(&font, x, 15, {})
		}
		testing.expect(t, len(s.lines) <= SHAPE_CACHE_LINES_MAX)
	}
}

@(private = "file")
fmt_line :: proc(i: int) -> string {
	buf: [64]u8
	b := strings.builder_from_bytes(buf[:])
	strings.write_string(&b, "Row ")
	strings.write_int(&b, i)
	strings.write_string(&b, ": the quick brown fox")
	return strings.clone(strings.to_string(b), context.temp_allocator)
}
