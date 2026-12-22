package dagda

import "core:math"

// Scroll physics, macOS rubber-band overscroll, and overlay scroll bar
// visibility state machine (#440).
//
// Kept pure and allocation-free in package dagda so unit tests can verify
// velocity decay, spring-back, and wheel step easing directly without SDL.

SCROLL_WHEEL_ANIM_MS         :: f32(110)   // eased duration for discrete mouse-wheel notches
SCROLL_MOMENTUM_ARM_MS       :: f32(45)    // quiet gap after precise trackpad input before coast engages
SCROLL_MOMENTUM_TAU_SEC      :: f64(0.325) // exponential decay time constant (~0.952 per 16 ms)
SCROLL_MOMENTUM_MIN_START    :: f64(180.0) // px/s minimum release speed to start coasting
SCROLL_MOMENTUM_STOP_VEL     :: f64(8.0)   // px/s cutoff where coasting settles to rest
SCROLL_MOMENTUM_MAX_VEL      :: f64(6000.0)

SCROLL_OVERSCROLL_COEFF      :: f64(0.55)  // rubber-band resistance constant
SCROLL_OVERSCROLL_MAX_RATIO  :: f64(0.35)  // cap relative to viewport dimension
SCROLL_OVERSCROLL_MAX_PX     :: f64(160.0) // absolute rubber-band cap in content points
SCROLL_SPRING_STIFFNESS      :: f64(280.0) // critically damped return spring stiffness (k)
SCROLL_SPRING_DAMPING        :: f64(33.46640106136302) // 2 * sqrt(280)
SCROLL_SPRING_SETTLE_POS     :: f64(0.25)
SCROLL_SPRING_SETTLE_VEL     :: f64(2.0)
SCROLL_SPRING_BOUNCE_TRANSFER :: f64(0.35) // fraction of momentum velocity transferred into bounce at edge

SCROLL_OVERLAY_FADE_IN_MS    :: f32(100)
SCROLL_OVERLAY_HOLD_MS       :: f32(900)
SCROLL_OVERLAY_FADE_OUT_MS   :: f32(300)
SCROLL_OVERLAY_HOVER_MS      :: f32(140)

Scroll_Input_Kind :: enum u8 {
	Wheel_Notch,      // discrete mouse-wheel click -> short eased step
	Trackpad_Precise, // fractional precision touchpad/trackpad delta -> immediate + momentum
}

Scroll_Physics_Config :: struct {
	overscroll_enabled:   bool, // true on macOS by default, false on Linux/Windows
	os_supplies_momentum: bool, // true on macOS (Cocoa NSEvent momentum), false on Linux/Windows
	reduced_motion:       bool, // turns off animated wheel steps, momentum, overscroll, and fades
}

// Scroll_Axis_Physics holds the 1D animation state for one scroll axis
// (horizontal or vertical) using f64 precision so large virtual lists stay exact.
Scroll_Axis_Physics :: struct {
	// Discrete mouse-wheel eased step animation.
	wheel_anim_active:  bool,
	wheel_start:        f64,
	wheel_target:       f64,
	wheel_elapsed_ms:   f32,
	wheel_duration_ms:  f32,

	// Trackpad velocity tracker & synthetic momentum coast.
	tracking_active:       bool,
	tracking_idle_ms:      f32,
	tracking_samples:      int,
	tracked_vel:           f64, // px/s
	last_sample_delta:     f64,
	pending_same_ms_delta: f64,
	momentum_active:       bool,
	momentum_vel:          f64, // px/s

	// Rubber-band overscroll displacement & spring-back velocity.
	// overscroll < 0 means pulled past leading edge (top/left);
	// overscroll > 0 means pulled past trailing edge (bottom/right).
	overscroll:         f64,
	overscroll_raw:     f64, // accumulated unresisted pull while gesture is active
	overscroll_vel:     f64, // px/s
	overscroll_idle_ms: f32,
	spring_active:      bool,
}

Scroll_Physics_State :: struct {
	x: Scroll_Axis_Physics,
	y: Scroll_Axis_Physics,
}

