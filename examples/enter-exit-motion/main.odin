// Enter/exit presence transitions, OKLab colour interpolation, and default
// overlay/control motion (#438).
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

CANVAS :: dagda.Size{640, 380}

ID_BG           :: dagda.Object_Id(1)
ID_TITLE        :: dagda.Object_Id(2)
ID_TOAST_BTN    :: dagda.Object_Id(3)
ID_COLOR_BTN    :: dagda.Object_Id(4)
ID_MOTION_BTN   :: dagda.Object_Id(5)
ID_SWATCH_CARD  :: dagda.Object_Id(6)
ID_SWATCH_LABEL :: dagda.Object_Id(7)
ID_TOAST_CARD   :: dagda.Object_Id(10)
ID_TOAST_TEXT   :: dagda.Object_Id(11)

ID_MENU_FILE    :: dagda.Object_Id(100)
ID_MENU_TOAST   :: dagda.Object_Id(101)
ID_MENU_SWATCH  :: dagda.Object_Id(102)

App_State :: struct {
	toast_visible:    bool,
	swatch_green:     bool,
	reduced_override: sdlhost.Reduced_Motion_Override,
	elements:         [9]dagda.Canvas_Element,
	graphics:         [3]sdlhost.Graphic,
	label_styles:     [3]dagda.Label_Style_Entry,
	button_styles:    [3]dagda.Button_Style_Entry,
	transitions:      [3]dagda.Element_Transition,
	menu_items:       [2]sdlhost.Menu_Item,
	menus:            [1]sdlhost.Menu,
}

build_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^App_State)(user_data)

	swatch_col := s.swatch_green ? dagda.Color{38, 198, 92, 255} : dagda.Color{235, 58, 52, 255}
	swatch_border := s.swatch_green ? dagda.Color{24, 148, 68, 255} : dagda.Color{176, 36, 32, 255}
	swatch_text := s.swatch_green ? "OKLab Swatch: Emerald" : "OKLab Swatch: Crimson"

	n := 0
	s.elements[n] = {info = {id = ID_BG, role = "motion.bg"}, kind = .Rectangle, bounds = {0, 0, CANVAS.width, CANVAS.height}}; n += 1
	s.elements[n] = {info = {id = ID_TITLE, role = "motion.title"}, kind = .Label, text = "Enter/Exit Motion & OKLab Colour", bounds = {24, 44, 460, 28}}; n += 1
	s.elements[n] = {info = {id = ID_TOAST_BTN, role = "toast.toggle"}, kind = .Button, text = s.toast_visible ? "Dismiss Toast" : "Show Toast", bounds = {24, 88, 168, 40}}; n += 1
	s.elements[n] = {info = {id = ID_COLOR_BTN, role = "swatch.toggle"}, kind = .Button, text = "Swap Colour", bounds = {208, 88, 156, 40}}; n += 1
	s.elements[n] = {info = {id = ID_MOTION_BTN, role = "motion.toggle"}, kind = .Button, text = sdlhost.current_reduced_motion() ? "Motion: Reduced" : "Motion: Full", bounds = {380, 88, 180, 40}}; n += 1
	s.elements[n] = {info = {id = ID_SWATCH_CARD, role = "swatch.card"}, kind = .Rectangle, bounds = {24, 152, 272, 110}}; n += 1
	s.elements[n] = {info = {id = ID_SWATCH_LABEL, role = "swatch.label"}, kind = .Label, text = swatch_text, bounds = {40, 192, 240, 30}}; n += 1
	if s.toast_visible {
		s.elements[n] = {info = {id = ID_TOAST_CARD, role = "toast.card"}, kind = .Rectangle, bounds = {320, 152, 296, 110}}; n += 1
		s.elements[n] = {info = {id = ID_TOAST_TEXT, role = "toast.text"}, kind = .Label, text = "Changes saved cleanly", bounds = {340, 192, 256, 30}}; n += 1
	}

	s.graphics = {
		{id = ID_BG, fill = {238, 242, 248, 255}},
		{
			id = ID_SWATCH_CARD, fill = swatch_col, stroke = swatch_border, stroke_width = 2,
			corner_radius = 16,
			shadow = {offset = {0, 6}, blur = 14, color = {18, 28, 48, 64}},
		},
		{
			id = ID_TOAST_CARD, fill = {28, 36, 52, 255}, stroke = {82, 134, 224, 255}, stroke_width = 2,
			corner_radius = 16,
			shadow = {offset = {0, 8}, blur = 18, color = {14, 20, 36, 90}},
		},
	}

	s.label_styles = {
		{id = ID_TITLE, style = {box = .None, color = dagda.Color{24, 34, 54, 255}, font_size = 20, align = .Left}},
		{id = ID_SWATCH_LABEL, style = {box = .None, color = dagda.Color{255, 255, 255, 255}, font_size = 15, align = .Center}},
		{id = ID_TOAST_TEXT, style = {box = .None, color = dagda.Color{244, 248, 255, 255}, font_size = 15, align = .Center}},
	}

	btn_base := dagda.Button_Style{
		fill          = dagda.Color{46, 110, 224, 255},
		hover         = dagda.Color{66, 130, 242, 255},
		pressed       = dagda.Color{32, 84, 186, 255},
		border        = dagda.Color{30, 82, 180, 255},
		text          = dagda.Color{255, 255, 255, 255},
		corner_radius = f32(10),
		font_size     = f32(14),
	}
	s.button_styles = {
		{id = ID_TOAST_BTN, style = btn_base},
		{id = ID_COLOR_BTN, style = btn_base},
		{id = ID_MOTION_BTN, style = btn_base},
	}

	s.transitions = {
		{
			id         = ID_SWATCH_CARD,
			properties = {.Color},
			curve      = dagda.transition_ease_out(240),
		},
		{
			id    = ID_TOAST_CARD,
			curve = dagda.transition_ease_out(200),
			enter = dagda.transition_enter(opacity = 0, scale = 0.94, offset = {0, 14}),
			exit  = dagda.transition_exit(opacity = 0, scale = 0.96, offset = {0, -10}, curve = dagda.transition_ease_in(180)),
		},
		{
			id    = ID_TOAST_TEXT,
			curve = dagda.transition_ease_out(200),
			enter = dagda.transition_enter(opacity = 0, scale = 0.94, offset = {0, 14}),
			exit  = dagda.transition_exit(opacity = 0, scale = 0.96, offset = {0, -10}, curve = dagda.transition_ease_in(180)),
		},
	}

	s.menu_items = {
		{info = {id = ID_MENU_TOAST, role = "menu.toast"}, text = s.toast_visible ? "Dismiss Toast" : "Show Toast", enabled = true},
		{info = {id = ID_MENU_SWATCH, role = "menu.swatch"}, text = "Swap Swatch Colour", enabled = true},
	}
	s.menus = {
		{text = "Motion", items = s.menu_items[:]},
	}

	return {size = CANVAS, elements = s.elements[:n]}
}

