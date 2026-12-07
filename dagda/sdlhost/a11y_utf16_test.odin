#+test
package sdlhost

import "core:testing"

@(test)
test_a11y_utf16_offset_mapping :: proc(t: ^testing.T) {
	// "café 😀!"
	// bytes:  c(0) a(1) f(2) é(3..4) ' '(5) 😀(6..9) !(10)  -> len = 11
	// utf16:  c(0) a(1) f(2) é(3)    ' '(4) 😀(5..6) !(7)   -> len = 8
	s := "café 😀!"
	testing.expect_value(t, len(s), 11)
	testing.expect_value(t, a11y_utf16_len(s), 8)

	// UTF-8 byte -> UTF-16 code unit
	testing.expect_value(t, a11y_utf8_byte_to_utf16_offset(s, -1), 0)
	testing.expect_value(t, a11y_utf8_byte_to_utf16_offset(s, 0), 0)
	testing.expect_value(t, a11y_utf8_byte_to_utf16_offset(s, 3), 3)  // before 'é'
	testing.expect_value(t, a11y_utf8_byte_to_utf16_offset(s, 4), 3)  // mid 'é' floors to 3
	testing.expect_value(t, a11y_utf8_byte_to_utf16_offset(s, 5), 4)  // before ' '
	testing.expect_value(t, a11y_utf8_byte_to_utf16_offset(s, 6), 5)  // before '😀'
	testing.expect_value(t, a11y_utf8_byte_to_utf16_offset(s, 8), 5)  // mid '😀' floors to 5
	testing.expect_value(t, a11y_utf8_byte_to_utf16_offset(s, 10), 7) // before '!'
	testing.expect_value(t, a11y_utf8_byte_to_utf16_offset(s, 11), 8) // end
	testing.expect_value(t, a11y_utf8_byte_to_utf16_offset(s, 99), 8) // clamped

	// UTF-16 code unit -> UTF-8 byte
	testing.expect_value(t, a11y_utf16_offset_to_utf8_byte(s, -1), 0)
	testing.expect_value(t, a11y_utf16_offset_to_utf8_byte(s, 0), 0)
	testing.expect_value(t, a11y_utf16_offset_to_utf8_byte(s, 3), 3)  // before 'é'
	testing.expect_value(t, a11y_utf16_offset_to_utf8_byte(s, 4), 5)  // before ' '
	testing.expect_value(t, a11y_utf16_offset_to_utf8_byte(s, 5), 6)  // before '😀'
	testing.expect_value(t, a11y_utf16_offset_to_utf8_byte(s, 6), 6)  // mid surrogate pair floors to 6!
	testing.expect_value(t, a11y_utf16_offset_to_utf8_byte(s, 7), 10) // before '!'
	testing.expect_value(t, a11y_utf16_offset_to_utf8_byte(s, 8), 11) // end
	testing.expect_value(t, a11y_utf16_offset_to_utf8_byte(s, 99), 11)
}

@(test)
test_a11y_utf16_roundtrip_and_stepping :: proc(t: ^testing.T) {
	s := "Aé—😀Z"
	units := a11y_utf8_to_utf16(s)
	defer delete(units)

	// A(1) + é(1) + —(1) + 😀(2) + Z(1) = 6 UTF-16 units
	testing.expect_value(t, len(units), 6)

	decoded := a11y_utf16_to_utf8(units)
	defer delete(decoded)
	testing.expect_value(t, decoded, s)

	// Step forward over surrogate pair: offset 3 -> +1 char should land at 5 (skipping both surrogates)
	p1, m1 := a11y_utf16_step_char(units, 3, 1)
	testing.expect_value(t, p1, 5)
	testing.expect_value(t, m1, 1)

	// Step backward over surrogate pair: offset 5 -> -1 char should land at 3
	p2, m2 := a11y_utf16_step_char(units, 5, -1)
	testing.expect_value(t, p2, 3)
	testing.expect_value(t, m2, -1)

	// Step forward past end clamps cleanly
	p3, m3 := a11y_utf16_step_char(units, 3, 10)
	testing.expect_value(t, p3, 6)
	testing.expect_value(t, m3, 2)
}

@(test)
test_a11y_utf16_grapheme_clamp :: proc(t: ^testing.T) {
	// Combining acute accent: "e\u0301" (3 UTF-8 bytes, 2 UTF-16 units, 1 grapheme)
	s := "e\u0301x"
	testing.expect_value(t, a11y_utf16_len(s), 3)
	// UTF-16 offset 1 lands between 'e' and U+0301 -> grapheme clamp snaps to 0 (start of cluster)
	testing.expect_value(t, a11y_utf16_offset_to_grapheme_byte(s, 1), 0)
	testing.expect_value(t, a11y_utf16_offset_to_grapheme_byte(s, 2), 3)
}
