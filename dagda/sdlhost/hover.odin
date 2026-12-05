package sdlhost

import "dagda:dagda"
import sdl "vendor:sdl3"

Pointer_Shape :: enum { Auto, Default, Text, Move, Resize_NS, Resize_EW, Resize_NE_SW, Resize_NW_SE }
Edge_Region :: enum { Interior, Border, NW, N, NE, E, SE, S, SW, W }

Edge_Zone :: struct {
	id: dagda.Object_Id,
	band: f32,        // canvas units inward from each edge
	handle_size: f32, // square side in canvas units; zero omits the eight handles
}

Hover_Event :: struct {
	point: dagda.Point, // canvas coordinates, or logical window coordinates for flow layout
	has_target: bool,
	target_id: dagda.Object_Id,
	region: Edge_Region,
}

// edge_handle_bounds is shared by element painting in applications and host
// hit-testing. Corners take priority if the box is too small for all handles.
edge_handle_bounds :: proc(r: dagda.Rect, handle_size: f32, edge: Edge_Region) -> dagda.Rect {
	if edge == .Border || edge == .Interior { return {} }
	side := max(0, min(handle_size, r.width, r.height))
	x := r.x + (r.width - side) / 2
	y := r.y + (r.height - side) / 2
	#partial switch edge {
	case .NW, .W, .SW: x = r.x
	case .NE, .E, .SE: x = r.x + r.width - side
	}
	#partial switch edge {
	case .NW, .N, .NE: y = r.y
	case .SW, .S, .SE: y = r.y + r.height - side
	}
	return {x, y, side, side}
}

@(private = "package")
Hover_State :: struct {
	point: dagda.Point, // last window point; map against the current frame at delivery
	pending, left: bool,
	outside, refresh_cursor: bool,
	shape: Pointer_Shape,
	saved_cursor: ^sdl.Cursor,
	has_saved_cursor: bool,
	cursors: [Pointer_Shape]^sdl.Cursor,
}

hover_enabled :: proc(h: ^Host) -> bool {
	return h.app.on_hover != nil || h.app.pointer_shape != nil || len(h.app.edge_zones) != 0
}

hover_target :: proc(h: ^Host, p: dagda.Point) -> (ev: Hover_Event, has_zone: bool) {
	ev.point = p
	if h.frame.has_canvas {
		ev.point, _ = window_to_canvas_unclamped(h.frame.transform, p)
	}
	ev.target_id, ev.has_target = dagda.hit_test(h.frame, p)
	if !ev.has_target || !h.frame.has_canvas || h.app.on_pointer == nil ||
	   !text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, ev.target_id) {
		return
	}
	for zone in h.app.edge_zones {
		if zone.id != ev.target_id || (zone.band <= 0 && zone.handle_size <= 0) { continue }
		el, _ := dagda.find(h.frame, ev.target_id)
		r := el.canvas_bounds
		has_zone = true
		if zone.handle_size > 0 {
			for region in ([?]Edge_Region{.NW, .NE, .SE, .SW, .N, .E, .S, .W}) {
				if dagda.contains(edge_handle_bounds(r, zone.handle_size, region), ev.point) {
					ev.region = region
					return
				}
			}
		}
		if zone.band > 0 && (ev.point.x < r.x + zone.band || ev.point.y < r.y + zone.band ||
		    ev.point.x >= r.x + r.width - zone.band || ev.point.y >= r.y + r.height - zone.band) {
			ev.region = .Border
		}
		return
	}
	return
}

hover_apply :: proc(h: ^Host, ev: Hover_Event) {
	shape: Pointer_Shape
	if h.app.pointer_shape != nil {
		shape = h.app.pointer_shape(h.app.user_data, ev)
	}
	if shape == .Auto {
		shape = .Default
		if ev.has_target && ev.region == .Interior && text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, ev.target_id) {
			shape = .Text
		}
	}
	hover_set_cursor(h, shape)
}

hover_set_cursor :: proc(h: ^Host, shape: Pointer_Shape) {
	if h.hover.shape == shape { return }
	h.hover.shape = shape
	if h.window == nil { return }
	if !h.hover.has_saved_cursor {
		h.hover.saved_cursor = sdl.GetCursor()
		h.hover.has_saved_cursor = true
	}
	cursor := sdl.GetDefaultCursor()
	if shape != .Default {
		if h.hover.cursors[shape] == nil {
			system := [Pointer_Shape]sdl.SystemCursor{
				.Auto=.DEFAULT, .Default=.DEFAULT, .Text=.TEXT, .Move=.MOVE,
				.Resize_NS=.NS_RESIZE, .Resize_EW=.EW_RESIZE,
				.Resize_NW_SE=.NWSE_RESIZE, .Resize_NE_SW=.NESW_RESIZE,
			}
			h.hover.cursors[shape] = sdl.CreateSystemCursor(system[shape])
		}
		cursor = h.hover.cursors[shape]
	}
	if cursor != nil { _ = sdl.SetCursor(cursor) }
}

hover_destroy :: proc(state: ^Hover_State) {
	if state.has_saved_cursor { _ = sdl.SetCursor(state.saved_cursor) }
	for cursor in state.cursors {
		if cursor != nil { sdl.DestroyCursor(cursor) }
	}
}

// One delivery per host event batch. A leave has priority; if re-entry
// follows in the same batch its newest point is delivered on the next tick.
hover_flush :: proc(h: ^Host) {
	if !h.hover.pending && !h.hover.left && !h.hover.refresh_cursor { return }
	notify := h.hover.pending || h.hover.left
	h.hover.refresh_cursor = false
	captured := h.pointer.active || h.text_edit.dragging
	ev: Hover_Event
	use_default := h.hover.left || h.hover.outside
	if h.hover.left {
		h.hover.left = false
	} else {
		h.hover.pending = false
		if captured { return }
		p := h.hover.point
		if !h.hover.outside {
			ev, _ = hover_target(h, p)
			if menu_is_open(&h.menu) || menu_hit_bar_title(h, p) >= 0 {
				// Popup input belongs to the host. Report only visible menu
				// targets, using the same IDs that inspect exposes.
				frame := host_driver_frame(h)
				id, hit := dagda.hit_test(frame^, p)
				el, found := dagda.find(frame^, id)
				ev.target_id, ev.has_target, ev.region = 0, false, .Interior
				if hit && found && el.window_overlay {
					ev.target_id, ev.has_target = id, true
				}
				use_default = true
			}
		}
	}
	if notify && h.app.on_hover != nil {
		h.app.on_hover(h.app.user_data, ev)
		h.needs_redraw = true
	}
	if !captured {
		if use_default {
			hover_set_cursor(h, .Default)
		} else {
			hover_apply(h, ev)
		}
	}
}
