// chrome-surfaces paints the host's own chrome with surfaces (#313): a
// gradient menu bar, a textured popup surface (a tiled image under a thin
// bevel, with its own drop shadow) for menus, submenus, the dropdown list,
// the colour picker, tooltips, KeyTip badges and the command palette, and a
// bevelled gradient highlight for the hovered or keyboard row and the open
// menu title.
//
//   --surfaces on    (default) Palette.chrome_bar_surface,
//                    chrome_popup_surface and chrome_highlight_surface
//   --surfaces none  the same palette colours with no chrome surfaces
//
// Building with -define:CHROME_LOW_CONTRAST=true gives the popup texture
// dark tiles under the dark menu text; `dagda verify` then fails with
// text_contrast (docs/verify.md).
//
// DAGDA_APPEARANCE_CONTRAST=high paints the flat chrome colours instead.
//
// stdout: READY, then ACTIVATE <id>, ACTION <name>, CHOOSE <option id>,
// COLOR <#RRGGBB>.
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

CHROME_LOW_CONTRAST :: #config(CHROME_LOW_CONTRAST, false)

SIZE :: dagda.Object_Id(1)
FILL :: dagda.Object_Id(2)
BOLD :: dagda.Object_Id(3)
ITALIC :: dagda.Object_Id(4)
DOC :: dagda.Object_Id(5)
SIZE_OPT :: dagda.Object_Id(100) // 100..102
SWATCH :: dagda.Object_Id(200)   // 200..202
M_NEW :: dagda.Object_Id(300)
M_OPEN :: dagda.Object_Id(301)
M_ALIGN :: dagda.Object_Id(310)
M_CLEAR :: dagda.Object_Id(311)
M_GONE :: dagda.Object_Id(312)
M_LEFT :: dagda.Object_Id(320)
M_CENTER :: dagda.Object_Id(321)

PAPER :: u64(1) // the popup texture, App.images

INK :: dagda.Color{46, 30, 14, 255}
PAPER_LIGHT :: dagda.Color{252, 245, 230, 255}
PAPER_DARK :: dagda.Color{90, 60, 30, 255} when CHROME_LOW_CONTRAST else dagda.Color{240, 228, 204, 255}

PALETTE_COLOURS :: dagda.Palette{
	background            = dagda.Color{238, 230, 214, 255},
	letterbox             = dagda.Color{238, 230, 214, 255},
	sheet                 = dagda.Color{238, 230, 214, 255},
	label_text            = INK,
	label_fill            = dagda.Color{250, 244, 230, 255},
	label_border          = dagda.Color{170, 140, 100, 255},
	button_fill           = dagda.Color{236, 224, 200, 255},
	button_hover          = dagda.Color{226, 210, 180, 255},
	button_pressed        = dagda.Color{214, 196, 160, 255},
	button_border         = dagda.Color{150, 120, 80, 255},
	button_text           = INK,
	chrome_bar            = dagda.Color{236, 222, 194, 255},
	chrome_surface        = dagda.Color{248, 240, 224, 255},
	chrome_border         = dagda.Color{150, 116, 72, 255},
	chrome_text           = INK,
	chrome_highlight      = dagda.Color{214, 166, 92, 255},
	chrome_highlight_text = dagda.Color{30, 18, 6, 255},
	accent                = dagda.Color{160, 80, 20, 255},
}

State :: struct {
	palette:    dagda.Palette,
	size:       dagda.Object_Id,
	fill:       dagda.Color,
	elements:   [5]dagda.Canvas_Element,
	size_opts:  [3]dagda.Dropdown_Option,
	dropdowns:  [1]dagda.Dropdown,
	swatches:   [3]dagda.Color_Swatch,
	pickers:    [1]dagda.Color_Picker,
	file:       [2]sdlhost.Menu_Item,
	format:     [3]sdlhost.Menu_Item,
	align:      [2]sdlhost.Menu_Item,
	menus:      [2]sdlhost.Menu,
	submenus:   [1]sdlhost.Submenu,
	tips:       [2]dagda.Tooltip,
	key_tips:   [3]sdlhost.Key_Tip,
	actions:    [3]dagda.Named_Action,
	images:     [1]sdlhost.Image_Source,
	paper:      [8 * 8 * 4]u8,
	bar_stops:  [2]dagda.Gradient_Stop,
	hi_stops:   [2]dagda.Gradient_Stop,
}

