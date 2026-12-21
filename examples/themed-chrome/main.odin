// themed-chrome shows the host's own controls following the theme (#238):
// the menu bar, a menu with a submenu, dropdown triggers and their list, a
// colour picker and its popup, and toggle buttons in each state.
//
//   --palette none    (default) no App.palette: the host's built-in light or
//                     dark chrome for the system appearance
//                     (DAGDA_APPEARANCE_SCHEME=light|dark overrides it)
//   --palette tokens  controls.palette_of(tokens for the system appearance),
//                     recomputed when the appearance changes
//   --palette custom  a sepia palette that sets every chrome colour
//
// "Font" is a narrow dropdown trigger with a Button_Style (13-point text, a
// 6-point inset, rounded corners and its own fill); its value is cut at the
// chevron. The colour picker's swatches are the app's own colours and are
// never themed.
//
// stdout: READY, then CHOOSE <dropdown id> <option id>, COLOR <#RRGGBB>,
// ACTIVATE <id>.
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/controls"
import "dagda:dagda/sdlhost"

SIZE :: dagda.Object_Id(1)
FONT :: dagda.Object_Id(2)
FILL :: dagda.Object_Id(3)
ITALIC :: dagda.Object_Id(4)
BOLD :: dagda.Object_Id(5)
UNDER :: dagda.Object_Id(6)
DOC :: dagda.Object_Id(7)
SIZE_OPT :: dagda.Object_Id(100) // 100..102
FONT_OPT :: dagda.Object_Id(110) // 110..111
SWATCH :: dagda.Object_Id(200)   // 200..202
M_ALIGN :: dagda.Object_Id(300)
M_CLEAR :: dagda.Object_Id(301)
M_GONE :: dagda.Object_Id(302)
M_LEFT :: dagda.Object_Id(310)
M_CENTER :: dagda.Object_Id(311)

STYLE_FILL :: dagda.Color{200, 60, 40, 255}
STYLE_HOVER :: dagda.Color{220, 90, 60, 255}
STYLE_TEXT :: dagda.Color{255, 255, 255, 255}

SEPIA :: dagda.Palette{
	background            = dagda.Color{246, 238, 222, 255},
	letterbox             = dagda.Color{246, 238, 222, 255},
	sheet                 = dagda.Color{246, 238, 222, 255},
	label_text            = dagda.Color{50, 34, 18, 255},
	label_fill            = dagda.Color{250, 244, 230, 255},
	label_border          = dagda.Color{170, 140, 100, 255},
	button_fill           = dagda.Color{236, 224, 200, 255},
	button_hover          = dagda.Color{226, 210, 180, 255},
	button_pressed        = dagda.Color{214, 196, 160, 255},
	button_border         = dagda.Color{150, 120, 80, 255},
	button_text           = dagda.Color{60, 40, 20, 255},
	chrome_bar            = dagda.Color{240, 230, 210, 255},
	chrome_surface        = dagda.Color{250, 244, 230, 255},
	chrome_border         = dagda.Color{170, 140, 100, 255},
	chrome_text           = dagda.Color{50, 34, 18, 255},
	chrome_highlight      = dagda.Color{200, 160, 90, 255},
	chrome_highlight_text = dagda.Color{30, 20, 10, 255},
	accent                = dagda.Color{160, 80, 20, 255},
	// The system title bar matches the menu bar (#449).
	title_bar             = dagda.Color{240, 230, 210, 255},
	title_bar_text        = dagda.Color{50, 34, 18, 255},
	title_bar_border      = dagda.Color{170, 140, 100, 255},
}

Palette_Mode :: enum {
	None,
	Tokens,
	Custom,
}

State :: struct {
	mode:      Palette_Mode,
	palette:   dagda.Palette,
	size:      dagda.Object_Id,
	font:      dagda.Object_Id,
	fill:      dagda.Color,
	elements:  [7]dagda.Canvas_Element,
	size_opts: [3]dagda.Dropdown_Option,
	font_opts: [2]dagda.Dropdown_Option,
	dropdowns: [2]dagda.Dropdown,
	swatches:  [3]dagda.Color_Swatch,
	pickers:   [1]dagda.Color_Picker,
	toggles:   [3]dagda.Toggle_Button,
	styles:    [1]dagda.Button_Style_Entry,
	format:    [3]sdlhost.Menu_Item,
	align:     [2]sdlhost.Menu_Item,
	menus:     [1]sdlhost.Menu,
	submenus:  [1]sdlhost.Submenu,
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
		{info = {id = SIZE, role = "tb.size"}, kind = .Button, text = text_of(s.size_opts[:], s.size), bounds = {16, 16, 96, 32}},
		{info = {id = FONT, role = "tb.font"}, kind = .Button, text = text_of(s.font_opts[:], s.font), bounds = {124, 16, 84, 32}},
		{info = {id = FILL, role = "tb.fill"}, kind = .Button, text = "Fill", bounds = {220, 16, 84, 32}},
		{info = {id = ITALIC, role = "tb.italic"}, kind = .Button, text = "I", bounds = {316, 16, 44, 32}},
		{info = {id = BOLD, role = "tb.bold"}, kind = .Button, text = "B", bounds = {368, 16, 44, 32}},
		{info = {id = UNDER, role = "tb.underline"}, kind = .Button, text = "U", bounds = {420, 16, 44, 32}},
		{info = {id = DOC, role = "doc.body"}, kind = .Label, text = "Follows the theme", bounds = {16, 72, 448, 120}},
	}
	s.dropdowns = {
		{id = SIZE, kind = .List, options = s.size_opts[:], selected = s.size},
		{id = FONT, kind = .List, options = s.font_opts[:], selected = s.font},
	}
	s.pickers = {{id = FILL, kind = .Palette, swatches = s.swatches[:], value = s.fill}}
	return {size = {width = 480, height = 210}, elements = s.elements[:]}
}

