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
test_transition_lerp_rect_and_color :: proc(t: ^testing.T) {
	r := transition_lerp_rect({0, 10, 100, 40}, {20, 30, 200, 80}, 0.5)
	testing.expect_value(t, r, Rect{10, 20, 150, 60})

	c := transition_lerp_color({0, 100, 200, 50}, {100, 200, 100, 250}, 0.5)
	testing.expect_value(t, c, Color{50, 150, 150, 150})
}
