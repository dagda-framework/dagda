package sdlhost

import "dagda:dagda"

// Host-side variable-height virtual lists, bottom pinning, prepend anchoring,
// and aligned jump-to-row (issue #340).
//
// Plain fixed-height virtual lists (measure_row == nil, len(row_heights) == 0,
// pin_to_bottom == false, anchor_on_prepend == false) never enter this path and
// incur zero per-frame work or allocations.

SCROLL_PIN_EPSILON      :: f64(1.0)
VLIST_MEASURE_MAX_ITERS :: 8

@(private = "package")
vlist_uses_extended_state :: proc(spec: dagda.Virtual_List_Spec) -> bool {
	return dagda.virtual_list_is_variable(spec) || spec.pin_to_bottom || spec.anchor_on_prepend
}

@(private = "file")
vlist_measure_at :: proc(spec: dagda.Virtual_List_Spec, row: int) -> (h: f32, ok: bool) {
	if row < 0 || row >= spec.row_count {
		return 0, false
	}
	if row < len(spec.row_heights) {
		th := spec.row_heights[row]
		if dagda.scroll_finite(th) && th > 0 {
			return th, true
		}
	}
	if spec.measure_row != nil {
		rid, _ := dagda.virtual_row_id_for_index(spec, row)
		mdata := spec.measure_data != nil ? spec.measure_data : spec.row_lookup_data
		mh, mok := spec.measure_row(mdata, row, rid)
		if mok && dagda.scroll_finite(mh) && mh > 0 {
			return mh, true
		}
	}
	return 0, false
}

@(private = "package")
vlist_row_y_f64 :: proc(e: ^Scroll_Offset_Entry, spec: dagda.Virtual_List_Spec, row: int) -> f64 {
	if e != nil && e.vlist_variable && e.vlist_initialized {
		return dagda.virtual_heights_row_y(&e.heights, row)
	}
	return f64(row) * f64(dagda.virtual_list_estimated_height(spec))
}

@(private = "package")
vlist_row_height_f64 :: proc(e: ^Scroll_Offset_Entry, spec: dagda.Virtual_List_Spec, row: int) -> f64 {
	if e != nil && e.vlist_variable && e.vlist_initialized {
		return dagda.virtual_heights_row_height(&e.heights, row)
	}
	return f64(dagda.virtual_list_estimated_height(spec))
}

@(private = "package")
vlist_total_height_f64 :: proc(e: ^Scroll_Offset_Entry, spec: dagda.Virtual_List_Spec) -> f64 {
	if e != nil && e.vlist_variable && e.vlist_initialized {
		return dagda.virtual_heights_total(&e.heights)
	}
	return f64(spec.row_count) * f64(dagda.virtual_list_estimated_height(spec))
}

@(private = "package")
vlist_visible_range_entry :: proc(
	e: ^Scroll_Offset_Entry,
	spec: dagda.Virtual_List_Spec,
	offset_y: f64,
	vp_h: f64,
	overscan: int,
) -> dagda.Virtual_Row_Range {
	if e != nil && e.vlist_variable && e.vlist_initialized {
		return dagda.virtual_heights_visible_range(&e.heights, offset_y, vp_h, overscan)
	}
	return dagda.virtual_row_range(f32(offset_y), f32(vp_h), spec.row_count, dagda.virtual_list_estimated_height(spec), overscan)
}