app_action :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	s := (^State)(data)
	switch id {
	case ITALIC, BOLD, UNDER:
		for &t in s.toggles {
			if t.id == id {
				state := t.state.? or_else .Off
				t.state = state == .On ? dagda.Toggle_State.Off : dagda.Toggle_State.On
			}
		}
	}
	say("ACTIVATE %d", id)
	return true
}

app_choose :: proc(data: rawptr, choice: sdlhost.Dropdown_Choice) -> sdlhost.Dropdown_Result {
	s := (^State)(data)
	if choice.kind != .Option {
		return .Refused
	}
	switch choice.dropdown_id {
	case SIZE: s.size = choice.option_id
	case FONT: s.font = choice.option_id
	}
	say("CHOOSE %d %d", choice.dropdown_id, choice.option_id)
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

// theme refreshes the palette for the system appearance (tokens mode).
theme :: proc(s: ^State) {
	switch s.mode {
	case .None:
	case .Tokens:
		a := sdlhost.system_appearance()
		s.palette = controls.palette_of(controls.tokens(controls.scheme_for(a), 1, a.contrast == .High))
		// The system title bar matches the menu bar, and follows light and
		// dark with the rest of the theme (#449).
		if bar, ok := s.palette.chrome_bar.?; ok {
			s.palette.title_bar = bar
		} else {
			s.palette.title_bar = s.palette.background
		}
	case .Custom:
		s.palette = SEPIA
	}
}

app_appearance :: proc(data: rawptr, _: dagda.System_Appearance) {
	theme((^State)(data))
}

main :: proc() {
	s: State
	host_args: [dynamic]string
	defer delete(host_args)
	for i := 1; i < len(os.args); i += 1 {
		if os.args[i] == "--palette" && i + 1 < len(os.args) {
			i += 1
			switch os.args[i] {
			case "none":   s.mode = .None
			case "tokens": s.mode = .Tokens
			case "custom": s.mode = .Custom
			case:          os.exit(2)
			}
		} else {
			append(&host_args, os.args[i])
		}
	}
	opts, ok := sdlhost.parse_cli_args(host_args[:])
	if !ok {
		fmt.eprintln("usage: themed-chrome [--palette none|tokens|custom] [--size WxH] [--socket <path>] [--control-stdin]")
		os.exit(2)
	}

	s.size_opts = {{info = {id = SIZE_OPT, role = "size.12"}, text = "12"}, {info = {id = SIZE_OPT + 1, role = "size.14"}, text = "14"}, {info = {id = SIZE_OPT + 2, role = "size.18"}, text = "18"}}
	s.font_opts = {{info = {id = FONT_OPT, role = "font.helvetica"}, text = "Helvetica Neue"}, {info = {id = FONT_OPT + 1, role = "font.georgia"}, text = "Georgia"}}
	s.size, s.font = SIZE_OPT + 1, FONT_OPT
	s.swatches = {
		{info = {id = SWATCH, role = "fill.red"}, color = {255, 0, 0, 255}, name = "Red"},
		{info = {id = SWATCH + 1, role = "fill.green"}, color = {0, 160, 0, 255}, name = "Green"},
		{info = {id = SWATCH + 2, role = "fill.blue"}, color = {0, 0, 255, 255}, name = "Blue"},
	}
	s.fill = {255, 0, 0, 255}
	s.toggles = {{id = ITALIC, state = .Off}, {id = BOLD, state = .On}, {id = UNDER, state = .Mixed}}
	s.styles = {{id = FONT, style = {fill = STYLE_FILL, hover = STYLE_HOVER, text = STYLE_TEXT, corner_radius = 6, font_size = 13, inset = 6}}}
	s.format = {
		{{id = M_ALIGN, role = "format.align"}, "Align", true},
		{{id = M_CLEAR, role = "format.clear"}, "Clear Formatting", true},
		{{id = M_GONE, role = "format.unavailable"}, "Unavailable", false},
	}
	s.align = {{{id = M_LEFT, role = "align.left"}, "Left", true}, {{id = M_CENTER, role = "align.center"}, "Center", true}}
	s.menus = {{text = "Format", items = s.format[:]}}
	s.submenus = {{item_id = M_ALIGN, items = s.align[:]}}
	theme(&s)

	app := sdlhost.App{
		title          = "Dagda — Themed Chrome",
		width          = 480,
		height         = 240,
		user_data      = &s,
		canvas         = app_canvas,
		handle         = app_action,
		dropdowns      = s.dropdowns[:],
		on_dropdown    = app_choose,
		color_pickers  = s.pickers[:],
		on_color       = app_color,
		toggle_buttons = s.toggles[:],
		button_styles  = s.styles[:],
		menus          = s.menus[:],
		submenus       = s.submenus[:],
		on_appearance  = app_appearance,
	}
	if s.mode != .None {
		app.palette = &s.palette
	}
	say("READY")
	if code := sdlhost.run(app, opts); code != 0 {
		os.exit(code)
	}
}
