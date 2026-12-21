#+test
#+build !js
package dagda

import "core:math"
import "core:testing"

@(test)
test_rich_text_span_validation_and_grapheme_boundaries :: proc(t: ^testing.T) {
	// "e\u0301x" has a 3-byte decomposed grapheme 'e' + U+0301 at [0, 3), then 'x' at [3, 4).
	text := "e\u0301x"

	// Valid grapheme-aligned spans.
	testing.expect(t, text_style_span_valid(text, {start = 0, end = 3, style = {bold = true}}))
	testing.expect(t, text_style_span_valid(text, {start = 3, end = 4, style = {italic = true}}))
	testing.expect(t, text_style_span_valid(text, {start = 0, end = 4, style = {underline = true, font_size = 20}}))

	// Invalid: mid-grapheme (1 splits combining sequence; 2 splits UTF-8 sequence).
	testing.expect(t, !text_style_span_valid(text, {start = 0, end = 1, style = {bold = true}}))
	testing.expect(t, !text_style_span_valid(text, {start = 1, end = 4, style = {bold = true}}))
	testing.expect(t, !text_style_span_valid(text, {start = 0, end = 2, style = {bold = true}}))
	testing.expect(t, !text_style_span_valid(text, {start = 2, end = 4, style = {bold = true}}))

	// Invalid: empty, reversed, negative, past end, or no valid style fields.
	testing.expect(t, !text_style_span_valid(text, {start = 0, end = 0, style = {bold = true}}))
	testing.expect(t, !text_style_span_valid(text, {start = 3, end = 0, style = {bold = true}}))
	testing.expect(t, !text_style_span_valid(text, {start = -1, end = 3, style = {bold = true}}))
	testing.expect(t, !text_style_span_valid(text, {start = 0, end = 5, style = {bold = true}}))
	testing.expect(t, !text_style_span_valid(text, {start = 0, end = 3, style = {}}))
	testing.expect(t, !text_style_span_valid(text, {start = 0, end = 3, style = {font_size = 0}}))
	testing.expect(t, !text_style_span_valid(text, {start = 0, end = 3, style = {font_size = -12}}))
	testing.expect(t, !text_style_span_valid(text, {start = 0, end = 3, style = {font_size = math.nan_f32()}}))
	testing.expect(t, !text_style_span_valid(text, {start = 0, end = 3, style = {font_size = math.inf_f32(1)}}))

	// Paragraph alignment lookup: later entry wins, invalid ignored.
	aligns := [?]Text_Paragraph_Align{
		{paragraph = 0, align = .Center},
		{paragraph = 1, align = .Right},
		{paragraph = 0, align = .Left},
	}
	entry := Styled_Text_Entry{id = 1, paragraph_aligns = aligns[:]}
	testing.expect_value(t, styled_text_align_of(entry, 0), Label_H_Align.Left)
	testing.expect_value(t, styled_text_align_of(entry, 1), Label_H_Align.Right)
	testing.expect_value(t, styled_text_align_of(entry, 2), Label_H_Align.Left)
}

@(test)
test_paragraph_indent_lookup :: proc(t: ^testing.T) {
	indents := [?]Paragraph_Indent{
		{id = 1, paragraph = 0, left = 36, first_line = -18},
		{id = 1, paragraph = 0, left = -4, first_line = 0},   // invalid: negative left
		{id = 1, paragraph = 1, left = 12, first_line = 6},
		{id = 2, paragraph = 0, left = 99, first_line = 0},   // other element
		{id = 1, paragraph = 0, left = 40, first_line = -20}, // later valid wins
	}
	frame := Frame{paragraph_indents = indents[:]}
	left, first, ok := paragraph_indent_of(frame, 1, 0)
	testing.expect(t, ok)
	testing.expect_value(t, left, f32(40))
	testing.expect_value(t, first, f32(-20))
	left, first, ok = paragraph_indent_of(frame, 1, 1)
	testing.expect(t, ok && left == 12 && first == 6)
	_, _, ok = paragraph_indent_of(frame, 1, 2)
	testing.expect(t, !ok)
	// A hanging indent is valid; NaN/Inf and negative paragraphs are not.
	testing.expect(t, paragraph_indent_valid({paragraph = 0, left = 36, first_line = -18}))
	testing.expect(t, !paragraph_indent_valid({paragraph = -1, left = 0, first_line = 0}))
	testing.expect(t, !paragraph_indent_valid({paragraph = 0, left = math.nan_f32(), first_line = 0}))
}