// Scroll_Overlay_State tracks the thin overlay scroll bar fade & hover-expand
// animation for one scroll container.
Scroll_Overlay_State :: struct {
	alpha:        f32, // 0 = hidden, 1 = fully visible
	hold_ms:      f32, // remaining visible hold time before fade-out
	fading_in:    bool,
	hover_expand: f32, // 0 = thin resting bar, 1 = expanded interactive bar
	hovered:      bool,
	dragging:     bool,
}

// scroll_classify_wheel decides whether a raw SDL wheel delta (before
// SCROLL_WHEEL_STEP scaling) came from a discrete mouse-wheel notch or a
// precise trackpad.
scroll_classify_wheel :: proc(dx, dy: f32, integer_x, integer_y: i32) -> Scroll_Input_Kind {
	is_whole :: proc(v: f32) -> bool {
		a := math.abs(v)
		if a < 1e-4 {
			return true
		}
		if a < 0.99 {
			return false
		}
		r := math.round(a)
		return math.abs(a - r) < 0.01
	}
	if !is_whole(dx) || !is_whole(dy) {
		return .Trackpad_Precise
	}
	// Whole-integer deltas require non-zero SDL integer ticks so coalesced
	// fractional trackpad events that happen to sum to a whole number (with
	// integer_x == 0 && integer_y == 0) stay Trackpad_Precise.
	if integer_x != 0 || integer_y != 0 {
		return .Wheel_Notch
	}
	return .Trackpad_Precise
}

// scroll_rubber_band maps an unresisted pull excess past an edge to a resisted
// displacement using the classic hyperbolic rubber-band curve:
//   d = (c * |excess| * dim) / (dim + c * |excess|), capped at min(0.35*dim, 160).
scroll_rubber_band :: proc(excess: f64, viewport_dim: f64) -> f64 {
	if excess == 0 || viewport_dim <= 0 {
		return 0
	}
	sign := excess < 0 ? f64(-1) : f64(1)
	ax := math.abs(excess)
	d := (SCROLL_OVERSCROLL_COEFF * ax * viewport_dim) / (viewport_dim + SCROLL_OVERSCROLL_COEFF * ax)
	cap_px := min(viewport_dim * SCROLL_OVERSCROLL_MAX_RATIO, SCROLL_OVERSCROLL_MAX_PX)
	if d > cap_px {
		d = cap_px
	}
	return sign * d
}

// scroll_rubber_band_inverse recovers the unresisted excess corresponding to a
// current rubber-band displacement d so re-grabbing mid-spring stays continuous.
scroll_rubber_band_inverse :: proc(d: f64, viewport_dim: f64) -> f64 {
	if d == 0 || viewport_dim <= 0 {
		return 0
	}
	sign := d < 0 ? f64(-1) : f64(1)
	ad := math.abs(d)
	cap_px := min(viewport_dim * SCROLL_OVERSCROLL_MAX_RATIO, SCROLL_OVERSCROLL_MAX_PX)
	if ad >= cap_px {
		ad = cap_px * 0.999
	}
	denom := viewport_dim - ad
	if denom <= 1e-6 {
		return sign * viewport_dim
	}
	return sign * (ad * viewport_dim) / (SCROLL_OVERSCROLL_COEFF * denom)
}

scroll_axis_cancel :: proc(a: ^Scroll_Axis_Physics) {
	a^ = {}
}

scroll_physics_cancel :: proc(p: ^Scroll_Physics_State) {
	p^ = {}
}

scroll_axis_has_active :: proc(a: Scroll_Axis_Physics) -> bool {
	return a.wheel_anim_active || a.tracking_active || a.momentum_active || a.spring_active || math.abs(a.overscroll) > 1e-4
}

scroll_physics_has_active :: proc(p: Scroll_Physics_State) -> bool {
	return scroll_axis_has_active(p.x) || scroll_axis_has_active(p.y)
}

