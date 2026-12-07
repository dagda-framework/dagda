#+test
package sdlhost

import "core:math"
import "core:testing"
import sdl "vendor:sdl3"

@(private = "file")
dash_graphic :: proc(dash, gap: f32) -> Graphic {
	return {stroke = {255, 255, 255, 255}, stroke_width = 2, dash_length = dash, dash_gap = gap}
}

@(test)
test_dash_pattern_solid_fallbacks :: proc(t: ^testing.T) {
	// Unset, zero, negative, NaN and Inf patterns all stay solid.
	for g in ([?]Graphic{
		dash_graphic(0, 8), dash_graphic(8, 0), dash_graphic(-4, 8), dash_graphic(8, -1),
		dash_graphic(math.nan_f32(), 8), dash_graphic(8, math.inf_f32(1)),
		dash_graphic(8, math.nan_f32()), {stroke = {255, 255, 255, 255}, stroke_width = 2},
	}) {
		_, ok := dash_pattern(g, 1, 1)
		testing.expect(t, !ok)
	}
	// No stroke or no width cannot dash either.
	_, ok1 := dash_pattern(Graphic{dash_length = 8, dash_gap = 4}, 1, 1)
	testing.expect(t, !ok1)
	_, ok2 := dash_pattern(Graphic{stroke = {1, 2, 3, 255}, dash_length = 8, dash_gap = 4}, 1, 1)
	testing.expect(t, !ok2)
	_, ok3 := dash_pattern(dash_graphic(8, 4), 0, 0)
	testing.expect(t, !ok3)
}

@(test)
test_dash_pattern_scaling_and_minimum :: proc(t: ^testing.T) {
	p, ok := dash_pattern(dash_graphic(10, 5), 1, 1)
	testing.expect(t, ok)
	testing.expect_value(t, p, Dash_Pattern{dash = 10, gap = 5, period = 15})
	// Density / zoom scale both phases (2x density draws 2x-long dashes).
	p2, ok2 := dash_pattern(dash_graphic(10, 5), 2, 2)
	testing.expect(t, ok2)
	testing.expect_value(t, p2, Dash_Pattern{dash = 20, gap = 10, period = 30})
	// Tiny phases clamp to one device pixel, preserving bounded work.
	p3, ok3 := dash_pattern(dash_graphic(0.05, 0.02), 1, 1)
	testing.expect(t, ok3)
	testing.expect_value(t, p3, Dash_Pattern{dash = 1, gap = 1, period = 2})
	// ...including under zoom-out (small scale).
	p4, ok4 := dash_pattern(dash_graphic(8, 8), 0.25, 0.25)
	testing.expect(t, ok4)
	testing.expect_value(t, p4, Dash_Pattern{dash = 2, gap = 2, period = 4})
}

@(test)
test_dash_intervals_bounded :: proc(t: ^testing.T) {
	p, _ := dash_pattern(dash_graphic(0.05, 0.05), 1, 1)
	// A huge contour with a clamped 2px period is rescaled to the cap.
	b := dash_bounded(p, 1_000_000)
	testing.expect(t, dash_interval_count(b, 1_000_000) <= DASH_MAX_INTERVALS)
	testing.expect(t, b.dash >= 1 && b.gap >= 1)
	// Ordinary contours keep their pattern untouched.
	p2, _ := dash_pattern(dash_graphic(12, 8), 1, 1)
	testing.expect_value(t, dash_bounded(p2, 400), p2)
	testing.expect_value(t, dash_interval_count(p2, 400), 20)
	testing.expect_value(t, dash_interval_count(p2, 0), 0)
}

@(test)
test_dash_rounded_rect_contour_counts_match :: proc(t: ^testing.T) {
	// Radius 2 with stroke 4 on a wide rectangle: rounded outer contour,
	// square inner contour, same fixed sample count so the band dashes
	// instead of falling back to solid on mismatched counts.
	outer_buf, inner_buf: [192]sdl.FPoint
	b := sdl.FRect{0, 0, 150, 84}
	outer := rounded_rect_points(b, 2, 2, &outer_buf)
	inner := rounded_rect_points({4, 4, 142, 76}, 0, 0, &inner_buf)
	testing.expect_value(t, len(inner), len(outer))
	testing.expect(t, len(outer) >= 36)
	// Ellipse contours likewise always share a count.
	eo_buf, ei_buf: [192]sdl.FPoint
	eo := ellipse_points(b, 75, 42, &eo_buf)
	ei := ellipse_points(b, 71, 38, &ei_buf)
	testing.expect_value(t, len(ei), len(eo))
}

@(test)
test_dash_huge_finite_values_still_paint :: proc(t: ^testing.T) {
	// Both phases huge but finite: scaling/summing must not overflow the
	// period to Inf (which made the interval count zero and the stroke
	// disappear). A huge dash on a short line is a single full interval.
	p, ok := dash_pattern(dash_graphic(2e38, 2e38), 1, 1)
	testing.expect(t, ok)
	testing.expect(t, !math.is_inf(p.period) && !math.is_nan(p.period))
	testing.expect_value(t, dash_interval_count(p, 100), 1)
	p2, ok2 := dash_pattern(dash_graphic(3e38, 4), 2, 2)
	testing.expect(t, ok2)
	testing.expect(t, !math.is_inf(p2.dash) && !math.is_inf(p2.period))
	testing.expect_value(t, dash_interval_count(p2, 100), 1)
	// Counts are bounded before int conversion even for absurd perimeters.
	p3, _ := dash_pattern(dash_graphic(0.05, 0.05), 1, 1)
	testing.expect_value(t, dash_interval_count(p3, 3e38), DASH_MAX_INTERVALS)
	b := dash_bounded(p3, 3e38)
	testing.expect(t, !math.is_inf(b.period))
	testing.expect(t, dash_interval_count(b, 3e38) <= DASH_MAX_INTERVALS)
}

@(test)
test_dash_nonfinite_geometry_falls_back :: proc(t: ^testing.T) {
	p, _ := dash_pattern(dash_graphic(10, 5), 1, 1)
	// Non-finite or empty perimeters draw no intervals (solid fallback).
	testing.expect_value(t, dash_interval_count(p, math.inf_f32(1)), 0)
	testing.expect_value(t, dash_interval_count(p, math.nan_f32()), 0)
	testing.expect_value(t, dash_interval_count(p, 0), 0)
	// A contour whose segment lengths overflow f32 is not viable.
	outer_buf, inner_buf: [192]sdl.FPoint
	outer := ellipse_points(sdl.FRect{0, 0, 2e38, 2e38}, 2e38, 2e38, &outer_buf)
	inner := ellipse_points(sdl.FRect{0, 0, 2e38, 2e38}, 2e38, 2e38, &inner_buf)
	_, _, ok := dash_band_perimeter(outer, inner)
	testing.expect(t, !ok)
	// Very thin but non-degenerate ellipses keep paired sample counts.
	to_buf, ti_buf: [192]sdl.FPoint
	to := ellipse_points(sdl.FRect{0, 0, 4, 3}, 2, 1.5, &to_buf)
	ti := ellipse_points(sdl.FRect{0, 0, 4, 3}, 1.2, 0.7, &ti_buf)
	testing.expect_value(t, len(ti), len(to))
	testing.expect_value(t, len(to), 64)
}