@(private = "package")
vlist_sync_structure :: proc(e: ^Scroll_Offset_Entry, spec: dagda.Virtual_List_Spec, vp_h: f64) {
	est := dagda.virtual_list_estimated_height(spec)
	if est <= 0 {
		est = 32
	}
	is_var := dagda.virtual_list_is_variable(spec)

	if !e.vlist_initialized || e.vlist_variable != is_var || (is_var && e.last_estimated != est) {
		first_time := !e.vlist_initialized
		e.vlist_variable = is_var
		e.last_estimated = est
		if is_var {
			dagda.virtual_heights_reset(&e.heights, spec.row_count, est)
		} else {
			dagda.virtual_heights_destroy(&e.heights)
		}
		e.last_row_count = spec.row_count
		e.vlist_initialized = true
		total := vlist_total_height_f64(e, spec)
		max_y := max(total - max(vp_h, 0), 0)
		if first_time && spec.pin_to_bottom && !e.has_explicit_offset {
			e.pinned = true
			e.offset_y_f64 = max_y
		} else if spec.pin_to_bottom {
			e.offset_y_f64 = clamp(e.offset_y_f64, 0, max_y)
			e.pinned = e.offset_y_f64 >= max_y - SCROLL_PIN_EPSILON
		} else {
			e.pinned = false
			e.offset_y_f64 = clamp(e.offset_y_f64, 0, max_y)
		}
		e.offset.y = f32(e.offset_y_f64)
		return
	}

	if !spec.pin_to_bottom {
		e.pinned = false
	}

	old_count := e.last_row_count
	new_count := spec.row_count

	// Detect structural mutations (prepend / append / truncate / reset) in O(1)
	// by checking where the previous row 0's stable ID sits now.
	prepended := 0
	old_first_at_0 := old_count == 0 || !e.has_first_row_id
	if old_count > 0 && new_count > 0 && e.has_first_row_id {
		if idx, ok := dagda.virtual_row_index_for_id(spec, e.first_row_id_prev); ok {
			if idx == 0 {
				old_first_at_0 = true
			} else if idx > 0 {
				prepended = idx
			}
		}
	}

	if new_count <= 0 {
		if is_var {
			dagda.virtual_heights_reset(&e.heights, 0, est)
		}
		e.offset_y_f64 = 0
		e.offset.y = 0
		if spec.pin_to_bottom {
			e.pinned = true
		}
		e.last_row_count = 0
		return
	}

	if prepended > 0 {
		if is_var {
			dagda.virtual_heights_prepend(&e.heights, prepended)
			cur_n := dagda.virtual_heights_count(&e.heights)
			if cur_n < new_count {
				dagda.virtual_heights_append(&e.heights, new_count - cur_n)
			} else if cur_n > new_count {
				dagda.virtual_heights_truncate(&e.heights, new_count)
			}
		}
		total := vlist_total_height_f64(e, spec)
		max_y := max(total - max(vp_h, 0), 0)
		if spec.pin_to_bottom && e.pinned {
			e.offset_y_f64 = max_y
		} else if spec.anchor_on_prepend && e.has_anchor {
			if new_anchor_idx, ok_a := dagda.virtual_row_index_for_id(spec, e.anchor_id); ok_a {
				ay := vlist_row_y_f64(e, spec, new_anchor_idx)
				e.offset_y_f64 = clamp(ay - e.anchor_screen_y, 0, max_y)
				e.anchor_row_idx = new_anchor_idx
			} else {
				e.offset_y_f64 = clamp(e.offset_y_f64, 0, max_y)
			}
		} else {
			e.offset_y_f64 = clamp(e.offset_y_f64, 0, max_y)
		}
	} else if old_first_at_0 {
		if new_count > old_count {
			if is_var {
				dagda.virtual_heights_append(&e.heights, new_count - old_count)
			}
		} else if new_count < old_count {
			if is_var {
				dagda.virtual_heights_truncate(&e.heights, new_count)
			}
		}
		total := vlist_total_height_f64(e, spec)
		max_y := max(total - max(vp_h, 0), 0)
		if spec.pin_to_bottom && e.pinned {
			e.offset_y_f64 = max_y
		} else {
			e.offset_y_f64 = clamp(e.offset_y_f64, 0, max_y)
		}
	} else {
		// Old row 0 is no longer present (reset, filter, or top trim).
		if is_var {
			dagda.virtual_heights_reset(&e.heights, new_count, est)
		}
		total := vlist_total_height_f64(e, spec)
		max_y := max(total - max(vp_h, 0), 0)
		if spec.pin_to_bottom && e.pinned {
			e.offset_y_f64 = max_y
		} else if spec.anchor_on_prepend && e.has_anchor {
			if new_anchor_idx, ok_a := dagda.virtual_row_index_for_id(spec, e.anchor_id); ok_a {
				ay := vlist_row_y_f64(e, spec, new_anchor_idx)
				e.offset_y_f64 = clamp(ay - e.anchor_screen_y, 0, max_y)
				e.anchor_row_idx = new_anchor_idx
			} else {
				e.offset_y_f64 = clamp(e.offset_y_f64, 0, max_y)
			}
		} else {
			e.offset_y_f64 = clamp(e.offset_y_f64, 0, max_y)
		}
	}

	e.last_row_count = new_count
	e.offset.y = f32(e.offset_y_f64)
}

