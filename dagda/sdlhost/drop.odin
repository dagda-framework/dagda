package sdlhost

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
	in_batch:  bool,
	hovering:  bool,
	has_point: bool,
	point:     dagda.Point, // last logical window point seen during the drop
	paths:     [dynamic]string,
}

@(private = "package")
drop_clear_paths :: proc(d: ^Drop_State) {
	for p in d.paths {
		delete(p)
	}
	clear(&d.paths)
}

@(private = "package")
drop_destroy :: proc(d: ^Drop_State) {
	drop_clear_paths(d)
	delete(d.paths)
	d^ = {}
}

@(private = "file")
drop_map_point :: proc(h: ^Host, win_point: dagda.Point) -> (point: dagda.Point, in_canvas: bool, has_target: bool, target_id: dagda.Object_Id) {
	point = win_point
	in_canvas = true
	if h.frame.has_canvas {
		t := h.frame.transform
		fitted := dagda.Rect{
			x      = t.offset.x,
			y      = t.offset.y,
			width  = t.canvas.width * t.scale,
			height = t.canvas.height * t.scale,
		}
		in_canvas = dagda.contains(fitted, win_point)
		point, _ = window_to_canvas_unclamped(t, win_point)
	}
	target_id, has_target = dagda.hit_test(h.frame, win_point)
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

	needs_rebuild := false
	#partial switch ev.type {
	case .DROP_BEGIN:
		drop_clear_paths(&h.drop)
		h.drop.in_batch = true
		h.drop.hovering = false
		h.drop.has_point = false
		h.drop.point = {}

	case .DROP_POSITION:
		win_point := dagda.Point{x = ev.drop.x, y = ev.drop.y}
		h.drop.point = win_point
		h.drop.has_point = true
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
		if ev.drop.x != 0 || ev.drop.y != 0 || !h.drop.has_point {
			h.drop.point = {x = ev.drop.x, y = ev.drop.y}
			h.drop.has_point = true
		}
		if ev.drop.data != nil {
			path := string(ev.drop.data)
			if len(path) > 0 {
				if h.drop.in_batch {
					cloned, err := strings.clone(path)
					if err == nil {
						append(&h.drop.paths, cloned)
					}
				} else {
					single := [1]string{path}
					if drop_deliver_files(h, single[:], h.drop.point) {
						needs_rebuild = true
					}
				}
			}
		}

	case .DROP_TEXT:
		// Preserve text drops into a focused editable field without
		// invoking on_file_drop.
		if ev.drop.data != nil && h.text_edit.focused {
			text_ev: sdl.Event
			text_ev.type = .TEXT_INPUT
			text_ev.text.windowID = ev.drop.windowID
			text_ev.text.text = ev.drop.data
			if !host_dispatch_text_event(h, &text_ev) {
				return false
			}
		}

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
		if len(h.drop.paths) > 0 {
			if drop_deliver_files(h, h.drop.paths[:], h.drop.point) {
				needs_rebuild = true
			}
		}
		drop_clear_paths(&h.drop)
		h.drop.in_batch = false
		h.drop.has_point = false
	}

	if needs_rebuild {
		if !host_rebuild_frame(h) {
			return false
		}
		h.needs_redraw = true
	}
	return true
}
