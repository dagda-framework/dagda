// toolbar-colors shows colour pickers on a toolbar (issue #130).
//
// "Fill" is a .Full picker with alpha: a palette of theme colours then
// standard colours, plus "More colours..." with hex, R, G, B and A entry.
// "Text" is a .Palette picker (swatches only, opaque) with no current colour
// until one is chosen. "Lock" disables or enables Fill (a driver can press it
// while the person has Fill open: the host then cancels the open picker). The
// shape shows the previewed fill while the person browses and the committed
// fill otherwise. Only commits enter the undo history ("Undo" restores the
// previous fill); previews and cancels never do.
//
// Toolbar presses keep text focus, so opening a picker never disturbs the
// caret, selection or IME composition in the document field.
//
// stdout: READY, then one line per callback:
//   PREVIEW <fill|text> <#RRGGBBAA|none>
//   COMMIT <fill|text> <#RRGGBBAA> <swatch id|custom> <origin>
//   CANCEL <fill|text>
//   ACTIVATE <lock|undo> <origin>
//   COMMIT doc <text>
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

DOC :: dagda.Object_Id(0)
FILL :: dagda.Object_Id(10)
TEXT :: dagda.Object_Id(11)
LOCK :: dagda.Object_Id(12)
UNDO :: dagda.Object_Id(14)
SHAPE :: dagda.Object_Id(13)
STATUS :: dagda.Object_Id(20)
FILL_SW :: dagda.Object_Id(100) // 100.. one per FILL_COLORS entry
TEXT_SW :: dagda.Object_Id(200) // 200.. one per TEXT_COLORS entry
TOOLBAR_BOTTOM :: f32(56)

Named :: struct {
	name:  string,
	color: dagda.Color,
}

// Theme colours (first row), then standard colours.
FILL_COLORS := [?]Named{
	{"Background", {255, 255, 255, 255}}, {"Text", {0, 0, 0, 255}}, {"Accent 1", {68, 114, 196, 255}},
	{"Accent 2", {237, 125, 49, 255}}, {"Accent 3", {165, 165, 165, 255}}, {"Accent 4", {255, 192, 0, 255}},
	{"Accent 5", {91, 155, 213, 255}}, {"Accent 6", {112, 173, 71, 255}},
	{"Dark red", {192, 0, 0, 255}}, {"Red", {255, 0, 0, 255}}, {"Orange", {255, 192, 0, 255}},
	{"Yellow", {255, 255, 0, 255}}, {"Light green", {146, 208, 80, 255}}, {"Green", {0, 176, 80, 255}},
	{"Blue", {0, 112, 192, 255}}, {"Purple", {112, 48, 160, 255}},
}
TEXT_COLORS := [?]Named{{"Black", {0, 0, 0, 255}}, {"Dark red", {192, 0, 0, 255}}, {"Blue", {0, 112, 192, 255}}, {"Green", {0, 176, 80, 255}}}

State :: struct {
	text:       string,
	fill:       dagda.Color,
	preview:    Maybe(dagda.Color),
	text_color: Maybe(dagda.Color),
	locked:     bool,
	undo:       [dynamic]dagda.Color, // fills before each commit
	status:     string,
	elements:   [7]dagda.Canvas_Element,
	editable:   [1]dagda.Object_Id,
	fill_sw:    [len(FILL_COLORS)]dagda.Color_Swatch,
	text_sw:    [len(TEXT_COLORS)]dagda.Color_Swatch,
	pickers:    [2]dagda.Color_Picker,
	graphics:   [1]sdlhost.Graphic,
}

say :: proc(format: string, args: ..any) {
	fmt.printf(format, ..args)
	fmt.println()
	_ = os.flush(os.stdout)
}