@(private = "package")
vlist_measure_and_compensate :: proc(e: ^Scroll_Offset_Entry, spec: dagda.Virtual_List_Spec, vp_h: f64, overscan: int) {
	if !e.vlist_variable || !e.vlist_initialized || spec.row_count <= 0 || vp_h <= 0 {
		return
	}
	has_table := len(spec.row_heights) > 0
	has_cb := spec.measure_row != nil
	if !has_table && !has_cb {
		return
	}

	initial_vis := dagda.virtual_heights_visible_range(&e.heights, e.offset_y_f64, vp_h, overscan)
	strict_initial := dagda.virtual_heights_visible_range(&e.heights, e.offset_y_f64, vp_h, 0)
	anchor_row := strict_initial.first
	if !e.pinned && !e.pending_jump && e.has_anchor && e.offset_y_f64 > 0 {
		if e.anchor_row_idx >= initial_vis.first && e.anchor_row_idx <= initial_vis.first + initial_vis.count + 4 {
			anchor_row = e.anchor_row_idx
		}
	}

	for _ in 0 ..< VLIST_MEASURE_MAX_ITERS {
		vis := dagda.virtual_heights_visible_range(&e.heights, e.offset_y_f64, vp_h, overscan)
		if vis.count <= 0 {
			break
		}
		any_changed := false
		anchor_shift: f64 = 0
		for i in 0 ..< vis.count {
			row := vis.first + i
			already := dagda.virtual_heights_is_measured(&e.heights, row)
			if already && !has_table {
				continue
			}
			h_meas: f32
			h_ok: bool
			if has_table && row < len(spec.row_heights) && dagda.scroll_finite(spec.row_heights[row]) && spec.row_heights[row] > 0 {
				h_meas, h_ok = spec.row_heights[row], true
			} else if !already && has_cb {
				h_meas, h_ok = vlist_measure_at(spec, row)
			}
			if !h_ok {
				continue
			}
			diff, changed := dagda.virtual_heights_set_height(&e.heights, row, h_meas)
			if changed {
				any_changed = true
				if !e.pinned && row < anchor_row {
					anchor_shift += diff
				}
			}
		}

		total := dagda.virtual_heights_total(&e.heights)
		max_y := max(total - vp_h, 0)
		if e.pinned && spec.pin_to_bottom {
			e.offset_y_f64 = max_y
		} else if anchor_shift != 0 {
			e.offset_y_f64 = clamp(e.offset_y_f64 + anchor_shift, 0, max_y)
		} else {
			e.offset_y_f64 = clamp(e.offset_y_f64, 0, max_y)
		}
		if !any_changed {
			break
		}
	}

	// If the user scrolled down and reached the bottom after measurement, re-pin.
	if spec.pin_to_bottom && e.user_scrolled && e.scroll_delta_y >= 0 {
		total := dagda.virtual_heights_total(&e.heights)
		max_y := max(total - vp_h, 0)
		if e.offset_y_f64 >= max_y - SCROLL_PIN_EPSILON {
			e.pinned = true
			e.offset_y_f64 = max_y
		}
	}
	e.offset.y = f32(e.offset_y_f64)
}

@(private = "package")
vlist_record_anchor :: proc(e: ^Scroll_Offset_Entry, spec: dagda.Virtual_List_Spec, vp_h: f64) {
	e.offset.y = f32(e.offset_y_f64)
	if spec.row_count > 0 {
		e.first_row_id_prev, e.has_first_row_id = dagda.virtual_row_id_for_index(spec, 0)
		e.last_row_id_prev, e.has_last_row_id = dagda.virtual_row_id_for_index(spec, spec.row_count - 1)
	} else {
		e.has_first_row_id = false
		e.has_last_row_id = false
	}

	strict := vlist_visible_range_entry(e, spec, e.offset_y_f64, vp_h, 0)
	if strict.count > 0 {
		aid, aok := dagda.virtual_row_id_for_index(spec, strict.first)
		e.anchor_row_idx = strict.first
		e.anchor_screen_y = vlist_row_y_f64(e, spec, strict.first) - e.offset_y_f64
		e.anchor_id = aid
		e.has_anchor = aok
	} else {
		e.has_anchor = false
	}
	e.user_scrolled = false
	e.scroll_delta_y = 0
	e.pending_jump = false
}

