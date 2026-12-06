package sdlhost

import "core:c"
import "core:encoding/json"
import "core:math"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Scroll containers and virtualized lists in sdlhost (issue #154).
//
// The host owns each container's scroll offset across rebuilds, clamps it to
// [0, max_offset], shifts declared child elements from content coordinates into
// canvas/window coordinates, clips painting and hit-testing to the container
// viewport, draws scrollbars, handles wheel/trackpad/keyboard/scrollbar input,
// scrolls focused elements into view, and exposes driver ops:
//   - {"op":"scroll"} / {"op":"scroll","id":<cid>}           (.Read / .Inspect)
//   - {"op":"scroll-set","id":<cid>,"x":<f>,"y":<f>}         (.Mutate / .Invoke)
//   - {"op":"scroll-into-view","id":<el_id>}                 (.Mutate / .Invoke)
//   - {"op":"scroll-into-view","container":<cid>,"row":<i>}  (.Mutate / .Invoke)

SCROLL_WHEEL_STEP    :: f32(48)
SCROLL_LINE_STEP     :: f32(32)
SCROLLBAR_THICKNESS  :: f32(10)
SCROLLBAR_MARGIN     :: f32(2)
SCROLLBAR_MIN_THUMB  :: f32(24)

@(private = "package")
Scroll_Offset_Entry :: struct {
	id:     dagda.Object_Id,
	offset: dagda.Point,
}

@(private = "package")
Scroll_State :: struct {
	entries:         [dynamic]Scroll_Offset_Entry,
	resolved:        [dynamic]dagda.Resolved_Scroll_Container, // backs frame.scroll_containers
	dragging:        bool,
	drag_id:         dagda.Object_Id,
	drag_horizontal: bool,
	drag_grab_pos:   f32, // pointer offset from thumb leading edge in logical window coords
	last_focus_id:   dagda.Object_Id,
	has_last_focus:  bool,
}

@(private = "package")
scroll_destroy :: proc(s: ^Scroll_State) {
	delete(s.entries)
	delete(s.resolved)
	s^ = {}
}

@(private = "file")
scroll_find_entry :: proc(s: ^Scroll_State, id: dagda.Object_Id) -> ^Scroll_Offset_Entry {
	for &e in s.entries {
		if e.id == id {
			return &e
		}
	}
	return nil
}

@(private = "package")
scroll_set_raw_offset :: proc(s: ^Scroll_State, id: dagda.Object_Id, offset: dagda.Point) {
	if e := scroll_find_entry(s, id); e != nil {
		e.offset = offset
		return
	}
	append(&s.entries, Scroll_Offset_Entry{id = id, offset = offset})
}

@(private = "package")
scroll_get_raw_offset :: proc(s: ^Scroll_State, id: dagda.Object_Id) -> (dagda.Point, bool) {
	if e := scroll_find_entry(s, id); e != nil {
		return e.offset, true
	}
	return {}, false
}

// scroll_offset_of returns the current host-owned scroll offset (in content /
// canvas coordinates) for container id. Safe to call from App.canvas / App.view
// builders and host callbacks. Returns ({0, 0}, false) when outside a host or
// before the container has been scrolled.
scroll_offset_of :: proc(id: dagda.Object_Id) -> (dagda.Point, bool) {
	h := dispatch_host
	if h == nil {
		return {}, false
	}
	return scroll_get_raw_offset(&h.scroll, id)
}

// scroll_visible_rows computes the visible row range for a virtualized list
// using the host's current scroll offset for container_id. Safe to call from
// App.canvas / App.view builders so only visible rows are built.
scroll_visible_rows :: proc(
	container_id: dagda.Object_Id,
	viewport_height: f32,
	row_count: int,
	row_height: f32,
	overscan: int = 1,
) -> dagda.Virtual_Row_Range {
	off, _ := scroll_offset_of(container_id)
	return dagda.virtual_row_range(off.y, viewport_height, row_count, row_height, overscan)
}

// scroll_set_offset updates the host-owned scroll offset for container_id from
// a host callback (not permitted inside App.view/canvas builders). Returns true
// if the clamped offset changed.
scroll_set_offset :: proc(container_id: dagda.Object_Id, offset: dagda.Point) -> bool {
	h := dispatch_host
	if h == nil || dispatch_in_builder {
		return false
	}
	return host_scroll_set_offset(h, container_id, offset)
}

// scroll_into_view minimally scrolls container_id so content_rect (in content
// coordinates) is visible inside its viewport. Permitted from host callbacks
// (not inside App.view/canvas builders). Returns true if the offset changed.
scroll_into_view :: proc(container_id: dagda.Object_Id, content_rect: dagda.Rect) -> bool {
	h := dispatch_host
	if h == nil || dispatch_in_builder {
		return false
	}
	return host_scroll_into_view_rect(h, container_id, content_rect)
}

@(private = "package")
host_scroll_set_offset :: proc(h: ^Host, container_id: dagda.Object_Id, offset: dagda.Point) -> bool {
	sc, ok := dagda.scroll_container_of(h.frame, container_id)
	if !ok {
		return false
	}
	clamped := dagda.scroll_clamp_offset(offset, sc.content_size, {sc.viewport_canvas.width, sc.viewport_canvas.height})
	prev, _ := scroll_get_raw_offset(&h.scroll, container_id)
	scroll_set_raw_offset(&h.scroll, container_id, clamped)
	return clamped.x != prev.x || clamped.y != prev.y
}

@(private = "package")
host_scroll_into_view_rect :: proc(h: ^Host, container_id: dagda.Object_Id, content_rect: dagda.Rect) -> bool {
	sc, ok := dagda.scroll_container_of(h.frame, container_id)
	if !ok {
		return false
	}
	prev, _ := scroll_get_raw_offset(&h.scroll, container_id)
	vp_size := dagda.Size{sc.viewport_canvas.width, sc.viewport_canvas.height}
	next := dagda.scroll_offset_for_rect(prev, content_rect, vp_size, sc.content_size)
	scroll_set_raw_offset(&h.scroll, container_id, next)
	return next.x != prev.x || next.y != prev.y
}

@(private = "file")
rect_intersect_f32 :: proc(a, b: dagda.Rect) -> dagda.Rect {
	x0 := max(a.x, b.x)
	y0 := max(a.y, b.y)
	x1 := min(a.x + a.width, b.x + b.width)
	y1 := min(a.y + a.height, b.y + b.height)
	return {x = x0, y = y0, width = max(x1 - x0, 0), height = max(y1 - y0, 0)}
}

// host_resolve_scroll_containers resolves App.scroll_containers against
// h.frame: clamps host-owned offsets, transforms child elements from content
// coordinates into canvas/window coordinates, and attaches clip rectangles so
// painting, hit-testing, capture/tree, and accessibility all agree.
@(private = "package")
host_resolve_scroll_containers :: proc(h: ^Host) -> bool {
	clear(&h.scroll.resolved)
	h.frame.scroll_containers = nil
	if len(h.app.scroll_containers) == 0 {
		return true
	}

	fitted_win := dagda.Rect{0, 0, h.viewport.width, h.viewport.height}
	if h.frame.has_canvas {
		t := h.frame.transform
		fitted_win = {
			x      = t.offset.x,
			y      = t.offset.y,
			width  = t.canvas.width * t.scale,
			height = t.canvas.height * t.scale,
		}
	}

	outer: for sc in h.app.scroll_containers {
		for seen in h.scroll.resolved {
			if seen.id == sc.id {
				continue outer
			}
		}

		vp_canvas := sc.viewport
		if (vp_canvas.width <= 0 || vp_canvas.height <= 0) {
			if el, found := dagda.find(h.frame, sc.id); found {
				vp_canvas = el.canvas_bounds
			}
		}
		if vp_canvas.width <= 0 || vp_canvas.height <= 0 {
			continue
		}

		content := sc.content_size
		if sc.virtual_list.row_count > 0 && sc.virtual_list.row_height > 0 && content.height <= 0 {
			content.height = f32(sc.virtual_list.row_count) * sc.virtual_list.row_height
		}
		if content.width < vp_canvas.width {
			content.width = vp_canvas.width
		}
		if content.height < vp_canvas.height {
			content.height = vp_canvas.height
		}

		vp_size := dagda.Size{vp_canvas.width, vp_canvas.height}
		raw_off, _ := scroll_get_raw_offset(&h.scroll, sc.id)
		clamped := dagda.scroll_clamp_offset(raw_off, content, vp_size)
		scroll_set_raw_offset(&h.scroll, sc.id, clamped)
		mx := dagda.scroll_max_offset(content, vp_size)

		vp_win_base := vp_canvas
		if h.frame.has_canvas {
			vp_win_base = dagda.canvas_rect_to_window(h.frame.transform, vp_canvas)
		}
		vp_win_base = rect_intersect_f32(vp_win_base, fitted_win)

		vp_win_zoom := vp_win_base
		container_zoomed := false
		if h.frame.has_canvas && h.frame.has_zoom {
			vp_win_zoom = rect_intersect_f32(
				dagda.canvas_rect_to_window(h.frame.zoom_transform, vp_canvas),
				h.frame.zoom_clip_window,
			)
			if el_sc, found_sc := dagda.find(h.frame, sc.id); found_sc && el_sc.zoomed {
				container_zoomed = true
			} else if len(sc.child_ids) > 0 {
				for cid in sc.child_ids {
					if el_c, found_c := dagda.find(h.frame, cid); found_c && el_c.zoomed {
						container_zoomed = true
						break
					}
				}
			}
		}
		vp_win := container_zoomed ? vp_win_zoom : vp_win_base

		vis_rows: dagda.Virtual_Row_Range
		if sc.virtual_list.row_count > 0 && sc.virtual_list.row_height > 0 {
			vis_rows = dagda.virtual_row_range(clamped.y, vp_canvas.height, sc.virtual_list.row_count, sc.virtual_list.row_height, 1)
		}

		role := len(sc.role) > 0 ? sc.role : "scroll"
		prev_len := len(h.scroll.resolved)
		_, aerr := append(&h.scroll.resolved, dagda.Resolved_Scroll_Container{
			id              = sc.id,
			role            = role,
			viewport_canvas = vp_canvas,
			viewport_window = vp_win,
			content_size    = content,
			offset          = clamped,
			max_offset      = mx,
			virtual_list    = sc.virtual_list,
			visible_rows    = vis_rows,
		})
		if aerr != nil || len(h.scroll.resolved) != prev_len + 1 {
			clear(&h.scroll.resolved)
			h.frame.scroll_containers = nil
			return false
		}

		// Transform every child element from content coordinates to canvas &
		// window coordinates and attach the container's clip rectangle.
		if len(sc.child_ids) > 0 {
			for &el in h.frame.elements {
				if el.window_overlay {
					continue
				}
				is_child := false
				for cid in sc.child_ids {
					if el.info.id == cid {
						is_child = true
						break
					}
				}
				if !is_child {
					continue
				}
				cb := el.canvas_bounds
				shifted := dagda.Rect{
					x      = vp_canvas.x + cb.x - clamped.x,
					y      = vp_canvas.y + cb.y - clamped.y,
					width  = cb.width,
					height = cb.height,
				}
				el.canvas_bounds = shifted
				if h.frame.has_canvas {
					t := el.zoomed && h.frame.has_zoom ? h.frame.zoom_transform : h.frame.transform
					el.bounds = dagda.canvas_rect_to_window(t, shifted)
				} else {
					el.bounds = shifted
				}
				el.has_clip = true
				el.clip_window = (el.zoomed && h.frame.has_zoom) ? vp_win_zoom : vp_win_base
				el.scroll_container_id = sc.id
			}
		}
	}

	h.frame.scroll_containers = h.scroll.resolved[:]
	return true
}

// scroll_vbar_rects computes the vertical scrollbar track and thumb rectangles
// in logical window coordinates. Returns ok=false when no vertical scrolling is
// needed.
@(private = "package")
scroll_vbar_rects :: proc(sc: dagda.Resolved_Scroll_Container) -> (track: dagda.Rect, thumb: dagda.Rect, ok: bool) {
	if sc.max_offset.y <= 0 || sc.viewport_window.width <= SCROLLBAR_THICKNESS + 2 || sc.viewport_window.height <= 4 {
		return {}, {}, false
	}
	vp := sc.viewport_window
	has_hbar := sc.max_offset.x > 0
	bottom_pad := has_hbar ? (SCROLLBAR_THICKNESS + SCROLLBAR_MARGIN * 2) : SCROLLBAR_MARGIN
	track = {
		x      = vp.x + vp.width - SCROLLBAR_THICKNESS - SCROLLBAR_MARGIN,
		y      = vp.y + SCROLLBAR_MARGIN,
		width  = SCROLLBAR_THICKNESS,
		height = max(vp.height - SCROLLBAR_MARGIN - bottom_pad, 1),
	}
	ratio := clamp(sc.viewport_canvas.height / max(sc.content_size.height, 1), 0, 1)
	thumb_h := clamp(track.height * ratio, min(SCROLLBAR_MIN_THUMB, track.height), track.height)
	travel := max(track.height - thumb_h, 0)
	t := sc.max_offset.y > 0 ? clamp(sc.offset.y / sc.max_offset.y, 0, 1) : 0
	thumb = {
		x      = track.x + 1,
		y      = track.y + travel * t,
		width  = max(track.width - 2, 1),
		height = thumb_h,
	}
	return track, thumb, true
}

// scroll_hbar_rects computes the horizontal scrollbar track and thumb rectangles
// in logical window coordinates.
@(private = "package")
scroll_hbar_rects :: proc(sc: dagda.Resolved_Scroll_Container) -> (track: dagda.Rect, thumb: dagda.Rect, ok: bool) {
	if sc.max_offset.x <= 0 || sc.viewport_window.height <= SCROLLBAR_THICKNESS + 2 || sc.viewport_window.width <= 4 {
		return {}, {}, false
	}
	vp := sc.viewport_window
	has_vbar := sc.max_offset.y > 0
	right_pad := has_vbar ? (SCROLLBAR_THICKNESS + SCROLLBAR_MARGIN * 2) : SCROLLBAR_MARGIN
	track = {
		x      = vp.x + SCROLLBAR_MARGIN,
		y      = vp.y + vp.height - SCROLLBAR_THICKNESS - SCROLLBAR_MARGIN,
		width  = max(vp.width - SCROLLBAR_MARGIN - right_pad, 1),
		height = SCROLLBAR_THICKNESS,
	}
	ratio := clamp(sc.viewport_canvas.width / max(sc.content_size.width, 1), 0, 1)
	thumb_w := clamp(track.width * ratio, min(SCROLLBAR_MIN_THUMB, track.width), track.width)
	travel := max(track.width - thumb_w, 0)
	t := sc.max_offset.x > 0 ? clamp(sc.offset.x / sc.max_offset.x, 0, 1) : 0
	thumb = {
		x      = track.x + travel * t,
		y      = track.y + 1,
		width  = thumb_w,
		height = max(track.height - 2, 1),
	}
	return track, thumb, true
}

@(private = "package")
scroll_draw_bars :: proc(h: ^Host, scale_x, scale_y: f32) {
	if len(h.frame.scroll_containers) == 0 {
		return
	}
	r := h.renderer
	for sc in h.frame.scroll_containers {
		if track, thumb, ok := scroll_vbar_rects(sc); ok {
			t_px := scale_frect({track.x, track.y, track.width, track.height}, scale_x, scale_y)
			sdl.SetRenderDrawColor(r, 24, 28, 36, 200)
			sdl.RenderFillRect(r, &t_px)
			th_px := scale_frect({thumb.x, thumb.y, thumb.width, thumb.height}, scale_x, scale_y)
			is_drag := h.scroll.dragging && h.scroll.drag_id == sc.id && !h.scroll.drag_horizontal
			if is_drag {
				sdl.SetRenderDrawColor(r, 148, 176, 224, 255)
			} else {
				sdl.SetRenderDrawColor(r, 102, 118, 148, 225)
			}
			sdl.RenderFillRect(r, &th_px)
		}
		if track, thumb, ok := scroll_hbar_rects(sc); ok {
			t_px := scale_frect({track.x, track.y, track.width, track.height}, scale_x, scale_y)
			sdl.SetRenderDrawColor(r, 24, 28, 36, 200)
			sdl.RenderFillRect(r, &t_px)
			th_px := scale_frect({thumb.x, thumb.y, thumb.width, thumb.height}, scale_x, scale_y)
			is_drag := h.scroll.dragging && h.scroll.drag_id == sc.id && h.scroll.drag_horizontal
			if is_drag {
				sdl.SetRenderDrawColor(r, 148, 176, 224, 255)
			} else {
				sdl.SetRenderDrawColor(r, 102, 118, 148, 225)
			}
			sdl.RenderFillRect(r, &th_px)
		}
	}
}

// scroll_handle_wheel handles mouse-wheel and trackpad scrolling over scroll
// containers. Returns true if the event was consumed (and rebuilds if offset
// changed).
@(private = "package")
scroll_handle_wheel :: proc(h: ^Host, ev: ^sdl.Event) -> (consumed: bool, ok: bool) {
	if len(h.frame.scroll_containers) == 0 {
		return false, true
	}
	// Preserve Ctrl/Cmd+wheel for canvas zoom.
	mods := sdl.GetModState()
	when ODIN_OS == .Darwin {
		if (mods & sdl.KMOD_GUI) != {} { return false, true }
	} else {
		if (mods & sdl.KMOD_CTRL) != {} { return false, true }
	}

	p := dagda.Point{x = ev.wheel.mouse_x, y = ev.wheel.mouse_y}
	target_idx := -1
	for i := len(h.frame.scroll_containers) - 1; i >= 0; i -= 1 {
		if dagda.contains(h.frame.scroll_containers[i].viewport_window, p) {
			target_idx = i
			break
		}
	}
	if target_idx < 0 {
		return false, true
	}

	sc := h.frame.scroll_containers[target_idx]
	dx := ev.wheel.x
	dy := ev.wheel.y
	if ev.wheel.direction == .FLIPPED {
		dx = -dx
		dy = -dy
	}
	if (mods & sdl.KMOD_SHIFT) != {} && dx == 0 && dy != 0 {
		dx = -dy
		dy = 0
	}

	// Positive SDL wheel.y scrolls UP (decreasing offset.y); negative scrolls DOWN.
	next := dagda.Point{
		x = sc.offset.x + dx * SCROLL_WHEEL_STEP,
		y = sc.offset.y - dy * SCROLL_WHEEL_STEP,
	}
	if host_scroll_set_offset(h, sc.id, next) {
		if !host_rebuild_frame(h) {
			return true, false
		}
	}
	return true, true
}

// scroll_handle_mouse handles scrollbar track clicks and thumb dragging.
@(private = "package")
scroll_handle_mouse :: proc(h: ^Host, ev: ^sdl.Event) -> (consumed: bool, needs_rebuild: bool) {
	if len(h.frame.scroll_containers) == 0 {
		h.scroll.dragging = false
		return false, false
	}
	#partial switch ev.type {
	case .MOUSE_BUTTON_DOWN:
		if ev.button.button != sdl.BUTTON_LEFT {
			return false, false
		}
		p := dagda.Point{x = ev.button.x, y = ev.button.y}
		for i := len(h.frame.scroll_containers) - 1; i >= 0; i -= 1 {
			sc := h.frame.scroll_containers[i]
			if track, thumb, ok := scroll_vbar_rects(sc); ok && dagda.contains(track, p) {
				if dagda.contains(thumb, p) {
					h.scroll.dragging = true
					h.scroll.drag_id = sc.id
					h.scroll.drag_horizontal = false
					h.scroll.drag_grab_pos = p.y - thumb.y
					return true, false
				}
				// Track click: jump thumb centre to p.y.
				travel := max(track.height - thumb.height, 1)
				t := clamp((p.y - track.y - thumb.height * 0.5) / travel, 0, 1)
				h.scroll.dragging = true
				h.scroll.drag_id = sc.id
				h.scroll.drag_horizontal = false
				h.scroll.drag_grab_pos = thumb.height * 0.5
				changed := host_scroll_set_offset(h, sc.id, {sc.offset.x, t * sc.max_offset.y})
				return true, changed
			}
			if track, thumb, ok := scroll_hbar_rects(sc); ok && dagda.contains(track, p) {
				if dagda.contains(thumb, p) {
					h.scroll.dragging = true
					h.scroll.drag_id = sc.id
					h.scroll.drag_horizontal = true
					h.scroll.drag_grab_pos = p.x - thumb.x
					return true, false
				}
				travel := max(track.width - thumb.width, 1)
				t := clamp((p.x - track.x - thumb.width * 0.5) / travel, 0, 1)
				h.scroll.dragging = true
				h.scroll.drag_id = sc.id
				h.scroll.drag_horizontal = true
				h.scroll.drag_grab_pos = thumb.width * 0.5
				changed := host_scroll_set_offset(h, sc.id, {t * sc.max_offset.x, sc.offset.y})
				return true, changed
			}
		}
	case .MOUSE_MOTION:
		if !h.scroll.dragging {
			return false, false
		}
		sc, ok := dagda.scroll_container_of(h.frame, h.scroll.drag_id)
		if !ok {
			h.scroll.dragging = false
			return true, false
		}
		if !h.scroll.drag_horizontal {
			if track, thumb, vok := scroll_vbar_rects(sc); vok {
				travel := max(track.height - thumb.height, 1)
				t := clamp((ev.motion.y - h.scroll.drag_grab_pos - track.y) / travel, 0, 1)
				changed := host_scroll_set_offset(h, sc.id, {sc.offset.x, t * sc.max_offset.y})
				return true, changed
			}
		} else {
			if track, thumb, hok := scroll_hbar_rects(sc); hok {
				travel := max(track.width - thumb.width, 1)
				t := clamp((ev.motion.x - h.scroll.drag_grab_pos - track.x) / travel, 0, 1)
				changed := host_scroll_set_offset(h, sc.id, {t * sc.max_offset.x, sc.offset.y})
				return true, changed
			}
		}
		return true, false
	case .MOUSE_BUTTON_UP:
		if h.scroll.dragging && ev.button.button == sdl.BUTTON_LEFT {
			h.scroll.dragging = false
			return true, false
		}
	}
	return false, false
}

