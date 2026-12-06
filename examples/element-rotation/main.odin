// element-rotation demonstrates per-element rotation (Rectangle, Ellipse,
// Line, Image, and Label/editable field), hit-testing against rotated
// outlines, combined zoom+rotation, and un-rotating an editable field while
// focused via App.on_text_selection.
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

RECT_ID :: dagda.Object_Id(10)
ELLIPSE_ID :: dagda.Object_Id(11)
LINE_ID :: dagda.Object_Id(12)
IMG_ID :: dagda.Object_Id(13)
FIELD_ID :: dagda.Object_Id(14)
BTN_ZOOM_ID :: dagda.Object_Id(20)
STATUS_ID :: dagda.Object_Id(21)

SIZE :: dagda.Size{width = 640, height = 400}

// 1x1 bright-green RGBA PNG.
GREEN_PNG := [?]u8{
	0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
	0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
	0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
	0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
	0x89, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x44, 0x41,
	0x54, 0x78, 0x9C, 0x63, 0x60, 0xF8, 0xCF, 0xF0,
	0x1F, 0x00, 0x04, 0x01, 0x01, 0xFF, 0x71, 0xEB,
	0x47, 0xE5, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45,
	0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
}

State :: struct {
	text:          string,
	buf:           [128]u8,
	field_focused: bool,
	zoom:          dagda.Canvas_Zoom,
	chrome_ids:    [2]dagda.Object_Id,
	editable:      [1]dagda.Object_Id,
	elements:      [7]dagda.Canvas_Element,
	graphics:      [4]sdlhost.Graphic,
	images:        [1]sdlhost.Image_Source,
	rotations:     [5]dagda.Element_Rotation,
	status_buf:    [96]u8,
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^State)(data)
	// Downstream pattern for rotated editable fields: temporarily un-rotate
	// while focused for axis-aligned caret/selection/IME editing, then restore.
	s.rotations = {
		{id = RECT_ID, angle_degrees = 90},
		{id = ELLIPSE_ID, angle_degrees = 30},
		{id = LINE_ID, angle_degrees = 45},
		{id = IMG_ID, angle_degrees = 90},
		{id = FIELD_ID, angle_degrees = 0 if s.field_focused else 30},
	}
	status := fmt.bprintf(s.status_buf[:], "zoom=%.1f focused=%d", s.zoom.scale, 1 if s.field_focused else 0)
	s.elements = {
		// Rect 140x30 centered at (140, 220) -> unrotated [70..210]x[205..235]; 90-deg rotated [125..155]x[150..290].
		{info = {id = RECT_ID, role = "rot.rect"}, kind = .Rectangle, bounds = {70, 205, 140, 30}},
		// Image 140x30 centered at (300, 220) -> 90-deg rotated [285..315]x[150..290].
		{info = {id = IMG_ID, role = "rot.img"}, kind = .Image, bounds = {230, 205, 140, 30}},
		{info = {id = ELLIPSE_ID, role = "rot.ellipse"}, kind = .Ellipse, bounds = {400, 120, 120, 50}},
		{info = {id = LINE_ID, role = "rot.line"}, kind = .Line, bounds = {400, 190, 120, 40}},
		{info = {id = FIELD_ID, role = "rot.field"}, kind = .Label, text = s.text, bounds = {400, 260, 180, 48}},
		{info = {id = BTN_ZOOM_ID, role = "chrome.zoom200"}, kind = .Button, text = "200%", bounds = {16, 12, 80, 36}},
		{info = {id = STATUS_ID, role = "chrome.status"}, kind = .Label, text = status, bounds = {112, 12, 300, 36}},
	}
	return {size = SIZE, elements = s.elements[:]}
}

handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	s := (^State)(data)
	if id == BTN_ZOOM_ID && action == .Activate {
		s.zoom.scale = 2.0 if s.zoom.scale < 1.5 else 1.0
		return true
	}
	return false
}

commit :: proc(data: rawptr, id: dagda.Object_Id, proposed: string) -> bool {
	s := (^State)(data)
	if id != FIELD_ID || len(proposed) > len(s.buf) { return false }
	n := copy(s.buf[:], proposed)
	s.text = string(s.buf[:n])
	return true
}

on_text_selection :: proc(data: rawptr, sel: sdlhost.Text_Selection) -> bool {
	s := (^State)(data)
	now_focused := sel.active && sel.id == FIELD_ID
	if now_focused != s.field_focused {
		s.field_focused = now_focused
		return true
	}
	return false
}

ready :: proc(_: rawptr, _: sdlhost.Rebuild_Handle) {
	fmt.println("READY")
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: element-rotation [--size WxH] [--control-stdin] [--socket PATH]")
		os.exit(2)
	}
	s: State
	n := copy(s.buf[:], "hello")
	s.text = string(s.buf[:n])
	s.chrome_ids = {BTN_ZOOM_ID, STATUS_ID}
	s.editable = {FIELD_ID}
	s.zoom = {scale = 1.0, pan = {0, 0}, region = {0, 60, 640, 340}, chrome_ids = s.chrome_ids[:]}
	s.graphics = {
		{id = RECT_ID, fill = {220, 40, 40, 255}},
		{id = IMG_ID, image_id = 1, image_fit = .Stretch},
		{id = ELLIPSE_ID, fill = {60, 120, 220, 255}, stroke = {220, 230, 255, 255}, stroke_width = 2},
		{id = LINE_ID, stroke = {240, 200, 60, 255}, stroke_width = 3, start = {0, 0.5}, end = {1, 0.5}},
	}
	s.images = {{id = 1, format = .PNG, bytes = GREEN_PNG[:]}}

	os.exit(sdlhost.run({
		title                 = "Element rotation",
		width                 = i32(SIZE.width),
		height                = i32(SIZE.height),
		user_data             = &s,
		canvas                = canvas,
		handle                = handle,
		on_ready              = ready,
		on_text_selection     = on_text_selection,
		canvas_zoom           = &s.zoom,
		graphics              = s.graphics[:],
		images                = s.images[:],
		rotations             = s.rotations[:],
		text_edit             = {enabled = true, on_commit = commit},
		editable_text_targets = s.editable[:],
	}, opts))
}
