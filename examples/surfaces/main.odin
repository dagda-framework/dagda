package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

// Surfaces (#312): a colour, a gradient, a bevel and a shadow, on canvas
// shapes and on each button state. Unset slots keep that state's existing
// colour. The palette is pinned so the plain button is the same blue on
// every platform. Image fills (#311) are a later field.

State :: struct {
	elements:     [10]dagda.Canvas_Element,
	graphics:     [4]sdlhost.Graphic,
	paths:        [1]sdlhost.Element_Path,
	path_pts:     [4]dagda.Point,
	styles:       [5]dagda.Button_Style_Entry,
	toggles:      [1]dagda.Toggle_Button,
	path_stops:   [2]dagda.Gradient_Stop,
	btn_stops:    [2]dagda.Gradient_Stop,
	orange_stops: [2]dagda.Gradient_Stop,
	palette:      dagda.Palette,
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^State)(data)
	return {size = {480, 320}, elements = s.elements[:]}
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		os.exit(2)
	}
	s := State{
		path_stops = {
			{position = 0, color = {255, 80, 40, 255}},
			{position = 1, color = {40, 80, 220, 255}},
		},
		btn_stops = {
			{position = 0, color = {255, 90, 40, 255}},
			{position = 1, color = {40, 70, 210, 255}},
		},
		orange_stops = {
			{position = 0, color = {220, 140, 20, 255}},
			{position = 1, color = {220, 140, 20, 255}},
		},
		path_pts = {{0, 0}, {1, 0}, {1, 1}, {0, 1}},
		palette = {
			sheet          = {26, 31, 42, 255},
			button_fill    = {52, 108, 194, 255},
			button_hover   = {64, 124, 214, 255},
			button_pressed = {46, 98, 178, 255},
			button_border  = {118, 176, 255, 255},
			button_text    = {248, 250, 255, 255},
		},
		elements = {
			{info = {1, "rect.bevel"}, kind = .Rectangle, bounds = {16, 16, 96, 64}},
			{info = {2, "ellipse.flat"}, kind = .Ellipse, bounds = {140, 16, 80, 64}},
			{info = {3, "path.grad"}, kind = .Path, bounds = {250, 16, 120, 80}},
			{info = {4, "btn.grad"}, kind = .Button, text = "Grad", bounds = {16, 110, 140, 48}},
			{info = {5, "btn.raised"}, kind = .Button, text = "Raised", bounds = {170, 110, 140, 48}},
			{info = {6, "btn.disabled"}, kind = .Button, text = "Off", bounds = {324, 110, 140, 48}, disabled = true},
			{info = {7, "btn.toggle"}, kind = .Button, text = "On", bounds = {16, 176, 140, 48}},
			{info = {8, "btn.offset"}, kind = .Button, text = "Nudge", bounds = {170, 176, 140, 48}},
			{info = {9, "btn.plain"}, kind = .Button, text = "Plain", bounds = {324, 176, 140, 48}},
			{info = {10, "rect.shadow"}, kind = .Rectangle, bounds = {16, 236, 100, 48}},
		},
	}
	s.graphics = {
		{id = 1, surface = dagda.Surface{
			color = {210, 60, 50, 255},
			bevel = dagda.Bevel{
				light = {255, 230, 210, 255},
				dark  = {90, 20, 20, 255},
				width = 6,
				kind  = .Raised,
			},
		}},
		{id = 2, surface = dagda.Surface{color = {40, 90, 200, 255}}},
		{id = 3, surface = dagda.Surface{
			gradient = dagda.Gradient{kind = .Linear, angle_degrees = 90, stops = s.path_stops[:]},
		}},
		// A hard surface shadow. It replaces Graphic.shadow; this shape sets none.
		{id = 10, surface = dagda.Surface{
			color = {72, 110, 160, 255},
			shadow = dagda.Shadow{offset = {8, 8}, color = {40, 48, 70, 255}},
		}},
	}
	s.paths = {{id = 3, points = s.path_pts[:]}}
	grad := dagda.Surface{gradient = dagda.Gradient{kind = .Linear, angle_degrees = 90, stops = s.btn_stops[:]}}
	orange := dagda.Surface{gradient = dagda.Gradient{kind = .Linear, stops = s.orange_stops[:]}}
	raised := dagda.Surface{
		color = {200, 50, 40, 255},
		bevel = dagda.Bevel{
			light = {255, 236, 220, 255},
			dark  = {80, 16, 16, 255},
			width = 6,
			kind  = .Raised,
		},
		// The shadow sits in the gap above the button below. Pressed, a
		// smaller shadow on pressed_surface replaces it. pressed_offset is
		// not set here, so the face stays put.
		shadow = dagda.Shadow{offset = {0, 4}, blur = 10, color = {16, 24, 40, 110}},
	}
	// Hovered, the raised face brightens and keeps its shadow. Pressed,
	// the bevel turns inset and the shadow shrinks, so the button looks
	// pushed in.
	raised_hover := raised
	raised_hover.color = {224, 72, 60, 255}
	raised_pressed := raised
	raised_pressed.color = {170, 40, 32, 255}
	raised_pressed.bevel = dagda.Bevel{
		light = {255, 236, 220, 255},
		dark  = {80, 16, 16, 255},
		width = 6,
		kind  = .Inset,
	}
	raised_pressed.shadow = dagda.Shadow{offset = {0, 1}, blur = 2, spread = -2, color = {16, 24, 40, 80}}
	// Buttons that set only surface keep it while hovered and pressed.
	s.styles = {
		{id = 4, style = {border = dagda.Color{}, surface = grad}},
		{id = 5, style = {
			border = dagda.Color{},
			surface = raised,
			hover_surface = raised_hover,
			pressed_surface = raised_pressed,
		}},
		{id = 6, style = {disabled_surface = dagda.Surface{color = {120, 120, 120, 255}}}},
		{id = 7, style = {surface = dagda.Surface{color = {40, 160, 90, 255}}}},
		{id = 8, style = {border = dagda.Color{}, surface = orange, pressed_offset = dagda.Point{4, 3}}},
	}
	s.toggles = {{id = 7, state = .On}}

	fmt.println("READY")
	_ = os.flush(os.stdout)
	os.exit(sdlhost.run({
		title          = "Surfaces",
		width          = 480,
		height         = 320,
		user_data      = &s,
		canvas         = canvas,
		graphics       = s.graphics[:],
		paths          = s.paths[:],
		button_styles  = s.styles[:],
		toggle_buttons = s.toggles[:],
		palette        = &s.palette,
	}, opts))
}
