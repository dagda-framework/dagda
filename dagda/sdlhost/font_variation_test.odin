#+test
package sdlhost

import "core:fmt"
import "core:math"
import "core:os"
import "core:testing"

@(private = "file")
VAR_DIR :: #directory + "/../../tests/fonts/adwaita/"

@(test)
test_variable_ui_style_faces :: proc(t: ^testing.T) {
	font: Font
	if !testing.expect(t, font_init_with_paths(&font, VAR_DIR + "AdwaitaSans-Regular.ttf")) { return }
	defer font_destroy(&font)

	// The upright fixture has no named styles. The italic sibling has its
	// original named instances. Both must shape and rasterize at weight 700.
	ink: [Font_Style_Face]int
	for style in Font_Style_Face {
		face, id := font_resolve_glyph_styled(&font, 'H', 48, style)
		if !testing.expect(t, id != 0 && face != nil) { return }
		if style != .Regular && !testing.expect(t, face != font.face) { return }
		if style == .Italic || style == .Bold_Italic {
			testing.expect_value(t, font.styled_faces[style].path, VAR_DIR + "AdwaitaSans-Italic.ttf")
		}
		if style == .Bold_Italic { testing.expect_value(t, string(face.style_name), "Bold Italic") }
		coords: [2]FT_Fixed // opsz, wght
		testing.expect_value(t, FT_Get_Var_Design_Coordinates(face, 2, raw_data(coords[:])), FT_Error(0))
		// Bold 700, Medium 500 and Semibold 600 set wght; the rest keep 400.
		weight := font_style_weight(style)
		bold := weight > 0
		testing.expect_value(t, coords[1], FT_Fixed(bold ? weight : 400) * 65536)

		// An interior row above the H's crossbar intersects just its two stems.
		g := font_get_glyph_styled(&font, 'H', 48, style)
		if !testing.expect(t, len(g.alpha) == g.width*g.height && g.height > 4) { return }
		row := (g.height / 4) * g.width
		for alpha in g.alpha[row:row + g.width] { ink[style] += int(alpha) }

		line := shape_line(&font, "Hlmo", 32, {style = style})
		if !testing.expect(t, line != nil && len(line.glyphs) == 4) { return }
		sf := line.glyphs[0].face
		testing.expect_value(t, sf.styled, style)
		if bold {
			if testing.expect_value(t, sf.variation_count, 2) {
				testing.expect_value(t, sf.variations[1].Value, weight)
			}
		}
		if style == .Bold {
			testing.expect(t, math.abs(line.width - f32(1530 + 633 + 1869 + 1256)*32/2048) < 0.5)
		}
	}
	testing.expect(t, ink[.Bold] > ink[.Regular] * 5 / 4)
	testing.expect(t, ink[.Bold_Italic] > ink[.Italic] * 5 / 4)
	testing.expect(t, ink[.Regular] < ink[.Medium] && ink[.Medium] < ink[.Semibold] && ink[.Semibold] < ink[.Bold])

	// The original upright file, with named styles and no sibling filename
	// convention, should resolve Bold without applying custom coordinates.
	if testing.expect(t, font_load_face(&font, VAR_DIR + "AdwaitaSans-Subset.ttf")) {
		face := font.styled_faces[.Bold].face
		if testing.expect(t, face != nil) { testing.expect_value(t, string(face.style_name), "Bold") }
		testing.expect(t, font.styled_faces[.Italic].face == nil)
		bi := font.styled_faces[.Bold_Italic].face
		if testing.expect(t, bi != nil && bi != face) { testing.expect_value(t, string(bi.style_name), "Bold") }
		bold := shape_line(&font, "Hlmo", 32, {style = .Bold})
		bold_italic := shape_line(&font, "Hlmo", 32, {style = .Bold_Italic})
		if testing.expect(t, bold != nil && bold_italic != nil) {
			testing.expect_value(t, bold_italic.width, bold.width)
		}
	}
}

@(test)
test_variable_bold_preserves_optical_size :: proc(t: ^testing.T) {
	path := VAR_DIR + "AdwaitaSans-Display.ttf"
	font: Font
	if !testing.expect(t, font_init_with_paths(&font, path)) { return }
	defer font_destroy(&font)
	// Bold exists at opsz 14. Display Regular (instance 1) uses opsz 32.
	if !testing.expect(t, font_load_face(&font, path, 1 << 16)) { return }
	styles := [2]Font_Style_Face{.Bold, .Bold_Italic}
	for style in styles {
		face := font.styled_faces[style].face
		if !testing.expect(t, face != nil) { return }
		coords: [2]FT_Fixed
		testing.expect_value(t, FT_Get_Var_Design_Coordinates(face, 2, raw_data(coords[:])), FT_Error(0))
		testing.expect_value(t, coords, [2]FT_Fixed{32 << 16, 650 << 16})
	}
}

@(test)
test_variable_italic_sibling_without_hyphen :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "dagda-font-", context.temp_allocator)
	if !testing.expect(t, err == nil) { return }
	defer os.remove(dir)
	upright := fmt.tprintf("%s/SFNS.ttf", dir)
	italic := fmt.tprintf("%s/SFNSItalic.ttf", dir)
	if !testing.expect(t, os.copy_file(upright, VAR_DIR + "AdwaitaSans-Regular.ttf") == nil) { return }
	defer os.remove(upright)
	if !testing.expect(t, os.copy_file(italic, VAR_DIR + "AdwaitaSans-Italic.ttf") == nil) { return }
	defer os.remove(italic)
	font: Font
	if !testing.expect(t, font_init_with_paths(&font, upright)) { return }
	defer font_destroy(&font)
	testing.expect_value(t, font.styled_faces[.Italic].path, italic)
	testing.expect_value(t, font.styled_faces[.Bold_Italic].path, italic)
}
