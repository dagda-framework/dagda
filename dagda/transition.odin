package dagda

import "core:math"

// Opt-in per-element transition specifications and curve math (GH #161).
//
// Pure Odin (no OS or SDL imports; compiles cleanly for js_wasm32).
// Hosts key transition state by Object_Id so active animations survive frame
// rebuilds and retarget smoothly when an element's target geometry, opacity,
// or colour changes mid-flight.

Transition_Curve_Kind :: enum {
	Linear,
	Ease_In,
	Ease_Out,
	Ease_In_Out,
	Spring,
}

// Transition_Curve configures either a duration-based easing curve
// (.Linear, .Ease_In, .Ease_Out, .Ease_In_Out) or a damped harmonic spring
// (.Spring). Zero or negative duration_ms snaps immediately. For .Spring,
// omitted (<= 0) parameters fall back to sensible defaults (stiffness = 180,
// damping = 20, mass = 1).
Transition_Curve :: struct {
	kind:        Transition_Curve_Kind,
	duration_ms: f32,
	stiffness:   f32,
	damping:     f32,
	mass:        f32,
}

Transition_Property :: enum {
	Geometry, // x, y, width, height
	Opacity,  // 0..1 element opacity
	Color,    // graphic fill/stroke and label text colour
}

Transition_Properties :: bit_set[Transition_Property]

TRANSITION_ALL_PROPERTIES :: Transition_Properties{.Geometry, .Opacity, .Color}

// Element_Transition opts one stable element ID into host-managed transitions.
// Leaving properties empty ({}) animates all properties (Geometry, Opacity,
// Color). Elements without an entry change immediately.
Element_Transition :: struct {
	id:         Object_Id,
	properties: Transition_Properties,
	curve:      Transition_Curve,
}

// Element_Opacity sets a per-element opacity in [0, 1] (values outside [0, 1]
// are clamped; non-finite values default to 1). Elements without an entry draw
// at full opacity (1.0).
Element_Opacity :: struct {
	id:      Object_Id,
	opacity: f32,
}

transition_linear :: proc(duration_ms: f32) -> Transition_Curve {
	return {kind = .Linear, duration_ms = duration_ms}
}

transition_ease_in :: proc(duration_ms: f32) -> Transition_Curve {
	return {kind = .Ease_In, duration_ms = duration_ms}
}

transition_ease_out :: proc(duration_ms: f32) -> Transition_Curve {
	return {kind = .Ease_Out, duration_ms = duration_ms}
}

transition_ease_in_out :: proc(duration_ms: f32) -> Transition_Curve {
	return {kind = .Ease_In_Out, duration_ms = duration_ms}
}

transition_spring :: proc(stiffness: f32 = 180, damping: f32 = 20, mass: f32 = 1) -> Transition_Curve {
	return {kind = .Spring, stiffness = stiffness, damping = damping, mass = mass}
}

transition_effective_properties :: proc(props: Transition_Properties) -> Transition_Properties {
	if props == {} {
		return TRANSITION_ALL_PROPERTIES
	}
	return props
}

transition_clamp_opacity :: proc(opacity: f32) -> f32 {
	if math.is_nan(opacity) || math.is_inf(opacity) {
		return 1
	}
	return clamp(opacity, 0, 1)
}

// transition_eval_duration evaluates a duration-based easing curve at
// elapsed_ms and returns the normalized progress t in [0, 1] and whether the
// curve has completed. When reduced_motion is true, or duration_ms <= 0 /
// non-finite, it snaps immediately to (1, true).
transition_eval_duration :: proc(curve: Transition_Curve, elapsed_ms: f32, reduced_motion := false) -> (t: f32, done: bool) {
	if reduced_motion || math.is_nan(curve.duration_ms) || math.is_inf(curve.duration_ms) || curve.duration_ms <= 0 {
		return 1, true
	}
	if math.is_nan(elapsed_ms) || math.is_inf(elapsed_ms) || elapsed_ms <= 0 {
		return 0, false
	}
	if elapsed_ms >= curve.duration_ms {
		return 1, true
	}
	u := elapsed_ms / curve.duration_ms
	switch curve.kind {
	case .Linear:
		return u, false
	case .Ease_In:
		return u * u * u, false
	case .Ease_Out:
		inv := 1 - u
		return 1 - inv * inv * inv, false
	case .Ease_In_Out:
		if u < 0.5 {
			return 4 * u * u * u, false
		}
		inv := -2 * u + 2
		return 1 - (inv * inv * inv) * 0.5, false
	case .Spring:
		return 1, true
	}
	return u, false
}

// transition_step_spring advances a 1D damped harmonic spring toward target by
// dt_sec using fixed sub-steps (<= 1/240s) for unconditional stability and
// deterministic virtual-clock results. When reduced_motion is true, it snaps
// immediately to (target, 0, true).
transition_step_spring :: proc(
	value: f32,
	velocity: f32,
	target: f32,
	curve: Transition_Curve,
	dt_sec: f32,
	eps_pos: f32 = 0.05,
	eps_vel: f32 = 0.5,
	reduced_motion := false,
) -> (next_value: f32, next_velocity: f32, settled: bool) {
	if reduced_motion {
		return target, 0, true
	}
	if math.is_nan(dt_sec) || math.is_inf(dt_sec) || dt_sec <= 0 {
		at_rest := math.abs(target - value) <= eps_pos && math.abs(velocity) <= eps_vel
		if at_rest {
			return target, 0, true
		}
		return value, velocity, false
	}
	k := (!math.is_nan(curve.stiffness) && !math.is_inf(curve.stiffness) && curve.stiffness > 0) ? curve.stiffness : 180
	c := (!math.is_nan(curve.damping) && !math.is_inf(curve.damping) && curve.damping > 0) ? curve.damping : 20
	m := (!math.is_nan(curve.mass) && !math.is_inf(curve.mass) && curve.mass > 0) ? curve.mass : 1

	MAX_STEP :: f32(1.0 / 240.0)
	// Cap total integration per call to 10 seconds to prevent runaway loops on
	// absurd virtual-time jumps while still allowing any reasonable spring to settle.
	rem := min(dt_sec, 10.0)
	v := value
	vel := velocity

	for rem > 0 {
		step := min(rem, MAX_STEP)
		rem -= step
		accel := (k * (target - v) - c * vel) / m
		vel += accel * step
		v += vel * step
		if math.abs(target - v) <= eps_pos && math.abs(vel) <= eps_vel {
			return target, 0, true
		}
	}
	if math.abs(target - v) <= eps_pos && math.abs(vel) <= eps_vel {
		return target, 0, true
	}
	return v, vel, false
}

transition_lerp_f32 :: proc(a, b, t: f32) -> f32 {
	return a + (b - a) * t
}

transition_lerp_rect :: proc(a, b: Rect, t: f32) -> Rect {
	return {
		x      = transition_lerp_f32(a.x, b.x, t),
		y      = transition_lerp_f32(a.y, b.y, t),
		width  = transition_lerp_f32(a.width, b.width, t),
		height = transition_lerp_f32(a.height, b.height, t),
	}
}

@(private = "file")
lerp_u8 :: proc(a, b: u8, t: f32) -> u8 {
	v := math.round(f32(a) + (f32(b) - f32(a)) * t)
	return u8(clamp(v, 0, 255))
}

transition_lerp_color :: proc(a, b: Color, t: f32) -> Color {
	return {
		r = lerp_u8(a.r, b.r, t),
		g = lerp_u8(a.g, b.g, t),
		b = lerp_u8(a.b, b.b, t),
		a = lerp_u8(a.a, b.a, t),
	}
}
