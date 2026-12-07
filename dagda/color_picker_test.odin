#+test
#+build !js
package dagda

import "core:testing"

@(test)
test_color_hex_round_trip :: proc(t: ^testing.T) {
	buf: [9]u8
	testing.expect_value(t, color_hex(buf[:], {0x12, 0xAB, 0x00, 0x80}, true), "#12AB0080")
	testing.expect_value(t, color_hex(buf[:], {0x12, 0xAB, 0x00, 0x80}, false), "#12AB00")
	short: [6]u8
	testing.expect_value(t, color_hex(short[:], {}, false), "")

	c, ok := color_parse_hex("#3366cc")
	testing.expect(t, ok && c == Color{0x33, 0x66, 0xCC, 255})
	c, ok = color_parse_hex("3366CC80")
	testing.expect(t, ok && c == Color{0x33, 0x66, 0xCC, 0x80})
	c, ok = color_parse_hex("#f0a")
	testing.expect(t, ok && c == Color{0xFF, 0x00, 0xAA, 255})
	for bad in ([?]string{"", "#", "12345", "#1234567", "#GG0000", "123456789"}) {
		_, ok = color_parse_hex(bad)
		testing.expect(t, !ok, bad)
	}
}

@(test)
test_color_picker_adapters :: proc(t: ^testing.T) {
	sw := [2]Color_Swatch{{info = {id = 0}, color = {1, 2, 3, 255}, name = "Zero"}, {info = {id = 7}, color = {9, 9, 9, 255}, name = "Grey"}}
	entries := [1]Color_Picker_Entry{{id = 5, kind = .Palette, swatches = sw[:], value = Color{1, 2, 3, 255}}}
	frame := Frame{color_pickers = entries[:]}
	e, ok := color_picker_of(frame, 5)
	testing.expect(t, ok && e.kind == .Palette)
	_, ok = color_picker_of(frame, 0)
	testing.expect(t, !ok)
	p, s, selected, found := color_swatch_of(frame, 0)
	testing.expect(t, found && p.id == 5 && s.name == "Zero" && selected)
	_, _, selected, found = color_swatch_of(frame, 7)
	testing.expect(t, found && !selected)
	_, _, _, found = color_swatch_of(frame, 8)
	testing.expect(t, !found)
}
