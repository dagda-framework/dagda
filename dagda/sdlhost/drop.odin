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

// push_sdl_file_drop queues a complete SDL3 drop sequence (DROP_BEGIN,
// DROP_POSITION, DROP_FILE, DROP_COMPLETE) onto the SDL event queue so
// --control-stdin drops traverse the exact same host_dispatch_drop_event path
// as OS drag-and-drop events.
@(private = "package")
push_sdl_file_drop :: proc(h: ^Host, x, y: f32, path: string) -> bool {
	if h == nil || len(path) == 0 || strings.index_byte(path, 0) >= 0 {
		return false
	}
	cstr, err := strings.clone_to_cstring(path)
	if err != nil || cstr == nil {
		delete(cstr)
		return false
	}
	prev_len := len(h.queued_control_cstrs)
	_, append_err := append(&h.queued_control_cstrs, cstr)
	if append_err != nil || len(h.queued_control_cstrs) != prev_len + 1 {
		delete(cstr)
		return false
	}

	win_id: sdl.WindowID = h.window != nil ? sdl.GetWindowID(h.window) : 0

	begin_ev: sdl.Event
	begin_ev.type = .DROP_BEGIN
	begin_ev.drop.windowID = win_id
	if !sdl.PushEvent(&begin_ev) {
		_ = pop(&h.queued_control_cstrs)
		delete(cstr)
		return false
	}

	pos_ev: sdl.Event
	pos_ev.type = .DROP_POSITION
	pos_ev.drop.windowID = win_id
	pos_ev.drop.x = x
	pos_ev.drop.y = y
	if !sdl.PushEvent(&pos_ev) {
		_ = pop(&h.queued_control_cstrs)
		delete(cstr)
		return false
	}

	file_ev: sdl.Event
	file_ev.type = .DROP_FILE
	file_ev.drop.windowID = win_id
	file_ev.drop.x = x
	file_ev.drop.y = y
	file_ev.drop.data = cstr
	if !sdl.PushEvent(&file_ev) {
		_ = pop(&h.queued_control_cstrs)
		delete(cstr)
		return false
	}

	complete_ev: sdl.Event
	complete_ev.type = .DROP_COMPLETE
	complete_ev.drop.windowID = win_id
	complete_ev.drop.x = x
	complete_ev.drop.y = y
	return sdl.PushEvent(&complete_ev)
}
