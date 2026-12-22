#+test
package controls

import "core:testing"
import "dagda:dagda"

@(test)
test_material_color_translucent_and_opaque_fallback :: proc(t: ^testing.T) {
	for scheme in ([?]Scheme{.Light, .Dark}) {
		tok := tokens(scheme)

		// Active material without reduce_transparency yields translucent colours (0 < a < 255).
		for role in ([?]Material_Surface_Role{.Sheet, .Surface, .Raised}) {
			c_live := material_color(tok, role, .Mica, false)
			testing.expect(t, c_live.a > 0 && c_live.a < 255, "active material should resolve translucent fill")

			// Active material == .None falls back to fully opaque (a == 255).
			c_none := material_color(tok, role, .None, false)
			testing.expect_value(t, c_none.a, u8(255))

			// reduce_transparency == true falls back to fully opaque even when material != .None.
			c_red := material_color(tok, role, .Acrylic, true)
			testing.expect_value(t, c_red, c_none)
			testing.expect_value(t, c_red.a, u8(255))

			// Opaque fallback must preserve WCAG AA (>= 4.5:1) contrast for body text.
			ratio := dagda.color_contrast_ratio(tok.text, c_none)
			testing.expectf(t, ratio >= 4.5, "scheme=%v role=%v text contrast %.2f < 4.5", scheme, role, ratio)
		}

		// High-contrast tokens always stay opaque even when a material is active.
		hc := tokens(scheme, 1, true)
		for role in ([?]Material_Surface_Role{.Sheet, .Surface, .Raised}) {
			c_hc := material_color(hc, role, .Mica, false)
			testing.expect_value(t, c_hc.a, u8(255))
			ratio := dagda.color_contrast_ratio(hc.text, c_hc)
			testing.expectf(t, ratio >= 7.0, "high-contrast scheme=%v role=%v contrast %.2f < 7.0", scheme, role, ratio)
		}
	}
}

@(test)
test_palette_for_material_and_custom_skin_zero_fallback :: proc(t: ^testing.T) {
	tok := tokens(.Dark)

	base := palette_of(tok)

	// No active material: palette_for_material matches palette_of.
	p_opaque := palette_for_material(tok, .None, false)
	testing.expect_value(t, p_opaque.sheet.?, base.sheet.?)
	testing.expect_value(t, p_opaque.background.?, base.background.?)
	testing.expect_value(t, p_opaque.letterbox.?, base.letterbox.?)
	testing.expect_value(t, p_opaque.chrome_bar.?, base.chrome_bar.?)
	testing.expect_value(t, p_opaque.chrome_surface.?, base.chrome_surface.?)
	testing.expect_value(t, p_opaque.sheet.?.a, u8(255))

	// Reduce transparency: also matches palette_of.
	p_red := palette_for_material(tok, .Mica, true)
	testing.expect_value(t, p_red.sheet.?, base.sheet.?)
	testing.expect_value(t, p_red.background.?, base.background.?)
	testing.expect_value(t, p_red.chrome_bar.?, base.chrome_bar.?)
	testing.expect_value(t, p_red.chrome_surface.?, base.chrome_surface.?)

	// Active material without reduce_transparency: sheet & chrome get translucent fills.
	p_live := palette_for_material(tok, .Mica, false)
	testing.expect(t, p_live.sheet.?.a < 255)
	testing.expect(t, p_live.background.?.a < 255)
	testing.expect(t, p_live.letterbox.?.a < 255)
	testing.expect(t, p_live.chrome_bar.?.a < 255)
	testing.expect(t, p_live.chrome_surface.?.a < 255)

	// Custom skin with zeroed translucent tokens derives sensible translucent alpha.
	custom := tok
	custom.sheet_translucent = {}
	custom.surface_translucent = {}
	custom.raised_translucent = {}
	c_derived := material_color(custom, .Surface, .Sidebar, false)
	testing.expect(t, c_derived.a > 0 && c_derived.a < 255)
	testing.expect_value(t, c_derived.r, custom.surface.r)
	testing.expect_value(t, c_derived.g, custom.surface.g)
	testing.expect_value(t, c_derived.b, custom.surface.b)
}
