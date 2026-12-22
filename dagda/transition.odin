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

// Transition_Presence configures the starting state of a newly added element
// (enter) or the ending state of a removed element (exit) (#438).
//
// Zero value has enabled = false (no enter/exit animation).
//   opacity: starting (enter) or ending (exit) opacity multiplier in [0, 1].
//   scale:   uniform scale around the element's center (<= 0 means 1.0).
//   offset:  logical-unit offset relative to the resting bounds.
//   curve:   optional curve override; zero kind+duration falls back to
//            Element_Transition.curve.
Transition_Presence :: struct {
	enabled: bool,
	opacity: f32,
	scale:   f32,
	offset:  Point,
	curve:   Transition_Curve,
}

// Element_Transition opts one stable element ID into host-managed transitions.
// Leaving properties empty ({}) animates all properties (Geometry, Opacity,
// Color). Elements without an entry change immediately.
Element_Transition :: struct {
	id:         Object_Id,
	properties: Transition_Properties,
	curve:      Transition_Curve,
	enter:      Transition_Presence,
	exit:       Transition_Presence,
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

transition_enter :: proc(
	opacity: f32 = 0,
	scale: f32 = 1,
	offset: Point = {},
	curve: Transition_Curve = {},
) -> Transition_Presence {
	return {
		enabled = true,
		opacity = transition_clamp_opacity(opacity),
		scale   = scale,
		offset  = offset,
		curve   = curve,
	}
}

transition_exit :: proc(
	opacity: f32 = 0,
	scale: f32 = 1,
	offset: Point = {},
	curve: Transition_Curve = {},
) -> Transition_Presence {
	return {
		enabled = true,
		opacity = transition_clamp_opacity(opacity),
		scale   = scale,
		offset  = offset,
		curve   = curve,
	}
}

// transition_presence_curve returns p.curve when explicitly configured, else
// falls back to base.
transition_presence_curve :: proc(p: Transition_Presence, base: Transition_Curve) -> Transition_Curve {
	if p.curve.kind == .Spring || p.curve.duration_ms > 0 {
		return p.curve
	}
	return base
}

// transition_presence_rect applies a presence spec's uniform scale (around
// rect's center) and offset. Under reduced_motion, movement and scale are
// suppressed so only opacity fades (#438).
transition_presence_rect :: proc(rect: Rect, p: Transition_Presence, reduced_motion := false) -> Rect {
	if reduced_motion || !p.enabled {
		return rect
	}
	sc := (!math.is_nan(p.scale) && !math.is_inf(p.scale) && p.scale > 0) ? p.scale : f32(1)
	dx := (!math.is_nan(p.offset.x) && !math.is_inf(p.offset.x)) ? p.offset.x : f32(0)
	dy := (!math.is_nan(p.offset.y) && !math.is_inf(p.offset.y)) ? p.offset.y : f32(0)
	nw := rect.width * sc
	nh := rect.height * sc
	return {
		x      = rect.x + (rect.width - nw) * 0.5 + dx,
		y      = rect.y + (rect.height - nh) * 0.5 + dy,
		width  = nw,
		height = nh,
	}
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
srgb_to_linear :: proc(u: f32) -> f32 {
	c := clamp(u, 0, 1)
	if c <= 0.04045 {
		return c / 12.92
	}
	return math.pow((c + 0.055) / 1.055, 2.4)
}

@(private = "file")
linear_to_srgb :: proc(u: f32) -> f32 {
	c := clamp(u, 0, 1)
	if c <= 0.0031308 {
		return 12.92 * c
	}
	return 1.055 * math.pow(c, 1.0 / 2.4) - 0.055
}

@(private = "file")
signed_cbrt :: proc(x: f32) -> f32 {
	if x < 0 {
		return -math.pow(-x, f32(1.0 / 3.0))
	}
	if x == 0 {
		return 0
	}
	return math.pow(x, f32(1.0 / 3.0))
}

// color_to_oklab_premul converts an sRGB Color to premultiplied OKLab
// {L*alpha, a*alpha, b*alpha, alpha} for perceptually uniform colour
// transitions without muddy midpoints or dark transparent fringes (#438).
color_to_oklab_premul :: proc(c: Color) -> [4]f32 {
	alpha := f32(c.a) / 255.0
	if alpha <= 0 {
		return {0, 0, 0, 0}
	}
	r := srgb_to_linear(f32(c.r) / 255.0)
	g := srgb_to_linear(f32(c.g) / 255.0)
	b := srgb_to_linear(f32(c.b) / 255.0)

	l := 0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b
	m := 0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b
	s := 0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b

	l_ := signed_cbrt(l)
	m_ := signed_cbrt(m)
	s_ := signed_cbrt(s)

	L := 0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_
	oa := 1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_
	ob := 0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_
	return {L * alpha, oa * alpha, ob * alpha, alpha}
}

// oklab_premul_to_color converts premultiplied OKLab {L*alpha, a*alpha,
// b*alpha, alpha} back to an sRGB Color.
oklab_premul_to_color :: proc(p: [4]f32) -> Color {
	alpha := clamp(p[3], 0, 1)
	a_u8 := u8(clamp(math.round(alpha * 255.0), 0, 255))
	if a_u8 == 0 || alpha <= 1e-6 {
		return {0, 0, 0, 0}
	}
	inv := 1.0 / alpha
	L := p[0] * inv
	oa := p[1] * inv
	ob := p[2] * inv

	l_ := L + 0.3963377774 * oa + 0.2158037573 * ob
	m_ := L - 0.1055613458 * oa - 0.0638541728 * ob
	s_ := L - 0.0894841775 * oa - 1.2914855480 * ob

	l := l_ * l_ * l_
	m := m_ * m_ * m_
	s := s_ * s_ * s_

	r := +4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s
	g := -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s
	b := -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s

	return {
		r = u8(clamp(math.round(linear_to_srgb(r) * 255.0), 0, 255)),
		g = u8(clamp(math.round(linear_to_srgb(g) * 255.0), 0, 255)),
		b = u8(clamp(math.round(linear_to_srgb(b) * 255.0), 0, 255)),
		a = a_u8,
	}
}

// transition_lerp_color interpolates two sRGB colours in premultiplied OKLab
// space so saturated fades keep perceptual brightness and fades to transparent
// keep their hue (#438).
transition_lerp_color :: proc(a, b: Color, t: f32) -> Color {
	if a == b || t <= 0 {
		return a
	}
	if t >= 1 {
		return b
	}
	pa := color_to_oklab_premul(a)
	pb := color_to_oklab_premul(b)
	mixed := [4]f32{
		transition_lerp_f32(pa[0], pb[0], t),
		transition_lerp_f32(pa[1], pb[1], t),
		transition_lerp_f32(pa[2], pb[2], t),
		transition_lerp_f32(pa[3], pb[3], t),
	}
	return oklab_premul_to_color(mixed)
}
