package dagda

import "core:math"

// Painted extent of a level (zero-height) or upright (zero-width) .Line
// element in logical window coordinates, before rotation (#335).
//
// Since #320, a .Line with a zero-extent side paints its stroke band rather
// than nothing. The element's own bounds stay zero on that axis so layout,
// inspect bounds, and painting are unchanged; hosts pass the widened box in
// Frame.line_extents (the same way Frame.shadows carries shadows, #310) so
// hit_test and the driver's drawn, drawn_pixels, and capture report the
// stroked box. Lines with non-zero width and height never use this table.
Line_Extent :: struct {
	id:     Object_Id,
	bounds: Rect,
}

@(private = "file")
line_extent_finite :: proc(v: f32) -> bool {
	return !math.is_nan(v) && !math.is_inf(v)
}

// line_extent_valid reports whether r is a finite, positive-area rectangle.
line_extent_valid :: proc(r: Rect) -> bool {
	return line_extent_finite(r.x) && line_extent_finite(r.y) &&
		line_extent_finite(r.width) && line_extent_finite(r.height) &&
		r.width > 0 && r.height > 0
}

// line_extent_of returns the resolved painted extent bound to id in frame,
// if any.
line_extent_of :: proc(frame: Frame, id: Object_Id) -> (Rect, bool) {
	for entry in frame.line_extents {
		if entry.id == id && line_extent_valid(entry.bounds) {
			return entry.bounds, true
		}
	}
	return {}, false
}

// line_extent_bounds returns the logical window box (before rotation) used for
// hit-testing and driver view reporting of el: its resolved line extent when
// el is a level or upright .Line with one, otherwise el.bounds unchanged.
line_extent_bounds :: proc(frame: Frame, el: Resolved_Element) -> Rect {
	if len(frame.line_extents) > 0 && el.kind == .Line &&
		el.bounds.width >= 0 && el.bounds.height >= 0 &&
		(el.bounds.width == 0 || el.bounds.height == 0) {
		if ext, ok := line_extent_of(frame, el.info.id); ok {
			return ext
		}
	}
	return el.bounds
}
