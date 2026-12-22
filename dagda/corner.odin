package dagda

// Corner_Style selects the corner curve for rounded rectangles (#441).
//   .Circular   — quarter-ellipse arcs (default, byte-identical to prior builds).
//   .Continuous — G² curvature-continuous superellipse (squircle) corners,
//                 matching macOS and iOS continuous rounded rectangles.
Corner_Style :: enum u8 {
	Circular   = 0,
	Continuous = 1,
}

// CONTINUOUS_CORNER_SMOOTHING scales the corner reach along each axis before
// clamping to half the box side, matching Apple's continuous corner tangent
// transition distance (~1.528665 * r) for an n = 4 superellipse.
CONTINUOUS_CORNER_SMOOTHING :: f32(1.528665)

// corner_style_reach returns the effective corner transition distance along a
// side of length `side` for radius `r` and corner style `style`.
corner_style_reach :: proc "contextless" (r, side: f32, style: Corner_Style) -> f32 {
	if !(r > 0) || !(side > 0) {
		return 0
	}
	half := side * 0.5
	if style == .Continuous {
		return min(r * CONTINUOUS_CORNER_SMOOTHING, half)
	}
	return min(r, half)
}
