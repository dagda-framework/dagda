#+test
package sdlhost

import "core:testing"
import "dagda:dagda"

@(test)
test_title_bar_colors_want :: proc(t: ^testing.T) {
	// No palette, or one without title bar fields: nothing to apply.
	testing.expect(t, !title_bar_colors_want(nil, true).set)
	empty := dagda.Palette{background = dagda.Color{10, 10, 10, 255}}
	w := title_bar_colors_want(&empty, true)
	testing.expect(t, !w.set)
	testing.expect(t, w.dark, "follows the desktop when nothing is set")

	// A dark bar: dark mode, white text by default.
	p := dagda.Palette{title_bar = dagda.Color{0x1A, 0x1D, 0x21, 255}}
	w = title_bar_colors_want(&p, false)
	testing.expect(t, w.set && w.has_caption && w.dark)
	testing.expect_value(t, w.text, dagda.Color{255, 255, 255, 255})
	testing.expect(t, !w.has_border)

	// A light bar: light mode, black text, even on a dark desktop.
	p = dagda.Palette{title_bar = dagda.Color{0xF4, 0xEC, 0xD8, 255}}
	w = title_bar_colors_want(&p, true)
	testing.expect(t, !w.dark)
	testing.expect_value(t, w.text, dagda.Color{0, 0, 0, 255})

	// Explicit text and border win; text alone keeps the desktop's mode.
	p = dagda.Palette{title_bar = dagda.Color{0x1A, 0x1D, 0x21, 255}, title_bar_text = dagda.Color{0xC8, 0xA0, 0x60, 255}, title_bar_border = dagda.Color{1, 2, 3, 255}}
	w = title_bar_colors_want(&p, false)
	testing.expect_value(t, w.text, dagda.Color{0xC8, 0xA0, 0x60, 255})
	testing.expect(t, w.has_border && w.border == dagda.Color{1, 2, 3, 255})
	p = dagda.Palette{title_bar_text = dagda.Color{9, 9, 9, 255}}
	w = title_bar_colors_want(&p, true)
	testing.expect(t, w.set && !w.has_caption && w.dark)
}

@(test)
test_title_bar_color_is_dark :: proc(t: ^testing.T) {
	testing.expect(t, title_bar_color_is_dark({0, 0, 0, 255}))
	testing.expect(t, !title_bar_color_is_dark({255, 255, 255, 255}))
	// Saturated blue is dark, saturated yellow is light.
	testing.expect(t, title_bar_color_is_dark({0x25, 0x63, 0xEB, 255}))
	testing.expect(t, !title_bar_color_is_dark({0xFA, 0xCC, 0x15, 255}))
}

@(test)
test_title_bar_readback_strings :: proc(t: ^testing.T) {
	// "-" not asked, "x" refused, "?" accepted but unreadable, else the value read.
	testing.expect_value(t, title_bar_readback_string({state = .Not_Asked}), "-")
	testing.expect_value(t, title_bar_readback_string({state = .Refused}), "x")
	testing.expect_value(t, title_bar_readback_string({state = .Unreadable}), "?")
	testing.expect_value(t, title_bar_readback_string({state = .Read, color = {0xF0, 0xE6, 0xD2, 255}}), "F0E6D2")
	testing.expect_value(t, title_bar_dark_string(.Read, true), "1")
	testing.expect_value(t, title_bar_dark_string(.Read, false), "0")
	testing.expect_value(t, title_bar_dark_string(.Unreadable, true), "?")
	testing.expect_value(t, title_bar_dark_string(.Not_Asked, false), "-")
	// A colour palette asks for a hidden start only where colours apply.
	p := dagda.Palette{title_bar = dagda.Color{1, 2, 3, 255}}
	when ODIN_OS == .Windows || ODIN_OS == .Darwin {
		testing.expect(t, title_bar_color_wants_hidden_start(&p, false))
	} else {
		testing.expect(t, !title_bar_color_wants_hidden_start(&p, false))
	}
	testing.expect(t, !title_bar_color_wants_hidden_start(&p, true))
	testing.expect(t, !title_bar_color_wants_hidden_start(nil, false))
}

when ODIN_OS == .Windows {
	@(test)
	test_title_bar_colorref :: proc(t: ^testing.T) {
		testing.expect_value(t, title_bar_colorref({0x11, 0x22, 0x33, 255}), u32(0x00332211))
	}
}