// scroll_handle_key provides default keyboard scrolling (Up, Down, PageUp,
// PageDown, Home, End) when no text field, menu, or App.on_key consumed the key.
@(private = "package")
scroll_handle_key :: proc(h: ^Host, key: Key, mods: Key_Mods) -> bool {
	if len(h.frame.scroll_containers) == 0 || .Ctrl in mods || .Alt in mods || .GUI in mods {
		return false
	}
	// Pick container owning the focused element, or fall back to the first container.
	target_id := h.frame.scroll_containers[0].id
	if h.text_edit.focused {
		if el, ok := dagda.find(h.frame, h.text_edit.active_id); ok && el.has_clip {
			target_id = el.scroll_container_id
		}
	} else if h.focus.has_focus {
		if el, ok := dagda.find(h.frame, h.focus.focused_id); ok && el.has_clip {
			target_id = el.scroll_container_id
		}
	}
	sc, ok := dagda.scroll_container_of(h.frame, target_id)
	if !ok {
		return false
	}
	page := max(sc.viewport_canvas.height - SCROLL_LINE_STEP, SCROLL_LINE_STEP)
	next := sc.offset
	#partial switch key {
	case .Down:
		next.y += SCROLL_LINE_STEP
	case .Up:
		next.y -= SCROLL_LINE_STEP
	case .PageDown:
		next.y += page
	case .PageUp:
		next.y -= page
	case .Home:
		next.y = 0
	case .End:
		next.y = sc.max_offset.y
	case:
		return false
	}
	return host_scroll_set_offset(h, sc.id, next)
}