say :: proc(format: string, args: ..any) {
	fmt.printf(format, ..args)
	fmt.println()
	_ = os.flush(os.stdout)
}

text_of :: proc(opts: []dagda.Dropdown_Option, id: dagda.Object_Id) -> string {
	for o in opts {
		if o.info.id == id {
			return o.text
		}
	}
	return ""
}

app_canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^State)(data)
	s.elements = {
		{info = {id = SIZE, role = "tb.size"}, kind = .Button, text = text_of(s.size_opts[:], s.size), bounds = {16, 48, 96, 32}},
		{info = {id = FILL, role = "tb.fill"}, kind = .Button, text = "Fill", bounds = {124, 48, 96, 32}},
		{info = {id = BOLD, role = "tb.bold"}, kind = .Button, text = "B", bounds = {232, 48, 44, 32}},
		{info = {id = ITALIC, role = "tb.italic"}, kind = .Button, text = "I", bounds = {284, 48, 44, 32}},
		{info = {id = DOC, role = "doc.body"}, kind = .Label, text = "Chrome on surfaces", bounds = {16, 100, 488, 140}},
	}
	s.dropdowns = {{id = SIZE, kind = .List, options = s.size_opts[:], selected = s.size}}
	s.pickers = {{id = FILL, kind = .Full, swatches = s.swatches[:], value = s.fill}}
	return {size = {width = 520, height = 260}, elements = s.elements[:]}
}

app_handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	say("ACTIVATE %d", id)
	return true
}

app_on_action :: proc(data: rawptr, inv: sdlhost.Action_Invocation) -> bool {
	say("ACTION %s", inv.name)
	return true
}

app_choose :: proc(data: rawptr, choice: sdlhost.Dropdown_Choice) -> sdlhost.Dropdown_Result {
	s := (^State)(data)
	if choice.kind != .Option {
		return .Refused
	}
	s.size = choice.option_id
	say("CHOOSE %d", choice.option_id)
	return .Accepted
}

app_color :: proc(data: rawptr, ev: sdlhost.Color_Event) -> sdlhost.Color_Result {
	s := (^State)(data)
	if ev.kind == .Commit {
		if c, ok := ev.color.?; ok {
			s.fill = c
			say("COLOR #%02X%02X%02X", c.r, c.g, c.b)
		}
	}
	return .Accepted
}

// paper fills an 8x8 texture: light paper with a darker diagonal weave.
paper :: proc(px: []u8) {
	for y in 0 ..< 8 {
		for x in 0 ..< 8 {
			c := ((x + y) % 4 == 0) ? PAPER_DARK : PAPER_LIGHT
			o := (y * 8 + x) * 4
			px[o], px[o + 1], px[o + 2], px[o + 3] = c.r, c.g, c.b, c.a
		}
	}
}

