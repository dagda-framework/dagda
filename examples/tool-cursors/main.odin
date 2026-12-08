package main

import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

// Tool cursors (#282): a small drawing app whose toolbar arms tools.
// The pointer_shape callback is the single place that decides the
// pointer: Hand over the toolbar, the armed tool's system cursor over
// the canvas (crosshair, then a pointing hand for the brush), the text
// I-beam over the notes field (via Auto), and the host default over
// menus. Drivers read the current shape with {"op":"cursor"}.

CROSS_ID :: dagda.Object_Id(10)
BRUSH_ID :: dagda.Object_Id(11)
CANVAS_ID :: dagda.Object_Id(20)
NOTES_ID :: dagda.Object_Id(30)
STATUS_ID :: dagda.Object_Id(40)

Tool :: enum {
	None,
	Crosshair,
	Brush,
}

State :: struct {
	armed:     Tool,
	notes:     string,
	notes_buf: [128]u8,
	status:    string,
	status_buf: [64]u8,
	elements:  [5]dagda.Canvas_Element,
	menus:     [1]sdlhost.Menu,
	items:     [1]sdlhost.Menu_Item,
	editable:  [1]dagda.Object_Id,
}

set_text :: proc(buf: []u8, value: string) -> string {
	copy(buf, value)
	return string(buf[:len(value)])
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^State)(data)
	tool := s.armed == .Crosshair ? "Crosshair armed" : s.armed == .Brush ? "Brush armed" : "No tool armed"
	s.status = set_text(s.status_buf[:], tool)
	s.elements = {
		{info = {id = CROSS_ID, role = "tool.crosshair"}, kind = .Button, text = "Crosshair", bounds = {20, 20, 130, 36}},
		{info = {id = BRUSH_ID, role = "tool.brush"}, kind = .Button, text = "Brush", bounds = {170, 20, 130, 36}},
		{info = {id = CANVAS_ID, role = "canvas"}, kind = .Rectangle, bounds = {20, 76, 440, 120}},
		{info = {id = NOTES_ID, role = "notes"}, kind = .Label, text = s.notes, bounds = {20, 216, 440, 36}},
		{info = {id = STATUS_ID, role = "status"}, kind = .Label, text = s.status, bounds = {20, 262, 440, 28}},
	}
	return {size = {480, 320}, elements = s.elements[:]}
}

handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	s := (^State)(data)
	if action != .Activate {
		return false
	}
	switch id {
	case CROSS_ID:
		s.armed = .Crosshair
	case BRUSH_ID:
		s.armed = .Brush
	case:
		return false
	}
	return true
}

pointer_shape :: proc(data: rawptr, ev: sdlhost.Hover_Event) -> sdlhost.Pointer_Shape {
	s := (^State)(data)
	if !ev.has_target {
		return .Auto
	}
	switch ev.target_id {
	case CANVAS_ID:
		switch s.armed {
		case .Crosshair:
			return .Crosshair
		case .Brush:
			return .Hand
		case .None:
			return .Default
		}
	case CROSS_ID, BRUSH_ID:
		return .Hand
	}
	return .Auto // text fields and everything else keep today's defaults
}

commit :: proc(data: rawptr, id: dagda.Object_Id, value: string) -> bool {
	s := (^State)(data)
	if id != NOTES_ID || len(value) > len(s.notes_buf) {
		return false
	}
	s.notes = set_text(s.notes_buf[:], value)
	return true
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok { os.exit(2) }
	s: State
	s.notes = set_text(s.notes_buf[:], "Notes")
	s.editable = {NOTES_ID}
	s.items = {{{id = 50, role = "file.new"}, "New", true}}
	s.menus = {{"File", s.items[:]}}
	_ = strings.clone
	os.exit(sdlhost.run({
		title = "Tool cursors", width = 480, height = 320, user_data = &s,
		canvas = canvas, handle = handle, pointer_shape = pointer_shape,
		editable_text_targets = s.editable[:], multiline_text_targets = s.editable[:],
		menus = s.menus[:],
		text_edit = {enabled = true, on_commit = commit},
	}, opts))
}