// scroll_ensure_focused_visible checks whether keyboard or text-edit focus
// moved onto a scrolled child element and minimally scrolls its owning
// container so the focused element is visible. Returns true if a rebuild is
// needed.
@(private = "package")
scroll_ensure_focused_visible :: proc(h: ^Host) -> bool {
	if len(h.frame.scroll_containers) == 0 {
		h.scroll.has_last_focus = false
		return false
	}
	has_f := h.text_edit.focused || h.focus.has_focus
	fid := h.text_edit.focused ? h.text_edit.active_id : h.focus.focused_id
	if !has_f {
		h.scroll.has_last_focus = false
		return false
	}
	if h.scroll.has_last_focus && h.scroll.last_focus_id == fid {
		return false
	}
	h.scroll.has_last_focus = true
	h.scroll.last_focus_id = fid

	el, found := dagda.find(h.frame, fid)
	if !found || !el.has_clip {
		return false
	}
	sc, ok := dagda.scroll_container_of(h.frame, el.scroll_container_id)
	if !ok {
		return false
	}
	// Recover content coordinates from shifted canvas_bounds.
	content_rect := dagda.Rect{
		x      = el.canvas_bounds.x - sc.viewport_canvas.x + sc.offset.x,
		y      = el.canvas_bounds.y - sc.viewport_canvas.y + sc.offset.y,
		width  = el.canvas_bounds.width,
		height = el.canvas_bounds.height,
	}
	return host_scroll_into_view_rect(h, sc.id, content_rect)
}