// scroll_axis_apply_delta feeds a scroll delta (in content points, positive =
// scrolling down/right) into one axis. Returns the new clamped logical offset.
scroll_axis_apply_delta :: proc(
	a: ^Scroll_Axis_Physics,
	cur_offset: f64,
	max_offset: f64,
	viewport_dim: f64,
	delta: f64,
	kind: Scroll_Input_Kind,
	dt_since_prev_ms: f32,
	cfg: Scroll_Physics_Config,
) -> f64 {
	if delta == 0 || math.is_nan(delta) || math.is_inf(delta) {
		return clamp(cur_offset, 0, max(max_offset, 0))
	}
	mx := max(max_offset, 0)

	// Reduced motion disables all scroll animations and overscroll.
	if cfg.reduced_motion {
		scroll_axis_cancel(a)
		return clamp(cur_offset + delta, 0, mx)
	}

	if kind == .Wheel_Notch {
		// Cancel trackpad momentum and start/extend the short eased wheel step.
		a.tracking_active = false
		a.tracking_idle_ms = 0
		a.tracking_samples = 0
		a.last_sample_delta = 0
		a.pending_same_ms_delta = 0
		a.momentum_active = false
		a.momentum_vel = 0
		a.tracked_vel = 0

		base_target := a.wheel_anim_active ? a.wheel_target : cur_offset
		raw_target := base_target + delta
		clamped_target := clamp(raw_target, 0, mx)

		// If wheel pushes past an edge on macOS with overscroll enabled, give a
		// subtle rubber-band nudge that springs back immediately.
		if cfg.overscroll_enabled && viewport_dim > 0 && raw_target != clamped_target {
			edge_excess := raw_target - clamped_target
			a.overscroll_raw = scroll_rubber_band_inverse(a.overscroll, viewport_dim) + edge_excess * 0.45
			a.overscroll = scroll_rubber_band(a.overscroll_raw, viewport_dim)
			a.overscroll_vel = 0
			a.overscroll_idle_ms = 0
			a.spring_active = true
		}

		if math.abs(clamped_target - cur_offset) < 0.01 {
			a.wheel_anim_active = false
			return clamped_target
		}
		a.wheel_anim_active = true
		a.wheel_start = cur_offset
		a.wheel_target = clamped_target
		a.wheel_elapsed_ms = 0
		a.wheel_duration_ms = SCROLL_WHEEL_ANIM_MS
		return cur_offset
	}

	// Precise trackpad delta: apply immediately for 1:1 finger tracking.
	// If a discrete wheel ease was in flight in the same direction, finish it
	// into base_offset so switching to precise input never drops distance.
	base_offset := cur_offset
	if a.wheel_anim_active {
		if (a.wheel_target - cur_offset) * delta >= 0 {
			base_offset = clamp(a.wheel_target, 0, mx)
		}
		a.wheel_anim_active = false
	}
	a.momentum_active = false
	a.momentum_vel = 0

	// Track instantaneous velocity for platforms where the OS does not deliver
	// momentum wheel events. Require at least 2 same-direction samples before
	// arming momentum so a single isolated fractional event (such as a hi-res
	// mouse wheel detent) never flings.
	if !cfg.os_supplies_momentum {
		sample_dt_ms := dt_since_prev_ms
		if !a.tracking_active || sample_dt_ms > SCROLL_MOMENTUM_ARM_MS {
			a.tracking_active = true
			a.tracking_idle_ms = 0
			a.tracking_samples = 1
			a.tracked_vel = 0
			a.last_sample_delta = delta
			a.pending_same_ms_delta = 0
		} else if sample_dt_ms <= 0 {
			// Same-timestamp event: accumulate delta without resetting velocity.
			if a.last_sample_delta * delta < 0 {
				a.tracking_samples = 1
				a.tracked_vel = 0
				a.last_sample_delta = delta
				a.pending_same_ms_delta = 0
			} else {
				a.pending_same_ms_delta += delta
				a.last_sample_delta = delta
			}
			a.tracking_idle_ms = 0
		} else {
			if a.last_sample_delta * delta < 0 {
				a.tracking_samples = 1
				a.tracked_vel = 0
				a.last_sample_delta = delta
				a.pending_same_ms_delta = 0
			} else {
				clamped_dt_s := f64(clamp(sample_dt_ms, 2, 80)) / 1000.0
				inst_vel := (delta + a.pending_same_ms_delta) / clamped_dt_s
				a.pending_same_ms_delta = 0
				a.tracking_samples += 1
				if a.tracking_samples == 2 {
					a.tracked_vel = inst_vel
				} else {
					// Frame-rate independent exponential smoothing (tau = 25 ms).
					alpha := 1.0 - math.exp(-clamped_dt_s / 0.025)
					a.tracked_vel = a.tracked_vel * (1.0 - alpha) + inst_vel * alpha
				}
				a.tracked_vel = clamp(a.tracked_vel, -SCROLL_MOMENTUM_MAX_VEL, SCROLL_MOMENTUM_MAX_VEL)
				a.last_sample_delta = delta
			}
			a.tracking_idle_ms = 0
		}
	}

	// Consume existing overscroll before moving the logical offset when
	// pulling back toward the valid range.
	rem := delta
	if cfg.overscroll_enabled && viewport_dim > 0 && a.overscroll != 0 {
		if a.overscroll * rem < 0 {
			// Pulling back toward zero overscroll.
			if math.abs(rem) <= math.abs(a.overscroll) {
				a.overscroll += rem
				a.overscroll_raw = scroll_rubber_band_inverse(a.overscroll, viewport_dim)
				a.overscroll_vel = 0
				a.overscroll_idle_ms = 0
				a.spring_active = false
				return clamp(base_offset, 0, mx)
			}
			rem += a.overscroll
			a.overscroll = 0
			a.overscroll_raw = 0
			a.overscroll_vel = 0
			a.spring_active = false
		}
	}

	raw_next := base_offset + rem
	clamped_next := clamp(raw_next, 0, mx)
	if cfg.overscroll_enabled && viewport_dim > 0 && raw_next != clamped_next {
		excess := raw_next - clamped_next
		if a.overscroll == 0 {
			a.overscroll_raw = excess
		} else {
			a.overscroll_raw = scroll_rubber_band_inverse(a.overscroll, viewport_dim) + excess
		}
		a.overscroll = scroll_rubber_band(a.overscroll_raw, viewport_dim)
		a.overscroll_vel = 0
		a.overscroll_idle_ms = 0
		a.spring_active = false // waits briefly for gesture pause before springing back
	} else if !cfg.overscroll_enabled {
		a.overscroll = 0
		a.overscroll_raw = 0
		a.overscroll_vel = 0
		a.spring_active = false
	}
	return clamped_next
}

