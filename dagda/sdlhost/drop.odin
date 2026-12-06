package sdlhost

import "core:math"
import "core:strconv"
import "core:strings"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Drop_Phase identifies the stage of an external drag-and-drop hover over the
// window for App.on_drop_hover.
Drop_Phase :: enum {
	Enter,
	Move,
	Leave,
}

// Drop_Hover_Event reports drag-over position and target while an external
// drop gesture moves over the window. point is in canvas coordinates for
// canvas apps (or logical window coordinates for flow layout). in_canvas is
// true when the window point lies inside the fitted canvas rectangle (always
// true for flow layout); drops over the letterbox report in_canvas = false
// and has_target = false.
Drop_Hover_Event :: struct {
	phase:      Drop_Phase,
	point:      dagda.Point,
	in_canvas:  bool,
	has_target: bool,
	target_id:  dagda.Object_Id,
}

// File_Drop_Event reports one completed drop of one or more file paths onto
// the window. paths and its strings are borrowed for the duration of the
// callback only; copy any path you need to retain. point, in_canvas,
// has_target, and target_id are mapped against the current resolved frame.
File_Drop_Event :: struct {
	paths:      []string,
	point:      dagda.Point,
	in_canvas:  bool,
	has_target: bool,
	target_id:  dagda.Object_Id,
}

@(private = "package")
Drop_State :: struct {
	in_batch:     bool,
	batch_failed: bool,
	hovering:     bool,
	point:        dagda.Point, // last logical window point seen during the drop
	paths:        [dynamic]string,
}

@(private = "package")
drop_clear_paths :: proc(d: ^Drop_State) {
	alloc := d.paths.allocator.procedure != nil ? d.paths.allocator : context.allocator
	for p in d.paths {
		delete(p, alloc)
	}
	clear(&d.paths)
}

@(private = "package")
drop_destroy :: proc(d: ^Drop_State) {
	drop_clear_paths(d)
	delete(d.paths)
	d^ = {}
}

@(private = "package")
drop_map_point :: proc(h: ^Host, win_point: dagda.Point) -> (point: dagda.Point, in_canvas: bool, has_target: bool, target_id: dagda.Object_Id) {
	point = win_point
	in_canvas = true
	target_id, has_target = dagda.hit_test(h.frame, win_point)
	if h.frame.has_canvas {
		use_zoom := false
		if h.frame.has_zoom {
			if has_target {
				if el, ok := dagda.find(h.frame, target_id); ok {
					use_zoom = el.zoomed
				}
			} else if dagda.contains(h.frame.zoom_clip_window, win_point) {
				use_zoom = true
			}
		}
		t := use_zoom ? h.frame.zoom_transform : h.frame.transform
		if use_zoom {
			in_canvas = dagda.contains(h.frame.zoom_clip_window, win_point)
		} else {
			fitted := dagda.Rect{
				x      = t.offset.x,
				y      = t.offset.y,
				width  = t.canvas.width * t.scale,
				height = t.canvas.height * t.scale,
			}
			in_canvas = dagda.contains(fitted, win_point)
		}
		point, _ = window_to_canvas_unclamped(t, win_point)
	}
	return
}

@(private = "file")
drop_deliver_files :: proc(h: ^Host, paths: []string, win_point: dagda.Point) -> bool {
	if h.app.on_file_drop == nil || len(paths) == 0 {
		return false
	}
	point, in_canvas, has_target, target_id := drop_map_point(h, win_point)
	ev := File_Drop_Event{
		paths      = paths,
		point      = point,
		in_canvas  = in_canvas,
		has_target = has_target,
		target_id  = target_id,
	}
	return h.app.on_file_drop(h.app.user_data, ev)
}

