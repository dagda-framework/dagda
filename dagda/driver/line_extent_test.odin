#+test
package driver

import "core:strings"
import "core:testing"
import "dagda:dagda"

@(private = "file")
LE_Fake :: struct {
	info:      View_Info,
	png:       []u8,
	last_rect: Pixel_Rect,
	calls:     int,
}

@(private = "file")
le_info :: proc(ctx: rawptr) -> (View_Info, bool) {
	return (^LE_Fake)(ctx).info, true
}

@(private = "file")
le_capture :: proc(ctx: rawptr, rect: Pixel_Rect, allocator := context.allocator) -> ([]u8, bool) {
	f := (^LE_Fake)(ctx)
	f.calls += 1
	f.last_rect = rect
	out := make([]u8, len(f.png), allocator)
	copy(out, f.png)
	return out, true
}

@(test)
test_driver_line_extent_view_tree_capture_and_hit_test :: proc(t: ^testing.T) {
	els := [?]dagda.Resolved_Element{
		{info = {id = 1, role = "line.level"}, kind = .Line, bounds = {180, 230, 100, 0}, canvas_bounds = {180, 230, 100, 0}},
		{info = {id = 2, role = "line.upright"}, kind = .Line, bounds = {400, 115, 0, 80}, canvas_bounds = {400, 115, 0, 80}},
		{info = {id = 3, role = "line.sloped"}, kind = .Line, bounds = {200, 130, 170, 70}, canvas_bounds = {200, 130, 170, 70}},
		{info = {id = 4, role = "line.unstroked"}, kind = .Line, bounds = {50, 50, 100, 0}, canvas_bounds = {50, 50, 100, 0}},
		{info = {id = 5, role = "line.edge"}, kind = .Line, bounds = {0, 0, 120, 0}, canvas_bounds = {0, 0, 120, 0}},
		{info = {id = 6, role = "line.rot"}, kind = .Line, bounds = {20, 40, 80, 0}, canvas_bounds = {20, 40, 80, 0}},
		{info = {id = 7, role = "line.odd"}, kind = .Line, bounds = {180, 270, 100, 0}, canvas_bounds = {180, 270, 100, 0}},
	}
	extents := [?]dagda.Line_Extent{
		{id = 1, bounds = {180, 228, 100, 4}},
		{id = 2, bounds = {398, 115, 4, 80}},
		// Ignored because id 3 has non-zero width and height.
		{id = 3, bounds = {0, 0, 480, 360}},
		{id = 5, bounds = {0, -3, 120, 6}},
		{id = 6, bounds = {20, 38, 80, 4}},
		{id = 7, bounds = {180, 268.5, 100, 3}},
	}
	rotations := [?]dagda.Element_Rotation{
		{id = 6, angle_degrees = 90},
	}
	frame := dagda.Frame{
		elements     = els[:],
		has_canvas   = true,
		transform    = {scale = 1, offset = {0, 0}, canvas = {480, 360}, viewport = {480, 360}},
		rotations    = rotations[:],
		line_extents = extents[:],
	}

	info_1x := View_Info{window = {480, 360}, pixel_width = 480, pixel_height = 360, frame_serial = 1}
	info_2x := View_Info{window = {480, 360}, pixel_width = 960, pixel_height = 720, frame_serial = 1}

	// Level line: stroked band at 1x and 2x.
	v1 := element_view(frame, info_1x, els[0])
	testing.expect(t, v1.visible)
	testing.expect_value(t, v1.drawn, dagda.Rect{180, 228, 100, 4})
	testing.expect_value(t, v1.drawn_pixels, Pixel_Rect{180, 228, 100, 4})

	v1_2x := element_view(frame, info_2x, els[0])
	testing.expect(t, v1_2x.visible)
	testing.expect_value(t, v1_2x.drawn, dagda.Rect{180, 228, 100, 4})
	testing.expect_value(t, v1_2x.drawn_pixels, Pixel_Rect{360, 456, 200, 8})

	// Upright line: stroked band at 1x and 2x.
	v2 := element_view(frame, info_1x, els[1])
	testing.expect(t, v2.visible)
	testing.expect_value(t, v2.drawn, dagda.Rect{398, 115, 4, 80})
	testing.expect_value(t, v2.drawn_pixels, Pixel_Rect{398, 115, 4, 80})

	// Sloped line: keeps its own bounds untouched.
	v3 := element_view(frame, info_1x, els[2])
	testing.expect(t, v3.visible)
	testing.expect_value(t, v3.drawn, dagda.Rect{200, 130, 170, 70})
	testing.expect_value(t, v3.drawn_pixels, Pixel_Rect{200, 130, 170, 70})

	// Unstroked level line (no extent): still Not_Drawn.
	v4 := element_view(frame, info_1x, els[3])
	testing.expect(t, !v4.visible)

	// Level line on top canvas edge: clipped to the half inside the canvas.
	v5 := element_view(frame, info_1x, els[4])
	testing.expect(t, v5.visible)
	testing.expect_value(t, v5.drawn, dagda.Rect{0, 0, 120, 3})
	testing.expect_value(t, v5.drawn_pixels, Pixel_Rect{0, 0, 120, 3})

	// Level line rotated 90 degrees: upright box at (58, 0, 4, 80).
	v6 := element_view(frame, info_1x, els[5])
	testing.expect(t, v6.visible)
	testing.expect_value(t, v6.drawn, dagda.Rect{58, 0, 4, 80})
	testing.expect_value(t, v6.drawn_pixels, Pixel_Rect{58, 0, 4, 80})

	// Odd stroke width (3 pt at y=270 -> 268.5..271.5): outward pixels at 1x, exact at 2x.
	v7_1x := element_view(frame, info_1x, els[6])
	testing.expect(t, v7_1x.visible)
	testing.expect_value(t, v7_1x.drawn, dagda.Rect{180, 268.5, 100, 3})
	testing.expect_value(t, v7_1x.drawn_pixels, Pixel_Rect{180, 268, 100, 4})
	v7_2x := element_view(frame, info_2x, els[6])
	testing.expect_value(t, v7_2x.drawn_pixels, Pixel_Rect{360, 537, 200, 6})

	// tree and capture through dispatch_view.
	png := [?]u8{1, 2, 3}
	fake := LE_Fake{info = info_1x, png = png[:]}
	view := View_Source{ctx = &fake, info = le_info, capture = le_capture}

	tree := dispatch_view(frame, view, `{"op":"tree"}`)
	defer delete(tree)
	testing.expect(t, strings.contains(tree, `"id":1,"role":"line.level","kind":"line","text":"","bounds":{"x":180,"y":230,"width":100,"height":0}`), tree)
	testing.expect(t, strings.contains(tree, `"drawn":{"x":180,"y":228,"width":100,"height":4},"drawn_pixels":{"x":180,"y":228,"width":100,"height":4}`), tree)
	testing.expect(t, strings.contains(tree, `"id":4,"role":"line.unstroked"`), tree)
	testing.expect(t, strings.contains(tree, `"drawn":null,"drawn_pixels":null`), tree)

	cap1 := dispatch_view(frame, view, `{"op":"capture","id":1}`)
	defer delete(cap1)
	testing.expect(t, strings.contains(cap1, `"ok":true`), cap1)
	testing.expect(t, strings.contains(cap1, `"rect":{"x":180,"y":228,"width":100,"height":4},"rect_pixels":{"x":180,"y":228,"width":100,"height":4},"width":100,"height":4`), cap1)
	testing.expect_value(t, fake.last_rect, Pixel_Rect{180, 228, 100, 4})

	cap4 := dispatch_view(frame, view, `{"op":"capture","id":4}`)
	defer delete(cap4)
	testing.expect_value(t, cap4, `{"ok":false,"error":"Not_Drawn"}`)

	// hit-test op reaches the stroked level and upright lines, misses outside.
	ht_level, _ := dispatch(frame, nil, nil, `{"op":"hit-test","x":230,"y":230}`)
	defer delete(ht_level)
	testing.expect_value(t, ht_level, `{"ok":true,"id":1}`)

	ht_upright, _ := dispatch(frame, nil, nil, `{"op":"hit-test","x":400,"y":155}`)
	defer delete(ht_upright)
	testing.expect_value(t, ht_upright, `{"ok":true,"id":2}`)

	ht_miss, _ := dispatch(frame, nil, nil, `{"op":"hit-test","x":230,"y":235}`)
	defer delete(ht_miss)
	testing.expect_value(t, ht_miss, `{"ok":true,"id":null}`)

	ht_unstroked, _ := dispatch(frame, nil, nil, `{"op":"hit-test","x":100,"y":50}`)
	defer delete(ht_unstroked)
	testing.expect_value(t, ht_unstroked, `{"ok":true,"id":null}`)
}
