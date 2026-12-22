// Continuous (squircle) corners (#441): side-by-side comparison of .Circular
// and .Continuous rounded rectangles across fills, strokes, dashed strokes,
// drop shadows, linear gradients, bevelled surfaces, styled buttons, and
// rounded editable text fields.
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

CANVAS :: dagda.Size{880, 560}

ID_BG            :: dagda.Object_Id(1)
ID_HEADER        :: dagda.Object_Id(2)
ID_TOGGLE        :: dagda.Object_Id(3)
ID_STATUS        :: dagda.Object_Id(4)

ID_LEFT_HEAD     :: dagda.Object_Id(10)
ID_LEFT_ICON     :: dagda.Object_Id(11)
ID_LEFT_SURF     :: dagda.Object_Id(12)
ID_LEFT_DASH     :: dagda.Object_Id(13)
ID_LEFT_BTN      :: dagda.Object_Id(14)
ID_LEFT_FIELD    :: dagda.Object_Id(15)

ID_RIGHT_HEAD    :: dagda.Object_Id(20)
ID_RIGHT_ICON    :: dagda.Object_Id(21)
ID_RIGHT_SURF    :: dagda.Object_Id(22)
ID_RIGHT_DASH    :: dagda.Object_Id(23)
ID_RIGHT_BTN     :: dagda.Object_Id(24)
ID_RIGHT_FIELD   :: dagda.Object_Id(25)

ID_LIVE_CARD     :: dagda.Object_Id(30)
ID_LIVE_LABEL    :: dagda.Object_Id(31)

Mode :: enum {
	Compare,
	All_Circular,
	All_Continuous,
}

App_State :: struct {
	mode:          Mode,
	live_cont:     bool,
	elements:      [18]dagda.Canvas_Element,
	graphics:      [8]sdlhost.Graphic,
	gradients:     [2]dagda.Element_Gradient,
	label_styles:  [5]dagda.Label_Style_Entry,
	button_styles: [3]dagda.Button_Style_Entry,
	field_styles:  [2]dagda.Field_Style,
	edit_targets:  [2]dagda.Object_Id,
	icon_stops:    [2]dagda.Gradient_Stop,
	surf_stops:    [2]dagda.Gradient_Stop,
	status_buf:    [64]u8,
	live_buf:      [64]u8,
}

left_style :: proc(a: ^App_State) -> dagda.Corner_Style {
	switch a.mode {
	case .Compare, .All_Circular:
		return .Circular
	case .All_Continuous:
		return .Continuous
	}
	return .Circular
}

right_style :: proc(a: ^App_State) -> dagda.Corner_Style {
	switch a.mode {
	case .Compare, .All_Continuous:
		return .Continuous
	case .All_Circular:
		return .Circular
	}
	return .Continuous
}