hex :: proc(c: Maybe(dagda.Color)) -> string {
	v, ok := c.?
	if !ok {
		return "none"
	}
	buf: [9]u8
	return strings.clone(dagda.color_hex(buf[:], v, true), context.temp_allocator)
}

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^State)(user_data)
	shown := s.preview.? or_else s.fill
	delete(s.status)
	s.status = fmt.aprintf("fill=%s shown=%s text=%s locked=%v undo=%d", hex(s.fill), hex(shown), hex(s.text_color), s.locked, len(s.undo))
	for c, i in FILL_COLORS {
		s.fill_sw[i] = {info = {id = FILL_SW + dagda.Object_Id(i), role = "fill.swatch"}, color = c.color, name = c.name}
	}
	for c, i in TEXT_COLORS {
		s.text_sw[i] = {info = {id = TEXT_SW + dagda.Object_Id(i), role = "text.swatch"}, color = c.color, name = c.name}
	}
	s.pickers = {
		{id = FILL, kind = .Full, swatches = s.fill_sw[:], value = s.fill, alpha = true, disabled = s.locked},
		{id = TEXT, kind = .Palette, swatches = s.text_sw[:], value = s.text_color},
	}
	s.graphics = {{id = SHAPE, fill = shown, stroke = {40, 40, 40, 255}, stroke_width = 2}}
	s.elements = {
		{info = {id = FILL, role = "tb.fill"}, kind = .Button, text = "Fill", bounds = {x = 8, y = 8, width = 110, height = 40}},
		{info = {id = TEXT, role = "tb.text"}, kind = .Button, text = "Text", bounds = {x = 130, y = 8, width = 110, height = 40}},
		{info = {id = LOCK, role = "tb.lock"}, kind = .Button, text = s.locked ? "Unlock" : "Lock", bounds = {x = 252, y = 8, width = 96, height = 40}},
		{info = {id = UNDO, role = "tb.undo"}, kind = .Button, text = "Undo", bounds = {x = 360, y = 8, width = 96, height = 40}},
		{info = {id = DOC, role = "doc.body"}, kind = .Label, text = s.text, bounds = {x = 8, y = 330, width = 704, height = 40}},
		{info = {id = SHAPE, role = "doc.shape"}, kind = .Rectangle, bounds = {x = 420, y = 120, width = 200, height = 120}},
		{info = {id = STATUS, role = "doc.status"}, kind = .Label, text = s.status, bounds = {x = 8, y = 390, width = 704, height = 40}},
	}
	return {size = {width = 720, height = 452}, elements = s.elements[:]}
}

on_color :: proc(user_data: rawptr, ev: sdlhost.Color_Event) -> sdlhost.Color_Result {
	s := (^State)(user_data)
	which := ev.picker_id == FILL ? "fill" : "text"
	switch ev.kind {
	case .Preview:
		if ev.picker_id == FILL {
			s.preview = ev.color
		}
		say("PREVIEW %s %s", which, hex(ev.color))
	case .Commit:
		c := ev.color.? or_else dagda.Color{}
		if ev.picker_id == FILL {
			append(&s.undo, s.fill)
			s.fill = c
			s.preview = nil
		} else {
			s.text_color = c
		}
		if sw, ok := ev.swatch_id.?; ok {
			say("COMMIT %s %s %d %v", which, hex(c), u64(sw), sdlhost.current_action_origin())
		} else {
			say("COMMIT %s %s custom %v", which, hex(c), sdlhost.current_action_origin())
		}
	case .Cancel:
		if ev.picker_id == FILL {
			s.preview = nil
		}
		say("CANCEL %s", which)
	}
	return .Accepted
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	s := (^State)(user_data)
	switch id {
	case LOCK:
		s.locked = !s.locked
		say("ACTIVATE lock %v", sdlhost.current_action_origin())
	case UNDO:
		if prev, ok := pop_safe(&s.undo); ok {
			s.fill = prev
		}
		say("ACTIVATE undo %v", sdlhost.current_action_origin())
	case:
		return false
	}
	return true
}

commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	s := (^State)(user_data)
	delete(s.text)
	s.text = strings.clone(new_text)
	say("COMMIT doc %s", new_text)
	return true
}

keep_focus :: proc(user_data: rawptr, hit: sdlhost.Hover_Event) -> bool {
	return hit.has_target && hit.point.y < TOOLBAR_BOTTOM
}

on_ready :: proc(user_data: rawptr, h: sdlhost.Rebuild_Handle) {
	say("READY")
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: toolbar-colors [--size WxH] [--control-stdin] [--socket PATH]")
		os.exit(2)
	}
	s := State{text = strings.clone("Sales grew 20%"), fill = FILL_COLORS[2].color}
	s.editable = {DOC}
	code := sdlhost.run({
		title                    = "Toolbar Colours",
		width                    = 720,
		height                   = 452,
		user_data                = &s,
		canvas                   = canvas,
		handle                   = handle,
		on_ready                 = on_ready,
		text_edit                = {enabled = true, on_commit = commit},
		editable_text_targets    = s.editable[:],
		graphics                 = s.graphics[:],
		color_pickers            = s.pickers[:],
		on_color                 = on_color,
		keep_text_focus_on_press = keep_focus,
	}, opts)
	delete(s.text)
	delete(s.status)
	delete(s.undo)
	os.exit(code)
}