// scroll_axis_step advances one axis's wheel easing, momentum decay, and
// overscroll spring-back by dt_ms milliseconds. Returns the new logical offset
// and whether either the logical offset or visual overscroll changed.
scroll_axis_step :: proc(
	a: ^Scroll_Axis_Physics,
	cur_offset: f64,
	max_offset: f64,
	viewport_dim: f64,
	dt_ms: f32,
	cfg: Scroll_Physics_Config,
) -> (next_offset: f64, offset_changed: bool, overscroll_changed: bool) {
	mx := max(max_offset, 0)
	cur := clamp(cur_offset, 0, mx)

	if cfg.reduced_motion {
		had_over := a.overscroll != 0
		target := a.wheel_anim_active ? clamp(a.wheel_target, 0, mx) : cur
		scroll_axis_cancel(a)
		return target, target != cur, had_over
	}

	if dt_ms <= 0 {
		return cur, false, false
	}
	dt_clamped := min(dt_ms, 100) // cap stall spikes to 100 ms per step
	prev_over := a.overscroll
	next := cur

	// 1. Eased mouse-wheel notch step (cubic ease-out).
	if a.wheel_anim_active {
		a.wheel_elapsed_ms += dt_clamped
		dur := max(a.wheel_duration_ms, 1)
		t := clamp(a.wheel_elapsed_ms / dur, 0, 1)
		inv := 1.0 - f64(t)
		eased := 1.0 - inv * inv * inv
		next = clamp(a.wheel_start + (a.wheel_target - a.wheel_start) * eased, 0, mx)
		if t >= 1.0 {
			next = clamp(a.wheel_target, 0, mx)
			a.wheel_anim_active = false
		}
	}

	// 2. Arm synthetic momentum once trackpad events pause briefly.
	if a.tracking_active {
		a.tracking_idle_ms += dt_clamped
		if a.tracking_idle_ms >= SCROLL_MOMENTUM_ARM_MS {
			a.tracking_active = false
			if !cfg.os_supplies_momentum && a.tracking_samples >= 2 && math.abs(a.tracked_vel) >= SCROLL_MOMENTUM_MIN_START {
				a.momentum_active = true
				a.momentum_vel = a.tracked_vel
			}
			a.tracked_vel = 0
			a.tracking_samples = 0
			a.last_sample_delta = 0
			a.pending_same_ms_delta = 0
		}
	}

	// 3. Exponential momentum decay: v(t) = v0 * exp(-dt / tau),
	//    exact displacement integral = v0 * tau * (1 - exp(-dt / tau)).
	if a.momentum_active {
		dt_s := f64(dt_clamped) / 1000.0
		decay := math.exp(-dt_s / SCROLL_MOMENTUM_TAU_SEC)
		disp := a.momentum_vel * SCROLL_MOMENTUM_TAU_SEC * (1.0 - decay)
		a.momentum_vel *= decay

		raw_next := next + disp
		clamped_next := clamp(raw_next, 0, mx)
		next = clamped_next
		if raw_next != clamped_next {
			// Hit leading or trailing edge during coast.
			if cfg.overscroll_enabled && viewport_dim > 0 {
				a.overscroll_vel += a.momentum_vel * SCROLL_SPRING_BOUNCE_TRANSFER
				a.spring_active = true
			}
			a.momentum_vel = 0
			a.momentum_active = false
		} else if math.abs(a.momentum_vel) < SCROLL_MOMENTUM_STOP_VEL {
			a.momentum_vel = 0
			a.momentum_active = false
		}
	}

	// 4. Arm overscroll spring-back once gesture pauses, then integrate
	//    critically damped spring in <= 4 ms substeps for unconditional stability.
	if math.abs(a.overscroll) > 1e-4 || math.abs(a.overscroll_vel) > 1e-4 {
		if !cfg.overscroll_enabled || viewport_dim <= 0 {
			a.overscroll = 0
			a.overscroll_raw = 0
			a.overscroll_vel = 0
			a.spring_active = false
		} else {
			if !a.spring_active {
				a.overscroll_idle_ms += dt_clamped
				if a.overscroll_idle_ms >= SCROLL_MOMENTUM_ARM_MS {
					a.spring_active = true
				}
			}
			if a.spring_active {
				rem_s := f64(dt_clamped) / 1000.0
				cap_px := min(viewport_dim * SCROLL_OVERSCROLL_MAX_RATIO, SCROLL_OVERSCROLL_MAX_PX)
				for rem_s > 0 {
					step := min(rem_s, 0.004)
					acc := -SCROLL_SPRING_STIFFNESS * a.overscroll - SCROLL_SPRING_DAMPING * a.overscroll_vel
					a.overscroll_vel += acc * step
					a.overscroll += a.overscroll_vel * step
					a.overscroll = clamp(a.overscroll, -cap_px, cap_px)
					rem_s -= step
				}
				a.overscroll_raw = scroll_rubber_band_inverse(a.overscroll, viewport_dim)
				if math.abs(a.overscroll) < SCROLL_SPRING_SETTLE_POS && math.abs(a.overscroll_vel) < SCROLL_SPRING_SETTLE_VEL {
					a.overscroll = 0
					a.overscroll_raw = 0
					a.overscroll_vel = 0
					a.spring_active = false
				}
			}
		}
	} else {
		a.overscroll = 0
		a.overscroll_raw = 0
		a.overscroll_vel = 0
		a.spring_active = false
	}

	return next, math.abs(next - cur) > 1e-6, math.abs(a.overscroll - prev_over) > 1e-4
}

