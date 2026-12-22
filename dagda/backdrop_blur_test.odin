#+test
package dagda

import "core:math"
import "core:testing"

@(test)
test_backdrop_blur_clamping_and_validation :: proc(t: ^testing.T) {
	// Zero, negative, NaN, and Inf radii are invalid and clamp to 0.
	testing.expect(t, !backdrop_blur_valid({}))
	testing.expect_value(t, backdrop_blur_clamped_radius({radius = 0}), f32(0))
	testing.expect_value(t, backdrop_blur_clamped_radius({radius = -12}), f32(0))
	testing.expect_value(t, backdrop_blur_clamped_radius({radius = math.nan_f32()}), f32(0))
	testing.expect_value(t, backdrop_blur_clamped_radius({radius = math.inf_f32(1)}), f32(0))
	testing.expect_value(t, backdrop_blur_clamped_radius({radius = math.inf_f32(-1)}), f32(0))
	testing.expect(t, !backdrop_blur_valid({radius = -1, tint = {255, 255, 255, 180}}))
	testing.expect(t, !backdrop_blur_valid({radius = math.nan_f32(), tint = {255, 255, 255, 180}}))

	// Positive radii clamp to BACKDROP_BLUR_MAX_RADIUS.
	testing.expect(t, backdrop_blur_valid({radius = 12}))
	testing.expect_value(t, backdrop_blur_clamped_radius({radius = 12}), f32(12))
	testing.expect_value(t, backdrop_blur_clamped_radius({radius = 200}), BACKDROP_BLUR_MAX_RADIUS)
	testing.expect(t, backdrop_blur_valid({radius = 200}))
}

@(test)
test_backdrop_blur_params_and_halo :: proc(t: ^testing.T) {
	// Non-positive or non-finite inputs yield zero levels and halo.
	l0, o0, r0 := backdrop_blur_params(0)
	testing.expect_value(t, l0, 0)
	testing.expect_value(t, o0, f32(0))
	testing.expect_value(t, r0, i32(0))

	l_nan, _, r_nan := backdrop_blur_params(math.nan_f32())
	testing.expect_value(t, l_nan, 0)
	testing.expect_value(t, r_nan, i32(0))

	testing.expect_value(t, backdrop_blur_halo_px({radius = 0}, 1), i32(0))
	testing.expect_value(t, backdrop_blur_halo_px({radius = 12}, 0), i32(0))
	testing.expect_value(t, backdrop_blur_halo_px({radius = 12}, -2), i32(0))
	testing.expect_value(t, backdrop_blur_halo_px({radius = 12}, math.nan_f32()), i32(0))

	// Halo grows monotonically with radius and scale and never exceeds max levels.
	prev_halo := i32(0)
	for r in ([?]f32{2, 6, 12, 24, 48, 64}) {
		levels, offset, reach := backdrop_blur_params(r)
		testing.expect(t, levels >= 1 && levels <= BACKDROP_BLUR_MAX_LEVELS)
		testing.expect(t, offset > 0 && offset <= 1.25)
		testing.expect(t, reach >= i32(math.ceil(r)) || reach >= 4)
		testing.expect(t, reach >= prev_halo)
		prev_halo = reach
	}
	h1 := backdrop_blur_halo_px({radius = 12}, 1.0)
	h2 := backdrop_blur_halo_px({radius = 12}, 2.0)
	testing.expect(t, h1 > 0 && h2 > h1)
}

@(test)
test_backdrop_blur_fallback_color :: proc(t: ^testing.T) {
	// Explicit fallback wins verbatim (including alpha 0).
	bb_explicit := Backdrop_Blur{
		radius   = 16,
		tint     = {255, 255, 255, 120},
		fallback = Color{240, 244, 250, 248},
	}
	testing.expect_value(t, backdrop_blur_fallback_color(bb_explicit), Color{240, 244, 250, 248})

	bb_zero_fb := Backdrop_Blur{
		radius   = 16,
		tint     = {255, 255, 255, 160},
		fallback = Color{0, 0, 0, 0},
	}
	testing.expect_value(t, backdrop_blur_fallback_color(bb_zero_fb), Color{0, 0, 0, 0})

	// Translucent tint without fallback elevates alpha to BACKDROP_BLUR_FALLBACK_MIN_ALPHA.
	bb_translucent := Backdrop_Blur{
		radius = 16,
		tint   = {30, 36, 48, 150},
	}
	testing.expect_value(t, backdrop_blur_fallback_color(bb_translucent), Color{30, 36, 48, BACKDROP_BLUR_FALLBACK_MIN_ALPHA})

	// Already-high tint alpha is preserved, not lowered.
	bb_opaque := Backdrop_Blur{
		radius = 16,
		tint   = {30, 36, 48, 250},
	}
	testing.expect_value(t, backdrop_blur_fallback_color(bb_opaque), Color{30, 36, 48, 250})

	// Zero-alpha tint without fallback stays transparent (does not invent opaque black).
	bb_empty := Backdrop_Blur{radius = 16}
	testing.expect_value(t, backdrop_blur_fallback_color(bb_empty), Color{0, 0, 0, 0})
}

@(test)
test_surface_backdrop_blur_helper :: proc(t: ^testing.T) {
	s_none := Surface{color = {10, 20, 30, 255}}
	_, ok_none := surface_backdrop_blur(s_none)
	testing.expect(t, !ok_none)

	want := Backdrop_Blur{radius = 14, tint = {245, 248, 255, 170}}
	s_blur := Surface{backdrop_blur = want}
	got, ok := surface_backdrop_blur(s_blur)
	testing.expect(t, ok)
	testing.expect_value(t, got, want)
}
