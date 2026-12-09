package main

import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

// Drop shadows (#310): a blurred shadow under a rounded card, a hard shadow
// under a rectangle, a shrunk shadow under an ellipse, a shadow that turns
// with a rotated path, and a palette shadow under the host menus. The
// "Lift card" button (or View > Lift card) raises the card: a longer,
// softer shadow. The rectangle on the right has no shadow.

BG_ID      :: dagda.Object_Id(1)
CARD_ID    :: dagda.Object_Id(2)
HARD_ID    :: dagda.Object_Id(3)
ELLIPSE_ID :: dagda.Object_Id(4)
PATH_ID    :: dagda.Object_Id(5)
LIFT_ID    :: dagda.Object_Id(6)
PLAIN_ID   :: dagda.Object_Id(7)
DROP_ID    :: dagda.Object_Id(8)

RESTING :: dagda.Shadow{offset = {0, 8}, blur = 20, color = {16, 24, 40, 90}}
LIFTED  :: dagda.Shadow{offset = {0, 22}, blur = 40, spread = 2, color = {16, 24, 40, 110}}

State :: struct {
	lifted:     bool,
	elements:   [7]dagda.Canvas_Element,
	graphics:   [6]sdlhost.Graphic,
	paths:      [1]sdlhost.Element_Path,
	rotations:  [1]dagda.Element_Rotation,
	arrow:      [7]dagda.Point,
	view_items: [2]sdlhost.Menu_Item,
	menus:      [1]sdlhost.Menu,
	palette:    dagda.Palette,
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^State)(data)
	s.elements = {
		{info = {BG_ID, "shadow.bg"}, kind = .Rectangle, bounds = {0, 0, 960, 600}},
		{info = {CARD_ID, "shadow.card"}, kind = .Rectangle, bounds = {80, 80, 300, 180}},
		{info = {HARD_ID, "shadow.hard"}, kind = .Rectangle, bounds = {460, 90, 180, 120}},
		{info = {ELLIPSE_ID, "shadow.ellipse"}, kind = .Ellipse, bounds = {720, 80, 180, 140}},
		{info = {PATH_ID, "shadow.path"}, kind = .Path, bounds = {110, 340, 260, 160}},
		{info = {PLAIN_ID, "shadow.none"}, kind = .Rectangle, bounds = {720, 340, 180, 140}},
		{info = {LIFT_ID, "shadow.lift"}, kind = .Button, text = s.lifted ? "Drop card" : "Lift card", bounds = {460, 380, 180, 56}},
	}
	// The card's shadow follows the model; the table is rewritten on each
	// rebuild, on the host thread.
	s.graphics[1].shadow = s.lifted ? LIFTED : RESTING
	return {size = {960, 600}, elements = s.elements[:]}
}

handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	s := (^State)(data)
	if action != .Activate {
		return false
	}
	switch id {
	case LIFT_ID:
		s.lifted = !s.lifted
	case DROP_ID:
		s.lifted = false
	case:
		return false
	}
	s.view_items[0].enabled = !s.lifted
	s.view_items[1].enabled = s.lifted
	return true
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		os.exit(2)
	}
	s := State{
		arrow = {{0, 0.3}, {0.6, 0.3}, {0.6, 0}, {1, 0.5}, {0.6, 1}, {0.6, 0.7}, {0, 0.7}},
	}
	s.graphics = {
		{id = BG_ID, fill = {232, 236, 242, 255}},
		{id = CARD_ID, fill = {255, 255, 255, 255}, corner_radius = 18, shadow = RESTING},
		{id = HARD_ID, fill = {250, 214, 90, 255}, stroke = {40, 48, 70, 255}, stroke_width = 2,
		 shadow = {offset = {10, 10}, color = {40, 48, 70, 255}}},
		{id = ELLIPSE_ID, fill = {110, 170, 245, 255}, shadow = {offset = {0, 14}, blur = 14, spread = -6, color = {0, 20, 60, 110}}},
		{id = PATH_ID, fill = {240, 120, 90, 255}, shadow = {offset = {6, 12}, blur = 10, color = {60, 20, 10, 120}}},
		{id = PLAIN_ID, fill = {150, 196, 165, 255}},
	}
	s.paths = {{id = PATH_ID, points = s.arrow[:]}}
	s.rotations = {{id = PATH_ID, angle_degrees = -12}}
	s.view_items = {
		{info = {LIFT_ID, "menu.lift"}, text = "Lift card", enabled = true},
		{info = {DROP_ID, "menu.drop"}, text = "Drop card", enabled = false},
	}
	s.menus = {{text = "View", items = s.view_items[:]}}
	s.palette.popup_shadow = dagda.Shadow{offset = {0, 6}, blur = 14, color = {0, 0, 0, 120}}
	os.exit(sdlhost.run({
		title     = "Drop shadows",
		width     = 960,
		height    = 600,
		user_data = &s,
		canvas    = canvas,
		handle    = handle,
		graphics  = s.graphics[:],
		paths     = s.paths[:],
		rotations = s.rotations[:],
		menus     = s.menus[:],
		palette   = &s.palette,
	}, opts))
}
