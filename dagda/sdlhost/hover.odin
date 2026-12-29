package sdlhost

import "core:strings"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Pointer_Shape is the pointer the host shows for the current hover.
// The tool shapes (#282) map to the SDL system cursors of the same
// meaning where the platform provides one; Copy has no SDL system
// cursor, so it falls back to the platform default cursor on SDL
// backends while the driver still reports "copy". Custom image
// cursors are not part of this enum (no system equivalent needed).
// Ordinals of the pre-#282 values are stable: the new tool shapes are
// appended AFTER Hidden so Hidden stays 8 and any serialized older
// value keeps its meaning.
Pointer_Shape :: enum { Auto, Default, Text, Move, Resize_NS, Resize_EW, Resize_NE_SW, Resize_NW_SE, Hidden, Hand, Crosshair, Wait, Progress, Not_Allowed, Copy }

// pointer_shape_name is the driver spelling of a shape.
pointer_shape_name :: proc(shape: Pointer_Shape) -> string {
	switch shape {
	case .Auto: return "auto"
	case .Default: return "default"
	case .Text: return "text"
	case .Move: return "move"
	case .Resize_NS: return "resize-ns"
	case .Resize_EW: return "resize-ew"
	case .Resize_NE_SW: return "resize-ne-sw"
	case .Resize_NW_SE: return "resize-nw-se"
	case .Hand: return "hand"
	case .Crosshair: return "crosshair"
	case .Wait: return "wait"
	case .Progress: return "progress"
	case .Not_Allowed: return "not-allowed"
	case .Copy: return "copy"
	case .Hidden: return "hidden"
	}
	return "auto"
}

// pointer_shape_system_cursor maps a shape to its SDL system cursor.
// Copy (and anything unmapped) maps to the default cursor: SDL exposes
// no copy system cursor on any platform it supports here.
pointer_shape_system_cursor :: proc(shape: Pointer_Shape) -> sdl.SystemCursor {
	switch shape {
	case .Text: return .TEXT
	case .Move: return .MOVE
	case .Resize_NS: return .NS_RESIZE
	case .Resize_EW: return .EW_RESIZE
	case .Resize_NW_SE: return .NWSE_RESIZE
	case .Resize_NE_SW: return .NESW_RESIZE
	case .Hand: return .POINTER
	case .Crosshair: return .CROSSHAIR
	case .Wait: return .WAIT
	case .Progress: return .PROGRESS
	case .Not_Allowed: return .NOT_ALLOWED
	case .Auto, .Default, .Copy, .Hidden: return .DEFAULT
	}
	return .DEFAULT
}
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
	has_point, pending, left: bool,
	outside, refresh_cursor: bool,
	await_visible_request: bool, // keep a stale fullscreen policy from hiding the windowed cursor
	shape: Pointer_Shape,
	saved_cursor: ^sdl.Cursor,
	has_saved_cursor: bool,
	cursors: [Pointer_Shape]^sdl.Cursor,
	attempted: bit_set[Pointer_Shape], // unsupported backends can return nil
	target: Hover_Target_State,        // opt-in hover target tracking (#400)
}

// Window menus own the whole painted bar, including gaps between titles.
hover_over_menu :: proc(h: ^Host, p: dagda.Point) -> bool {
	return menu_is_open(&h.menu) || control_popup_is_open(h) || (menu_bar_visible(h) && dagda.contains({0, 0, h.viewport.width, menu_metrics(h).bar_h}, p))
}

// host_disabled_at reports the disabled button (#243) that the raw hit test
// finds at the window point p, if any. Raw geometry still finds a disabled
// button; interaction (press, hover targets) treats it as inert.
@(private = "package")
host_disabled_at :: proc(h: ^Host, p: dagda.Point) -> (id: dagda.Object_Id, disabled: bool) {
	hit_id, hit := dagda.hit_test(h.frame, p)
	if !hit {
		return 0, false
	}
	el, found := dagda.find(h.frame, hit_id)
	if !found || !el.disabled || el.window_overlay {
		return 0, false
	}
	return hit_id, true
}

hover_target :: proc(h: ^Host, p: dagda.Point) -> (ev: Hover_Event, has_zone: bool) {
	ev.point = p
	ev.target_id, ev.has_target = dagda.hit_test(h.frame, p)
	if h.frame.has_canvas {
		use_zoom := false
		if h.frame.has_zoom {
			if ev.has_target {
				if el, ok := dagda.find(h.frame, ev.target_id); ok {
					use_zoom = el.zoomed
				}
			} else if dagda.contains(h.frame.zoom_clip_window, p) {
				use_zoom = true
			}
		}
		t := use_zoom ? h.frame.zoom_transform : h.frame.transform
		ev.point, _ = window_to_canvas_unclamped(t, p)
	}
	// Under an open palette (#246) nothing is a target.
	if palette_is_open(h) {
		ev.has_target, ev.target_id = false, 0
		return
	}
	// A disabled button (#243) is no interaction target: hover reports no
	// target over it (so on_hover and pointer_shape show nothing active), as
	// over empty space. It still covers what lies under it: hit_test, the
	// driver and tooltips see it, and nothing beneath is reported.
	if _, disabled := host_disabled_at(h, p); disabled {
		ev.has_target, ev.target_id = false, 0
		return
	}
	if !ev.has_target || !h.frame.has_canvas || h.app.on_pointer == nil {
		return
	}
	for zone in h.app.edge_zones {
		if zone.id != ev.target_id || (zone.band <= 0 && zone.handle_size <= 0) { continue }
		el, _ := host_find_element(h, ev.target_id)
		if (el.kind not_in bit_set[dagda.Element_Kind]{.Rectangle, .Ellipse, .Line, .Image, .Path}) &&
		   !text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, ev.target_id) { return }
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

hover_shape :: proc(h: ^Host, ev: Hover_Event) -> Pointer_Shape {
	shape: Pointer_Shape
	if h.app.pointer_shape != nil {
		shape = h.app.pointer_shape(h.app.user_data, ev)
	}
	if shape != .Hidden {
		h.hover.await_visible_request = false
	} else if h.hover.await_visible_request {
		shape = .Auto
	}
	if shape == .Auto {
		shape = .Default
		if ev.has_target && ev.region == .Interior {
			if _, over_link := inline_link_hit_test(h, h.hover.point); over_link {
				shape = .Hand
			} else if text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, ev.target_id) ||
			          dagda.text_selectable(h.frame, ev.target_id) {
				shape = .Text
			}
		}
	}
	return shape
}