build_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^App_State)(user_data)
	ls := left_style(a)
	rs := right_style(a)
	live_s := a.live_cont ? dagda.Corner_Style.Continuous : dagda.Corner_Style.Circular

	status_text := fmt.bprintf(a.status_buf[:], "Live preview: %s", a.live_cont ? "Continuous (squircle)" : "Circular")
	live_text := fmt.bprintf(a.live_buf[:], "Corner_Style.%s", a.live_cont ? "Continuous" : "Circular")

	a.icon_stops = {
		{position = 0.0, color = {54, 134, 248, 255}},
		{position = 1.0, color = {118, 72, 232, 255}},
	}
	a.surf_stops = {
		{position = 0.0, color = {252, 253, 255, 255}},
		{position = 1.0, color = {224, 231, 244, 255}},
	}
	bevel_surf := dagda.Surface{
		color    = {238, 242, 250, 255},
		gradient = dagda.Gradient{kind = .Linear, angle_degrees = 90, stops = a.surf_stops[:]},
		bevel    = dagda.Bevel{kind = .Raised, width = 2, light = {255, 255, 255, 220}, dark = {112, 126, 152, 170}},
	}
	card_shadow := dagda.Shadow{offset = {0, 8}, blur = 18, color = {18, 30, 58, 76}}
	subtle_shadow := dagda.Shadow{offset = {0, 4}, blur = 12, color = {18, 30, 58, 56}}

	a.elements = {
		{info = {id = ID_BG, role = "corners.bg"}, kind = .Rectangle, bounds = {0, 0, CANVAS.width, CANVAS.height}},
		{info = {id = ID_HEADER, role = "corners.title"}, kind = .Label, text = "Continuous (Squircle) vs Circular Corners", bounds = {32, 20, 520, 32}},
		{info = {id = ID_TOGGLE, role = "corners.toggle"}, kind = .Button, text = "Toggle Live Style", bounds = {680, 18, 168, 36}},
		{info = {id = ID_STATUS, role = "corners.status"}, kind = .Label, text = status_text, bounds = {32, 52, 360, 22}},

		// Left column (Circular in Compare mode)
		{info = {id = ID_LEFT_HEAD, role = "corners.left.heading"}, kind = .Label, text = "Circular (default)", bounds = {32, 92, 384, 24}},
		{info = {id = ID_LEFT_ICON, role = "corners.left.icon"}, kind = .Rectangle, bounds = {32, 128, 136, 136}},
		{info = {id = ID_LEFT_SURF, role = "corners.left.surface"}, kind = .Rectangle, bounds = {188, 128, 228, 136}},
		{info = {id = ID_LEFT_DASH, role = "corners.left.dashed"}, kind = .Rectangle, bounds = {32, 286, 384, 84}},
		{info = {id = ID_LEFT_BTN, role = "corners.left.button"}, kind = .Button, text = "Primary Action", bounds = {32, 392, 180, 46}},
		{info = {id = ID_LEFT_FIELD, role = "corners.left.field"}, kind = .Label, text = "Circular input", bounds = {228, 392, 188, 46}},

		// Right column (Continuous in Compare mode)
		{info = {id = ID_RIGHT_HEAD, role = "corners.right.heading"}, kind = .Label, text = "Continuous (squircle)", bounds = {464, 92, 384, 24}},
		{info = {id = ID_RIGHT_ICON, role = "corners.right.icon"}, kind = .Rectangle, bounds = {464, 128, 136, 136}},
		{info = {id = ID_RIGHT_SURF, role = "corners.right.surface"}, kind = .Rectangle, bounds = {620, 128, 228, 136}},
		{info = {id = ID_RIGHT_DASH, role = "corners.right.dashed"}, kind = .Rectangle, bounds = {464, 286, 384, 84}},
		{info = {id = ID_RIGHT_BTN, role = "corners.right.button"}, kind = .Button, text = "Primary Action", bounds = {464, 392, 180, 46}},
		{info = {id = ID_RIGHT_FIELD, role = "corners.right.field"}, kind = .Label, text = "Squircle input", bounds = {660, 392, 188, 46}},

		// Bottom live preview card toggled by ID_TOGGLE
		{info = {id = ID_LIVE_CARD, role = "corners.live.card"}, kind = .Rectangle, bounds = {32, 466, 816, 68}},
		{info = {id = ID_LIVE_LABEL, role = "corners.live.label"}, kind = .Label, text = live_text, bounds = {56, 484, 768, 32}},
	}

	a.graphics = {
		{id = ID_BG, fill = {238, 242, 248, 255}},
		{id = ID_LEFT_ICON, fill = {64, 120, 240, 255}, stroke = {255, 255, 255, 190}, stroke_width = 2, corner_radius = 36, corner_style = ls, shadow = card_shadow},
		{id = ID_LEFT_SURF, surface = bevel_surf, stroke = {174, 186, 208, 255}, stroke_width = 1, corner_radius = 32, corner_style = ls, shadow = subtle_shadow},
		{id = ID_LEFT_DASH, fill = {255, 255, 255, 255}, stroke = {54, 96, 178, 255}, stroke_width = 2, corner_radius = 22, corner_style = ls, dash_length = 10, dash_gap = 6},
		{id = ID_RIGHT_ICON, fill = {64, 120, 240, 255}, stroke = {255, 255, 255, 190}, stroke_width = 2, corner_radius = 36, corner_style = rs, shadow = card_shadow},
		{id = ID_RIGHT_SURF, surface = bevel_surf, stroke = {174, 186, 208, 255}, stroke_width = 1, corner_radius = 32, corner_style = rs, shadow = subtle_shadow},
		{id = ID_RIGHT_DASH, fill = {255, 255, 255, 255}, stroke = {54, 96, 178, 255}, stroke_width = 2, corner_radius = 22, corner_style = rs, dash_length = 10, dash_gap = 6},
		{id = ID_LIVE_CARD, fill = {255, 255, 255, 255}, stroke = {64, 122, 232, 255}, stroke_width = 2, corner_radius = 24, corner_style = live_s, shadow = subtle_shadow},
	}

	a.gradients = {
		{id = ID_LEFT_ICON, gradient = {kind = .Linear, angle_degrees = 135, stops = a.icon_stops[:]}},
		{id = ID_RIGHT_ICON, gradient = {kind = .Linear, angle_degrees = 135, stops = a.icon_stops[:]}},
	}

	heading_col := dagda.Color{24, 34, 54, 255}
	muted_col := dagda.Color{74, 88, 114, 255}
	a.label_styles = {
		{id = ID_HEADER, style = {box = .None, color = heading_col, font_size = 20, align = .Left}},
		{id = ID_STATUS, style = {box = .None, color = muted_col, font_size = 13, align = .Left}},
		{id = ID_LEFT_HEAD, style = {box = .None, color = heading_col, font_size = 15, align = .Left}},
		{id = ID_RIGHT_HEAD, style = {box = .None, color = heading_col, font_size = 15, align = .Left}},
		{id = ID_LIVE_LABEL, style = {box = .None, color = heading_col, font_size = 15, align = .Center}},
	}

	a.button_styles = {
		{
			id = ID_TOGGLE,
			style = {
				fill          = dagda.Color{255, 255, 255, 255},
				hover         = dagda.Color{244, 248, 255, 255},
				pressed       = dagda.Color{226, 235, 248, 255},
				border        = dagda.Color{164, 178, 202, 255},
				text          = heading_col,
				corner_radius = f32(12),
				font_size     = f32(14),
				corner_style  = live_s,
			},
		},
		{
			id = ID_LEFT_BTN,
			style = {
				fill          = dagda.Color{46, 114, 232, 255},
				hover         = dagda.Color{64, 128, 242, 255},
				pressed       = dagda.Color{34, 92, 198, 255},
				border        = dagda.Color{32, 86, 186, 255},
				text          = dagda.Color{255, 255, 255, 255},
				corner_radius = f32(16),
				font_size     = f32(15),
				corner_style  = ls,
			},
		},
		{
			id = ID_RIGHT_BTN,
			style = {
				fill          = dagda.Color{46, 114, 232, 255},
				hover         = dagda.Color{64, 128, 242, 255},
				pressed       = dagda.Color{34, 92, 198, 255},
				border        = dagda.Color{32, 86, 186, 255},
				text          = dagda.Color{255, 255, 255, 255},
				corner_radius = f32(16),
				font_size     = f32(15),
				corner_style  = rs,
			},
		},
	}

	a.field_styles = {
		{id = ID_LEFT_FIELD, font_size = 14, corner_radius = 16, corner_style = ls},
		{id = ID_RIGHT_FIELD, font_size = 14, corner_radius = 16, corner_style = rs},
	}
	a.edit_targets = {ID_LEFT_FIELD, ID_RIGHT_FIELD}

	return {size = CANVAS, elements = a.elements[:]}
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	a := (^App_State)(user_data)
	if id == ID_TOGGLE && action == .Activate {
		a.live_cont = !a.live_cont
		return true
	}
	return false
}