// --- Driver host operations (canonical named-op registry) ---

@(private = "file")
json_number_f32 :: proc(v: json.Value) -> (f32, bool) {
	switch n in v {
	case json.Float:
		return f32(n), true
	case json.Integer:
		return f32(n), true
	case json.Null, json.Boolean, json.String, json.Array, json.Object:
		return 0, false
	}
	return 0, false
}

@(private = "file")
json_u64 :: proc(v: json.Value) -> (u64, bool) {
	switch n in v {
	case json.Integer:
		if n < 0 { return 0, false }
		return u64(n), true
	case json.Float:
		if n < 0 || math.is_nan(n) || math.is_inf(n) || math.trunc(n) != n { return 0, false }
		return u64(n), true
	case json.Null, json.Boolean, json.String, json.Array, json.Object:
		return 0, false
	}
	return 0, false
}

@(private = "file")
write_scroll_container_json :: proc(b: ^strings.Builder, sc: dagda.Resolved_Scroll_Container) {
	strings.write_string(b, "{\"id\":")
	strings.write_u64(b, u64(sc.id))
	strings.write_string(b, ",\"role\":")
	driver.write_json_string(b, sc.role)
	strings.write_string(b, ",\"offset\":{\"x\":")
	driver.write_f32_exact(b, sc.offset.x)
	strings.write_string(b, ",\"y\":")
	driver.write_f32_exact(b, sc.offset.y)
	strings.write_string(b, "},\"max_offset\":{\"x\":")
	driver.write_f32_exact(b, sc.max_offset.x)
	strings.write_string(b, ",\"y\":")
	driver.write_f32_exact(b, sc.max_offset.y)
	strings.write_string(b, "},\"viewport\":{\"x\":")
	driver.write_f32_exact(b, sc.viewport_canvas.x)
	strings.write_string(b, ",\"y\":")
	driver.write_f32_exact(b, sc.viewport_canvas.y)
	strings.write_string(b, ",\"width\":")
	driver.write_f32_exact(b, sc.viewport_canvas.width)
	strings.write_string(b, ",\"height\":")
	driver.write_f32_exact(b, sc.viewport_canvas.height)
	strings.write_string(b, "},\"content_size\":{\"width\":")
	driver.write_f32_exact(b, sc.content_size.width)
	strings.write_string(b, ",\"height\":")
	driver.write_f32_exact(b, sc.content_size.height)
	strings.write_byte(b, '}')
	if sc.virtual_list.row_count > 0 && sc.virtual_list.row_height > 0 {
		strings.write_string(b, ",\"virtual_list\":{\"row_count\":")
		strings.write_int(b, sc.virtual_list.row_count)
		strings.write_string(b, ",\"row_height\":")
		driver.write_f32_exact(b, sc.virtual_list.row_height)
		strings.write_string(b, ",\"visible_first\":")
		strings.write_int(b, sc.visible_rows.first)
		strings.write_string(b, ",\"visible_count\":")
		strings.write_int(b, sc.visible_rows.count)
		strings.write_byte(b, '}')
	}
	strings.write_byte(b, '}')
}