// True means a different shape was selected, including on backends that
// cannot display system cursors. Only a transition touches SDL.
hover_set_cursor :: proc(h: ^Host, shape: Pointer_Shape) -> bool {
	if h.hover.shape == shape { return false }
	if h.window == nil {
		h.hover.shape = shape
		return true
	}
	if shape == .Hidden {
		if !sdl.HideCursor() { return false }
		h.hover.shape = .Hidden
		return true
	}
	if h.hover.shape == .Hidden && !sdl.ShowCursor() { return false }
	h.hover.shape = shape
	if !h.hover.has_saved_cursor {
		h.hover.saved_cursor = sdl.GetCursor()
		h.hover.has_saved_cursor = true
	}
	if shape not_in h.hover.attempted {
		h.hover.cursors[shape] = sdl.CreateSystemCursor(pointer_shape_system_cursor(shape))
		h.hover.attempted += {shape}
	}
	cursor := h.hover.cursors[shape]
	if cursor == nil { cursor = sdl.GetDefaultCursor() }
	if cursor != nil { _ = sdl.SetCursor(cursor) }
	return true
}

hover_destroy :: proc(state: ^Hover_State) {
	if state.shape == .Hidden { _ = sdl.ShowCursor() }
	if state.has_saved_cursor { _ = sdl.SetCursor(state.saved_cursor) }
	for cursor in state.cursors {
		if cursor != nil { sdl.DestroyCursor(cursor) }
	}
}

// One delivery per host event batch. A leave has priority; if re-entry
// follows in the same batch its newest point is delivered on the next tick.
hover_flush :: proc(h: ^Host) -> bool {
	if !h.hover.pending && !h.hover.left && !h.hover.refresh_cursor { return false }
	notify := h.hover.pending || h.hover.left
	h.hover.refresh_cursor = false
	captured := h.pointer.active || h.text_edit.dragging || h.label_sel.dragging
	ev: Hover_Event
	use_default := h.hover.left || h.hover.outside
	if h.hover.left {
		h.hover.left = false
		h.hover.refresh_cursor = !h.hover.outside // re-entry may have arrived without motion
	} else {
		h.hover.pending = false
		if !h.hover.has_point && h.fullscreen && !h.hover.outside && h.window != nil && h.app.pointer_shape != nil {
			// Keyboard/driver entry into Present may precede the first motion.
			if owner := sdl.GetMouseFocus(); owner != nil && owner != h.window { return false }
			mouse_state_logical(h.window, &h.hover.point.x, &h.hover.point.y)
			h.hover.has_point = true
		}
		if captured || !h.hover.has_point { return false }
		p := h.hover.point
		if !h.hover.outside {
			ev, _ = hover_target(h, p)
			if hover_over_menu(h, p) {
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
		if h.closing { return false }
		h.needs_redraw = true
	}
	if captured { return false }
	if use_default { return hover_set_cursor(h, .Default) }
	return hover_set_cursor(h, hover_shape(h, ev))
}

// --- Driver cursor op (#282) -------------------------------------------------
// {"op":"cursor"} reports the host's current pointer shape for this
// window, e.g. {"ok":true,"shape":"crosshair"}.

@(private = "package")
hover_register_ops :: proc(srv: ^driver.Server, h: ^Host) -> driver.Host_Op_Error {
	if srv == nil || h == nil {
		return .Invalid
	}
	if err := driver.server_register_op(srv, {
		name   = "cursor",
		access = .Read,
		ctx    = h,
		handle = host_driver_cursor_op,
	}); err != .None {
		return err
	}
	if err := driver.server_register_op(srv, {
		name   = "hover",
		access = .Read,
		ctx    = h,
		handle = host_driver_hover_op,
	}); err != .None {
		return err
	}
	return driver.server_register_op(srv, {
		name   = "hover-set",
		access = .Mutate,
		ctx    = h,
		handle = host_driver_hover_set_op,
	})
}

@(private = "package")
host_driver_cursor_op :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (reply: string, applied: bool) {
	_ = frame
	h := (^Host)(ctx)
	if h == nil {
		return driver.reply_error("Host_Unavailable"), false
	}
	b: strings.Builder
	strings.builder_init(&b)
	strings.write_string(&b, "{\"ok\":true,\"shape\":\"")
	strings.write_string(&b, pointer_shape_name(h.hover.shape))
	strings.write_string(&b, "\"}")
	return strings.to_string(b), false
}
