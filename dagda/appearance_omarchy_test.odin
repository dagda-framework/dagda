#+test
#+build !js
package dagda

import "core:testing"

SAMPLE_COLORS :: `
# Sample theme
mode = "dark"

accent = "#8bcbb1"
selection = "#2b5147"
muted = "#64887b"

background = "#142620"
dark_background = "#0f1e19"
darker_background = "#0a1713"
lighter_background = "#203b31"

foreground = "#dfede5"
dark_foreground = "#91ad9f"
light_foreground = "#bed6c9"

red = "#d88d91"
yellow = "#c5cc91"
`

@(test)
test_omarchy_parse_sample_colors :: proc(t: ^testing.T) {
	palette, scheme, ok := omarchy_parse_colors_toml(SAMPLE_COLORS)
	testing.expect(t, ok, "sample colors.toml should parse")
	testing.expect_value(t, scheme, Color_Scheme.Dark)
	testing.expect_value(t, palette.window, Color{0x14, 0x26, 0x20, 255})
	testing.expect_value(t, palette.pane, Color{0x0f, 0x1e, 0x19, 255})
	testing.expect_value(t, palette.hover, Color{0x20, 0x3b, 0x31, 255})
	testing.expect_value(t, palette.border, Color{0x64, 0x88, 0x7b, 255})
	testing.expect_value(t, palette.text, Color{0xdf, 0xed, 0xe5, 255})
	testing.expect_value(t, palette.dim_text, Color{0x91, 0xad, 0x9f, 255})
	testing.expect_value(t, palette.accent, Color{0x8b, 0xcb, 0xb1, 255})
	testing.expect_value(t, palette.selection, Color{0x2b, 0x51, 0x47, 255})
	testing.expect_value(t, palette.danger, Color{0xd8, 0x8d, 0x91, 255})

	applied, applied_ok := omarchy_appearance(appearance_default(), SAMPLE_COLORS)
	testing.expect(t, applied_ok)
	testing.expect_value(t, applied.palette_source, Palette_Source.Omarchy)
	testing.expect_value(t, applied.color_scheme, Color_Scheme.Dark)
	testing.expect(t, applied.has_accent)
	testing.expect_value(t, applied.accent, Color{0x8b, 0xcb, 0xb1, 255})
	got, has := applied.desktop_palette.?
	testing.expect(t, has)
	testing.expect_value(t, got, palette)
}

@(test)
test_omarchy_missing_values_are_derived :: proc(t: ^testing.T) {
	palette, scheme, ok := omarchy_parse_colors_toml("mode = \"light\"\nbackground = \"#f0f0f0\"\nforeground = \"#101010\"\n")
	testing.expect(t, ok)
	testing.expect_value(t, scheme, Color_Scheme.Light)
	testing.expect_value(t, palette.window, Color{0xf0, 0xf0, 0xf0, 255})
	testing.expect_value(t, palette.text, Color{0x10, 0x10, 0x10, 255})
	// Derived pane is darker than the window, hover and border sit
	// between background and foreground, and danger has a fallback.
	testing.expect(t, palette.pane.r < palette.window.r)
	testing.expect(t, palette.hover.r < palette.window.r && palette.hover.r > palette.text.r)
	testing.expect(t, palette.border.r < palette.window.r && palette.border.r > palette.text.r)
	testing.expect_value(t, palette.accent, palette.text)
	testing.expect_value(t, palette.danger, Color{214, 69, 69, 255})
}

@(test)
test_omarchy_invalid_keeps_previous_palette :: proc(t: ^testing.T) {
	previous, prev_ok := omarchy_appearance(appearance_default(), SAMPLE_COLORS)
	testing.expect(t, prev_ok)

	half_written := "mode = \"light\"\nbackground = \"#ffffff\"\nforeground = \"#0000"
	out, ok := omarchy_appearance(previous, half_written)
	testing.expect(t, !ok, "half-written file should not parse")
	testing.expect(t, appearance_equal(out, previous), "previous palette must be kept")

	invalid := "mode = \"dark\"\nbackground = \"not-a-color\"\nforeground = \"#000000\"\n"
	out2, ok2 := omarchy_appearance(previous, invalid)
	testing.expect(t, !ok2)
	testing.expect(t, appearance_equal(out2, previous))

	_, _, ok3 := omarchy_parse_colors_toml("mode = \"dark\"\nforeground = \"#000000\"\n")
	testing.expect(t, !ok3, "missing background should not parse")
}

@(test)
test_desktop_palette_contrast_fix :: proc(t: ^testing.T) {
	// Foreground almost identical to the background: the pair is far
	// below 4.5:1 and the text colour must be adjusted.
	palette, _, ok := omarchy_parse_colors_toml(
		"mode = \"dark\"\nbackground = \"#202020\"\nforeground = \"#252525\"\n")
	testing.expect(t, ok)
	testing.expect(t, palette.text == Color{0, 0, 0, 255} || palette.text == Color{255, 255, 255, 255},
		"low-contrast text should be replaced by black or white")
	testing.expect(t, color_contrast_ratio(palette.text, palette.window) >= 4.5)
	testing.expect(t, color_contrast_ratio(palette.text, palette.pane) >= 4.5)
	testing.expect(t, color_contrast_ratio(palette.text, palette.hover) >= 4.5)

	// A pair that already meets the floor is left alone.
	good := Desktop_Palette{window = {0, 0, 0, 255}, pane = {10, 10, 10, 255}, hover = {20, 20, 20, 255}, text = {255, 255, 255, 255}}
	testing.expect_value(t, desktop_palette_fix_contrast(good).text, Color{255, 255, 255, 255})
	testing.expect(t, color_contrast_ratio(Color{0, 0, 0, 255}, Color{255, 255, 255, 255}) > 20.9)
}