@(private = "package")
vlist_sync_and_measure :: proc(e: ^Scroll_Offset_Entry, spec: dagda.Virtual_List_Spec, vp_h: f64, overscan: int) -> dagda.Virtual_Row_Range {
	vlist_sync_structure(e, spec, vp_h)
	vlist_measure_and_compensate(e, spec, vp_h, overscan)
	vlist_record_anchor(e, spec, vp_h)
	return vlist_visible_range_entry(e, spec, e.offset_y_f64, vp_h, overscan)
}

// scroll_virtual_rows synchronizes variable-height measurements, bottom
// pinning, and prepend anchoring for container_id and returns the visible row
// range (with overscan). Safe to call from App.canvas / App.view builders.
// When called outside a running host (e.g. initial sizing before sdlhost.run),
// returns the fixed-estimate range starting at offset 0.
scroll_virtual_rows :: proc(
	container_id: dagda.Object_Id,
	viewport_height: f32,
	spec: dagda.Virtual_List_Spec,
	overscan: int = 1,
) -> dagda.Virtual_Row_Range {
	h := dispatch_host
	if h == nil {
		est := dagda.virtual_list_estimated_height(spec)
		return dagda.virtual_row_range(0, viewport_height, spec.row_count, est, overscan)
	}
	if !vlist_uses_extended_state(spec) {
		off, _ := scroll_get_raw_offset(&h.scroll, container_id)
		return dagda.virtual_row_range(off.y, viewport_height, spec.row_count, spec.row_height, overscan)
	}
	e := scroll_ensure_entry(&h.scroll, container_id)
	vis := vlist_sync_and_measure(e, spec, f64(viewport_height), overscan)
	e.vlist_synced_in_builder = true
	return vis
}

// scroll_row_metrics returns the content-space top Y and height of `row` in
// container_id. Safe to call from App.canvas / App.view builders after
// scroll_virtual_rows. Outside a host, falls back to fallback_height.
scroll_row_metrics :: proc(
	container_id: dagda.Object_Id,
	row: int,
	fallback_height: f32 = 0,
) -> (y: f32, height: f32) {
	h := dispatch_host
	if h != nil {
		if e := scroll_find_entry(&h.scroll, container_id); e != nil && e.vlist_initialized {
			if e.vlist_variable {
				return f32(dagda.virtual_heights_row_y(&e.heights, row)),
					f32(dagda.virtual_heights_row_height(&e.heights, row))
			}
			rh := e.last_estimated > 0 ? e.last_estimated : fallback_height
			return f32(row) * rh, rh
		}
	}
	return f32(row) * fallback_height, fallback_height
}

// scroll_is_pinned reports whether container_id is currently pinned to the
// bottom. Safe to call from builders and host callbacks.
scroll_is_pinned :: proc(container_id: dagda.Object_Id) -> bool {
	h := dispatch_host
	if h == nil {
		return false
	}
	if e := scroll_find_entry(&h.scroll, container_id); e != nil {
		return e.pinned
	}
	return false
}

// scroll_pin_to_bottom scrolls container_id to the bottom and engages bottom
// pinning (when the container's Virtual_List_Spec sets pin_to_bottom).
// Permitted from host callbacks (not inside builders).
scroll_pin_to_bottom :: proc(container_id: dagda.Object_Id) -> bool {
	h := dispatch_host
	if h == nil || dispatch_in_builder {
		return false
	}
	return host_scroll_pin_to_bottom(h, container_id)
}