// --- Overlay scroll bar state machine ---

scroll_overlay_wake :: proc(ov: ^Scroll_Overlay_State, reduced_motion: bool) {
	ov.hold_ms = SCROLL_OVERLAY_HOLD_MS
	if reduced_motion {
		ov.alpha = 1
		ov.fading_in = false
	} else if ov.alpha < 1 {
		ov.fading_in = true
	}
}

scroll_overlay_set_hover :: proc(ov: ^Scroll_Overlay_State, hovered, dragging, reduced_motion: bool) -> bool {
	prev_h := ov.hovered
	prev_d := ov.dragging
	ov.hovered = hovered
	ov.dragging = dragging
	if hovered || dragging {
		scroll_overlay_wake(ov, reduced_motion)
		if reduced_motion {
			ov.hover_expand = 1
		}
	} else if reduced_motion {
		ov.hover_expand = 0
	}
	return ov.hovered != prev_h || ov.dragging != prev_d
}

scroll_overlay_has_active :: proc(ov: Scroll_Overlay_State) -> bool {
	if ov.fading_in {
		return true
	}
	if !ov.hovered && !ov.dragging && (ov.hold_ms > 0 || ov.alpha > 0) {
		return true
	}
	target_exp: f32 = (ov.hovered || ov.dragging) ? 1 : 0
	return math.abs(ov.hover_expand - target_exp) > 0.001
}

