package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/driver"
import "dagda:dagda/sdlhost"

BOX :: dagda.Object_Id(7)
HANDLE_SIZE :: f32(12)
HANDLES :: [?]sdlhost.Edge_Region{.NW, .N, .NE, .E, .SE, .S, .SW, .W}

Document :: struct {
	rect: dagda.Rect,
	body: [1024]u8,
	length: int,
}

Box_App :: struct {
	doc, undo: Document,
	revision: dagda.Revision,
	has_undo, selected, dragging: bool,
	preview: dagda.Rect,
	press: dagda.Point,
	elements: [10]dagda.Canvas_Element,
	colors: [9]sdlhost.Decoration_Color,
	zone: [1]sdlhost.Edge_Zone,
	editable: [1]dagda.Object_Id,
}

canvas :: proc(ctx: rawptr) -> dagda.Canvas {
	s := (^Box_App)(ctx)
	r := s.dragging ? s.preview : s.doc.rect
	s.zone[0] = {id = BOX, band = 6, handle_size = s.selected ? HANDLE_SIZE : 0}
	s.elements[0] = {info = {id = BOX, role = "box.text"}, kind = .Label,
	                 bounds = r, text = string(s.doc.body[:s.doc.length])}
	n := 1
	if s.selected {
		s.elements[n] = {info = {id = 8, role = "box.frame"}, kind = .Frame, bounds = r}
		n += 1
		for edge, i in HANDLES {
			s.elements[n] = {info = {id = dagda.Object_Id(10 + i), role = "box.handle"},
			                 kind = .Handle, bounds = sdlhost.edge_handle_bounds(r, HANDLE_SIZE, edge)}
			n += 1
		}
	}
	return {size = {800, 500}, elements = s.elements[:n]}
}

hover :: proc(_: rawptr, ev: sdlhost.Hover_Event) {
	fmt.printf("HOVER target=%v id=%d region=%v\n", ev.has_target, ev.target_id, ev.region)
}

shape :: proc(_: rawptr, ev: sdlhost.Hover_Event) -> sdlhost.Pointer_Shape {
	if !ev.has_target || ev.target_id != BOX { return .Auto }
	switch ev.region {
	case .Border:  return .Move
	case .N, .S:   return .Resize_NS
	case .E, .W:   return .Resize_EW
	case .NE, .SW: return .Resize_NE_SW
	case .NW, .SE: return .Resize_NW_SE
	case .Interior: return .Auto
	}
	return .Auto
}

drag_rect :: proc(r: dagda.Rect, region: sdlhost.Edge_Region, delta: dagda.Point) -> dagda.Rect {
	// Keep handles disjoint even at minimum size.
	left, top := r.x, r.y
	right, bottom := left + r.width, top + r.height
	min_size := 3 * HANDLE_SIZE
	if region == .Border { return {left + delta.x, top + delta.y, r.width, r.height} }
	#partial switch region {
	case .NW, .W, .SW: left = min(left + delta.x, right - min_size)
	case .NE, .E, .SE: right = max(right + delta.x, left + min_size)
	}
	#partial switch region {
	case .NW, .N, .NE: top = min(top + delta.y, bottom - min_size)
	case .SW, .S, .SE: bottom = max(bottom + delta.y, top + min_size)
	}
	return {left, top, right - left, bottom - top}
}

checkpoint :: proc(s: ^Box_App) {
	s.undo = s.doc
	s.has_undo = true
	s.revision += 1
}

set_rect :: proc(s: ^Box_App, r: dagda.Rect) -> bool {
	if r == s.doc.rect || r.width < 3 * HANDLE_SIZE || r.height < 3 * HANDLE_SIZE { return false }
	checkpoint(s)
	s.doc.rect = r
	return true
}

pointer :: proc(ctx: rawptr, ev: sdlhost.Pointer_Event) -> bool {
	s := (^Box_App)(ctx)
	switch ev.phase {
	case .Press:
		if !ev.has_target || ev.target_id != BOX {
			changed := s.selected
			s.selected = false
			return changed
		}
		if ev.region == .Interior { return false }
		s.selected, s.dragging = true, true
		s.press, s.preview = ev.point, s.doc.rect
	case .Move, .Release:
		if !s.dragging { return false }
		s.preview = drag_rect(s.doc.rect, ev.region, {ev.point.x - s.press.x, ev.point.y - s.press.y})
		if ev.phase == .Release {
			s.dragging = false
			_ = set_rect(s, s.preview)
		}
	case .Cancel:
		if !s.dragging { return false }
		s.dragging = false
	}
	return true
}

commit_text :: proc(ctx: rawptr, id: dagda.Object_Id, text: string) -> bool {
	s := (^Box_App)(ctx)
	if id != BOX || len(text) > len(s.doc.body) { return false }
	checkpoint(s)
	s.doc.length = copy(s.doc.body[:], text)
	fmt.printf("COMMIT rev=%d\n", s.revision)
	return true
}

composition :: proc(_: rawptr, id: dagda.Object_Id, active: bool) {
	fmt.printf("COMPOSITION id=%d active=%v\n", id, active)
}

undo :: proc(ctx: rawptr) -> bool {
	s := (^Box_App)(ctx)
	if s.dragging || !s.has_undo { return false }
	s.doc = s.undo
	s.has_undo = false
	s.revision += 1
	return true
}

undo_field :: proc(ctx: rawptr, id: dagda.Object_Id) -> bool { return id == BOX && undo(ctx) }

edits := []dagda.Advertised_Edit{{object_id = BOX, edit = "set_rect", argument = .Rect}}
revision :: proc(ctx: rawptr, id: dagda.Object_Id) -> (dagda.Revision, bool) {
	return (^Box_App)(ctx).revision, id == BOX
}
edit :: proc(ctx: rawptr, target: dagda.Action_Target, _: string, arg: dagda.Edit_Argument) -> dagda.Edit_Result {
	s := (^Box_App)(ctx)
	if target.base_revision != s.revision { return .Stale_Revision }
	if s.dragging || !set_rect(s, arg.rect) { return .Not_Handled }
	return .Applied
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok { os.exit(2) }
	s := Box_App{selected = true, editable = {BOX}}
	s.doc.rect = {100, 80, 320, 160}
	s.colors[0] = {8, .Selection}
	for _, i in HANDLES { s.colors[i + 1] = {dagda.Object_Id(10 + i), .Selection} }
	s.doc.length = copy(s.doc.body[:], "abcd")
	os.exit(sdlhost.run({
		title = "Editable box", width = 800, height = 500, canvas = canvas, user_data = &s,
		text_edit = {enabled = true, on_commit = commit_text, on_undo = undo_field},
		editable_text_targets = s.editable[:], multiline_text_targets = s.editable[:],
		decoration_colors = s.colors[:], edge_zones = s.zone[:],
		on_hover = hover, pointer_shape = shape, on_pointer = pointer, on_composition = composition,
		on_undo = undo, edits = {edits = edits, handler = edit, revision_of = revision, user_data = &s},
	}, opts))
}