// host_dispatch_drop_event handles SDL DROP_BEGIN, DROP_POSITION, DROP_FILE,
// DROP_TEXT, and DROP_COMPLETE events on the host thread. Returns false only
// if a frame rebuild requested by a callback failed.
@(private = "package")
host_dispatch_drop_event :: proc(h: ^Host, ev: ^sdl.Event) -> bool {
	if h.window != nil && ev.drop.windowID != 0 && ev.drop.windowID != sdl.GetWindowID(h.window) {
		return true
	}
	prev_host := dispatch_host
	dispatch_host = h
	defer dispatch_host = prev_host

	needs_rebuild := false
	#partial switch ev.type {
	case .DROP_BEGIN:
		drop_clear_paths(&h.drop)
		h.drop.in_batch = true
		h.drop.batch_failed = false
		h.drop.hovering = false
		h.drop.point = {}

	case .DROP_POSITION:
		win_point := dagda.Point{x = ev.drop.x, y = ev.drop.y}
		h.drop.point = win_point
		phase: Drop_Phase = h.drop.hovering ? .Move : .Enter
		h.drop.hovering = true
		if h.app.on_drop_hover != nil {
			point, in_canvas, has_target, target_id := drop_map_point(h, win_point)
			if h.app.on_drop_hover(h.app.user_data, Drop_Hover_Event{
				phase      = phase,
				point      = point,
				in_canvas  = in_canvas,
				has_target = has_target,
				target_id  = target_id,
			}) {
				needs_rebuild = true
			}
		}

	case .DROP_FILE:
		// SDL3 DropEvent.x/y are always valid on DROP_FILE, including {0, 0}.
		h.drop.point = {x = ev.drop.x, y = ev.drop.y}
		if h.app.on_file_drop == nil || ev.drop.data == nil {
			break
		}
		path := string(ev.drop.data)
		if len(path) == 0 {
			break
		}
		if h.drop.in_batch {
			if h.drop.batch_failed {
				break
			}
			alloc := h.drop.paths.allocator.procedure != nil ? h.drop.paths.allocator : context.allocator
			cloned, clone_err := strings.clone(path, alloc)
			if clone_err != nil || len(cloned) != len(path) {
				delete(cloned, alloc)
				drop_clear_paths(&h.drop)
				h.drop.batch_failed = true
				break
			}
			prev_len := len(h.drop.paths)
			_, app_err := append(&h.drop.paths, cloned)
			if app_err != nil || len(h.drop.paths) != prev_len + 1 {
				delete(cloned, alloc)
				drop_clear_paths(&h.drop)
				h.drop.batch_failed = true
			}
		} else {
			single := [1]string{path}
			if drop_deliver_files(h, single[:], h.drop.point) {
				needs_rebuild = true
			}
		}

	case .DROP_TEXT:
		// Preserve preexisting v0.4.0 behavior: DROP_TEXT is not routed into
		// editable fields and does not invoke on_file_drop.

	case .DROP_COMPLETE:
		if h.drop.hovering {
			h.drop.hovering = false
			if h.app.on_drop_hover != nil {
				point, in_canvas, has_target, target_id := drop_map_point(h, h.drop.point)
				if h.app.on_drop_hover(h.app.user_data, Drop_Hover_Event{
					phase      = .Leave,
					point      = point,
					in_canvas  = in_canvas,
					has_target = has_target,
					target_id  = target_id,
				}) {
					needs_rebuild = true
				}
			}
		}
		if !h.drop.batch_failed && len(h.drop.paths) > 0 {
			if drop_deliver_files(h, h.drop.paths[:], h.drop.point) {
				needs_rebuild = true
			}
		}
		drop_clear_paths(&h.drop)
		h.drop.in_batch = false
		h.drop.batch_failed = false
	}

	if needs_rebuild {
		if !host_rebuild_frame(h) {
			return false
		}
		h.needs_redraw = true
	}
	return true
}

