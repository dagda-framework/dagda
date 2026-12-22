#+test
#+build !js
package dagda

import "core:math"
import "core:testing"

@(test)
test_transition_duration_curves :: proc(t: ^testing.T) {
	// Zero/negative duration snaps immediately.
	p0, d0 := transition_eval_duration(transition_linear(0), 0)
	testing.expect(t, d0 && p0 == 1)

	// Linear midpoint.
	pl, dl := transition_eval_duration(transition_linear(200), 100)
	testing.expect(t, !dl && math.abs(pl - 0.5) < 0.001)

	// Ease_In starts slower than linear; Ease_Out starts faster than linear.
	pi, di := transition_eval_duration(transition_ease_in(200), 100)
	po, do_ := transition_eval_duration(transition_ease_out(200), 100)
	testing.expect(t, !di && pi < 0.5 && math.abs(pi - 0.125) < 0.001)
	testing.expect(t, !do_ && po > 0.5 && math.abs(po - 0.875) < 0.001)

	// Ease_In_Out is symmetric around 0.5.
	pio, dio := transition_eval_duration(transition_ease_in_out(200), 100)
	testing.expect(t, !dio && math.abs(pio - 0.5) < 0.001)

	// Completion at duration_ms.
	pf, df := transition_eval_duration(transition_ease_out(200), 200)
	testing.expect(t, df && pf == 1)

	// Explicit reduced_motion=true snaps immediately at elapsed_ms=0.
	prm, drm := transition_eval_duration(transition_ease_out(200), 0, reduced_motion = true)
	testing.expect(t, drm && prm == 1)
}

@(test)
test_transition_spring_convergence_and_determinism :: proc(t: ^testing.T) {
	curve := transition_spring(stiffness = 200, damping = 22, mass = 1)

	// Mid-flight step moves toward target without settling immediately.
	v1, vel1, s1 := transition_step_spring(0, 0, 100, curve, 0.1)
	testing.expect(t, !s1 && v1 > 10 && v1 < 120 && vel1 != 0)

	// Deterministic: stepping again from identical initial state yields exact same values.
	v2, vel2, s2 := transition_step_spring(0, 0, 100, curve, 0.1)
	testing.expect_value(t, v1, v2)
	testing.expect_value(t, vel1, vel2)
	testing.expect_value(t, s1, s2)

	// Converges cleanly to exact target.
	vf, velf, sf := transition_step_spring(0, 0, 100, curve, 3.0)
	testing.expect(t, sf && vf == 100 && velf == 0)

	// Explicit reduced_motion=true snaps immediately.
	vrm, velrm, srm := transition_step_spring(0, 50, 100, curve, 0.016, reduced_motion = true)
	testing.expect(t, srm && vrm == 100 && velrm == 0)
}

@(test)
test_transition_lerp_rect_and_oklab_color :: proc(t: ^testing.T) {
	r := transition_lerp_rect({0, 10, 100, 40}, {20, 30, 200, 80}, 0.5)
	testing.expect_value(t, r, Rect{10, 20, 150, 60})

	// Exact endpoints and round-trip fidelity across primary and neutral colours.
	for col in ([?]Color{{0, 0, 0, 255}, {255, 255, 255, 255}, {255, 0, 0, 255}, {0, 255, 0, 255}, {0, 0, 255, 255}, {40, 140, 220, 255}}) {
		rt := oklab_premul_to_color(color_to_oklab_premul(col))
		testing.expectf(t, abs(int(rt.r) - int(col.r)) <= 1 && abs(int(rt.g) - int(col.g)) <= 1 && abs(int(rt.b) - int(col.b)) <= 1 && rt.a == col.a,
			"round-trip %v -> %v", col, rt)
	}
	red := Color{255, 0, 0, 255}
	green := Color{0, 255, 0, 255}
	testing.expect_value(t, transition_lerp_color(red, green, 0), red)
	testing.expect_value(t, transition_lerp_color(red, green, 1), green)

	// Saturated red -> green midpoint in OKLab matches CSS Color 4
	// color-mix(in oklab, #ff0000, #00ff00) = #d0a800 (208, 168, 0),
	// far brighter than sRGB {128, 128, 0}.
	mid_rg := transition_lerp_color(red, green, 0.5)
	testing.expectf(t, abs(int(mid_rg.r) - 208) <= 2 && abs(int(mid_rg.g) - 168) <= 2 && mid_rg.b == 0 && mid_rg.a == 255,
		"OKLab red->green midpoint: got %v, want ~(208, 168, 0, 255)", mid_rg)

	// Premultiplied alpha: opaque red -> transparent black keeps pure red hue
	// at alpha ~128 instead of muddying toward dark brown {128, 0, 0, 128}.
	mid_fade := transition_lerp_color(red, Color{0, 0, 0, 0}, 0.5)
	testing.expectf(t, mid_fade.r >= 254 && mid_fade.g == 0 && mid_fade.b == 0 && (mid_fade.a == 127 || mid_fade.a == 128),
		"premultiplied red->transparent should preserve red hue, got %v", mid_fade)

	// Different alphas: higher-alpha endpoint dominates the hue proportionally.
	c := transition_lerp_color({0, 100, 200, 50}, {100, 200, 100, 250}, 0.5)
	testing.expect_value(t, c.a, u8(150))
	testing.expectf(t, c.g > 170 && c.r > 70, "premultiplied alpha-weighted OKLab midpoint: %v", c)
}

@(test)
test_transition_presence_rect_and_reduced_motion :: proc(t: ^testing.T) {
	base := Rect{100, 50, 200, 100}
	p := transition_enter(opacity = 0, scale = 0.9, offset = {0, 12})
	testing.expect(t, p.enabled)
	testing.expect_value(t, p.opacity, f32(0))

	// Full motion scales around center and applies offset:
	// width 200*0.9=180 (x shifts +10), height 100*0.9=90 (y shifts +5 + 12 = +17).
	got := transition_presence_rect(base, p, reduced_motion = false)
	testing.expectf(t, math.abs(got.x - 110) < 1e-4 && math.abs(got.y - 67) < 1e-4 &&
		math.abs(got.width - 180) < 1e-4 && math.abs(got.height - 90) < 1e-4,
		"presence rect: got %v", got)

	// Reduced motion suppresses scale and offset completely.
	rm := transition_presence_rect(base, p, reduced_motion = true)
	testing.expect_value(t, rm, base)

	// Fallback curve resolution.
	base_curve := transition_ease_out(200)
	testing.expect_value(t, transition_presence_curve(p, base_curve), base_curve)
	override := transition_ease_in(120)
	p_ovr := transition_exit(opacity = 0, curve = override)
	testing.expect_value(t, transition_presence_curve(p_ovr, base_curve), override)
}
