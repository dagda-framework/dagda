package dagda

import "core:math"

// Scroll containers and virtualized lists (issue #154).
//
// A Scroll_Container defines a clipped scrollable viewport in canvas coordinates
// with a content_size and a list of child_ids whose declared Canvas_Element
// bounds are expressed in content coordinates (relative to the container's
// top-left corner). The host owns each container's scroll offset, clamps it to
// [0, max_offset], shifts child elements into window coordinates, clips their
// painting and hit-testing to the container viewport, and draws scrollbars.
//
// Virtualized lists build on top: the app supplies row_count and row_height
// (via Virtual_List_Spec), queries virtual_row_range() for the current scroll
// offset, and emits Canvas_Elements ONLY for the visible rows with stable
// Object_Ids.

// Virtual_Row_Lookup_Proc maps a stable offscreen Object_Id to its current
// 0-based row index in a virtualized list whose rows may be reordered,
// filtered, or inserted while preserving stable Object_Ids.
Virtual_Row_Lookup_Proc :: #type proc(user_data: rawptr, id: Object_Id) -> (row_index: int, ok: bool)

Virtual_List_Spec :: struct {
	row_count:       int,
	row_height:      f32,
	first_row_id:    Object_Id,               // fast path for fixed contiguous datasets when has_row_ids is true
	has_row_ids:     bool,
	row_index_of:    Virtual_Row_Lookup_Proc, // optional app lookup for reordered/filtered/inserted IDs (takes precedence)
	row_lookup_data: rawptr,

	// Appended in v0.18.0 (#340): variable per-row heights, bottom pinning,
	// prepend anchoring, and row index -> stable ID lookup. Zero values keep
	// the fixed-height row_height behaviour unchanged.
	row_id_of:            Virtual_Row_Id_Proc,      // optional row_index -> stable Object_Id (uses row_lookup_data)
	estimated_row_height: f32,                      // height estimate for unmeasured rows (> 0; falls back to row_height)
	row_heights:          []f32,                    // optional borrowed per-row height table (<= 0 uses estimated_row_height)
	measure_row:          Virtual_Row_Measure_Proc, // optional lazy per-row height callback
	measure_data:         rawptr,                   // user_data for measure_row (falls back to row_lookup_data if nil)
	pin_to_bottom:        bool,                     // keep pinned to bottom on append when at bottom
	anchor_on_prepend:    bool,                     // keep first visible row at same screen y when rows are prepended
}

Virtual_Row_Range :: struct {
	first:        int, // first visible row index (inclusive)
	count:        int, // number of rows to build (0 when empty)
	total_height: f32, // row_count * row_height
}

Scroll_Container :: struct {
	id:           Object_Id,
	role:         string, // optional semantic role (defaults to "scroll")
	viewport:     Rect,   // canvas coordinates; zero-size falls back to element[id].canvas_bounds if present
	content_size: Size,   // scrollable content dimensions in canvas coordinates
	child_ids:    []Object_Id,
	virtual_list: Virtual_List_Spec,
	// Appended in v0.20.0 (#409): optional ID of another Scroll_Container that
	// receives wheel events arriving over this container's viewport (e.g. a
	// pinned clip-only line-number gutter forwarding wheel input to its code
	// pane). nil (the zero value) scrolls this container itself.
	wheel_target: Maybe(Object_Id),
}

Resolved_Scroll_Container :: struct {
	id:              Object_Id,
	role:            string,
	viewport_canvas: Rect,
	viewport_window: Rect, // container viewport in logical window coords (clipped to fitted canvas)
	content_size:    Size,
	offset:          Point, // clamped host-owned offset in content/canvas coords
	max_offset:      Point,
	virtual_list:    Virtual_List_Spec,
	visible_rows:    Virtual_Row_Range,

	// Appended in v0.18.0 (#340): bottom-pin state and strict (overscan=0)
	// visible row IDs reported by the driver.
	pinned:               bool,
	first_visible_row_id: Object_Id,
	last_visible_row_id:  Object_Id,
	has_visible_row_ids:  bool,

	// Appended in v0.20.0 (#409): forwarded wheel target from Scroll_Container.
	wheel_target: Maybe(Object_Id),
}

scroll_finite :: proc(v: f32) -> bool {
	return !math.is_nan(v) && !math.is_inf(v)
}