// scroll_overlay_step advances an overlay scroll bar's fade-in, hold, fade-out,
// and hover-expansion state. Returns true when any visual value changed.
scroll_overlay_step :: proc(ov: ^Scroll_Overlay_State, dt_ms: f32, reduced_motion: bool) -> bool {
	if dt_ms <= 0 {
		return false
	}
	dt := min(dt_ms, 100)
	prev_a := ov.alpha
	prev_e := ov.hover_expand

	target_exp: f32 = (ov.hovered || ov.dragging) ? 1 : 0
	if reduced_motion {
		ov.hover_expand = target_exp
	} else if ov.hover_expand != target_exp {
		step := dt / SCROLL_OVERLAY_HOVER_MS
		if ov.hover_expand < target_exp {
			ov.hover_expand = min(ov.hover_expand + step, 1)
		} else {
			ov.hover_expand = max(ov.hover_expand - step, 0)
		}
	}

	if ov.hovered || ov.dragging {
		ov.hold_ms = SCROLL_OVERLAY_HOLD_MS
		if reduced_motion {
			ov.alpha = 1
			ov.fading_in = false
		} else if ov.alpha < 1 {
			ov.alpha = min(ov.alpha + dt / SCROLL_OVERLAY_FADE_IN_MS, 1)
			ov.fading_in = ov.alpha < 1
		}
		return math.abs(ov.alpha - prev_a) > 0.001 || math.abs(ov.hover_expand - prev_e) > 0.001
	}

	if ov.fading_in {
		if reduced_motion {
			ov.alpha = 1
			ov.fading_in = false
		} else {
			ov.alpha = min(ov.alpha + dt / SCROLL_OVERLAY_FADE_IN_MS, 1)
			if ov.alpha >= 1 {
				ov.fading_in = false
			}
		}
		return math.abs(ov.alpha - prev_a) > 0.001 || math.abs(ov.hover_expand - prev_e) > 0.001
	}

	if ov.hold_ms > 0 {
		if dt_ms < ov.hold_ms {
			ov.hold_ms -= dt_ms
			return math.abs(ov.alpha - prev_a) > 0.001 || math.abs(ov.hover_expand - prev_e) > 0.001
		}
		rem := dt_ms - ov.hold_ms
		ov.hold_ms = 0
		if reduced_motion {
			ov.alpha = 0
			return math.abs(ov.alpha - prev_a) > 0.001 || math.abs(ov.hover_expand - prev_e) > 0.001
		}
		if rem > 0 && ov.alpha > 0 {
			ov.alpha = max(ov.alpha - min(rem, 100) / SCROLL_OVERLAY_FADE_OUT_MS, 0)
		}
		return math.abs(ov.alpha - prev_a) > 0.001 || math.abs(ov.hover_expand - prev_e) > 0.001
	}

	if ov.alpha > 0 {
		if reduced_motion {
			ov.alpha = 0
		} else {
			ov.alpha = max(ov.alpha - dt / SCROLL_OVERLAY_FADE_OUT_MS, 0)
		}
	}

	return math.abs(ov.alpha - prev_a) > 0.001 || math.abs(ov.hover_expand - prev_e) > 0.001
}
