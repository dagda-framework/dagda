package sdlhost

import "dagda:dagda"
import sdl "vendor:sdl3"

// Pointer_Phase identifies the lifecycle stage of a canvas pointer gesture.
Pointer_Phase :: enum {
	Press,
	Move,
	Release,
	Cancel,
}

// Pointer_Event carries a canvas pointer gesture transition with a stable
// target ID (captured on press) and logical canvas coordinates.
Pointer_Event :: struct {
	phase:      Pointer_Phase,
	has_target: bool,
	target_id:  dagda.Object_Id,
	point:      dagda.Point,
	region:     Edge_Region, // captured at press; Interior for ordinary gestures
	// Modifiers held when the gesture's press arrived (#259), in event order:
	// keys whose down/up events were dispatched before the press, never later
	// queued ones. Captured at press like region: Move, Release and Cancel
	// repeat them, so pressing or releasing Shift mid-drag does not change
	// what the gesture means. Ctrl is Control on every platform; GUI is
	// Command on macOS.
	modifiers:  Key_Mods,
}

@(thread_local, private = "file")
dispatch_pointer_clicks: u8

// current_pointer_clicks returns the platform click count (1 for a single
// press, 2 for a double-click, ...) while executing an App.on_pointer .Press
// callback on this thread, and 0 on .Move, .Release, .Cancel, or outside
// App.on_pointer.
current_pointer_clicks :: proc() -> u8 {
	return dispatch_pointer_clicks
}

// Pointer_Handler receives canvas pointer gesture events and returns true
// when application state changed and the host should rebuild the frame.
Pointer_Handler :: #type proc(user_data: rawptr, ev: Pointer_Event) -> bool

// Pointer_State tracks an active left-button pointer gesture in sdlhost.
Pointer_State :: struct {
	active:      bool,
	has_target:  bool,
	target_id:   dagda.Object_Id,
	press_point: dagda.Point,
	last_point:  dagda.Point,
	moved:       bool,
	region:      Edge_Region,
	modifiers:   Key_Mods,
	use_zoom:    bool,
	// The press target was disabled during the gesture (#243): the release
	// still reaches App.on_pointer, but never activates it, even if it was
	// enabled again before the release.
	no_click:    bool,
}

// Pointer_Result summarizes how pointer_handle_event processed an SDL event.
Pointer_Result :: struct {
	changed:         bool,
	consumed:        bool,
	cancelled:       bool,
	suppress_click:  bool,
	has_click_id:    bool,
	click_target_id: dagda.Object_Id,
}

window_to_canvas_unclamped :: proc(t: dagda.Canvas_Transform, p: dagda.Point) -> (dagda.Point, bool) {
	if t.scale <= 0 {
		return {}, false
	}
	return {x = (p.x - t.offset.x) / t.scale, y = (p.y - t.offset.y) / t.scale}, true
}

pointer_cancel :: proc(
	p: ^Pointer_State,
	handler: Pointer_Handler,
	user_data: rawptr,
) -> (cancelled: bool, changed: bool) {
	if !p.active {
		return false, false
	}
	pe := Pointer_Event{
		phase      = .Cancel,
		region     = p.region,
		modifiers  = p.modifiers,
		has_target = p.has_target,
		target_id  = p.target_id,
		point      = p.last_point,
	}
	p^ = {}
	if handler != nil {
		prev_clicks := dispatch_pointer_clicks
		dispatch_pointer_clicks = 0
		changed = handler(user_data, pe)
		dispatch_pointer_clicks = prev_clicks
	}
	return true, changed
}

// pointer_try_activate activates target_id on release only if the exact same
// stable element ID is still under the release point and supports .Activate.
pointer_try_activate :: proc(
	frame: dagda.Frame,
	win_p: dagda.Point,
	target_id: dagda.Object_Id,
	handler: dagda.Action_Handler,
	user_data: rawptr,
) -> bool {
	hit_id, hit := dagda.hit_test(frame, win_p)
	if !hit || hit_id != target_id {
		return false
	}
	return dagda.invoke(frame, target_id, .Activate, handler, user_data) == .Applied
}

