#+test
package sdlhost

import "core:math"
import "core:testing"
import "dagda:dagda"

// #171: platform defaults for unstyled buttons and the focus ring.

@(private = "file")
pp_luminance :: proc(c: dagda.Color) -> f64 {
	lin :: proc(v: u8) -> f64 {
		s := f64(v) / 255.0
		return s <= 0.04045 ? s / 12.92 : math.pow((s + 0.055) / 1.055, 2.4)
	}
	return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b)
}

@(private = "file")
pp_contrast :: proc(a, b: dagda.Color) -> f64 {
	x, y := pp_luminance(a) + 0.05, pp_luminance(b) + 0.05
	return max(x, y) / min(x, y)
}

// The .Other row is a compatibility contract: it restates the legacy
// button and focus colours, in both schemes, so captures on platforms
// without a stock row stay byte-identical.
@(test)
test_platform_defaults_other_restates_legacy :: proc(t: ^testing.T) {
	for light in ([?]bool{false, true}) {
		pd := platform_defaults(.Other, light)
		testing.expect_value(t, pd.button_fill, dagda.Color{52, 108, 194, 255})
		testing.expect_value(t, pd.button_hover, dagda.Color{64, 124, 214, 255})
		testing.expect_value(t, pd.button_pressed, dagda.Color{46, 98, 178, 255})
		testing.expect_value(t, pd.button_border, dagda.Color{118, 176, 255, 255})
		testing.expect_value(t, pd.button_text, dagda.Color{248, 250, 255, 255})
		testing.expect_value(t, pd.focus_ring, dagda.Color{255, 206, 84, 255})
	}
}

@(private = "file")
pp_expect_color :: proc(t: ^testing.T, got: Maybe(dagda.Color), want: dagda.Color) {
	v, ok := got.?
	testing.expect(t, ok && v == want)
}

// The host's base palette takes its button and focus-ring colours from
// the row for the platform this binary was built for.
@(test)
test_host_base_palette_uses_platform_row :: proc(t: ^testing.T) {
	h: Host
	base := host_base_palette(&h)
	pd := platform_defaults(host_platform_kind(), false)
	pp_expect_color(t, base.button_fill, pd.button_fill)
	pp_expect_color(t, base.button_hover, pd.button_hover)
	pp_expect_color(t, base.button_pressed, pd.button_pressed)
	pp_expect_color(t, base.button_border, pd.button_border)
	pp_expect_color(t, base.button_text, pd.button_text)
	pp_expect_color(t, base.focus_ring, pd.focus_ring)
	// Nothing else in the base moved: the sheet is still the legacy one.
	testing.expect_value(t, base.sheet, LEGACY_PALETTE.sheet)
}

// An explicit App.palette colour still wins over the platform row.
@(test)
test_platform_defaults_yield_to_explicit_palette :: proc(t: ^testing.T) {
	h: Host
	base := host_base_palette(&h)
	custom := dagda.Color{12, 34, 56, 255}
	top: dagda.Palette
	top.button_fill = custom
	top.focus_ring = custom
	out := palette_over(top, base)
	pp_expect_color(t, out.button_fill, custom)
	pp_expect_color(t, out.focus_ring, custom)
	// Colours the app did not set keep the platform defaults.
	pd := platform_defaults(host_platform_kind(), false)
	pp_expect_color(t, out.button_text, pd.button_text)
}

// Accessibility floors for every row: button text meets WCAG 2.2 AA
// 4.5:1 on the face it is drawn on; the macOS/Windows focus rings meet
// 3:1 against the sheet they are drawn around (the ring sits outside
// the button, on the window background).
@(test)
test_platform_defaults_meet_contrast_floors :: proc(t: ^testing.T) {
	dark_sheet := dagda.Color{26, 31, 42, 255}
	light_sheet := dagda.Color{246, 248, 251, 255}
	for platform in Platform_Kind {
		for light in ([?]bool{false, true}) {
			pd := platform_defaults(platform, light)
			testing.expect(t, pp_contrast(pd.button_text, pd.button_fill) >= 4.5)
			if platform != .Other {
				// The new platform rows meet the text floor in every
				// state. The .Other row is exempt for hover/pressed: it
				// restates the shipped legacy colours (~3.9:1 on hover),
				// and changing it would repaint every existing capture.
				testing.expect(t, pp_contrast(pd.button_text, pd.button_hover) >= 4.5)
				testing.expect(t, pp_contrast(pd.button_text, pd.button_pressed) >= 4.5)
				sheet := light ? light_sheet : dark_sheet
				testing.expect(t, pp_contrast(pd.focus_ring, sheet) >= 3.0)
			}
		}
	}
}
