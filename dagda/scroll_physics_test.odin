#+test
package dagda

import "core:math"
import "core:testing"

@(test)
test_scroll_classify_wheel_vs_trackpad :: proc(t: ^testing.T) {
	// Whole-integer mouse wheel notch.
	testing.expect_value(t, scroll_classify_wheel(0, -1, 0, -1), Scroll_Input_Kind.Wheel_Notch)
	testing.expect_value(t, scroll_classify_wheel(0, 3, 0, 3), Scroll_Input_Kind.Wheel_Notch)
	// Fractional trackpad deltas.
	testing.expect_value(t, scroll_classify_wheel(0, -0.25, 0, 0), Scroll_Input_Kind.Trackpad_Precise)
	testing.expect_value(t, scroll_classify_wheel(0.15, -0.42, 0, 0), Scroll_Input_Kind.Trackpad_Precise)
	// Coalesced fractional trackpad deltas that sum to a whole number (with
	// integer_x/y == 0) must remain Trackpad_Precise, not Wheel_Notch.
	testing.expect_value(t, scroll_classify_wheel(0, -1.0, 0, 0), Scroll_Input_Kind.Trackpad_Precise)
	testing.expect_value(t, scroll_classify_wheel(2.0, 0, 0, 0), Scroll_Input_Kind.Trackpad_Precise)
}

@(test)
test_scroll_precise_preserves_wheel_target_and_no_single_event_fling :: proc(t: ^testing.T) {
	cfg := Scroll_Physics_Config{overscroll_enabled = false, os_supplies_momentum = false}

	// Bug 3: a wheel notch (-1 -> +48) immediately followed by a precise delta
	// (-0.5 -> +24) must preserve the notch's target and land at 72, not 24.
	a: Scroll_Axis_Physics
	off := scroll_axis_apply_delta(&a, 0, 1000, 400, 48, .Wheel_Notch, 16, cfg)
	testing.expect_value(t, off, 0.0)
	testing.expect(t, a.wheel_anim_active)
	off = scroll_axis_apply_delta(&a, off, 1000, 400, 24, .Trackpad_Precise, 16, cfg)
	testing.expect_value(t, off, 72.0)
	testing.expect(t, !a.wheel_anim_active)

	// Bug 4: a single isolated small precise event (e.g. hi-res wheel detent
	// y = -0.1 -> +4.8 px) must NOT arm momentum or coast past 4.8 px.
	a_single: Scroll_Axis_Physics
	off_s := scroll_axis_apply_delta(&a_single, 0, 1000, 400, 4.8, .Trackpad_Precise, 16, cfg)
	testing.expect_value(t, off_s, 4.8)
	for _ in 0 ..< 40 {
		off_s, _, _ = scroll_axis_step(&a_single, off_s, 1000, 400, 16, cfg)
	}
	testing.expect_value(t, off_s, 4.8)
	testing.expect(t, !a_single.momentum_active)
	testing.expect(t, !scroll_axis_has_active(a_single))

	// Same-ms batched events (dt == 0) must not reset tracked velocity.
	a_same: Scroll_Axis_Physics
	o := scroll_axis_apply_delta(&a_same, 0, 5000, 400, 16, .Trackpad_Precise, 0, cfg)
	o = scroll_axis_apply_delta(&a_same, o, 5000, 400, 16, .Trackpad_Precise, 16, cfg)
	vel_before := a_same.tracked_vel
	testing.expect(t, vel_before > 900)
	o = scroll_axis_apply_delta(&a_same, o, 5000, 400, 8, .Trackpad_Precise, 0, cfg)
	testing.expect_value(t, a_same.tracked_vel, vel_before)
	o = scroll_axis_apply_delta(&a_same, o, 5000, 400, 8, .Trackpad_Precise, 16, cfg)
	testing.expect(t, a_same.tracked_vel > 900)
}

