package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

THUMB_A_ID :: dagda.Object_Id(10)
THUMB_B_ID :: dagda.Object_Id(20)
STATUS_ID :: dagda.Object_Id(30)
NOTES_ID :: dagda.Object_Id(40)
BTN_ID :: dagda.Object_Id(50)

State :: struct {
	selected:     dagda.Object_Id,
	opened:       dagda.Object_Id,
	opens:        int,
	btn_hits:     int,
	a_x, a_y:     f32,
	b_x, b_y:     f32,
	dragging_id:  dagda.Object_Id,
	drag_dx:      f32,
	drag_dy:      f32,
	notes:        string,
	notes_buf:    [64]u8,
	status_buf:   [160]u8,
	elements:     [5]dagda.Canvas_Element,
	editable:     [1]dagda.Object_Id,
}

tile_name :: proc(id: dagda.Object_Id) -> string {
	switch id {
	case THUMB_A_ID: return "A"
	case THUMB_B_ID: return "B"
	case:            return "none"
	}
}

build_canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^State)(data)
	status := fmt.bprintf(
		s.status_buf[:],
		"selected=%s opened=%s opens=%d btn=%d a=%.0f,%.0f b=%.0f,%.0f",
		tile_name(s.selected),
		tile_name(s.opened),
		s.opens,
		s.btn_hits,
		s.a_x,
		s.a_y,
		s.b_x,
		s.b_y,
	)
	s.elements = {
		{info = {id = THUMB_A_ID, role = "thumb.a"}, kind = .Rectangle, text = "Slide A", bounds = {s.a_x, s.a_y, 140, 90}},
		{info = {id = THUMB_B_ID, role = "thumb.b"}, kind = .Rectangle, text = "Slide B", bounds = {s.b_x, s.b_y, 140, 90}},
		{info = {id = STATUS_ID, role = "status"}, kind = .Label, text = status, bounds = {20, 200, 560, 28}},
		{info = {id = NOTES_ID, role = "notes"}, kind = .Label, text = s.notes, bounds = {20, 240, 240, 32}},
		{info = {id = BTN_ID, role = "toolbar.btn"}, kind = .Button, text = "Action", bounds = {280, 240, 100, 32}},
	}
	return {size = {600, 300}, elements = s.elements[:]}
}

on_pointer :: proc(data: rawptr, ev: sdlhost.Pointer_Event) -> bool {
	s := (^State)(data)
	switch ev.phase {
	case .Press:
		if !ev.has_target || (ev.target_id != THUMB_A_ID && ev.target_id != THUMB_B_ID) {
			s.dragging_id = 0
			return false
		}
		s.selected = ev.target_id
		clicks := sdlhost.current_pointer_clicks()
		if clicks == 2 {
			s.opened = ev.target_id
			s.opens += 1
			s.dragging_id = 0
			return true
		}
		s.dragging_id = ev.target_id
		if ev.target_id == THUMB_A_ID {
			s.drag_dx = ev.point.x - s.a_x
			s.drag_dy = ev.point.y - s.a_y
		} else {
			s.drag_dx = ev.point.x - s.b_x
			s.drag_dy = ev.point.y - s.b_y
		}
		return true
	case .Move:
		if s.dragging_id == THUMB_A_ID {
			s.a_x = ev.point.x - s.drag_dx
			s.a_y = ev.point.y - s.drag_dy
			return true
		}
		if s.dragging_id == THUMB_B_ID {
			s.b_x = ev.point.x - s.drag_dx
			s.b_y = ev.point.y - s.drag_dy
			return true
		}
		return false
	case .Release, .Cancel:
		s.dragging_id = 0
		return false
	}
	return false
}

on_key :: proc(data: rawptr, key: sdlhost.Key, mods: sdlhost.Key_Mods, repeat: bool) -> bool {
	s := (^State)(data)
	#partial switch key {
	case .Left:
		s.selected = THUMB_A_ID
		return true
	case .Right:
		s.selected = THUMB_B_ID
		return true
	case .Enter:
		if !repeat && (s.selected == THUMB_A_ID || s.selected == THUMB_B_ID) {
			s.opened = s.selected
			s.opens += 1
			return true
		}
	}
	return false
}

on_handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	s := (^State)(data)
	if id == BTN_ID && action == .Activate {
		s.btn_hits += 1
		return true
	}
	return false
}

on_commit :: proc(data: rawptr, id: dagda.Object_Id, proposed: string) -> bool {
	s := (^State)(data)
	if id == NOTES_ID && len(proposed) <= len(s.notes_buf) {
		copy(s.notes_buf[:], proposed)
		s.notes = string(s.notes_buf[:len(proposed)])
		return true
	}
	return false
}

main :: proc() {
	st := State{
		a_x      = 40,
		a_y      = 40,
		b_x      = 240,
		b_y      = 40,
		notes    = "Notes",
		editable = {NOTES_ID},
	}
	app := sdlhost.App{
		title                 = "Slide Sorter",
		width                 = 600,
		height                = 300,
		user_data             = &st,
		canvas                = build_canvas,
		handle                = on_handle,
		on_pointer            = on_pointer,
		on_key                = on_key,
		text_edit             = {enabled = true, on_commit = on_commit},
		editable_text_targets = st.editable[:],
	}
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: slide-sorter [--size WxH] [--control-stdin] [--socket PATH]")
		os.exit(2)
	}
	os.exit(sdlhost.run(app, opts))
}
