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
