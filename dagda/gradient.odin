package dagda

import "core:math"

// Gradient fills for canvas graphics and full-element backgrounds (#264).
//
// Coordinates are in the element's own local normalized space (0..1 across the
// element's bounds):
//   - Linear: angle_degrees runs clockwise from +X (0° = left-to-right,
//     90° = top-to-bottom, 180° = right-to-left, 270° = bottom-to-top).
//     For non-square elements, the angle is preserved geometrically in element
//     coordinates and spans from t=0 at the entering corner to t=1 at the
//     exiting corner.
//   - Radial: center is in local normalized coordinates (e.g. {0.5, 0.5} for
//     the element centre) and radius is in local normalized units (> 0, e.g.
//     0.5 reaches from the centre to the edges).

Gradient_Kind :: enum {
	Linear,
	Radial,
}

// One colour stop along a gradient. position is normalized in [0, 1] (values
// outside [0, 1] are clamped during resolution). color is straight-alpha RGBA.
Gradient_Stop :: struct {
	position: f32,
	color:    Color,
}

// A linear or radial gradient with two or more colour stops.
// Stops are borrowed, just like Element strings and App tables.
Gradient :: struct {
	kind:          Gradient_Kind,
	angle_degrees: f32,             // Linear: clockwise from +X (0° = L->R, 90° = T->B)
	center:        Point,           // Radial: normalized local coordinates (0..1)
	radius:        f32,             // Radial: normalized local radius (> 0)
	stops:         []Gradient_Stop, // 2 or more stops
}

// Element_Gradient binds a gradient fill to a stable element ID.
// Object_Id 0 is valid; first valid entry wins for duplicate IDs.
Element_Gradient :: struct {
	id:       Object_Id,
	gradient: Gradient,
}

// gradient_valid reports whether g has finite geometry and at least two stops
// with finite positions (and radius > 0 for radial gradients).
gradient_valid :: proc(g: Gradient) -> bool {
	if len(g.stops) < 2 {
		return false
	}
	switch g.kind {
	case .Linear:
		if math.is_nan(g.angle_degrees) || math.is_inf(g.angle_degrees) {
			return false
		}
	case .Radial:
		if math.is_nan(g.center.x) || math.is_inf(g.center.x) ||
		   math.is_nan(g.center.y) || math.is_inf(g.center.y) ||
		   !(g.radius > 0) || math.is_nan(g.radius) || math.is_inf(g.radius) {
			return false
		}
	}
	for s in g.stops {
		if math.is_nan(s.position) || math.is_inf(s.position) {
			return false
		}
	}
	return true
}

// gradient_of returns the resolved gradient bound to id in frame, if any.
gradient_of :: proc(frame: Frame, id: Object_Id) -> (Gradient, bool) {
	for entry in frame.gradients {
		if entry.id == id && gradient_valid(entry.gradient) {
			return entry.gradient, true
		}
	}
	return {}, false
}

// gradient_linear_t computes the normalized gradient parameter t in [0, 1] for
// local normalized coordinates (u, v) in [0, 1]^2 inside an element of aspect
// dimensions (w, h) > 0, preserving the visual angle in element space.
gradient_linear_t :: proc(u, v, w, h, angle_degrees: f32) -> f32 {
	rad := f64(angle_degrees) * (math.PI / 180.0)
	dx := math.cos(rad)
	dy := math.sin(rad)
	// Snap near-zero trig values for exact cardinal angles (90°, 180°, 270°).
	if math.abs(dx) < 1e-12 { dx = 0 }
	if math.abs(dy) < 1e-12 { dy = 0 }
	ew := w > 0 ? f64(w) : 1.0
	eh := h > 0 ? f64(h) : 1.0
	denom := ew * math.abs(dx) + eh * math.abs(dy)
	if denom <= 0 {
		return 0
	}
	proj := (f64(u) - 0.5) * ew * dx + (f64(v) - 0.5) * eh * dy
	return clamp(f32(0.5 + proj / denom), 0, 1)
}

// gradient_radial_t computes the normalized gradient parameter t in [0, 1] for
// local normalized coordinates (u, v) relative to center and radius.
gradient_radial_t :: proc(u, v: f32, center: Point, radius: f32) -> f32 {
	if !(radius > 0) {
		return 1
	}
	du := f64(u) - f64(center.x)
	dv := f64(v) - f64(center.y)
	return clamp(f32(math.sqrt(du * du + dv * dv) / f64(radius)), 0, 1)
}

// gradient_sample_stops evaluates a sorted slice of stops at parameter t in [0, 1],
// returning straight-alpha RGBA rounded to nearest u8.
gradient_sample_stops :: proc(stops: []Gradient_Stop, t: f32) -> Color {
	n := len(stops)
	if n == 0 {
		return {}
	}
	if n == 1 || t <= stops[0].position {
		return stops[0].color
	}
	if t >= stops[n - 1].position {
		return stops[n - 1].color
	}
	for i in 0 ..< n - 1 {
		a := stops[i]
		b := stops[i + 1]
		if t <= b.position {
			span := b.position - a.position
			if span <= 0 {
				return b.color
			}
			f := clamp((t - a.position) / span, 0, 1)
			lerp_u8 :: proc(c0, c1: u8, f: f32) -> u8 {
				v := f32(c0) + (f32(c1) - f32(c0)) * f
				return u8(clamp(math.round(v), 0, 255))
			}
			return {
				r = lerp_u8(a.color.r, b.color.r, f),
				g = lerp_u8(a.color.g, b.color.g, f),
				b = lerp_u8(a.color.b, b.color.b, f),
				a = lerp_u8(a.color.a, b.color.a, f),
			}
		}
	}
	return stops[n - 1].color
}

// gradient_normalize clamps stop positions into [0, 1] and stably sorts them
// by position. The returned gradient borrows out[:n]. It fails when g is not
// valid or out is shorter than g.stops, and it does not write the app's slice.
gradient_normalize :: proc(g: Gradient, out: []Gradient_Stop) -> (Gradient, bool) {
	if !gradient_valid(g) || len(g.stops) > len(out) {
		return {}, false
	}
	n := len(g.stops)
	for i in 0 ..< n {
		out[i] = {position = clamp(g.stops[i].position, 0, 1), color = g.stops[i].color}
	}
	for i in 1 ..< n {
		key := out[i]
		k := i - 1
		for k >= 0 && out[k].position > key.position {
			out[k + 1] = out[k]
			k -= 1
		}
		out[k + 1] = key
	}
	ng := g
	ng.stops = out[:n]
	return ng, true
}
