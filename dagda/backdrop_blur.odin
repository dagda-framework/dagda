package dagda

import "core:math"

// Backdrop blur inside the window (#443).
//
// Backdrop_Blur blurs pixels already painted behind an element inside the
// same window, clips the blurred result to the element's shape (respecting
// corner_radius and corner_style), and composites tint on top.
//
// Lengths are in logical points (or canvas units on a canvas), scaled the
// same way as corner_radius.
//
// When live blur is unavailable or disabled (on the software renderer, during
// headless --snap captures, when high contrast is enabled, or when forced via
// DAGDA_BACKDROP_BLUR=0), the host paints a deterministic solid/tinted fallback
// surface using fallback if provided, or an elevated-opacity tint via
// backdrop_blur_fallback_color. On a live GPU path, radius <= 0 paints tint
// directly with no blur pass so animating radius up from 0 is continuous.

BACKDROP_BLUR_MAX_RADIUS        :: f32(64)
BACKDROP_BLUR_MAX_LEVELS        :: 4
BACKDROP_BLUR_FALLBACK_MIN_ALPHA :: u8(232)

Backdrop_Blur :: struct {
	radius:   f32,          // blur radius in logical/canvas points (> 0 to blur, clamped to BACKDROP_BLUR_MAX_RADIUS)
	tint:     Color,        // straight-alpha tint composited over the blurred backdrop
	fallback: Maybe(Color), // optional deterministic fallback colour when blur is unavailable or disabled
}

@(private = "file")
backdrop_blur_finite :: proc(v: f32) -> bool {
	return !math.is_nan(v) && !math.is_inf(v)
}

// backdrop_blur_clamped_radius returns the effective blur radius in logical
// points, clamped to [0, BACKDROP_BLUR_MAX_RADIUS]. Non-finite or <= 0 values
// return 0.
backdrop_blur_clamped_radius :: proc(b: Backdrop_Blur) -> f32 {
	if !backdrop_blur_finite(b.radius) || b.radius <= 0 {
		return 0
	}
	return min(b.radius, BACKDROP_BLUR_MAX_RADIUS)
}

// backdrop_blur_valid reports whether b requests a positive live blur radius.
backdrop_blur_valid :: proc(b: Backdrop_Blur) -> bool {
	return backdrop_blur_clamped_radius(b) > 0
}

// backdrop_blur_params returns the pyramid depth (1..4), per-pass diagonal
// tap offset in source texels, and conservative sampling reach in physical
// pixels for a 5-tap multi-pass downsample/upsample blur of radius_px physical
// pixels.
//
// reach_px is derived directly from levels and offset so that dirty-region
// invalidation and backdrop capture padding strictly contain every source pixel
// that can influence the blurred output.
backdrop_blur_params :: proc(radius_px: f32) -> (levels: int, offset: f32, reach_px: i32) {
	if !backdrop_blur_finite(radius_px) || radius_px <= 0 {
		return 0, 0, 0
	}
	r := min(radius_px, BACKDROP_BLUR_MAX_RADIUS * 4)
	if r <= 3.0 {
		levels = 1
		offset = clamp(r * 0.25, 0.25, 0.75)
	} else if r <= 8.0 {
		levels = 2
		offset = clamp(0.5 + (r - 3.0) / 10.0, 0.5, 1.0)
	} else if r <= 20.0 {
		levels = 3
		offset = clamp(0.5 + (r - 8.0) / 24.0, 0.5, 1.0)
	} else {
		levels = 4
		offset = clamp(0.5 + (r - 20.0) / 44.0, 0.5, 1.25)
	}
	// Each downsample+upsample pair across k=1..levels shifts by at most
	// 2 * (offset + 0.5) * (2^levels - 1) full-resolution pixels.
	span := f32((u32(1) << uint(levels)) - 1)
	reach_px = i32(math.ceil(f32(2.0) * (offset + 0.5) * span)) + 2
	return levels, offset, reach_px
}

// backdrop_blur_halo_px returns the conservative physical-pixel halo around an
// element's bounds whose pixels can affect its blurred backdrop at scale.
// Returns 0 when b does not blur or scale is non-positive / non-finite.
backdrop_blur_halo_px :: proc(b: Backdrop_Blur, scale: f32) -> i32 {
	r := backdrop_blur_clamped_radius(b)
	if r <= 0 || !backdrop_blur_finite(scale) || scale <= 0 {
		return 0
	}
	_, _, reach := backdrop_blur_params(r * scale)
	return reach
}

// backdrop_blur_fallback_color returns the deterministic colour painted when
// live backdrop blur is unavailable or disabled (software renderer, --snap,
// high contrast, or DAGDA_BACKDROP_BLUR=0).
//
// If fallback is explicitly set, that colour is returned verbatim (including
// alpha 0 to suppress painting). Otherwise, tint is returned with its alpha
// elevated to at least BACKDROP_BLUR_FALLBACK_MIN_ALPHA so translucent glass
// surfaces remain legible over busy backgrounds; a zero-alpha tint stays zero.
backdrop_blur_fallback_color :: proc(b: Backdrop_Blur) -> Color {
	if fb, ok := b.fallback.?; ok {
		return fb
	}
	if b.tint.a == 0 {
		return {}
	}
	col := b.tint
	if col.a < BACKDROP_BLUR_FALLBACK_MIN_ALPHA {
		col.a = BACKDROP_BLUR_FALLBACK_MIN_ALPHA
	}
	return col
}
