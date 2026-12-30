package sdlhost

import "core:fmt"
import "core:os"
import "dagda:dagda"

// Moving the frame instead of rebuilding it (#506). A scroll changes only
// where a container's children sit, so when nothing else in the frame
// depends on the offset the host places the children again from their
// content rects (Scroll_Child_Place) with the arithmetic a rebuild uses,
// and skips the builder and every resolver. A frame it cannot move this way
// is rebuilt as before.
//
// DAGDA_SCROLL_CHECK=1 rebuilds after every move as well and prints each
// element whose place differs.

// Test-only slowdown injection for perf/tests/test_check_budgets.py (#172).
// Compiled out completely when unset (zero instructions, zero bytes).
@(private = "package")
PERF_TEST_SLOWDOWN :: #config(DAGDA_PERF_TEST_SLOWDOWN, false)

// host_scroll_refresh shows the offsets the scroll entries now hold: it
// moves the frame when it can and rebuilds it otherwise. Returns false only
// if a rebuild failed.
@(private = "package")
host_scroll_refresh :: proc(h: ^Host) -> bool {
	when PERF_TEST_SLOWDOWN {
		return host_rebuild_frame(h)
	} else {
		if scroll_move_frame(h) {
			perf_note_scroll_move(h)
			if scroll_check_enabled() {
				return scroll_check_move(h)
			}
			return true
		}
		return host_rebuild_frame(h)
	}
}

@(private = "file")
scroll_check_state: struct {
	read, on, announced: bool,
}

@(private = "file")
scroll_check_enabled :: proc() -> bool {
	if !scroll_check_state.read {
		scroll_check_state.read = true
		v := os.get_env("DAGDA_SCROLL_CHECK", context.temp_allocator)
		scroll_check_state.on = v == "1"
	}
	return scroll_check_state.on
}

// scroll_move_blocked reports why no container can be moved in this frame:
// state a move would leave behind (popovers, menus, transitions, tooltips,
// inline links and images, text paths, zoom). "" when moves are possible.
@(private = "package")
scroll_move_blocked :: proc(h: ^Host) -> string {
	switch {
	case h.frame.has_zoom:                                   return "zoom"
	case h.popover.shown || h.popover.has_tail:              return "popover"
	case menu_is_open(&h.menu):                              return "menu"
	case control_popup_is_open(h):                           return "popup"
	case transition_has_active(&h.transitions):              return "transition"
	case h.tooltip.has_target || h.tooltip.visible:          return "tooltip"
	case len(h.inline_text.text_links) > 0:                  return "text links"
	case len(h.inline_text.inline_images) > 0:               return "inline images"
	case len(h.app.text_paths) > 0:                          return "text paths"
	case h.label_sel.dragging:                               return "label selection"
	case len(h.scroll.child_ranges) != len(h.frame.scroll_containers): return "stale places"
	}
	return ""
}

// scroll_container_movable reports whether container i of the frame can be
// moved: not a virtual list (its builder makes only the visible rows), not
// read by the builder, holding no other scroll container and no focused
// text field, and with every child still where the rebuild left it.
@(private = "file")
scroll_container_movable :: proc(h: ^Host, i: int, e: ^Scroll_Offset_Entry) -> bool {
	sc := h.frame.scroll_containers[i]
	if sc.virtual_list.row_count > 0 || vlist_uses_extended_state(sc.virtual_list) {
		return false
	}
	if e.read_gen == h.scroll.build_gen {
		return false
	}
	for other, j in h.frame.scroll_containers {
		if j == i {
			continue
		}
		if el, found := host_find_element(h, other.id); found && el.scroll_container_id == sc.id {
			return false
		}
	}
	if h.text_edit.focused {
		if el, found := host_find_element(h, h.text_edit.active_id); found && el.scroll_container_id == sc.id {
			return false
		}
	}
	r := h.scroll.child_ranges[i]
	if r[0] < 0 || r[1] > len(h.scroll.child_places) || r[0] > r[1] {
		return false
	}
	for p in h.scroll.child_places[r[0]:r[1]] {
		if p.index < 0 || p.index >= len(h.frame.elements) || h.frame.elements[p.index].info.id != p.id {
			return false
		}
	}
	return true
}

