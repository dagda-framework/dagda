package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

ID_TOGGLE :: dagda.Object_Id(1)
ID_PANEL  :: dagda.Object_Id(2)
ID_TITLE  :: dagda.Object_Id(3)
ID_MOTION :: dagda.Object_Id(4)

Panel_State :: struct {
	open:             bool,
	start_open_anim:  bool,
	reduced_override: sdlhost.Reduced_Motion_Override,
	elements:         [4]dagda.Canvas_Element,
	graphics:         [1]sdlhost.Graphic,
	label_styles:     [1]dagda.Label_Style_Entry,
	opacities:        [2]dagda.Element_Opacity,
	transitions:      [2]dagda.Element_Transition,
}

build_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^Panel_State)(user_data)

	panel_bounds := s.open ? dagda.Rect{20, 76, 360, 180} : dagda.Rect{20, 76, 96, 180}
	panel_fill := s.open ? dagda.Color{46, 108, 184, 255} : dagda.Color{44, 50, 64, 255}
	panel_stroke := s.open ? dagda.Color{126, 196, 255, 255} : dagda.Color{86, 96, 118, 255}
	panel_opacity: f32 = s.open ? 1.0 : 0.25
	title_bounds := s.open ? dagda.Rect{36, 92, 328, 44} : dagda.Rect{36, 92, 64, 44}
	title_color := s.open ? dagda.Color{245, 248, 255, 255} : dagda.Color{160, 170, 190, 255}

	s.elements = {
		{info = {id = ID_TOGGLE, role = "panel.toggle"}, kind = .Button, text = s.open ? "Close Panel" : "Open Panel", bounds = {20, 20, 150, 40}},
		{info = {id = ID_MOTION, role = "motion.toggle"}, kind = .Button, text = sdlhost.current_reduced_motion() ? "Motion: Reduced" : "Motion: Full", bounds = {184, 20, 196, 40}},
		{info = {id = ID_PANEL, role = "panel.surface"}, kind = .Rectangle, bounds = panel_bounds},
		{info = {id = ID_TITLE, role = "panel.title"}, kind = .Label, text = s.open ? "Inspector Open" : "Closed", bounds = title_bounds},
	}
	s.graphics = {
		{id = ID_PANEL, fill = panel_fill, stroke = panel_stroke, stroke_width = 2, corner_radius = 8},
	}
	s.label_styles = {
		{id = ID_TITLE, style = {box = .None, color = title_color}},
	}
	s.opacities = {
		{id = ID_PANEL, opacity = panel_opacity},
		{id = ID_TITLE, opacity = panel_opacity},
	}
	s.transitions = {
		{id = ID_PANEL, curve = dagda.transition_ease_out(240)},
		{id = ID_TITLE, curve = dagda.transition_spring(stiffness = 220, damping = 22)},
	}
	return {size = {400, 280}, elements = s.elements[:]}
}

on_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate {
		return false
	}
	s := (^Panel_State)(user_data)
	switch id {
	case ID_TOGGLE:
		s.open = !s.open
		return true
	case ID_MOTION:
		if sdlhost.current_reduced_motion() {
			_ = sdlhost.set_reduced_motion(.Off)
		} else {
			_ = sdlhost.set_reduced_motion(.On)
		}
		return true
	}
	return false
}

on_ready :: proc(user_data: rawptr, handle: sdlhost.Rebuild_Handle) {
	s := (^Panel_State)(user_data)
	if s.start_open_anim {
		// Trigger a real closed -> open transition immediately after the first
		// frame so headless `--open --virtual-time <ms> --snap <file.png>`
		// captures any deterministic point along the opening animation.
		s.open = true
		_ = sdlhost.request_rebuild(handle)
	}
	fmt.println("READY")
	_ = os.flush(os.stdout)
}

main :: proc() {
	state: Panel_State
	filtered := make([dynamic]string)
	defer delete(filtered)
	for arg in os.args[1:] {
		if arg == "--open" {
			state.start_open_anim = true
		} else {
			append(&filtered, arg)
		}
	}
	opts, ok := sdlhost.parse_cli_args(filtered[:])
	if !ok {
		fmt.eprintln("usage: animated-panel [--open] [--virtual-time <ms>] [--reduced-motion] [--snap <png>] [--socket <path>] [--control-stdin]")
		os.exit(2)
	}
	code := sdlhost.run({
		title          = "Dagda — Animated Panel",
		width          = 400,
		height         = 280,
		user_data      = &state,
		canvas         = build_canvas,
		handle         = on_handle,
		on_ready       = on_ready,
		graphics       = state.graphics[:],
		label_styles   = state.label_styles[:],
		opacities      = state.opacities[:],
		transitions    = state.transitions[:],
		reduced_motion = state.reduced_override,
	}, opts)
	if code != 0 {
		os.exit(code)
	}
}