main :: proc() {
	s: State
	surfaces := true
	host_args: [dynamic]string
	defer delete(host_args)
	for i := 1; i < len(os.args); i += 1 {
		if os.args[i] == "--surfaces" && i + 1 < len(os.args) {
			i += 1
			switch os.args[i] {
			case "on":   surfaces = true
			case "none": surfaces = false
			case:        os.exit(2)
			}
		} else {
			append(&host_args, os.args[i])
		}
	}
	opts, ok := sdlhost.parse_cli_args(host_args[:])
	if !ok {
		fmt.eprintln("usage: chrome-surfaces [--surfaces on|none] [--size WxH] [--socket <path>] [--control-stdin]")
		os.exit(2)
	}

	s.size_opts = {
		{info = {id = SIZE_OPT, role = "size.12"}, text = "12"},
		{info = {id = SIZE_OPT + 1, role = "size.14"}, text = "14"},
		{info = {id = SIZE_OPT + 2, role = "size.18"}, text = "18"},
	}
	s.size = SIZE_OPT + 1
	s.swatches = {
		{info = {id = SWATCH, role = "fill.red"}, color = {200, 40, 30, 255}, name = "Red"},
		{info = {id = SWATCH + 1, role = "fill.green"}, color = {30, 140, 60, 255}, name = "Green"},
		{info = {id = SWATCH + 2, role = "fill.blue"}, color = {30, 70, 200, 255}, name = "Blue"},
	}
	s.fill = {200, 40, 30, 255}
	s.file = {
		{{id = M_NEW, role = "file.new"}, "New", true},
		{{id = M_OPEN, role = "file.open"}, "Open", true},
	}
	s.format = {
		{{id = M_ALIGN, role = "format.align"}, "Align", true},
		{{id = M_CLEAR, role = "format.clear"}, "Clear Formatting", true},
		{{id = M_GONE, role = "format.unavailable"}, "Unavailable", false},
	}
	s.align = {{{id = M_LEFT, role = "align.left"}, "Left", true}, {{id = M_CENTER, role = "align.center"}, "Center", true}}
	s.menus = {{text = "File", items = s.file[:]}, {text = "Format", items = s.format[:]}}
	s.submenus = {{item_id = M_ALIGN, items = s.align[:]}}
	s.tips = {{id = BOLD, text = "Bold"}, {id = ITALIC, text = "Italic"}}
	s.key_tips = {{id = SIZE, keys = "S"}, {id = BOLD, keys = "B"}, {id = ITALIC, keys = "I"}}
	s.actions = {
		{name = "format.bold", label = "Bold"},
		{name = "format.italic", label = "Italic"},
		{name = "format.clear", label = "Clear Formatting"},
	}
	paper(s.paper[:])
	s.images = {{id = PAPER, format = .RGBA, width = 8, height = 8, bytes = s.paper[:]}}

	s.palette = PALETTE_COLOURS
	if surfaces {
		s.bar_stops = {{0, {252, 244, 226, 255}}, {1, {218, 196, 156, 255}}}
		s.hi_stops = {{0, {232, 190, 120, 255}}, {1, {204, 150, 72, 255}}}
		s.palette.chrome_bar_surface = dagda.Surface{
			color    = {236, 222, 194, 255},
			gradient = dagda.Gradient{kind = .Linear, angle_degrees = 90, stops = s.bar_stops[:]},
		}
		s.palette.chrome_popup_surface = dagda.Surface{
			color  = PAPER_LIGHT,
			image  = dagda.Surface_Image{id = PAPER, fit = .Tile},
			bevel  = dagda.Bevel{light = {255, 255, 255, 255}, dark = {196, 170, 130, 255}, width = 2, kind = .Raised},
			shadow = dagda.Shadow{offset = {0, 4}, blur = 10, color = {60, 40, 20, 90}},
		}
		s.palette.chrome_highlight_surface = dagda.Surface{
			color    = {214, 166, 92, 255},
			gradient = dagda.Gradient{kind = .Linear, angle_degrees = 90, stops = s.hi_stops[:]},
			bevel    = dagda.Bevel{light = {246, 220, 168, 255}, dark = {160, 110, 46, 255}, width = 1, kind = .Raised},
		}
	}

	app := sdlhost.App{
		title           = "Dagda — Chrome Surfaces",
		width           = 520,
		height          = 260,
		user_data       = &s,
		canvas          = app_canvas,
		handle          = app_handle,
		on_action       = app_on_action,
		dropdowns       = s.dropdowns[:],
		on_dropdown     = app_choose,
		color_pickers   = s.pickers[:],
		on_color        = app_color,
		menus           = s.menus[:],
		submenus        = s.submenus[:],
		tooltips        = s.tips[:],
		key_tips        = s.key_tips[:],
		actions         = s.actions[:],
		command_palette = {enabled = true},
		images          = s.images[:],
		palette         = &s.palette,
	}
	say("READY")
	if code := sdlhost.run(app, opts); code != 0 {
		os.exit(code)
	}
}