// parse_control_drop parses `<x> <y> <path>` for the --control-stdin `drop`
// command. Paths may contain spaces.
@(private = "package")
parse_control_drop :: proc(rest: string) -> (x: f32, y: f32, path: string, ok: bool) {
	s := strings.trim_left_space(rest)
	sp1 := strings.index_byte(s, ' ')
	if sp1 <= 0 {
		return 0, 0, "", false
	}
	xv, ok_x := strconv.parse_f32(s[:sp1])
	if !ok_x || math.is_nan(xv) || math.is_inf(xv) {
		return 0, 0, "", false
	}
	s2 := strings.trim_left_space(s[sp1 + 1:])
	sp2 := strings.index_byte(s2, ' ')
	if sp2 <= 0 {
		return 0, 0, "", false
	}
	yv, ok_y := strconv.parse_f32(s2[:sp2])
	if !ok_y || math.is_nan(yv) || math.is_inf(yv) {
		return 0, 0, "", false
	}
	p := strings.trim_left_space(s2[sp2 + 1:])
	p = strings.trim_right(p, "\r")
	if len(p) == 0 || strings.index_byte(p, 0) >= 0 {
		return 0, 0, "", false
	}
	return xv, yv, p, true
}

@(private = "package")
Queued_Control_Drop :: struct {
	x:    f32,
	y:    f32,
	path: cstring,
}

@(private = "package")
host_clear_control_drops :: proc(h: ^Host) {
	if h == nil {
		return
	}
	for d in h.queued_control_drops {
		if d != nil {
			delete(d.path)
			free(d)
		}
	}
	clear(&h.queued_control_drops)
}

// push_sdl_file_drop queues a single owned SDL user event representing a
// complete file drop (all-or-nothing, preserving FIFO input ordering). When
// popped in the host event loop, host_dispatch_control_drop_event delivers the
// full DROP_BEGIN -> DROP_POSITION -> DROP_FILE -> DROP_COMPLETE sequence
// through host_dispatch_drop_event.
@(private = "package")
push_sdl_file_drop :: proc(h: ^Host, x, y: f32, path: string) -> bool {
	if h == nil || len(path) == 0 || strings.index_byte(path, 0) >= 0 {
		return false
	}
	if h.control_drop_event_type == 0 {
		ev_type := sdl.RegisterEvents(1)
		if ev_type == 0 || ev_type == max(u32) {
			return false
		}
		h.control_drop_event_type = ev_type
	}

	cstr, err := strings.clone_to_cstring(path)
	if err != nil || cstr == nil {
		delete(cstr)
		return false
	}
	payload, p_err := new(Queued_Control_Drop)
	if p_err != nil || payload == nil {
		delete(cstr)
		free(payload)
		return false
	}
	payload^ = {x = x, y = y, path = cstr}

	prev_len := len(h.queued_control_drops)
	_, append_err := append(&h.queued_control_drops, payload)
	if append_err != nil || len(h.queued_control_drops) != prev_len + 1 {
		delete(cstr)
		free(payload)
		return false
	}

	ev: sdl.Event
	ev.type = sdl.EventType(h.control_drop_event_type)
	ev.user.windowID = h.window != nil ? sdl.GetWindowID(h.window) : 0
	ev.user.data1 = payload
	if !sdl.PushEvent(&ev) {
		_ = pop(&h.queued_control_drops)
		delete(cstr)
		free(payload)
		return false
	}
	return true
}

// host_dispatch_control_drop_event delivers a queued synthetic control-stdin
// drop event through host_dispatch_drop_event as a complete drop sequence.
@(private = "package")
host_dispatch_control_drop_event :: proc(h: ^Host, ev: ^sdl.Event) -> bool {
	if h == nil || ev == nil || ev.user.data1 == nil {
		return true
	}
	payload := (^Queued_Control_Drop)(ev.user.data1)
	win_id := ev.user.windowID

	seq := [4]sdl.Event{
		{type = .DROP_BEGIN},
		{type = .DROP_POSITION},
		{type = .DROP_FILE},
		{type = .DROP_COMPLETE},
	}
	for &sub in seq {
		sub.drop.windowID = win_id
		sub.drop.x = payload.x
		sub.drop.y = payload.y
	}
	seq[2].drop.data = payload.path

	ok := true
	for &sub in seq {
		if !host_dispatch_drop_event(h, &sub) {
			ok = false
			break
		}
	}

	// Remove and free payload now that delivery has completed.
	for item, i in h.queued_control_drops {
		if item == payload {
			ordered_remove(&h.queued_control_drops, i)
			break
		}
	}
	delete(payload.path)
	free(payload)
	return ok
}
