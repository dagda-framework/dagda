#+test
#+build !js
package dagda

import "core:math"
import "core:testing"

@(test)
test_appearance_normalize_and_equal :: proc(t: ^testing.T) {
	d := appearance_default()
	testing.expect_value(t, d.color_scheme, Color_Scheme.Dark)
	testing.expect_value(t, d.text_scale, f32(1.0))
	testing.expect_value(t, d.contrast, Contrast_Mode.Normal)
	testing.expect(t, !d.reduced_motion)
	testing.expect(t, !d.has_accent)

	n0 := appearance_normalize({color_scheme = .Light, text_scale = 0})
	testing.expect_value(t, n0.text_scale, f32(1.0))
	testing.expect_value(t, n0.accent, APPEARANCE_DEFAULT_ACCENT)

	n_nan := appearance_normalize({text_scale = math.nan_f32()})
	testing.expect_value(t, n_nan.text_scale, f32(1.0))

	n_lo := appearance_normalize({text_scale = 0.1})
	testing.expect_value(t, n_lo.text_scale, APPEARANCE_MIN_TEXT_SCALE)

	n_hi := appearance_normalize({text_scale = 9.0, has_accent = true, accent = {220, 80, 40, 255}, reduced_motion = true})
	testing.expect_value(t, n_hi.text_scale, APPEARANCE_MAX_TEXT_SCALE)
	testing.expect_value(t, n_hi.accent, Color{220, 80, 40, 255})
	testing.expect(t, n_hi.reduced_motion)
	testing.expect(t, !appearance_equal(n_lo, n_hi))
	testing.expect(t, appearance_equal(n_hi, n_hi))
}

@(test)
test_appearance_ui_font_fields :: proc(t: ^testing.T) {
	a := appearance_normalize({ui_font_family = "Adwaita Sans", ui_font_size = 11})
	b := a
	testing.expect(t, appearance_equal(a, b))
	b.ui_font_family = "JetBrainsMono Nerd Font"
	testing.expect(t, !appearance_equal(a, b), "a new family is a change")
	b = a
	b.ui_font_size = 12
	testing.expect(t, !appearance_equal(a, b), "a new size is a change")

	testing.expect_value(t, appearance_ui_font_px(a), f32(11) * 96 / 72)
	testing.expect_value(t, appearance_ui_font_px(appearance_default()), f32(0))
	testing.expect_value(t, appearance_normalize({ui_font_size = -1}).ui_font_size, f32(0))
	testing.expect_value(t, appearance_normalize({ui_font_size = math.nan_f32()}).ui_font_size, f32(0))
}
