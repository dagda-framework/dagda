package dagda

import "core:math"

// Element_Rotation binds a clockwise rotation angle (in degrees, about the
// element's centre) to a stable element ID. Object_Id 0 is valid.
// Non-finite angles or 0 leave the element unrotated.
Element_Rotation :: struct {
	id:            Object_Id,
	angle_degrees: f32,
}

// rotation_of returns the clockwise rotation angle in degrees for id in frame,
// or 0 when absent or non-finite.
rotation_of :: proc(frame: Frame, id: Object_Id) -> f32 {
	for r in frame.rotations {
		if r.id == id {
			if math.is_nan(r.angle_degrees) || math.is_inf(r.angle_degrees) {
				return 0
			}
			return r.angle_degrees
		}
	}
	return 0
}

// rotate_point_around rotates p clockwise by angle_degrees about center
// (screen/window coordinates where +Y points downward).
rotate_point_around :: proc(p: Point, center: Point, angle_degrees: f32) -> Point {
	if angle_degrees == 0 || math.is_nan(angle_degrees) || math.is_inf(angle_degrees) {
		return p
	}
	rad := angle_degrees * (math.PI / 180.0)
	cs := math.cos(rad)
	sn := math.sin(rad)
	dx := p.x - center.x
	dy := p.y - center.y
	return {
		x = center.x + dx * cs - dy * sn,
		y = center.y + dx * sn + dy * cs,
	}
}

// unrotate_point_around is the inverse of rotate_point_around.
unrotate_point_around :: proc(p: Point, center: Point, angle_degrees: f32) -> Point {
	return rotate_point_around(p, center, -angle_degrees)
}

// contains_rotated reports whether p lies inside rect r rotated clockwise by
// angle_degrees about r's centre.
contains_rotated :: proc(r: Rect, p: Point, angle_degrees: f32) -> bool {
	if angle_degrees == 0 || math.is_nan(angle_degrees) || math.is_inf(angle_degrees) {
		return contains(r, p)
	}
	center := Point{x = r.x + r.width * 0.5, y = r.y + r.height * 0.5}
	local := unrotate_point_around(p, center, angle_degrees)
	return contains(r, local)
}

// rotated_aabb returns the axis-aligned bounding box of rect r rotated
// clockwise by angle_degrees about its centre.
rotated_aabb :: proc(r: Rect, angle_degrees: f32) -> Rect {
	if angle_degrees == 0 || math.is_nan(angle_degrees) || math.is_inf(angle_degrees) {
		return r
	}
	center := Point{x = r.x + r.width * 0.5, y = r.y + r.height * 0.5}
	corners := [4]Point{
		rotate_point_around({r.x, r.y}, center, angle_degrees),
		rotate_point_around({r.x + r.width, r.y}, center, angle_degrees),
		rotate_point_around({r.x + r.width, r.y + r.height}, center, angle_degrees),
		rotate_point_around({r.x, r.y + r.height}, center, angle_degrees),
	}
	min_x, max_x := corners[0].x, corners[0].x
	min_y, max_y := corners[0].y, corners[0].y
	for c in corners[1:] {
		min_x = min(min_x, c.x)
		max_x = max(max_x, c.x)
		min_y = min(min_y, c.y)
		max_y = max(max_y, c.y)
	}
	return {x = min_x, y = min_y, width = max_x - min_x, height = max_y - min_y}
}
