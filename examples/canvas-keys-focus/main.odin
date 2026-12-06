// canvas-keys-focus exercises:
//   - Up, Down (with modifiers and repeat) and Delete delivered to App.on_key
//     when no editable field is focused
//   - Single-line and multiline editable field, menu, and IME precedence
//   - Clearing a selected box's outline in the very next frame via
//     App.on_text_selection when focus moves into an editable field
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

SINGLE_ID :: dagda.Object_Id(10)
MULTI_ID :: dagda.Object_Id(11)
BOX_ID :: dagda.Object_Id(12)
OUTLINE_ID :: dagda.Object_Id(13)
STATUS_ID :: dagda.Object_Id(14)
MENU_ITEM_ID :: dagda.Object_Id(20)
RESTORE_CMD_ID :: dagda.Object_Id(21)

SIZE :: dagda.Size{width = 640, height = 360}

State :: struct {
	single_text:  string,
	single_buf:   [128]u8,
	multi_text:   string,
	multi_buf:    [256]u8,
	box_y:        int,
	box_selected: bool,
	box_deleted:  int,
	key_calls:    int,
	builds:       int,
	sel_active:   bool,
	sel_id:       dagda.Object_Id,
	last_key:     string,
	status_buf:   [160]u8,
	elements:     [5]dagda.Canvas_Element,
	editable:     [2]dagda.Object_Id,
	multiline:    [1]dagda.Object_Id,
	menu_items:   [2]sdlhost.Menu_Item,
	menus:        [1]sdlhost.Menu,
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^State)(data)
	s.builds += 1
	status := fmt.bprintf(
		s.status_buf[:],
		"y=%d sel=%d del=%d keys=%d builds=%d focus=%d:%d last=%s",
		s.box_y,
		1 if s.box_selected else 0,
		s.box_deleted,
		s.key_calls,
		s.builds,
		1 if s.sel_active else 0,
		u64(s.sel_id),
		s.last_key,
	)
	n := 0
	s.elements[n] = {info = {id = STATUS_ID, role = "app.status"}, kind = .Label, text = status, bounds = {20, 44, 600, 32}}
	n += 1
	s.elements[n] = {info = {id = SINGLE_ID, role = "field.single"}, kind = .Label, text = s.single_text, bounds = {20, 96, 260, 44}}
	n += 1
	s.elements[n] = {info = {id = MULTI_ID, role = "field.multi"}, kind = .Label, text = s.multi_text, bounds = {20, 160, 260, 120}}
	n += 1
	s.elements[n] = {info = {id = BOX_ID, role = "box.a"}, kind = .Button, text = "Box A", bounds = {340, 96, 160, 80}}
	n += 1
	if s.box_selected {
		s.elements[n] = {info = {id = OUTLINE_ID, role = "box.outline"}, kind = .Frame, bounds = {336, 92, 168, 88}}
		n += 1
	}
	return {size = SIZE, elements = s.elements[:n]}
}

handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	s := (^State)(data)
	if action != .Activate {
		return false
	}
	if id == BOX_ID {
		s.box_selected = true
		return true
	}
	if id == RESTORE_CMD_ID {
		return sdlhost.restore_text_focus(SINGLE_ID)
	}
	return false
}

on_key :: proc(data: rawptr, key: sdlhost.Key, mods: sdlhost.Key_Mods, repeat: bool) -> bool {
	s := (^State)(data)
	step := 10 if .Shift in mods else 1
	switch key {
	case .Up:
		s.key_calls += 1
		s.box_y -= step
		s.last_key = "up_rep" if repeat else ("shift_up" if .Shift in mods else "up")
		return true
	case .Down:
		s.key_calls += 1
		s.box_y += step
		s.last_key = "down_rep" if repeat else ("shift_down" if .Shift in mods else "down")
		return true
	case .Delete:
		s.key_calls += 1
		s.last_key = "del_rep" if repeat else "del"
		if s.box_selected {
			s.box_selected = false
			s.box_deleted += 1
		}
		return true
	case .Left, .Right, .Escape, .Space, .PageUp, .PageDown, .Home, .End, .Enter:
		return false
	}
	return false
}

commit :: proc(data: rawptr, id: dagda.Object_Id, proposed: string) -> bool {
	s := (^State)(data)
	switch id {
	case SINGLE_ID:
		if len(proposed) > len(s.single_buf) { return false }
		n := copy(s.single_buf[:], proposed)
		s.single_text = string(s.single_buf[:n])
		return true
	case MULTI_ID:
		if len(proposed) > len(s.multi_buf) { return false }
		n := copy(s.multi_buf[:], proposed)
		s.multi_text = string(s.multi_buf[:n])
		return true
	}
	return false
}

on_text_selection :: proc(data: rawptr, sel: sdlhost.Text_Selection) -> bool {
	s := (^State)(data)
	changed_focus := s.sel_active != sel.active || s.sel_id != sel.id
	s.sel_active = sel.active
	s.sel_id = sel.id
	if sel.active && s.box_selected {
		s.box_selected = false
		return true
	}
	return changed_focus
}

ready :: proc(_: rawptr, _: sdlhost.Rebuild_Handle) {
	fmt.println("READY")
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: canvas-keys-focus [--size WxH] [--control-stdin] [--socket PATH]")
		os.exit(2)
	}
	s: State
	n1 := copy(s.single_buf[:], "abcd")
	s.single_text = string(s.single_buf[:n1])
	n2 := copy(s.multi_buf[:], "line1\nline2")
	s.multi_text = string(s.multi_buf[:n2])
	s.last_key = "none"
	s.editable = {SINGLE_ID, MULTI_ID}
	s.multiline = {MULTI_ID}
	s.menu_items = {
		{info = {id = MENU_ITEM_ID, role = "cmd.item"}, text = "Item", enabled = true},
		{info = {id = RESTORE_CMD_ID, role = "cmd.restore"}, text = "Restore", enabled = true},
	}
	s.menus = {{text = "Edit", items = s.menu_items[:]}}

	os.exit(sdlhost.run({
		title                  = "Canvas keys and focus",
		width                  = i32(SIZE.width),
		height                 = i32(SIZE.height),
		user_data              = &s,
		canvas                 = canvas,
		handle                 = handle,
		on_key                 = on_key,
		on_ready               = ready,
		on_text_selection      = on_text_selection,
		text_edit              = {enabled = true, on_commit = commit},
		editable_text_targets  = s.editable[:],
		multiline_text_targets = s.multiline[:],
		menus                  = s.menus[:],
	}, opts))
}