// #291: per-run background colours resolve to sorted, non-overlapping
// highlight ranges with the span override rule.
@(test)
test_text_highlights_resolve :: proc(t: ^testing.T) {
	yellow := Color{255, 230, 0, 255}
	orange := Color{255, 140, 0, 255}
	black := Color{0, 0, 0, 255}
	clear_bg := Color{0, 0, 0, 0}

	// A background-only span is a valid span.
	testing.expect(t, text_style_span_valid("abc", {start = 0, end = 1, style = {background = yellow}}))
	testing.expect(t, text_style_is_set({background = clear_bg}))

	out: [dynamic]Text_Highlight
	defer delete(out)

	// No background: nothing, even with colours.
	no_bg := [?]Text_Style_Span{{start = 0, end = 4, style = {color = black, bold = true}}}
	testing.expect(t, !text_style_spans_have_background(no_bg[:]))
	text_highlights_resolve(no_bg[:], &out)
	testing.expect_value(t, len(out), 0)

	// Two matches and a current match over the second (later span wins);
	// a transparent background removes the highlight from its range; an
	// explicit colour splits the range it covers; touching equal ranges merge.
	spans := [?]Text_Style_Span{
		{start = 0, end = 3, style = {background = yellow}},
		{start = 3, end = 5, style = {background = yellow}},  // merges with [0,3)
		{start = 10, end = 16, style = {background = yellow}},
		{start = 10, end = 16, style = {background = orange}}, // current match wins
		{start = 12, end = 14, style = {color = black, bold = true}}, // colour split inside
		{start = 20, end = 30, style = {background = yellow}},
		{start = 24, end = 26, style = {background = clear_bg}}, // cleared hole
		{start = 40, end = 42, style = {color = black}},           // colour only: not a highlight
	}
	text_highlights_resolve(spans[:], &out)
	want := [?]Text_Highlight{
		{start = 0, end = 5, background = yellow},
		{start = 10, end = 12, background = orange},
		{start = 12, end = 14, background = orange, color = black},
		{start = 14, end = 16, background = orange},
		{start = 20, end = 24, background = yellow},
		{start = 26, end = 30, background = yellow},
	}
	if testing.expect_value(t, len(out), len(want)) {
		for w, i in want {
			got := out[i]
			gc, gok := got.color.?
			wc, wok := w.color.?
			testing.expectf(t, got.start == w.start && got.end == w.end && got.background == w.background && gok == wok && (!gok || gc == wc),
				"highlight %d: got %v, want %v", i, got, w)
		}
	}

	// Appending to a non-empty list never merges into the previous element's
	// last range.
	more := [?]Text_Style_Span{{start = 30, end = 31, style = {background = yellow}}}
	n := len(out)
	text_highlights_resolve(more[:], &out)
	testing.expect_value(t, len(out), n + 1)

	// An earlier, wider highlight continues after a later, narrower one ends.
	clear(&out)
	nested := [?]Text_Style_Span{
		{start = 0, end = 10, style = {background = yellow}},
		{start = 4, end = 6, style = {background = orange}},
	}
	text_highlights_resolve(nested[:], &out)
	testing.expect_value(t, len(out), 3)
	if len(out) == 3 {
		testing.expect(t, out[0].start == 0 && out[0].end == 4 && out[0].background == yellow)
		testing.expect(t, out[1].start == 4 && out[1].end == 6 && out[1].background == orange)
		testing.expect(t, out[2].start == 6 && out[2].end == 10 && out[2].background == yellow)
	}
}

// #291, #460: which spans glyph layout may skip.
@(test)
test_text_style_only_background :: proc(t: ^testing.T) {
	yellow := Color{255, 230, 0, 255}
	testing.expect(t, text_style_only_background({background = yellow}))
	testing.expect(t, text_style_only_background({background = Color{}}))
	testing.expect(t, text_style_only_background({background = yellow, background_radius = 4, background_padding = 3}))
	testing.expect(t, text_style_only_background({background_radius = 4}))
	testing.expect(t, text_style_only_background({background_padding = 2}))
	testing.expect(t, !text_style_only_background({background_radius = -1}))
	testing.expect(t, !text_style_only_background({background_padding = math.nan_f32()}))
	// Fields dropped as invalid do not count as glyph styles.
	testing.expect(t, text_style_only_background({background = yellow, font_size = 0}))
	testing.expect(t, text_style_only_background({background = yellow, font_family = "  "}))
	testing.expect(t, !text_style_only_background({background = yellow, background_radius = 4, color = Color{0, 0, 0, 255}}))
	testing.expect(t, !text_style_only_background({background = yellow, color = Color{0, 0, 0, 255}}))
	testing.expect(t, !text_style_only_background({background = yellow, bold = false}))
	testing.expect(t, !text_style_only_background({background = yellow, font_size = 12}))
	testing.expect(t, !text_style_only_background({bold = true}))
	testing.expect(t, !text_style_only_background({}))
}