@(private = "package")
host_scroll_pin_to_bottom :: proc(h: ^Host, container_id: dagda.Object_Id) -> bool {
	sc, ok := dagda.scroll_container_of(h.frame, container_id)
	if !ok {
		return false
	}
	e := scroll_ensure_entry(&h.scroll, container_id)
	prev_y := e.offset_y_f64
	prev_pinned := e.pinned
	vp_h := f64(sc.viewport_canvas.height)

	if sc.virtual_list.pin_to_bottom {
		e.pinned = true
	}
	if dagda.virtual_list_is_variable(sc.virtual_list) && e.vlist_initialized {
		total := dagda.virtual_heights_total(&e.heights)
		e.offset_y_f64 = max(total - vp_h, 0)
		vlist_measure_and_compensate(e, sc.virtual_list, vp_h, 1)
		total = dagda.virtual_heights_total(&e.heights)
		e.offset_y_f64 = max(total - vp_h, 0)
		e.offset.y = f32(e.offset_y_f64)
		e.has_explicit_offset = true
		vlist_record_anchor(e, sc.virtual_list, vp_h)
		return e.offset_y_f64 != prev_y || e.pinned != prev_pinned
	}
	max_y := f64(sc.max_offset.y)
	e.offset_y_f64 = max_y
	e.offset.y = f32(max_y)
	e.has_explicit_offset = true
	return e.offset_y_f64 != prev_y || e.pinned != prev_pinned
}

// scroll_to_row scrolls container_id to 0-based row_index with alignment
// (Nearest, Top, Center, Bottom). Permitted from host callbacks.
scroll_to_row :: proc(
	container_id: dagda.Object_Id,
	row_index: int,
	align: dagda.Scroll_Align = .Nearest,
) -> bool {
	h := dispatch_host
	if h == nil || dispatch_in_builder {
		return false
	}
	return host_scroll_to_virtual_row(h, container_id, row_index, align)
}

// scroll_to_row_id scrolls container_id to the row identified by stable row_id
// with alignment (Nearest, Top, Center, Bottom). Permitted from host callbacks.
scroll_to_row_id :: proc(
	container_id: dagda.Object_Id,
	row_id: dagda.Object_Id,
	align: dagda.Scroll_Align = .Nearest,
) -> bool {
	h := dispatch_host
	if h == nil || dispatch_in_builder {
		return false
	}
	sc, ok := dagda.scroll_container_of(h.frame, container_id)
	if !ok {
		return false
	}
	row_idx, ok_row := dagda.virtual_row_index_for_id(sc.virtual_list, row_id)
	if !ok_row {
		return false
	}
	return host_scroll_to_virtual_row(h, container_id, row_idx, align)
}

@(private = "package")
host_scroll_to_virtual_row :: proc(
	h: ^Host,
	container_id: dagda.Object_Id,
	row_idx: int,
	align: dagda.Scroll_Align,
) -> bool {
	sc, ok := dagda.scroll_container_of(h.frame, container_id)
	if !ok {
		return false
	}
	spec := sc.virtual_list
	if row_idx < 0 || row_idx >= spec.row_count {
		return false
	}
	vp_h := f64(sc.viewport_canvas.height)
	if vp_h <= 0 {
		return false
	}

	e := scroll_ensure_entry(&h.scroll, container_id)
	prev_y := e.offset_y_f64

	if dagda.virtual_list_is_variable(spec) {
		if !e.vlist_initialized {
			vlist_sync_structure(e, spec, vp_h)
		}
		if h_m, ok_m := vlist_measure_at(spec, row_idx); ok_m {
			_, _ = dagda.virtual_heights_set_height(&e.heights, row_idx, h_m)
		}
		target_y := e.offset_y_f64
		for _ in 0 ..< VLIST_MEASURE_MAX_ITERS {
			ry := dagda.virtual_heights_row_y(&e.heights, row_idx)
			rh := dagda.virtual_heights_row_height(&e.heights, row_idx)
			total := dagda.virtual_heights_total(&e.heights)
			target_y = dagda.scroll_offset_for_span(e.offset_y_f64, ry, rh, vp_h, total, align)

			vis := dagda.virtual_heights_visible_range(&e.heights, target_y, vp_h, 1)
			any_changed := false
			for i in 0 ..< vis.count {
				r := vis.first + i
				if dagda.virtual_heights_is_measured(&e.heights, r) && len(spec.row_heights) == 0 {
					continue
				}
				if hm, hok := vlist_measure_at(spec, r); hok {
					if _, ch := dagda.virtual_heights_set_height(&e.heights, r, hm); ch {
						any_changed = true
					}
				}
			}
			if !any_changed {
				break
			}
		}
		ry := dagda.virtual_heights_row_y(&e.heights, row_idx)
		rh := dagda.virtual_heights_row_height(&e.heights, row_idx)
		total := dagda.virtual_heights_total(&e.heights)
		target_y = dagda.scroll_offset_for_span(e.offset_y_f64, ry, rh, vp_h, total, align)

		e.offset_y_f64 = target_y
		e.offset.y = f32(target_y)
		e.has_explicit_offset = true
		if spec.pin_to_bottom {
			max_y := max(total - vp_h, 0)
			e.pinned = target_y >= max_y - SCROLL_PIN_EPSILON
		} else {
			e.pinned = false
		}
		vlist_record_anchor(e, spec, vp_h)
		e.pending_jump = true
		return e.offset_y_f64 != prev_y
	}

	rh := f64(spec.row_height)
	if rh <= 0 {
		return false
	}
	total := max(f64(sc.content_size.height), f64(spec.row_count) * rh)
	target_y := dagda.scroll_offset_for_span(f64(e.offset.y), f64(row_idx) * rh, rh, vp_h, total, align)
	e.offset_y_f64 = target_y
	e.offset.y = f32(target_y)
	e.has_explicit_offset = true
	if spec.pin_to_bottom {
		max_y := max(total - vp_h, 0)
		e.pinned = target_y >= max_y - SCROLL_PIN_EPSILON
	} else {
		e.pinned = false
	}
	return e.offset_y_f64 != prev_y
}

