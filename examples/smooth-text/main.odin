package main

// Smooth 1x text rendering specimen (#396):
// Renders dark-mode and light-mode 12-15 px UI text side by side, including
// "No messages", "Workspace" and "Find". Pass --legacy (or set
// DAGDA_LEGACY_TEXT=1) to compare against v0.18.0 full-hinted rendering.

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

CANVAS_W :: 640
CANVAS_H :: 260

Specimen :: struct {
	legacy:       bool,
	elements:     [16]dagda.Canvas_Element,
	graphics:     [4]sdlhost.Graphic,
	label_styles: [12]dagda.Label_Style_Entry,
}

build_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^Specimen)(user_data)

	// Background panels: dark mode on the left, light mode on the right.
	s.elements[0] = {info = {id = 1, role = "panel.dark"}, kind = .Rectangle, bounds = {0, 0, 320, CANVAS_H}}
	s.elements[1] = {info = {id = 2, role = "panel.light"}, kind = .Rectangle, bounds = {320, 0, 320, CANVAS_H}}
	s.elements[2] = {info = {id = 3, role = "panel.divider"}, kind = .Rectangle, bounds = {319, 0, 2, CANVAS_H}}
	s.elements[3] = {info = {id = 4, role = "panel.dark.card"}, kind = .Rectangle, bounds = {14, 14, 292, 232}}

	s.graphics = {
		{id = 1, fill = {24, 26, 31, 255}},
		{id = 2, fill = {247, 248, 250, 255}},
		{id = 3, fill = {70, 76, 88, 255}},
		{id = 4, fill = {30, 33, 40, 255}, stroke = {52, 57, 68, 255}, stroke_width = 1, corner_radius = 8},
	}

	Row :: struct {
		size:    f32,
		y:       f32,
		text:    string,
		suffix:  string,
		muted:   bool,
	}
	rows := [6]Row{
		{15, 24, "Workspace", "15", false},
		{14, 56, "No messages", "14", false},
		{13, 88, "Find in Workspace", "13", false},
		{12, 118, "No messages  Workspace  Find", "12", false},
		{14, 150, "Smooth 1x UI text stays even.", "14.body", false},
		{13, 184, "Secondary muted status label", "13.muted", true},
	}

	dark_fg := dagda.Color{234, 236, 239, 255}
	dark_muted := dagda.Color{148, 156, 168, 255}
	light_fg := dagda.Color{26, 29, 35, 255}
	light_muted := dagda.Color{96, 104, 117, 255}

	dark_roles := [6]string{
		"dark.15", "dark.14", "dark.13", "dark.12", "dark.body", "dark.muted",
	}
	light_roles := [6]string{
		"light.15", "light.14", "light.13", "light.12", "light.body", "light.muted",
	}

	for row, i in rows {
		dark_id := dagda.Object_Id(10 + i)
		light_id := dagda.Object_Id(20 + i)
		s.elements[4 + i] = {
			info   = {id = dark_id, role = dark_roles[i]},
			kind   = .Label,
			text   = row.text,
			bounds = {26, row.y, 268, 26},
		}
		s.elements[10 + i] = {
			info   = {id = light_id, role = light_roles[i]},
			kind   = .Label,
			text   = row.text,
			bounds = {338, row.y, 268, 26},
		}
		s.label_styles[i] = {
			id = dark_id,
			style = {
				box       = .None,
				color     = row.muted ? dark_muted : dark_fg,
				font_size = row.size,
				align     = .Left,
			},
		}
		s.label_styles[6 + i] = {
			id = light_id,
			style = {
				box       = .None,
				color     = row.muted ? light_muted : light_fg,
				font_size = row.size,
				align     = .Left,
			},
		}
	}

	return {size = {CANVAS_W, CANVAS_H}, elements = s.elements[:]}
}

main :: proc() {
	opts, args, ok := sdlhost.parse_cli_args_split(os.args[1:], context.allocator)
	if !ok {
		fmt.eprintln("usage: smooth-text [--legacy] [--lcd] [--snap PNG] [--tree JSON] [--final-frame DIR] [--size WxH]")
		os.exit(2)
	}
	defer delete(args)

	s: Specimen
	aa: sdlhost.Text_AA
	for arg in args {
		switch arg {
		case "--lcd":
			aa = .Auto
		case "--legacy":
			s.legacy = true
		case:
			fmt.eprintf("unknown argument: %s\n", arg)
			os.exit(2)
		}
	}

	app := sdlhost.App{
		title               = "Smooth 1x Text",
		width               = CANVAS_W,
		height              = CANVAS_H,
		user_data           = &s,
		canvas              = build_canvas,
		graphics            = s.graphics[:],
		label_styles        = s.label_styles[:],
		disable_smooth_text = s.legacy,
		text_aa             = aa,
	}
	if code := sdlhost.run(app, opts); code != 0 {
		os.exit(code)
	}
}
