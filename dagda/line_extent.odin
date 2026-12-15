package dagda

import "core:math"

// Logical stroke half-width of a level (zero-height) or upright (zero-width)
// .Line element in window points, before rotation (#335).
//
// Since #320, a .Line with a zero-extent side paints its stroke band rather
// than nothing. The element's own bounds stay zero on that axis so layout,
// inspect bounds, and painting are unchanged; hosts pass the logical half-width
// (stroke_width * canvas_scale / 2) in Frame.line_extents (the same way
// Frame.shadows carries shadows, #310) so hit_test and the driver's drawn,
// drawn_pixels, and capture widen the zero axis of the element's current bounds
// at query time (staying accurate when transitions or popovers move bounds
// between rebuilds). Lines with non-zero width and height never use this table.
Line_Extent :: struct {
	id:          Object_Id,
	half_across: f32,
}

@(private = "file")
line_extent_finite :: proc(v: f32) -> bool {
	return !math.is_nan(v) && !math.is_inf(v)
}

// line_extent_valid reports whether half_across is a finite, positive logical
// half-width whose full width (2 * half_across) is also finite.
line_extent_valid :: proc(half_across: f32) -> bool {
	return line_extent_finite(half_across) && half_across > 0 && line_extent_finite(half_across * 2)
}

// line_extent_of returns the resolved logical stroke half-width bound to id
// in frame, if any.
line_extent_of :: proc(frame: Frame, id: Object_Id) -> (f32, bool) {
	for entry in frame.line_extents {
		if entry.id == id && line_extent_valid(entry.half_across) {
			return entry.half_across, true
		}
	}
	return 0, false
}

// line_extent_bounds returns the logical window box (before rotation) used for
// hit-testing and driver view reporting of el: el.bounds with any zero-extent
// axis widened by its resolved half_across when el is a level or upright .Line,
// otherwise el.bounds unchanged.
line_extent_bounds :: proc(frame: Frame, el: Resolved_Element) -> Rect {
	if len(frame.line_extents) > 0 && el.kind == .Line &&
		line_extent_finite(el.bounds.x) && line_extent_finite(el.bounds.y) &&
		line_extent_finite(el.bounds.width) && line_extent_finite(el.bounds.height) &&
		el.bounds.width >= 0 && el.bounds.height >= 0 &&
		(el.bounds.width == 0 || el.bounds.height == 0) {
		if half, ok := line_extent_of(frame, el.info.id); ok {
			box := el.bounds
			if box.width == 0 {
				box.x -= half
				box.width = half * 2
			}
			if box.height == 0 {
				box.y -= half
				box.height = half * 2
			}
			if line_extent_finite(box.x) && line_extent_finite(box.y) &&
				line_extent_finite(box.width) && line_extent_finite(box.height) &&
				box.width > 0 && box.height > 0 {
				return box
			}
		}
	}
	return el.bounds
}
