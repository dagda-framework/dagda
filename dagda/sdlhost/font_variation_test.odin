#+test
package sdlhost

import "core:math"
import "core:testing"

@(test)
test_variable_ui_style_faces :: proc(t: ^testing.T) {
	DIR :: #directory + "/../../tests/fonts/adwaita/"
	font: Font
	if !testing.expect(t, font_init_with_paths(&font, DIR + "AdwaitaSans-Regular.ttf")) { return }
	defer font_destroy(&font)

	// The upright fixture has no named styles. The italic sibling has its
	// original named instances. Both must shape and rasterize at weight 700.
	ink: [Font_Style_Face]int
	for style in Font_Style_Face {
		face, id := font_resolve_glyph_styled(&font, 'H', 48, style)
		if !testing.expect(t, id != 0 && face != nil) { return }
		if style != .Regular && !testing.expect(t, face != font.face) { return }
		if style == .Italic || style == .Bold_Italic {
			testing.expect_value(t, font.styled_faces[style].path, DIR + "AdwaitaSans-Italic.ttf")
		}
		if style == .Bold_Italic { testing.expect_value(t, string(face.style_name), "Bold Italic") }
		coords: [2]FT_Fixed // opsz, wght
		testing.expect_value(t, FT_Get_Var_Design_Coordinates(face, 2, raw_data(coords[:])), FT_Error(0))
		bold := style == .Bold || style == .Bold_Italic
		testing.expect_value(t, coords[1], FT_Fixed(bold ? 700 : 400) << 16)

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
				testing.expect_value(t, sf.variations[1].Value, f32(700))
			}
		}
		if style == .Bold {
			testing.expect(t, math.abs(line.width - f32(1530 + 633 + 1869 + 1256)*32/2048) < 0.5)
		}
	}
	testing.expect(t, ink[.Bold] > ink[.Regular] * 5 / 4)
	testing.expect(t, ink[.Bold_Italic] > ink[.Italic] * 5 / 4)

	// The original upright file, with named styles and no sibling filename
	// convention, should resolve Bold without applying custom coordinates.
	if testing.expect(t, font_load_face(&font, DIR + "AdwaitaSans-Subset.ttf")) {
		face := font.styled_faces[.Bold].face
		if testing.expect(t, face != nil) { testing.expect_value(t, string(face.style_name), "Bold") }
		testing.expect(t, font.styled_faces[.Italic].face == nil && font.styled_faces[.Bold_Italic].face == nil)
	}
}
