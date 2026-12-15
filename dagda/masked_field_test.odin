#+test
package dagda

import "core:testing"

@(test)
test_masked_field_graphemes_and_offsets :: proc(t: ^testing.T) {
	// ASCII, precomposed accent, combining mark (e + U+0301), ZWJ family emoji, ASCII.
	s := "aé" + "e\u0301" + "👨‍👩‍👧‍👦" + "z"
	testing.expect_value(t, grapheme_count(""), 0)
	testing.expect_value(t, grapheme_count("abc"), 3)
	testing.expect_value(t, grapheme_count(s), 5)

	bullets, ok := masked_string(s)
	testing.expect(t, ok)
	defer delete(bullets)
	testing.expect_value(t, bullets, "•••••")
	testing.expect_value(t, len(bullets), 5 * len(MASK_BULLET))

	// Check exact bijection at every grapheme boundary.
	boundaries := [?]int{
		0,
		1,                      // after "a"
		len("aé"),              // after "é"
		len("aé" + "e\u0301"),  // after "e\u0301"
		len(s) - 1,             // after family emoji
		len(s),                 // end
	}
	for b, idx in boundaries {
		m := masked_byte_offset(s, b)
		testing.expect_value(t, m, idx * len(MASK_BULLET))
		back := committed_byte_from_masked(s, m)
		testing.expect_value(t, back, b)
	}
}

@(test)
test_masked_field_lookup_and_accessible_name :: proc(t: ^testing.T) {
	elems := [2]Element{
		{info = {1, "user"}, kind = .Label, text = "alice"},
		{info = {2, "pass"}, kind = .Label, text = "s3cr3t"},
	}
	frame, ok := resolve({elements = elems[:]}, {400, 200})
	testing.expect(t, ok)
	defer frame_destroy(&frame)

	masked := [2]Masked_Field{
		{id = 2, revealed = false},
		{id = 2, revealed = true}, // duplicate: first entry wins
	}
	frame.masked_fields = masked[:]
	tt := [1]Tooltip_Entry{{id = 2, text = "Account password"}}
	frame.tooltips = tt[:]

	testing.expect(t, !is_masked_field(frame, 1))
	testing.expect(t, !is_masked_hidden(frame, 1))
	testing.expect(t, is_masked_field(frame, 2))
	testing.expect(t, is_masked_hidden(frame, 2))

	// accessible_name must never return el.text for a masked field; it falls back to tooltip.
	testing.expect_value(t, accessible_name(frame, frame.elements[0]), "alice")
	testing.expect_value(t, accessible_name(frame, frame.elements[1]), "Account password")

	// When revealed is true, is_masked_field stays true while is_masked_hidden is false.
	masked[0].revealed = true
	testing.expect(t, is_masked_field(frame, 2))
	testing.expect(t, !is_masked_hidden(frame, 2))
	testing.expect_value(t, accessible_name(frame, frame.elements[1]), "Account password")
}
