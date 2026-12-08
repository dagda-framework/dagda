// spring-switch is a switch whose knob moves 16 logical pixels on a
// position spring (#301). A solid square marker rides on the knob with the
// same spring, so a test can read the painted position from interior pixels
// of an axis-aligned square instead of the knob's anti-aliased outline.
//
// --knob-motion selects how the knob moves:
//   spring     (default) both legs animate on the spring
//   none       no transition; the knob jumps to each endpoint
//   snap-back  the outward leg animates; toggling off jumps to the origin
// The two broken modes exist so the acceptance test can show that its
// checks fail when a transition is snapped.
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

ID_TOGGLE :: dagda.Object_Id(1)
ID_TRACK  :: dagda.Object_Id(2)
ID_KNOB   :: dagda.Object_Id(3)
ID_MARKER :: dagda.Object_Id(4)

CANVAS_W :: f32(240)
CANVAS_H :: f32(120)

TRACK  :: dagda.Rect{100, 49, 38, 22}
KNOB_X :: f32(102) // off; on is KNOB_X + TRAVEL
KNOB_Y :: f32(51)
KNOB   :: f32(18)
TRAVEL :: f32(16)
MARKER :: f32(6) // centred on the knob

MARKER_COLOR :: dagda.Color{255, 0, 255, 255}

Knob_Motion :: enum {
	Spring,
	None,
	Snap_Back,
}

Switch_State :: struct {
	on:          bool,
	motion:      Knob_Motion,
	elements:    [4]dagda.Canvas_Element,
	graphics:    [3]sdlhost.Graphic,
	transitions: [2]dagda.Element_Transition,
}

KNOB_SPRING :: dagda.Transition_Curve{kind = .Spring, stiffness = 180, damping = 20, mass = 1}

build_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^Switch_State)(user_data)
	knob_x := KNOB_X + (s.on ? TRAVEL : 0)
	marker_off := (KNOB - MARKER) / 2

	s.elements = {
		{info = {id = ID_TOGGLE, role = "switch.toggle"}, kind = .Button, text = s.on ? "On" : "Off", bounds = {16, 46, 72, 28}},
		{info = {id = ID_TRACK, role = "switch.track"}, kind = .Rectangle, bounds = TRACK},
		{info = {id = ID_KNOB, role = "switch.knob"}, kind = .Ellipse, bounds = {knob_x, KNOB_Y, KNOB, KNOB}},
		{info = {id = ID_MARKER, role = "switch.marker"}, kind = .Rectangle, bounds = {knob_x + marker_off, KNOB_Y + marker_off, MARKER, MARKER}},
	}
	s.graphics = {
		{id = ID_TRACK, fill = s.on ? dagda.Color{40, 110, 220, 255} : dagda.Color{60, 64, 76, 255}, corner_radius = 11},
		{id = ID_KNOB, fill = {245, 246, 250, 255}},
		{id = ID_MARKER, fill = MARKER_COLOR},
	}

	// The broken modes keep the transition entries, so the host keeps
	// tracking the knob, but give them a zero-length curve, which the host
	// applies instantly.
	curve := KNOB_SPRING
	switch s.motion {
	case .Spring:
	case .None:
		curve = dagda.transition_linear(0)
	case .Snap_Back:
		if !s.on {
			curve = dagda.transition_linear(0)
		}
	}
	s.transitions = {
		{id = ID_KNOB, properties = {.Geometry}, curve = curve},
		{id = ID_MARKER, properties = {.Geometry}, curve = curve},
	}
	return {size = {CANVAS_W, CANVAS_H}, elements = s.elements[:]}
}

on_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate || id != ID_TOGGLE {
		return false
	}
	s := (^Switch_State)(user_data)
	s.on = !s.on
	return true
}

on_ready :: proc(user_data: rawptr, handle: sdlhost.Rebuild_Handle) {
	fmt.println("READY")
	_ = os.flush(os.stdout)
}

main :: proc() {
	state: Switch_State
	filtered := make([dynamic]string)
	defer delete(filtered)
	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		if args[i] == "--knob-motion" && i + 1 < len(args) {
			i += 1
			switch args[i] {
			case "spring":    state.motion = .Spring
			case "none":      state.motion = .None
			case "snap-back": state.motion = .Snap_Back
			case:
				fmt.eprintln("spring-switch: --knob-motion takes spring, none or snap-back")
				os.exit(2)
			}
		} else {
			append(&filtered, args[i])
		}
	}
	opts, ok := sdlhost.parse_cli_args(filtered[:])
	if !ok {
		fmt.eprintln("usage: spring-switch [--knob-motion spring|none|snap-back] [--driven-clock] [--socket <path>] [--snap <png>]")
		os.exit(2)
	}
	code := sdlhost.run({
		title          = "Dagda — Spring Switch",
		width          = i32(CANVAS_W),
		height         = i32(CANVAS_H),
		user_data      = &state,
		canvas         = build_canvas,
		handle         = on_handle,
		on_ready       = on_ready,
		graphics       = state.graphics[:],
		transitions    = state.transitions[:],
		reduced_motion = .Off, // the test measures motion, so a system setting must not snap it
	}, opts)
	if code != 0 {
		os.exit(code)
	}
}