// scroll_notify_prepend notifies the host that `count` rows were inserted at
// the top of container_id. Optional when Virtual_List_Spec supplies stable IDs
// (row_id_of / has_row_ids + row_index_of), which auto-detect prepends; useful
// when a container uses only a row_heights table without row ID callbacks.
scroll_notify_prepend :: proc(container_id: dagda.Object_Id, count: int) {
	h := dispatch_host
	if h == nil || count <= 0 {
		return
	}
	e := scroll_find_entry(&h.scroll, container_id)
	if e == nil || !e.vlist_initialized {
		return
	}
	if e.vlist_variable {
		dagda.virtual_heights_prepend(&e.heights, count)
	}
	e.last_row_count += count
	e.has_first_row_id = false
	if e.has_anchor {
		e.anchor_row_idx += count
	}
	if !e.pinned {
		est := e.vlist_variable ? e.heights.estimated : f64(e.last_estimated)
		e.offset_y_f64 += f64(count) * est
		e.offset.y = f32(e.offset_y_f64)
	}
}

// scroll_notify_append notifies the host that `count` rows were appended at
// the bottom of container_id (optional when stable IDs are supplied).
scroll_notify_append :: proc(container_id: dagda.Object_Id, count: int) {
	h := dispatch_host
	if h == nil || count <= 0 {
		return
	}
	e := scroll_find_entry(&h.scroll, container_id)
	if e == nil || !e.vlist_initialized {
		return
	}
	if e.vlist_variable {
		dagda.virtual_heights_append(&e.heights, count)
	}
	e.last_row_count += count
}

// scroll_invalidate_row clears the cached measured height of `row` in
// container_id so measure_row will re-measure it on the next rebuild (e.g.
// after an edited message changes height).
scroll_invalidate_row :: proc(container_id: dagda.Object_Id, row: int) {
	h := dispatch_host
	if h == nil || row < 0 {
		return
	}
	e := scroll_find_entry(&h.scroll, container_id)
	if e == nil || !e.vlist_initialized || !e.vlist_variable {
		return
	}
	_, _ = dagda.virtual_heights_clear_height(&e.heights, row)
}

// scroll_invalidate_all clears all cached measured heights in container_id
// (e.g. when a resize changes line wrapping across every row).
scroll_invalidate_all :: proc(container_id: dagda.Object_Id) {
	h := dispatch_host
	if h == nil {
		return
	}
	e := scroll_find_entry(&h.scroll, container_id)
	if e == nil || !e.vlist_initialized || !e.vlist_variable {
		return
	}
	dagda.virtual_heights_reset(&e.heights, e.last_row_count, e.last_estimated)
}
