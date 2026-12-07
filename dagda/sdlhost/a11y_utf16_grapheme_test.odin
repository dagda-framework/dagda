#+test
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

// A non-empty range ending between the halves of a surrogate pair, or inside
// an emoji ZWJ sequence, takes the whole grapheme; a caret stays collapsed.
@(test)
test_a11y_utf16_range_rounds_up_through_surrogates_and_zwj :: proc(t: ^testing.T) {
	Case :: struct {
		s:          string,
		loc, len16: int,
		lo, hi:     int,
	}
	cases := [?]Case{
		// "A😀B": A(1 unit, 1 byte) 😀(2 units, 4 bytes) B
		{"A😀B", 1, 1, 1, 5}, // ends between the surrogate halves
		{"A😀B", 1, 2, 1, 5},
		{"A😀B", 2, 1, 1, 5}, // starts between the halves: rounds down
		{"A😀B", 0, 2, 0, 5},
		{"A😀B", 3, 1, 5, 6},
		{"A😀B", 1, 0, 1, 1}, // caret
		{"A😀B", 2, 0, 1, 1}, // caret between the halves
		{"A😀B", 4, 1, 6, 6}, // past the end
		// "A👩‍💻B": 👩(2u,4b) ZWJ(1u,3b) 💻(2u,4b) is one grapheme, bytes 1..12
		{"A\U0001F469\u200D\U0001F4BBB", 1, 1, 1, 12},
		{"A\U0001F469\u200D\U0001F4BBB", 3, 1, 1, 12}, // the ZWJ itself
		{"A\U0001F469\u200D\U0001F4BBB", 5, 1, 1, 12}, // inside the second surrogate pair
		{"A\U0001F469\u200D\U0001F4BBB", 6, 1, 12, 13},
		{"A\U0001F469\u200D\U0001F4BBB", 3, 0, 1, 1}, // caret inside the sequence rounds down
		// a regional-indicator flag: two surrogate pairs, one grapheme
		{"\U0001F1FA\U0001F1F8!", 0, 1, 0, 8},
		{"\U0001F1FA\U0001F1F8!", 2, 1, 0, 8},
	}
	for c in cases {
		lo, hi := a11y_utf16_range_to_grapheme_bytes(c.s, c.loc, c.len16)
		testing.expectf(t, lo == c.lo && hi == c.hi, "%q (%d, %d): got [%d, %d), want [%d, %d)", c.s, c.loc, c.len16, lo, hi, c.lo, c.hi)
	}
}

// AXRangeForIndex: the UTF-16 range of the grapheme under an index.
@(test)
test_a11y_utf16_grapheme_range_at :: proc(t: ^testing.T) {
	Case :: struct {
		s:             string,
		index:         int,
		loc, length:   int,
	}
	cases := [?]Case{
		{"A😀B", 0, 0, 1},
		{"A😀B", 1, 1, 2}, // the emoji, not an empty range
		{"A😀B", 2, 1, 2}, // between its halves
		{"A😀B", 3, 3, 1},
		{"A😀B", 4, 4, 0}, // the end
		{"A\U0001F469\u200D\U0001F4BBB", 1, 1, 5},
		{"A\U0001F469\u200D\U0001F4BBB", 3, 1, 5},
		{"A\U0001F469\u200D\U0001F4BBB", 6, 6, 1},
		{"Hi 😀 there", 3, 3, 2}, // the acceptance fixture
		{"Hi 😀 there", 4, 3, 2},
		{"ae\u0301z", 1, 1, 2}, // e + combining acute: one grapheme, two units
	}
	for c in cases {
		loc, length := a11y_utf16_grapheme_range_at(c.s, c.index)
		testing.expectf(t, loc == c.loc && length == c.length, "%q index %d: got (%d, %d), want (%d, %d)", c.s, c.index, loc, length, c.loc, c.length)
	}
}
