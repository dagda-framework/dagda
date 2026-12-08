package main

import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

// Text on a path (#277): upward arc, downward arc, full circle, cubic Bézier
// wave with mixed colour/bold/italic runs + kerning, polyline with Hangul
// fallback, and squeeze vs clip overflow.

State :: struct {
	elements:     [7]dagda.Canvas_Element,
	text_paths:   [7]sdlhost.Text_Path_Entry,
	label_styles: [7]dagda.Label_Style_Entry,
	styled_texts: [1]dagda.Styled_Text_Entry,
	wave_spans:   [3]dagda.Text_Style_Span,
	poly_hangul:  [3]dagda.Point,
	poly_squeeze: [2]dagda.Point,
	poly_clip:    [2]dagda.Point,
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^State)(data)
	return {size = {960, 640}, elements = s.elements[:]}
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		os.exit(2)
	}
	wave_text := "AVWave Bold Italic"
	s := State{
		poly_hangul  = {{520, 420}, {680, 380}, {880, 460}},
		poly_squeeze = {{520, 560}, {700, 560}},
		poly_clip    = {{740, 560}, {880, 560}},
		wave_spans = {
			{start = 0,  end = 7,  style = {color = dagda.Color{255, 120, 90, 255}, font_size = 24}},
			{start = 7,  end = 12, style = {bold = true, color = dagda.Color{110, 240, 170, 255}, font_size = 24}},
			{start = 12, end = 18, style = {italic = true, color = dagda.Color{210, 150, 255, 255}, font_size = 24}},
		},
		elements = {
			{info = {1, "path.arc_up"},         kind = .Label, text = "DAGDA ARC TOP"},
			{info = {2, "path.arc_down"},       kind = .Label, text = "BOTTOM BADGE"},
			{info = {3, "path.circle"},         kind = .Label, text = "FULL CIRCLE • TEXT AROUND THE RING • "},
			{info = {4, "path.bezier_mixed"},   kind = .Label, text = wave_text},
			{info = {5, "path.polyline_hangul"}, kind = .Label, text = "To 한글 경로 Path"},
			{info = {6, "path.squeeze"},        kind = .Label, text = "Squeezed Long Curved Text"},
			{info = {7, "path.clip"},           kind = .Label, text = "Clipped Long Curved Text"},
		},
		label_styles = {
			{id = 1, style = {font_size = 24, color = dagda.Color{245, 248, 255, 255}}},
			{id = 2, style = {font_size = 22, color = dagda.Color{255, 215, 100, 255}}},
			{id = 3, style = {font_size = 20, color = dagda.Color{140, 215, 255, 255}}},
			{id = 4, style = {font_size = 24, color = dagda.Color{245, 248, 255, 255}}},
			{id = 5, style = {font_size = 24, color = dagda.Color{245, 240, 225, 255}}},
			{id = 6, style = {font_size = 20, color = dagda.Color{160, 245, 180, 255}}},
			{id = 7, style = {font_size = 20, color = dagda.Color{255, 160, 160, 255}}},
		},
	}
	s.styled_texts = {
		{id = 4, spans = s.wave_spans[:]},
	}
	s.text_paths = {
		{
			id      = 1,
			path    = dagda.Path_Arc{center = {200, 210}, radii = {130, 130}, start = 200, sweep = 140},
			options = {align = .Center, side = .Outside},
		},
		{
			id      = 2,
			path    = dagda.Path_Arc{center = {200, 210}, radii = {130, 130}, start = 160, sweep = -140},
			options = {align = .Center, side = .Outside},
		},
		{
			id      = 3,
			path    = dagda.Path_Arc{center = {560, 190}, radii = {115, 115}, start = -90, sweep = 360},
			options = {align = .Start, start_offset = 12, side = .Outside},
		},
		{
			id      = 4,
			path    = dagda.Path_Cubic{p0 = {40, 440}, p1 = {180, 340}, p2 = {320, 540}, p3 = {460, 440}},
			options = {align = .Center, side = .Outside},
		},
		{
			id      = 5,
			path    = dagda.Path_Polyline{points = s.poly_hangul[:], closed = false},
			options = {align = .Center, side = .Outside},
		},
		{
			id      = 6,
			path    = dagda.Path_Polyline{points = s.poly_squeeze[:], closed = false},
			options = {align = .Start, overflow = .Squeeze},
		},
		{
			id      = 7,
			path    = dagda.Path_Polyline{points = s.poly_clip[:], closed = false},
			options = {align = .Start, overflow = .Clip},
		},
	}
	os.exit(sdlhost.run({
		title        = "Text on a path",
		width        = 960,
		height       = 640,
		user_data    = &s,
		canvas       = canvas,
		label_styles = s.label_styles[:],
		styled_texts = s.styled_texts[:],
		text_paths   = s.text_paths[:],
	}, opts))
}