@(private = "package")
scroll_register_ops :: proc(srv: ^driver.Server, h: ^Host) -> driver.Host_Op_Error {
	if srv == nil || h == nil {
		return .Invalid
	}
	if err := driver.server_register_op(srv, {
		name   = "scroll",
		access = .Read,
		ctx    = h,
		handle = host_driver_scroll_op,
	}); err != .None {
		return err
	}
	if err := driver.server_register_op(srv, {
		name   = "scroll-set",
		access = .Mutate,
		ctx    = h,
		handle = host_driver_scroll_op,
	}); err != .None {
		return err
	}
	return driver.server_register_op(srv, {
		name   = "scroll-into-view",
		access = .Mutate,
		ctx    = h,
		handle = host_driver_scroll_op,
	})
}

@(private = "package")
host_driver_scroll_op :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (reply: string, applied: bool) {
	_ = frame
	h := (^Host)(ctx)
	if h == nil {
		return driver.reply_error("Host_Unavailable"), false
	}

	if req.op == "scroll" {
		if id_val, has_id := req.obj["id"]; has_id {
			cid, ok_id := json_u64(id_val)
			if !ok_id {
				return driver.reply_error("Invalid_Id"), false
			}
			sc, found := dagda.scroll_container_of(h.frame, dagda.Object_Id(cid))
			if !found {
				return driver.reply_error("Unknown_Scroll_Container"), false
			}
			b: strings.Builder
			strings.builder_init(&b)
			strings.write_string(&b, "{\"ok\":true,\"container\":")
			write_scroll_container_json(&b, sc)
			strings.write_byte(&b, '}')
			return strings.to_string(b), false
		}
		b: strings.Builder
		strings.builder_init(&b)
		strings.write_string(&b, "{\"ok\":true,\"containers\":[")
		for sc, i in h.frame.scroll_containers {
			if i > 0 { strings.write_byte(&b, ',') }
			write_scroll_container_json(&b, sc)
		}
		strings.write_string(&b, "]}")
		return strings.to_string(b), false
	}

	if req.op == "scroll-set" {
		id_val, has_id := req.obj["id"]
		cid, ok_id := json_u64(id_val)
		if !has_id || !ok_id {
			return driver.reply_error("Invalid_Id"), false
		}
		sc, found := dagda.scroll_container_of(h.frame, dagda.Object_Id(cid))
		if !found {
			return driver.reply_error("Unknown_Scroll_Container"), false
		}
		next := sc.offset
		has_coord := false
		if xv, has_x := req.obj["x"]; has_x {
			xf, ok_x := json_number_f32(xv)
			if !ok_x || !dagda.scroll_finite(xf) { return driver.reply_error("Invalid_Offset"), false }
			next.x = xf
			has_coord = true
		}
		if yv, has_y := req.obj["y"]; has_y {
			yf, ok_y := json_number_f32(yv)
			if !ok_y || !dagda.scroll_finite(yf) { return driver.reply_error("Invalid_Offset"), false }
			next.y = yf
			has_coord = true
		}
		if !has_coord {
			return driver.reply_error("Missing_Offset"), false
		}
		clamped := dagda.scroll_clamp_offset(next, sc.content_size, {sc.viewport_canvas.width, sc.viewport_canvas.height})
		changed := host_scroll_set_offset(h, sc.id, clamped)
		b: strings.Builder
		strings.builder_init(&b)
		strings.write_string(&b, "{\"ok\":true,\"id\":")
		strings.write_u64(&b, u64(sc.id))
		strings.write_string(&b, ",\"offset\":{\"x\":")
		driver.write_f32_exact(&b, clamped.x)
		strings.write_string(&b, ",\"y\":")
		driver.write_f32_exact(&b, clamped.y)
		strings.write_string(&b, "}}")
		return strings.to_string(b), changed
	}

	if req.op == "scroll-into-view" {
		// Form 1: {"op":"scroll-into-view","container":<cid>,"row":<index>}
		if c_val, has_c := req.obj["container"]; has_c {
			cid, ok_c := json_u64(c_val)
			r_val, has_r := req.obj["row"]
			row_u, ok_r := json_u64(r_val)
			if !ok_c || !has_r || !ok_r {
				return driver.reply_error("Invalid_Scroll_Target"), false
			}
			sc, found := dagda.scroll_container_of(h.frame, dagda.Object_Id(cid))
			if !found {
				return driver.reply_error("Unknown_Scroll_Container"), false
			}
			if sc.virtual_list.row_count <= 0 || sc.virtual_list.row_height <= 0 || row_u >= u64(sc.virtual_list.row_count) {
				return driver.reply_error("Row_Out_Of_Range"), false
			}
			target := dagda.Rect{
				x      = 0,
				y      = f32(row_u) * sc.virtual_list.row_height,
				width  = sc.viewport_canvas.width,
				height = sc.virtual_list.row_height,
			}
			changed := host_scroll_into_view_rect(h, sc.id, target)
			off, _ := scroll_get_raw_offset(&h.scroll, sc.id)
			b: strings.Builder
			strings.builder_init(&b)
			strings.write_string(&b, "{\"ok\":true,\"container\":")
			strings.write_u64(&b, u64(sc.id))
			strings.write_string(&b, ",\"row\":")
			strings.write_u64(&b, row_u)
			strings.write_string(&b, ",\"offset\":{\"x\":")
			driver.write_f32_exact(&b, off.x)
			strings.write_string(&b, ",\"y\":")
			driver.write_f32_exact(&b, off.y)
			strings.write_string(&b, "}}")
			return strings.to_string(b), changed
		}

		// Form 2: {"op":"scroll-into-view","id":<element_id>}
		// Works for both materialized children AND unbuilt virtualized rows
		// whose stable ID falls within a container's Virtual_List_Spec range.
		id_val, has_id := req.obj["id"]
		raw_id, ok_id := json_u64(id_val)
		if !has_id || !ok_id {
			return driver.reply_error("Invalid_Id"), false
		}
		target_id := dagda.Object_Id(raw_id)

		if el, found := dagda.find(h.frame, target_id); found && el.has_clip {
			sc, ok_sc := dagda.scroll_container_of(h.frame, el.scroll_container_id)
			if !ok_sc {
				return driver.reply_error("Unknown_Scroll_Container"), false
			}
			content_rect := dagda.Rect{
				x      = el.canvas_bounds.x - sc.viewport_canvas.x + sc.offset.x,
				y      = el.canvas_bounds.y - sc.viewport_canvas.y + sc.offset.y,
				width  = el.canvas_bounds.width,
				height = el.canvas_bounds.height,
			}
			changed := host_scroll_into_view_rect(h, sc.id, content_rect)
			off, _ := scroll_get_raw_offset(&h.scroll, sc.id)
			b: strings.Builder
			strings.builder_init(&b)
			strings.write_string(&b, "{\"ok\":true,\"container\":")
			strings.write_u64(&b, u64(sc.id))
			strings.write_string(&b, ",\"id\":")
			strings.write_u64(&b, raw_id)
			strings.write_string(&b, ",\"offset\":{\"x\":")
			driver.write_f32_exact(&b, off.x)
			strings.write_string(&b, ",\"y\":")
			driver.write_f32_exact(&b, off.y)
			strings.write_string(&b, "}}")
			return strings.to_string(b), changed
		}

		for sc in h.frame.scroll_containers {
			if row_idx, ok_row := dagda.virtual_row_index_for_id(sc.virtual_list, target_id); ok_row {
				target := dagda.Rect{
					x      = 0,
					y      = f32(row_idx) * sc.virtual_list.row_height,
					width  = sc.viewport_canvas.width,
					height = sc.virtual_list.row_height,
				}
				changed := host_scroll_into_view_rect(h, sc.id, target)
				off, _ := scroll_get_raw_offset(&h.scroll, sc.id)
				b: strings.Builder
				strings.builder_init(&b)
				strings.write_string(&b, "{\"ok\":true,\"container\":")
				strings.write_u64(&b, u64(sc.id))
				strings.write_string(&b, ",\"id\":")
				strings.write_u64(&b, raw_id)
				strings.write_string(&b, ",\"row\":")
				strings.write_int(&b, row_idx)
				strings.write_string(&b, ",\"offset\":{\"x\":")
				driver.write_f32_exact(&b, off.x)
				strings.write_string(&b, ",\"y\":")
				driver.write_f32_exact(&b, off.y)
				strings.write_string(&b, "}}")
				return strings.to_string(b), changed
			}
		}

		return driver.reply_error("Unknown_Object"), false
	}

	return driver.reply_error("Unknown_Operation"), false
}
