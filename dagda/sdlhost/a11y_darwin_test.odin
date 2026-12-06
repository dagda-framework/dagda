#+build darwin
package sdlhost

import "core:testing"

@(test)
test_a11y_utf16_offsets :: proc(t: ^testing.T) {
	s := "Hi 😀 café"
	// H i ␠ 😀(2 units, 4 bytes) ␠ c a f é(1 unit, 2 bytes)
	testing.expect_value(t, a11y_utf16_len(s), 10)
	testing.expect_value(t, a11y_byte_to_utf16(s, 3), 3)
	testing.expect_value(t, a11y_byte_to_utf16(s, 5), 3) // inside 😀
	testing.expect_value(t, a11y_byte_to_utf16(s, 7), 5)
	testing.expect_value(t, a11y_byte_to_utf16(s, len(s)), 10)
	testing.expect_value(t, a11y_byte_to_utf16(s, 99), 10)
	testing.expect_value(t, a11y_utf16_to_byte(s, 3), 3)
	testing.expect_value(t, a11y_utf16_to_byte(s, 4), 3) // between surrogate halves
	testing.expect_value(t, a11y_utf16_to_byte(s, 5), 7)
	testing.expect_value(t, a11y_utf16_to_byte(s, 10), len(s))
	testing.expect_value(t, a11y_utf16_to_byte(s, -1), 0)
	testing.expect_value(t, a11y_utf16_to_byte(s, 99), len(s))
}

@(test)
test_a11y_utf16_range_rounds_to_graphemes :: proc(t: ^testing.T) {
	s := "aéz" // a, e + combining acute, z
	lo, hi := a11y_utf16_range_to_bytes(s, 1, 1) // only the base "e"
	testing.expect_value(t, lo, 1)
	testing.expect_value(t, hi, 4) // widened over the combining mark
	lo, hi = a11y_utf16_range_to_bytes(s, 2, 0) // caret before the mark
	testing.expect_value(t, lo, 1)
	testing.expect_value(t, hi, 1)
	lo, hi = a11y_utf16_range_to_bytes(s, 0, 99)
	testing.expect_value(t, lo, 0)
	testing.expect_value(t, hi, len(s))
}

@(test)
test_a11y_inactive_without_cocoa :: proc(t: ^testing.T) {
	// Under the dummy driver the host has no Cocoa window: init is a no-op
	// and every hook is safe to call.
	h: Host
	a11y_init(&h)
	testing.expect(t, !h.a11y.active)
	a11y_sync(&h)
	a11y_poll(&h)
	a11y_destroy(&h)
	testing.expect(t, !h.a11y.active && !h.a11y.rebuild_failed)
}