@(test)
test_scroll_wheel_notch_eased_step :: proc(t: ^testing.T) {
	a: Scroll_Axis_Physics
	cfg := Scroll_Physics_Config{overscroll_enabled = false, os_supplies_momentum = false}

	// One downward wheel notch of 48 px starts an eased animation instead of jumping.
	off := scroll_axis_apply_delta(&a, 0, 1000, 400, 48, .Wheel_Notch, 16, cfg)
	testing.expect_value(t, off, 0.0)
	testing.expect(t, a.wheel_anim_active)
	testing.expect_value(t, a.wheel_target, 48.0)

	// Halfway through (~55 ms), ease-out is well past halfway (cubic ease-out at 0.5 is 0.875).
	mid, changed_mid, _ := scroll_axis_step(&a, off, 1000, 400, 55, cfg)
	testing.expect(t, changed_mid)
	testing.expect(t, mid > 30 && mid < 47, "mid-flight wheel step should ease smoothly")
	testing.expect(t, a.wheel_anim_active)

	// After full duration, it lands cleanly at 48.
	end, _, _ := scroll_axis_step(&a, mid, 1000, 400, 80, cfg)
	testing.expect_value(t, end, 48.0)
	testing.expect(t, !a.wheel_anim_active)

	// Rapid consecutive notches accumulate cleanly.
	off2 := scroll_axis_apply_delta(&a, end, 1000, 400, 48, .Wheel_Notch, 16, cfg)
	off2 = scroll_axis_apply_delta(&a, off2, 1000, 400, 48, .Wheel_Notch, 16, cfg)
	testing.expect_value(t, a.wheel_target, 144.0)
	end2, _, _ := scroll_axis_step(&a, off2, 1000, 400, 60, cfg)
	end2, _, _ = scroll_axis_step(&a, end2, 1000, 400, 60, cfg)
	testing.expect_value(t, end2, 144.0)
}

@(test)
test_scroll_trackpad_momentum_velocity_decay :: proc(t: ^testing.T) {
	a: Scroll_Axis_Physics
	cfg := Scroll_Physics_Config{overscroll_enabled = false, os_supplies_momentum = false}

	// Simulate a trackpad flick: 5 samples of 24 px every 16 ms (~1500 px/s).
	off: f64 = 100
	for _ in 0 ..< 5 {
		off = scroll_axis_apply_delta(&a, off, 5000, 400, 24, .Trackpad_Precise, 16, cfg)
	}
	testing.expect_value(t, off, 220.0)
	testing.expect(t, a.tracking_active)
	testing.expect(t, a.tracked_vel > 800, "tracked velocity should reflect flick speed")

	// Advance past arm gap (45 ms) so momentum coasting engages.
	off, _, _ = scroll_axis_step(&a, off, 5000, 400, 50, cfg)
	testing.expect(t, a.momentum_active, "momentum should engage after finger release")
	v_start := a.momentum_vel
	testing.expect(t, v_start > 800)

	// Velocity decays monotonically and offset advances smoothly.
	prev_v := v_start
	prev_off := off
	steps := 0
	for a.momentum_active && steps < 250 {
		next_off, moved, _ := scroll_axis_step(&a, off, 5000, 400, 16, cfg)
		testing.expect(t, next_off >= prev_off)
		if a.momentum_active {
			testing.expect(t, a.momentum_vel < prev_v, "momentum velocity must decay monotonically")
			testing.expect(t, moved)
		}
		prev_v = a.momentum_vel
		prev_off = next_off
		off = next_off
		steps += 1
	}
	testing.expect(t, !a.momentum_active, "momentum should settle to rest")
	testing.expect(t, off > 450, "momentum coast should glide noticeably past release offset")

	// When OS supplies momentum (macOS), synthetic coasting must NOT engage.
	a_mac: Scroll_Axis_Physics
	cfg_mac := Scroll_Physics_Config{overscroll_enabled = true, os_supplies_momentum = true}
	off_mac: f64 = 100
	for _ in 0 ..< 5 {
		off_mac = scroll_axis_apply_delta(&a_mac, off_mac, 5000, 400, 24, .Trackpad_Precise, 16, cfg_mac)
	}
	off_mac, _, _ = scroll_axis_step(&a_mac, off_mac, 5000, 400, 64, cfg_mac)
	testing.expect(t, !a_mac.momentum_active, "macOS OS-supplied momentum should not double-coast")
	testing.expect_value(t, off_mac, 220.0)
}