on_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate {
		return false
	}
	s := (^App_State)(user_data)
	switch id {
	case ID_TOAST_BTN, ID_MENU_TOAST:
		s.toast_visible = !s.toast_visible
		return true
	case ID_COLOR_BTN, ID_MENU_SWATCH:
		s.swatch_green = !s.swatch_green
		return true
	case ID_MOTION_BTN:
		if sdlhost.current_reduced_motion() {
			_ = sdlhost.set_reduced_motion(.Off)
		} else {
			_ = sdlhost.set_reduced_motion(.On)
		}
		return true
	}
	return false
}

main :: proc() {
	state := App_State{toast_visible = true}
	filtered := make([dynamic]string)
	defer delete(filtered)
	for arg in os.args[1:] {
		if arg == "--no-toast" {
			state.toast_visible = false
		} else {
			append(&filtered, arg)
		}
	}
	opts, ok := sdlhost.parse_cli_args(filtered[:])
	if !ok {
		fmt.eprintln("usage: enter-exit-motion [--no-toast] [--clock driven] [--reduced-motion] [--snap PNG] [--socket PATH]")
		os.exit(2)
	}
	_ = build_canvas(&state)
	code := sdlhost.run({
		title          = "Dagda — Enter/Exit & OKLab Motion",
		width          = i32(CANVAS.width),
		height         = i32(CANVAS.height),
		user_data      = &state,
		canvas         = build_canvas,
		handle         = on_handle,
		graphics       = state.graphics[:],
		label_styles   = state.label_styles[:],
		button_styles  = state.button_styles[:],
		transitions    = state.transitions[:],
		menus          = state.menus[:],
		reduced_motion = state.reduced_override,
	}, opts)
	if code != 0 {
		os.exit(code)
	}
}