// pointer_handle_event translates SDL pointer/cancel events on a canvas frame
// into Pointer_Event callbacks with a stable target ID and logical canvas
// coordinates.
//
// On release without motion, Pointer_Result reports has_click_id=true with the
// originally pressed target's stable ID and suppress_click=false so the host
// can activate that element only if it is still under the pointer.
pointer_handle_event :: proc(
	p: ^Pointer_State,
	frame: dagda.Frame,
	ev: ^sdl.Event,
	handler: Pointer_Handler,
	user_data: rawptr,
	press_region: Edge_Region = .Interior,
	press_modifiers: Key_Mods = {},
) -> (res: Pointer_Result) {
	if !frame.has_canvas || handler == nil {
		return {}
	}

	#partial switch ev.type {
	case .MOUSE_BUTTON_DOWN:
		if ev.button.button == sdl.BUTTON_LEFT {
			win_p := dagda.Point{x = ev.button.x, y = ev.button.y}
			id, hit := dagda.hit_test(frame, win_p)
			use_zoom := false
			if frame.has_zoom {
				if hit {
					if el, ok := dagda.find(frame, id); ok {
						use_zoom = el.zoomed
					}
				} else if dagda.contains(frame.zoom_clip_window, win_p) {
					use_zoom = true
				}
			}
			active_t := use_zoom ? frame.zoom_transform : frame.transform
			canvas_p, in_canvas := dagda.window_point_to_canvas(active_t, win_p)
			if !in_canvas {
				return {}
			}
			if p.active {
				cancelled, c := pointer_cancel(p, handler, user_data)
				res.cancelled = cancelled
				res.changed = c
			}
			p.active = true
			p.has_target = hit
			p.target_id = hit ? id : 0
			p.region = press_region
			p.modifiers = press_modifiers
			p.press_point = canvas_p
			p.last_point = canvas_p
			p.moved = false
			p.use_zoom = use_zoom
			clicks := ev.button.clicks > 0 ? ev.button.clicks : 1
			prev_clicks := dispatch_pointer_clicks
			dispatch_pointer_clicks = clicks
			changed := handler(user_data, {
				phase      = .Press,
				region     = p.region,
				modifiers  = p.modifiers,
				has_target = hit,
				target_id  = p.target_id,
				point      = canvas_p,
			})
			dispatch_pointer_clicks = prev_clicks
			if changed {
				res.changed = true
			}
			res.suppress_click = true
			res.consumed = true
			return res
		}
		if ev.button.button == sdl.BUTTON_RIGHT && p.active {
			res.cancelled, res.changed = pointer_cancel(p, handler, user_data)
			res.suppress_click = true
			res.consumed = true
			return res
		}

	case .MOUSE_MOTION:
		if !p.active {
			return {}
		}
		active_t := (p.use_zoom && frame.has_zoom) ? frame.zoom_transform : frame.transform
		canvas_p, ok := window_to_canvas_unclamped(active_t, {x = ev.motion.x, y = ev.motion.y})
		if !ok {
			res.consumed = true
			return res
		}
		if canvas_p != p.press_point {
			p.moved = true
		}
		p.last_point = canvas_p
		prev_clicks := dispatch_pointer_clicks
		dispatch_pointer_clicks = 0
		res.changed = handler(user_data, {
			phase      = .Move,
			region     = p.region,
			modifiers  = p.modifiers,
			has_target = p.has_target,
			target_id  = p.target_id,
			point      = canvas_p,
		})
		dispatch_pointer_clicks = prev_clicks
		res.consumed = true
		return res

	case .MOUSE_BUTTON_UP:
		if ev.button.button == sdl.BUTTON_LEFT && p.active {
			active_t := (p.use_zoom && frame.has_zoom) ? frame.zoom_transform : frame.transform
			canvas_p, ok := window_to_canvas_unclamped(active_t, {x = ev.button.x, y = ev.button.y})
			if !ok {
				canvas_p = p.last_point
			}
			if canvas_p != p.press_point {
				p.moved = true
			}
			was_moved := p.moved
			no_click := p.no_click
			had_target := p.has_target
			target_id := p.target_id
			pe := Pointer_Event{
				phase      = .Release,
				region     = p.region,
				modifiers  = p.modifiers,
				has_target = had_target,
				target_id  = target_id,
				point      = canvas_p,
			}
			p^ = {}
			prev_clicks := dispatch_pointer_clicks
			dispatch_pointer_clicks = 0
			res.changed = handler(user_data, pe)
			dispatch_pointer_clicks = prev_clicks
			res.consumed = true
			if !was_moved && had_target && !no_click {
				res.has_click_id = true
				res.click_target_id = target_id
				res.suppress_click = false
			} else {
				res.suppress_click = true
			}
			return res
		}

	case .KEY_DOWN:
		if ev.key.key == sdl.K_ESCAPE && p.active {
			res.cancelled, res.changed = pointer_cancel(p, handler, user_data)
			res.suppress_click = true
			res.consumed = true
			return res
		}

	case .WINDOW_FOCUS_LOST:
		if p.active {
			res.cancelled, res.changed = pointer_cancel(p, handler, user_data)
			res.suppress_click = true
			res.consumed = false
			return res
		}
	}

	return {}
}

// current_activation_click describes a pointer click during App.handle.
// Keyboard, accessibility and driver activations have a zero click count.
@(thread_local, private="package")
activation_click: struct {mods: Key_Mods, count: u8}

current_activation_click :: proc() -> (Key_Mods, u8) {
	return activation_click.mods, activation_click.count
}