@(test)
test_scroll_overscroll_rubber_band_and_spring_back :: proc(t: ^testing.T) {
	// Rubber-band curve is monotonic, strictly bounded, and invertible.
	r1 := scroll_rubber_band(40, 400)
	r2 := scroll_rubber_band(200, 400)
	r3 := scroll_rubber_band(5000, 400)
	testing.expect(t, r1 > 0 && r1 < 40)
	testing.expect(t, r2 > r1 && r2 < 200)
	testing.expect(t, r3 <= 140.0 + 1e-6, "rubber-band must cap at 0.35 * viewport")
	inv := scroll_rubber_band_inverse(r2, 400)
	testing.expect(t, math.abs(inv - 200) < 0.5, "rubber-band inverse should match excess")

	// Pull past top edge (offset = 0) with overscroll enabled (macOS).
	a: Scroll_Axis_Physics
	cfg := Scroll_Physics_Config{overscroll_enabled = true, os_supplies_momentum = true}
	off := scroll_axis_apply_delta(&a, 0, 1000, 400, -120, .Trackpad_Precise, 16, cfg)
	testing.expect_value(t, off, 0.0)
	testing.expect(t, a.overscroll < -20 && a.overscroll > -120, "overscroll should resist past top edge")

	// Pause -> spring engages and returns smoothly to 0 without overshooting past +1px.
	_, _, _ = scroll_axis_step(&a, 0, 1000, 400, 50, cfg)
	testing.expect(t, a.spring_active, "spring-back should engage after release")
	steps := 0
	for (a.spring_active || a.overscroll != 0) && steps < 120 {
		_, _, _ = scroll_axis_step(&a, 0, 1000, 400, 16, cfg)
		testing.expect(t, a.overscroll <= 0.5, "critically damped spring should not bounce past rest")
		steps += 1
	}
	testing.expect_value(t, a.overscroll, 0.0)
	testing.expect(t, !a.spring_active)

	// With overscroll disabled (Linux/Windows default), pulling past edge clamps to 0.
	a_off: Scroll_Axis_Physics
	cfg_off := Scroll_Physics_Config{overscroll_enabled = false, os_supplies_momentum = false}
	_ = scroll_axis_apply_delta(&a_off, 0, 1000, 400, -120, .Trackpad_Precise, 16, cfg_off)
	testing.expect_value(t, a_off.overscroll, 0.0)
}

@(test)
test_scroll_reduced_motion_and_overlay_bars :: proc(t: ^testing.T) {
	// Reduced motion snaps wheel steps immediately and disables overscroll & momentum.
	a: Scroll_Axis_Physics
	cfg := Scroll_Physics_Config{overscroll_enabled = true, os_supplies_momentum = false, reduced_motion = true}
	off := scroll_axis_apply_delta(&a, 0, 1000, 400, 48, .Wheel_Notch, 16, cfg)
	testing.expect_value(t, off, 48.0)
	testing.expect(t, !scroll_axis_has_active(a))

	off_edge := scroll_axis_apply_delta(&a, 0, 1000, 400, -100, .Trackpad_Precise, 16, cfg)
	testing.expect_value(t, off_edge, 0.0)
	testing.expect_value(t, a.overscroll, 0.0)

	// Overlay scroll bar wake -> hold -> fade-out cycle.
	ov: Scroll_Overlay_State
	testing.expect_value(t, ov.alpha, f32(0))
	scroll_overlay_wake(&ov, false)
	_ = scroll_overlay_step(&ov, 100, false)
	testing.expect_value(t, ov.alpha, f32(1))
	// Hold for 850 ms: still visible.
	for _ in 0 ..< 17 {
		_ = scroll_overlay_step(&ov, 50, false)
	}
	testing.expect_value(t, ov.alpha, f32(1))
	// Advance past hold + fade-out (500 ms total): fades to 0.
	for _ in 0 ..< 10 {
		_ = scroll_overlay_step(&ov, 50, false)
	}
	testing.expect_value(t, ov.alpha, f32(0))
	testing.expect(t, !scroll_overlay_has_active(ov))

	// Hovering keeps bar visible and expands it; leaving lets it fade.
	_ = scroll_overlay_set_hover(&ov, true, false, false)
	for _ in 0 ..< 4 {
		_ = scroll_overlay_step(&ov, 50, false)
	}
	testing.expect_value(t, ov.alpha, f32(1))
	testing.expect_value(t, ov.hover_expand, f32(1))
}
