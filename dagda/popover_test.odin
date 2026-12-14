#+test
package dagda

import "core:testing"

// #346: popover placement flips to the side with room and shifts to stay
// inside the area.
@(test)
test_popover_place :: proc(t: ^testing.T) {
	area := Rect{0, 0, 400, 300}
	// Below fits: under the anchor, left-aligned with it.
	r, side := popover_place(area, {50, 40, 100, 20}, {120, 80}, .Below, 2)
	testing.expect_value(t, r, Rect{50, 62, 120, 80})
	testing.expect_value(t, side, Popover_Side.Below)
	// Not enough room below, more above: flips above.
	r, side = popover_place(area, {50, 250, 100, 20}, {120, 80}, .Below, 2)
	testing.expect_value(t, r, Rect{50, 168, 120, 80})
	testing.expect_value(t, side, Popover_Side.Above)
	// Above without room flips below.
	r, side = popover_place(area, {50, 10, 100, 20}, {120, 80}, .Above, 2)
	testing.expect_value(t, side, Popover_Side.Below)
	testing.expect_value(t, r.y, f32(32))
	// Near the right edge it shifts left to stay inside.
	r, _ = popover_place(area, {350, 40, 10, 20}, {120, 80}, .Below, 2)
	testing.expect_value(t, r.x, f32(280))
	// Right flips left; vertical shift keeps it inside.
	r, side = popover_place(area, {330, 280, 40, 10}, {100, 60}, .Right, 2)
	testing.expect_value(t, side, Popover_Side.Left)
	testing.expect_value(t, r, Rect{228, 240, 100, 60})
	// Neither side fits: the larger side, clamped; too large is cut to the area.
	r, side = popover_place(area, {0, 100, 10, 10}, {500, 400}, .Below, 2)
	testing.expect_value(t, r, Rect{0, 0, 400, 300})
	testing.expect_value(t, side, Popover_Side.Below)
	// An offset area (a fitted canvas) is respected.
	r, _ = popover_place({100, 50, 200, 200}, {90, 40, 0, 0}, {50, 50}, .Below, 2)
	testing.expect_value(t, r, Rect{100, 50, 50, 50})
}
