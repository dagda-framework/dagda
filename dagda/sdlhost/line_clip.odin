package sdlhost

import sdl "vendor:sdl3"

// Level and upright lines (#320).
//
// graphic_draw clips every shape to its own bounds. A .Line whose bounds
// are zero tall (level) or zero wide (upright) would get an empty clip and
// paint nothing, so line_clip_box grows each zero-extent axis by half the
// stroke width on each side, in device pixels. The clip then holds exactly
// the stroke band across the line. Along the line it stays at the bounds, as
// it does for a sloped line, so the square caps past the endpoints are cut
// off there and a level line paints the same pixels as a filled rectangle
// of the bounds' width and the stroke's height (centred on the line). An
// axis with any non-zero extent is left alone, so lines with non-zero width
// and height paint exactly as before. Lines are drawn with SDL geometry,
// not anti-aliased. With an odd stroke width the geometry's long edges fall
// on pixel centres, where software and GPU renderers cover different
// pixels, so graphic_draw draws an unrotated level or upright line one
// device pixel wider on each side and this clip decides the band's edge.
// Dashed lines use the same band.
// The result is the unrotated box; graphic_draw takes its rotated
// bounding box when the element is rotated, and the parent clip still
// applies.

// line_draws_at reports whether bounds b can paint a .Line: both sides
// finite and non-negative, so a zero-extent side is allowed.
line_draws_at :: proc(b: sdl.FRect) -> bool {
	return b.w >= 0 && b.h >= 0 && b.w < max(f32) && b.h < max(f32)
}

// line_clip_box returns the box a .Line with stroke g is clipped to, before
// rotation. sx, sy are device pixels per canvas unit (zoom included).
line_clip_box :: proc(b: sdl.FRect, g: Graphic, sx, sy: f32) -> sdl.FRect {
	if b.w > 0 && b.h > 0 { return b }
	if g.stroke.a == 0 || !(g.stroke_width > 0) || g.stroke_width >= max(f32) { return b }
	box := b
	if box.w == 0 {
		half := g.stroke_width * sx * 0.5
		box.x -= half
		box.w = half * 2
	}
	if box.h == 0 {
		half := g.stroke_width * sy * 0.5
		box.y -= half
		box.h = half * 2
	}
	return box
}
