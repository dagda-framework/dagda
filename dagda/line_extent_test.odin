#+test
package dagda

import "core:math"
import "core:testing"

@(test)
test_line_extent_validation_and_lookup :: proc(t: ^testing.T) {
	testing.expect(t, line_extent_valid(2))
	testing.expect(t, line_extent_valid(1.5))
	testing.expect(t, !line_extent_valid(0))
	testing.expect(t, !line_extent_valid(-1))
	testing.expect(t, !line_extent_valid(math.nan_f32()))
	testing.expect(t, !line_extent_valid(math.inf_f32(1)))
	testing.expect(t, !line_extent_valid(math.inf_f32(-1)))
	testing.expect(t, !line_extent_valid(max(f32)))

	// ID 0 is valid; invalid entries are ignored; first valid match wins.
	extents := [?]Line_Extent{
		{id = 0, half_across = 2},
		{id = 1, half_across = 0}, // invalid: ignored
		{id = 1, half_across = 3},
		{id = 2, half_across = 1.5},
	}
	frame := Frame{line_extents = extents[:]}

	got0, ok0 := line_extent_of(frame, 0)
	testing.expect(t, ok0)
	testing.expect_value(t, got0, f32(2))

	got1, ok1 := line_extent_of(frame, 1)
	testing.expect(t, ok1)
	testing.expect_value(t, got1, f32(3))

	_, ok9 := line_extent_of(frame, 9)
	testing.expect(t, !ok9)
}

@(test)
test_line_extent_hit_test_axis_rotated_and_sloped :: proc(t: ^testing.T) {
	els := [?]Resolved_Element{
		{info = {id = 1, role = "bg"}, kind = .Rectangle, bounds = {0, 0, 200, 200}},
		{info = {id = 2, role = "level"}, kind = .Line, bounds = {20, 50, 100, 0}},
		{info = {id = 3, role = "upright"}, kind = .Line, bounds = {150, 20, 0, 80}},
		{info = {id = 4, role = "sloped"}, kind = .Line, bounds = {20, 110, 60, 40}},
		{info = {id = 5, role = "rot_level"}, kind = .Line, bounds = {100, 150, 40, 0}},
		{info = {id = 6, role = "dot"}, kind = .Line, bounds = {170, 160, 0, 0}},
		{info = {id = 7, role = "no_extent"}, kind = .Line, bounds = {20, 180, 100, 0}},
	}
	extents := [?]Line_Extent{
		{id = 2, half_across = 2},
		{id = 3, half_across = 2},
		// Even if an extent were attached to a non-zero line, it must be ignored.
		{id = 4, half_across = 50},
		{id = 5, half_across = 2},
		{id = 6, half_across = 2},
	}
	rotations := [?]Element_Rotation{
		{id = 5, angle_degrees = 90},
	}
	frame := Frame{
		elements     = els[:],
		has_canvas   = true,
		transform    = {scale = 1, offset = {0, 0}, canvas = {200, 200}, viewport = {200, 200}},
		rotations    = rotations[:],
		line_extents = extents[:],
	}

	// Level line (id 2): y in [48, 52), x in [20, 120).
	id, hit := hit_test(frame, {70, 50})
	testing.expect(t, hit && id == 2)
	id, hit = hit_test(frame, {70, 48})
	testing.expect(t, hit && id == 2)
	id, hit = hit_test(frame, {70, 52}) // exclusive bottom edge falls through to bg
	testing.expect(t, hit && id == 1)
	id, hit = hit_test(frame, {19, 50})
	testing.expect(t, hit && id == 1)

	// Moving el.bounds in place widens the new bounds at query time.
	els[1].bounds.y = 75
	testing.expect_value(t, line_extent_bounds(frame, els[1]), Rect{20, 73, 100, 4})
	id, hit = hit_test(frame, {70, 75})
	testing.expect(t, hit && id == 2)
	id, hit = hit_test(frame, {70, 50})
	testing.expect(t, hit && id == 1)

	// Upright line (id 3): x in [148, 152), y in [20, 100).
	id, hit = hit_test(frame, {150, 60})
	testing.expect(t, hit && id == 3)
	id, hit = hit_test(frame, {147, 60})
	testing.expect(t, hit && id == 1)

	// Sloped line (id 4): keeps its own bounds {20, 110, 60, 40}, ignoring the bogus extent.
	testing.expect_value(t, line_extent_bounds(frame, els[3]), Rect{20, 110, 60, 40})
	id, hit = hit_test(frame, {50, 130})
	testing.expect(t, hit && id == 4)
	id, hit = hit_test(frame, {5, 5})
	testing.expect(t, hit && id == 1)

	// Rotated level line (id 5): centre (120, 150), rotated 90 deg -> upright [118, 122) x [130, 170).
	id, hit = hit_test(frame, {120, 135})
	testing.expect(t, hit && id == 5)
	id, hit = hit_test(frame, {105, 150})
	testing.expect(t, hit && id == 1)

	// Zero-size dot line (id 6): [168, 172) x [158, 162).
	id, hit = hit_test(frame, {170, 160})
	testing.expect(t, hit && id == 6)

	// Zero-height line without extent (id 7): never hits (falls through to bg).
	id, hit = hit_test(frame, {70, 180})
	testing.expect(t, hit && id == 1)
}

@(test)
test_line_extent_hit_test_respects_clips :: proc(t: ^testing.T) {
	// Level line sitting right on the canvas top edge (y=10 in window, letterbox above).
	els := [?]Resolved_Element{
		{info = {id = 1, role = "edge_line"}, kind = .Line, bounds = {10, 10, 80, 0}},
		{info = {id = 2, role = "scroll_line"}, kind = .Line, bounds = {10, 50, 80, 0}, has_clip = true, clip_window = {30, 40, 40, 20}},
	}
	extents := [?]Line_Extent{
		{id = 1, half_across = 3},
		{id = 2, half_across = 2},
	}
	frame := Frame{
		elements     = els[:],
		has_canvas   = true,
		transform    = {scale = 1, offset = {0, 10}, canvas = {100, 80}, viewport = {100, 100}},
		line_extents = extents[:],
	}

	// Above canvas top edge (in letterbox): miss even though line extent reaches y=7.
	_, hit_lb := hit_test(frame, {50, 8})
	testing.expect(t, !hit_lb)
	// Inside canvas, inside lower half of stroke band: hit.
	id, hit_in := hit_test(frame, {50, 11})
	testing.expect(t, hit_in && id == 1)

	// Scroll clip cuts the line to x in [30, 70).
	_, hit_left := hit_test(frame, {20, 50})
	testing.expect(t, !hit_left)
	id2, hit_mid := hit_test(frame, {50, 50})
	testing.expect(t, hit_mid && id2 == 2)
}