// #460: background_radius and background_padding sanitize, resolve through
// text_highlights_resolve with later-span-wins, and split/merge properly.
@(test)
test_text_highlights_resolve_radius_and_padding :: proc(t: ^testing.T) {
	blue := Color{40, 80, 140, 255}
	green := Color{32, 96, 64, 255}

	// Sanitization drops negative/NaN/Inf, keeps >= 0.
	san := text_style_sanitize({
		background         = blue,
		background_radius  = -2,
		background_padding = math.inf_f32(1),
	})
	testing.expect(t, san.background_radius == nil)
	testing.expect(t, san.background_padding == nil)
	san_zero := text_style_sanitize({background_radius = 0, background_padding = 0})
	testing.expect_value(t, san_zero.background_radius.? or_else -1, f32(0))
	testing.expect_value(t, san_zero.background_padding.? or_else -1, f32(0))
	testing.expect(t, text_style_is_set(san_zero))

	spans := [?]Text_Style_Span{
		{start = 0, end = 10, style = {background = blue, background_radius = 4, background_padding = 3}},
		{start = 3, end = 7, style = {background = green}},                                // keeps radius=4, padding=3
		{start = 5, end = 8, style = {background_radius = 6, background_padding = 0}},     // overrides radius & padding
		{start = 12, end = 16, style = {background = blue, background_radius = 4}},
		{start = 16, end = 20, style = {background = blue, background_radius = 4}},        // merges with [12,16)
	}
	out: [dynamic]Text_Highlight
	defer delete(out)
	text_highlights_resolve(spans[:], &out)
	if !testing.expect_value(t, len(out), 6) { return }

	// [0, 3): blue, r=4, p=3
	testing.expect(t, out[0].start == 0 && out[0].end == 3 && out[0].background == blue)
	testing.expect_value(t, out[0].background_radius.? or_else -1, f32(4))
	testing.expect_value(t, out[0].background_padding.? or_else -1, f32(3))
	// [3, 5): green, r=4, p=3
	testing.expect(t, out[1].start == 3 && out[1].end == 5 && out[1].background == green)
	testing.expect_value(t, out[1].background_radius.? or_else -1, f32(4))
	testing.expect_value(t, out[1].background_padding.? or_else -1, f32(3))
	// [5, 7): green, r=6, p=0
	testing.expect(t, out[2].start == 5 && out[2].end == 7 && out[2].background == green)
	testing.expect_value(t, out[2].background_radius.? or_else -1, f32(6))
	testing.expect_value(t, out[2].background_padding.? or_else -1, f32(0))
	// [7, 8): blue, r=6, p=0
	testing.expect(t, out[3].start == 7 && out[3].end == 8 && out[3].background == blue)
	testing.expect_value(t, out[3].background_radius.? or_else -1, f32(6))
	testing.expect_value(t, out[3].background_padding.? or_else -1, f32(0))
	// [8, 10): blue, r=4, p=3
	testing.expect(t, out[4].start == 8 && out[4].end == 10 && out[4].background == blue)
	testing.expect_value(t, out[4].background_radius.? or_else -1, f32(4))
	testing.expect_value(t, out[4].background_padding.? or_else -1, f32(3))
	// [12, 20): merged blue, r=4, padding nil
	testing.expect(t, out[5].start == 12 && out[5].end == 20 && out[5].background == blue)
	testing.expect_value(t, out[5].background_radius.? or_else -1, f32(4))
	testing.expect(t, out[5].background_padding == nil)
}

// #291: the common find workload, thousands of disjoint matches, each with
// a background-only span or a background plus a text colour, resolves to
// one highlight per match (k <= 2 spans cover any byte).
@(test)
test_text_highlights_resolve_disjoint_find_workload :: proc(t: ^testing.T) {
	N :: 5000
	yellow := Color{255, 226, 92, 255}
	orange := Color{255, 150, 50, 255}
	ink := Color{20, 20, 20, 255}
	spans := make([dynamic]Text_Style_Span, 0, 2 * N)
	defer delete(spans)
	for i in 0 ..< N {
		start := i * 10 + 3
		if i % 2 == 0 {
			append(&spans, Text_Style_Span{start = start, end = start + 4, style = {background = yellow}})
		} else {
			// The current-match style: a background and, separately, a colour.
			append(&spans, Text_Style_Span{start = start, end = start + 4, style = {background = orange}})
			append(&spans, Text_Style_Span{start = start, end = start + 4, style = {color = ink}})
		}
	}
	out: [dynamic]Text_Highlight
	defer delete(out)
	text_highlights_resolve(spans[:], &out)
	if !testing.expect_value(t, len(out), N) { return }
	for hl, i in out {
		start := i * 10 + 3
		_, has_col := hl.color.?
		ok := hl.start == start && hl.end == start + 4 && hl.background == (i % 2 == 0 ? yellow : orange) && has_col == (i % 2 == 1)
		if !testing.expectf(t, ok, "match %d: %v", i, hl) { return }
	}
}