on_commit :: proc(_: rawptr, _: dagda.Object_Id, _: string) -> bool {
	return false
}

main :: proc() {
	state := App_State{mode = .Compare, live_cont = true}
	raw := os.args[1:]
	args := make([dynamic]string)
	defer delete(args)
	for arg in raw {
		switch arg {
		case "--all-circular":
			state.mode = .All_Circular
			state.live_cont = false
		case "--all-continuous":
			state.mode = .All_Continuous
			state.live_cont = true
		case:
			append(&args, arg)
		}
	}
	opts, ok := sdlhost.parse_cli_args(args[:])
	if !ok {
		fmt.eprintln("usage: continuous-corners [--all-circular|--all-continuous] [--size WxH] [--snap PNG] [--socket PATH]")
		os.exit(2)
	}
	_ = build_canvas(&state)
	code := sdlhost.run({
		title                 = "Dagda — Continuous Corners",
		width                 = i32(CANVAS.width),
		height                = i32(CANVAS.height),
		user_data             = &state,
		canvas                = build_canvas,
		handle                = handle,
		graphics              = state.graphics[:],
		gradients             = state.gradients[:],
		label_styles          = state.label_styles[:],
		button_styles         = state.button_styles[:],
		field_styles          = state.field_styles[:],
		text_edit             = {enabled = true, on_commit = on_commit},
		editable_text_targets = state.edit_targets[:],
	}, opts)
	if code != 0 {
		os.exit(code)
	}
}
