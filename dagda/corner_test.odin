#+test
package dagda

import "core:math"
import "core:testing"

@(test)
test_corner_style_reach :: proc(t: ^testing.T) {
	// Circular reach equals radius clamped to half the side.
	testing.expect_value(t, corner_style_reach(12, 100, .Circular), f32(12))
	testing.expect_value(t, corner_style_reach(60, 100, .Circular), f32(50))
	testing.expect_value(t, corner_style_reach(0, 100, .Circular), f32(0))
	testing.expect_value(t, corner_style_reach(-5, 100, .Circular), f32(0))
	testing.expect_value(t, corner_style_reach(12, 0, .Circular), f32(0))

	// Continuous reach extends by CONTINUOUS_CORNER_SMOOTHING, clamped to side * 0.5.
	got := corner_style_reach(20, 200, .Continuous)
	want := f32(20) * CONTINUOUS_CORNER_SMOOTHING
	testing.expectf(t, math.abs(got - want) < 1e-4, "continuous reach: got %v, want %v", got, want)

	// Clamps cleanly to half the side for large radii (full superellipse pill/squircle).
	testing.expect_value(t, corner_style_reach(40, 100, .Continuous), f32(50))
	testing.expect_value(t, corner_style_reach(0, 100, .Continuous), f32(0))
	testing.expect_value(t, corner_style_reach(12, -10, .Continuous), f32(0))
}

@(test)
test_corner_style_predicates :: proc(t: ^testing.T) {
	// Default zero value is .Circular and does not mark a style as set.
	bs_zero: Button_Style
	testing.expect_value(t, bs_zero.corner_style, Corner_Style.Circular)
	testing.expect(t, !button_style_is_set(bs_zero))
	testing.expect(t, !button_style_face_is_set(bs_zero))

	// Setting only corner_style without a radius or other face field does NOT
	// mark a button styled (so unstyled toggles keep their native appearance).
	bs_only := Button_Style{corner_style = .Continuous}
	testing.expect(t, !button_style_is_set(bs_only))
	testing.expect(t, !button_style_face_is_set(bs_only))

	// With a radius, .Continuous participates in the styled button.
	bs_cont := Button_Style{corner_radius = 8, corner_style = .Continuous}
	testing.expect(t, button_style_is_set(bs_cont))
	testing.expect(t, button_style_face_is_set(bs_cont))

	// Field_Style zero value is .Circular; explicit .Continuous marks field_style_is_set
	// and survives field_style_sanitize.
	fs_zero := Field_Style{id = 1}
	testing.expect_value(t, fs_zero.corner_style, Corner_Style.Circular)
	testing.expect(t, !field_style_is_set(fs_zero))

	fs_cont := Field_Style{id = 1, corner_radius = 12, corner_style = .Continuous}
	testing.expect(t, field_style_is_set(fs_cont))
	sanitized := field_style_sanitize(fs_cont)
	testing.expect_value(t, sanitized.corner_style, Corner_Style.Continuous)
	testing.expect_value(t, sanitized.corner_radius.?, f32(12))
}
