package sdlhost

import "core:testing"

@(test)
test_a11y_utf16_offsets_surrogates_and_clamping :: proc(t: ^testing.T) {
	s := "Hi 😀 café"
	// H i ␠ 😀(2 units, 4 bytes) ␠ c a f é(1 unit, 2 bytes)
	testing.expect_value(t, a11y_utf16_len(s), 10)
	testing.expect_value(t, a11y_utf8_byte_to_utf16_offset(s, 3), 3)
	testing.expect_value(t, a11y_utf8_byte_to_utf16_offset(s, 5), 3) // inside 😀
	testing.expect_value(t, a11y_utf8_byte_to_utf16_offset(s, 7), 5)
	testing.expect_value(t, a11y_utf8_byte_to_utf16_offset(s, len(s)), 10)
	testing.expect_value(t, a11y_utf8_byte_to_utf16_offset(s, 99), 10)
	testing.expect_value(t, a11y_utf16_offset_to_utf8_byte(s, 3), 3)
	testing.expect_value(t, a11y_utf16_offset_to_utf8_byte(s, 4), 3) // between surrogate halves
	testing.expect_value(t, a11y_utf16_offset_to_utf8_byte(s, 5), 7)
	testing.expect_value(t, a11y_utf16_offset_to_utf8_byte(s, 10), len(s))
	testing.expect_value(t, a11y_utf16_offset_to_utf8_byte(s, -1), 0)
	testing.expect_value(t, a11y_utf16_offset_to_utf8_byte(s, 99), len(s))
}

@(test)
test_a11y_utf16_range_rounds_to_graphemes :: proc(t: ^testing.T) {
	s := "aéz" // a, e + combining acute, z
	lo, hi := a11y_utf16_range_to_grapheme_bytes(s, 1, 1) // only the base "e"
	testing.expect_value(t, lo, 1)
	testing.expect_value(t, hi, 4) // widened over the combining mark
	lo, hi = a11y_utf16_range_to_grapheme_bytes(s, 2, 0) // caret before the mark
	testing.expect_value(t, lo, 1)
	testing.expect_value(t, hi, 1)
	lo, hi = a11y_utf16_range_to_grapheme_bytes(s, 0, 99)
	testing.expect_value(t, lo, 0)
	testing.expect_value(t, hi, len(s))
}
