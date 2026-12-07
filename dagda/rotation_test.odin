#+test
#+build !js
package dagda

import "core:math"
import "core:testing"

@(test)
test_rotated_hit_test_and_combined_zoom :: proc(t: ^testing.T) {
	// Rectangle 200x40 centered at (300, 200): unrotated bounds [200..400] x [180..220].
	// Rotated 90 degrees about centre (300, 200): occupies [280..320] x [100..300].
	RECT_ID :: Object_Id(0) // ID 0 is valid
	elems := [1]Canvas_Element{
		{info = {id = RECT_ID, role = "rot.rect"}, kind = .Rectangle, bounds = {200, 180, 200, 40}},
	}
	c := Canvas{size = {600, 400}, elements = elems[:]}
	f, ok := resolve_canvas(c, {600, 400})
	testing.expect(t, ok)
	defer frame_destroy(&f)

	rots := [1]Element_Rotation{{id = RECT_ID, angle_degrees = 90}}
	f.rotations = rots[:]

	// Point (300, 120) is OUTSIDE unrotated [200..400]x[180..220], but INSIDE 90-deg rotated outline!
	testing.expect(t, !contains(f.elements[0].bounds, {300, 120}))
	hid, hok := hit_test(f, {300, 120})
	testing.expect(t, hok)
	testing.expect_value(t, hid, RECT_ID)

	// Point (220, 200) is INSIDE unrotated bounds, but OUTSIDE 90-deg rotated outline!
	testing.expect(t, contains(f.elements[0].bounds, {220, 200}))
	_, miss := hit_test(f, {220, 200})
	testing.expect(t, !miss)

	// Non-finite angle falls back cleanly to 0 (unrotated).
	bad_rots := [1]Element_Rotation{{id = RECT_ID, angle_degrees = math.nan_f32()}}
	f.rotations = bad_rots[:]
	testing.expect_value(t, rotation_of(f, RECT_ID), f32(0))
	_, hit_unrot := hit_test(f, {220, 200})
	testing.expect(t, hit_unrot)

	// Combined 200% zoom + pan + 90-degree rotation:
	// Region centre is (300, 200); at 200% zoom with pan {0, 0}, element 200x40 becomes 400x80
	// centered at (300, 200). Rotated 90 deg: [260..340] x [0..400].
	fz, zok := resolve_canvas_zoom(c, {600, 400}, {scale = 2.0, pan = {0, 0}, region = {0, 0, 600, 400}})
	testing.expect(t, zok)
	defer frame_destroy(&fz)
	fz.rotations = rots[:]
	// Point (300, 50) is inside the zoomed+rotated outline, outside unrotated [100..500]x[160..240].
	testing.expect(t, !contains(fz.elements[0].bounds, {300, 50}))
	zhid, zhok := hit_test(fz, {300, 50})
	testing.expect(t, zhok)
	testing.expect_value(t, zhid, RECT_ID)
}