// scroll_move_target is where container sc's children belong now: the
// entry's offset clamped as a rebuild clamps it, and the overscroll.
@(private = "file")
scroll_move_target :: proc(h: ^Host, sc: dagda.Resolved_Scroll_Container, e: ^Scroll_Offset_Entry) -> (offset, over: dagda.Point) {
	raw, _ := scroll_get_raw_offset(&h.scroll, sc.id)
	vp_size := dagda.Size{sc.viewport_canvas.width, sc.viewport_canvas.height}
	offset = dagda.scroll_clamp_offset(raw, sc.content_size, vp_size)
	over = {f32(e.physics.x.overscroll), f32(e.physics.y.overscroll)}
	return
}

// scroll_move_frame moves every container whose offset or overscroll
// changed since the frame was made. Returns false, having changed nothing,
// when there is nothing to move or any of them cannot be moved; the caller
// then rebuilds.
@(private = "package")
scroll_move_frame :: proc(h: ^Host) -> bool {
	if len(h.frame.scroll_containers) == 0 || scroll_move_blocked(h) != "" {
		return false
	}
	changed := 0
	for sc, i in h.frame.scroll_containers {
		e := scroll_find_entry(&h.scroll, sc.id)
		if e == nil {
			continue
		}
		offset, over := scroll_move_target(h, sc, e)
		if offset == sc.offset && over == e.applied_over {
			continue
		}
		if !scroll_container_movable(h, i, e) {
			return false
		}
		changed += 1
	}
	if changed == 0 {
		return false
	}
	rsx, rsy := host_render_scale(h)
	render_scale := [2]f32{rsx, rsy}
	for &sc, i in h.scroll.resolved {
		e := scroll_find_entry(&h.scroll, sc.id)
		if e == nil {
			continue
		}
		offset, over := scroll_move_target(h, sc, e)
		if offset == sc.offset && over == e.applied_over {
			continue
		}
		scroll_set_raw_offset(&h.scroll, sc.id, offset)
		e.applied_over = over
		sc.offset = offset
		r := h.scroll.child_ranges[i]
		for p in h.scroll.child_places[r[0]:r[1]] {
			scroll_place_child(h, &h.frame.elements[p.index], p.content, sc.viewport_canvas, offset, over, render_scale)
		}
	}
	h.scroll.rebuild_pending = false
	h.scroll.moves += 1
	// Hover, hit caches and drivers see a new frame.
	h.frame_serial += 1
	host_sync_driver_frame(h)
	a11y_sync(h)
	h.needs_redraw = true
	return true
}

// scroll_check_move rebuilds the frame scroll_move_frame just moved and
// prints every element whose place the rebuild puts elsewhere.
@(private = "file")
scroll_check_move :: proc(h: ^Host) -> bool {
	Place :: struct {
		id:            dagda.Object_Id,
		bounds:        dagda.Rect,
		canvas_bounds: dagda.Rect,
		clip:          dagda.Rect,
		has_clip:      bool,
		container:     dagda.Object_Id,
	}
	if !scroll_check_state.announced {
		scroll_check_state.announced = true
		fmt.eprintln("dagda: SCROLL_CHECK on: each moved frame is compared with a rebuild")
	}
	moved := make([]Place, len(h.frame.elements), context.temp_allocator)
	for el, i in h.frame.elements {
		moved[i] = {el.info.id, el.bounds, el.canvas_bounds, el.clip_window, el.has_clip, el.scroll_container_id}
	}
	if !host_rebuild_frame(h) {
		return false
	}
	if len(h.frame.elements) != len(moved) {
		fmt.eprintf("dagda: SCROLL_CHECK moved frame has %d elements, rebuild %d\n", len(moved), len(h.frame.elements))
		return true
	}
	bad := 0
	for el, i in h.frame.elements {
		m := moved[i]
		r := Place{el.info.id, el.bounds, el.canvas_bounds, el.clip_window, el.has_clip, el.scroll_container_id}
		if m != r {
			if bad < 5 {
				fmt.eprintf("dagda: SCROLL_CHECK element %d (index %d): moved %v, rebuilt %v\n", el.info.id, i, m, r)
			}
			bad += 1
		}
	}
	if bad > 0 {
		fmt.eprintf("dagda: SCROLL_CHECK %d of %d elements differ\n", bad, len(moved))
	}
	return true
}