scroll_max_offset :: proc(content: Size, viewport: Size) -> Point {
	cw := scroll_finite(content.width) ? max(content.width, 0) : 0
	ch := scroll_finite(content.height) ? max(content.height, 0) : 0
	vw := scroll_finite(viewport.width) ? max(viewport.width, 0) : 0
	vh := scroll_finite(viewport.height) ? max(viewport.height, 0) : 0
	return {
		x = max(cw - vw, 0),
		y = max(ch - vh, 0),
	}
}

scroll_clamp_offset :: proc(offset: Point, content: Size, viewport: Size) -> Point {
	mx := scroll_max_offset(content, viewport)
	ox := scroll_finite(offset.x) ? offset.x : 0
	oy := scroll_finite(offset.y) ? offset.y : 0
	return {
		x = clamp(ox, 0, mx.x),
		y = clamp(oy, 0, mx.y),
	}
}

// scroll_offset_for_rect returns the minimal clamped scroll offset that brings
// target (in content coordinates) into view inside a viewport of viewport_size.
// If target is already fully visible, current (clamped) is returned unchanged.
// If target is larger than the viewport along an axis, its leading edge aligns
// with the viewport's leading edge.
scroll_offset_for_rect :: proc(current: Point, target: Rect, viewport_size: Size, content_size: Size) -> Point {
	out := scroll_clamp_offset(current, content_size, viewport_size)
	if viewport_size.width > 0 && target.width >= 0 {
		if target.x < out.x {
			out.x = target.x
		} else if target.x + target.width > out.x + viewport_size.width {
			out.x = target.x + target.width - viewport_size.width
			if target.x < out.x {
				out.x = target.x
			}
		}
	}
	if viewport_size.height > 0 && target.height >= 0 {
		if target.y < out.y {
			out.y = target.y
		} else if target.y + target.height > out.y + viewport_size.height {
			out.y = target.y + target.height - viewport_size.height
			if target.y < out.y {
				out.y = target.y
			}
		}
	}
	return scroll_clamp_offset(out, content_size, viewport_size)
}

// virtual_row_range computes the contiguous slice of row indices visible in
// [offset_y, offset_y + viewport_height) with optional overscan rows on each
// side. Pure and allocation-free so builders can emit only visible rows.
virtual_row_range :: proc(
	offset_y: f32,
	viewport_height: f32,
	row_count: int,
	row_height: f32,
	overscan: int = 1,
) -> Virtual_Row_Range {
	if row_count <= 0 || !scroll_finite(row_height) || row_height <= 0 {
		return {}
	}
	total_h := f32(row_count) * row_height
	if !scroll_finite(viewport_height) || viewport_height <= 0 {
		return {total_height = total_h}
	}
	oy := scroll_finite(offset_y) ? clamp(offset_y, 0, max(total_h - viewport_height, 0)) : 0
	pad := max(overscan, 0)
	first := int(math.floor(oy / row_height)) - pad
	if first < 0 {
		first = 0
	}
	last_excl := int(math.ceil((oy + viewport_height) / row_height)) + pad
	if last_excl > row_count {
		last_excl = row_count
	}
	if last_excl <= first {
		return {first = first, count = 0, total_height = total_h}
	}
	return {
		first        = first,
		count        = last_excl - first,
		total_height = total_h,
	}
}

// virtual_row_index_for_id maps a stable row Object_Id back to its current
// 0-based row index. When spec.row_index_of is provided (supporting reorder,
// filter, and insert with noncontiguous stable IDs), it takes precedence;
// otherwise, when spec.has_row_ids is true, it uses the contiguous fast path
// [first_row_id, first_row_id + row_count).
virtual_row_index_for_id :: proc(spec: Virtual_List_Spec, id: Object_Id) -> (index: int, ok: bool) {
	if spec.row_count <= 0 || (spec.row_height <= 0 && !virtual_list_is_variable(spec)) {
		return 0, false
	}
	if spec.row_index_of != nil {
		idx, found := spec.row_index_of(spec.row_lookup_data, id)
		if !found || idx < 0 || idx >= spec.row_count {
			return 0, false
		}
		return idx, true
	}
	if !spec.has_row_ids {
		return 0, false
	}
	base := u64(spec.first_row_id)
	raw := u64(id)
	if raw < base {
		return 0, false
	}
	delta := raw - base
	if delta >= u64(spec.row_count) {
		return 0, false
	}
	return int(delta), true
}

// scroll_container_of looks up a resolved scroll container by ID in frame.
scroll_container_of :: proc(frame: Frame, id: Object_Id) -> (Resolved_Scroll_Container, bool) {
	for sc in frame.scroll_containers {
		if sc.id == id {
			return sc, true
		}
	}
	return {}, false
}
