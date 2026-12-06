// slide-sorter: a canvas builder that reads the logical viewport with
// sdlhost.current_viewport() (issue #188) and lays 16:9 slide previews out in
// as many columns as fit, at 1:1 between canvas and window points. A narrow
// window shows two columns; widening it shows four. Pointer presses and the
// driver both see the current layout.
//
// Output lines (stdout): READY, LAYOUT <cols> <width>x<height> (each build
// whose layout differs from the previous one), SELECT <n> <Local|Driver>.
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

SLIDES :: 8
MIN_TILE :: f32(240) // narrowest preview before a column is dropped
GAP :: f32(16)
MAX_COLS :: 6
SELECTION :: dagda.Object_Id(100)

NAMES := [SLIDES]string{"Slide 1", "Slide 2", "Slide 3", "Slide 4", "Slide 5", "Slide 6", "Slide 7", "Slide 8"}

State :: struct {
	elements: [SLIDES + 1]dagda.Canvas_Element,
	selected: int,
	cols:     int,
	size:     dagda.Size,
}

// columns is the number of MIN_TILE-wide previews (with gaps) that fit.
columns :: proc(width: f32) -> int {
	return clamp(int((width - GAP) / (MIN_TILE + GAP)), 1, MAX_COLS)
}

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^State)(user_data)
	vp, ok := sdlhost.current_viewport()
	if !ok || vp.width <= 0 || vp.height <= 0 {
		vp = {width = 1180, height = 720} // minimized: keep a sensible layout
	}
	cols := columns(vp.width)
	if cols != s.cols || vp != s.size {
		s.cols, s.size = cols, vp
		fmt.printfln("LAYOUT %d %dx%d", cols, int(vp.width), int(vp.height))
		_ = os.flush(os.stdout)
	}
	tile_w := (vp.width - GAP * f32(cols + 1)) / f32(cols)
	tile_h := tile_w * 9 / 16
	for i in 0 ..< SLIDES {
		col, row := i % cols, i / cols
		s.elements[i] = {
			info   = {id = dagda.Object_Id(i + 1), role = "sorter.slide"},
			kind   = .Button,
			text   = NAMES[i],
			bounds = {x = GAP + f32(col) * (tile_w + GAP), y = GAP + f32(row) * (tile_h + GAP), width = tile_w, height = tile_h},
		}
	}
	sel := s.elements[s.selected].bounds
	s.elements[SLIDES] = {
		info   = {id = SELECTION, role = "sorter.selection"},
		kind   = .Frame,
		bounds = {x = sel.x - 4, y = sel.y - 4, width = sel.width + 8, height = sel.height + 8},
	}
	// Canvas points equal window points; if the rows overflow the window the
	// canvas is taller and the host fits it (a real sorter would scroll).
	rows := (SLIDES + cols - 1) / cols
	height := max(vp.height, GAP + f32(rows) * (tile_h + GAP))
	return {size = {width = vp.width, height = height}, elements = s.elements[:]}
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	s := (^State)(user_data)
	if action != .Activate || id < 1 || id > SLIDES {
		return false
	}
	s.selected = int(id) - 1
	origin := sdlhost.current_action_origin() == .Driver ? "Driver" : "Local"
	fmt.printfln("SELECT %d %s", int(id), origin)
	_ = os.flush(os.stdout)
	return true
}

on_ready :: proc(user_data: rawptr, h: sdlhost.Rebuild_Handle) {
	fmt.println("READY")
	_ = os.flush(os.stdout)
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: slide-sorter [--size WxH] [--control-stdin] [--socket PATH]")
		os.exit(2)
	}
	s := State{}
	os.exit(sdlhost.run({
		title     = "Slide Sorter",
		width     = 560,
		height    = 720,
		user_data = &s,
		canvas    = canvas,
		handle    = handle,
		on_ready  = on_ready,
	}, opts))
}
