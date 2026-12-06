// Left and Right change the counter. Escape resets it. Focus the field or
// open the menu to give the same keys to the host's editor or menu instead.
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

FIELD :: dagda.Object_Id(2)
RESET :: dagda.Object_Id(3)
BUTTON :: dagda.Object_Id(4)

State :: struct {
	count:    int,
	number:   [32]u8,
	text:     string,
	storage:  [128]u8,
	elements: [4]dagda.Canvas_Element,
	// Six-slide deck: slide and selected are 1-based for display.
	slide:     int,
	selected:  int,
	key_calls: int,
	builds:    int,
	deck:      [64]u8,
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^State)(data)
	s.builds += 1
	s.elements = {
		{info = {id = 1, role = "keys.count"}, kind = .Label,
		 text = fmt.bprintf(s.number[:], "%d", s.count), bounds = {16, 48, 260, 44}},
		{info = {id = FIELD, role = "keys.field"}, kind = .Label,
		 text = s.text, bounds = {16, 108, 260, 44}},
		{info = {id = 5, role = "keys.deck"}, kind = .Label,
		 text = fmt.bprintf(s.deck[:], "slide=%d selected=%d keys=%d builds=%d", s.slide, s.selected, s.key_calls, s.builds), bounds = {16, 4, 288, 32}},
		{info = {id = BUTTON, role = "keys.button"}, kind = .Button,
		 text = "Reset", bounds = {232, 108, 72, 44}},
	}
	return {size = {320, 180}, elements = s.elements[:]}
}

on_key :: proc(data: rawptr, key: sdlhost.Key, mods: sdlhost.Key_Mods, repeat: bool) -> bool {
	s := (^State)(data)
	if mods != {} || repeat {
		return false
	}
	// Slide policy lives here in the fixture, not in Dagda:
	// Space and PageDown advance, PageUp goes back, Home and
	// End reach the boundaries, navigation stops at either
	// end (the callback count still updates),
	// and Escape returns to the selected slide.
	switch key {
	case .Left:   s.count -= 1
	case .Right:  s.count += 1
	case .Escape:
		handled := false
		if s.count != 0 { s.count = 0; handled = true }
		if s.slide != s.selected { s.slide = s.selected; handled = true }
		return handled
	case .Space, .PageDown:
		s.key_calls += 1
		if s.slide < 6 { s.slide += 1 }
	case .PageUp:
		s.key_calls += 1
		if s.slide > 1 { s.slide -= 1 }
	case .Home:
		s.key_calls += 1
		s.slide = 1
	case .End:
		s.key_calls += 1
		s.slide = 6
	case .Up, .Down, .Delete, .Enter:
		return false
	}
	return true
}

handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if (id != RESET && id != BUTTON) || action != .Activate { return false }
	(^State)(data).count = 0
	return true
}

commit :: proc(data: rawptr, id: dagda.Object_Id, proposed: string) -> bool {
	s := (^State)(data)
	if id != FIELD || len(proposed) > len(s.storage) { return false }
	n := copy(s.storage[:], proposed)
	s.text = string(s.storage[:n])
	return true
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok { os.exit(2) }
	state := State{text = "abcd", slide = 3, selected = 3}
	items := [1]sdlhost.Menu_Item{{info = {id = RESET, role = "keys.reset"}, text = "Reset", enabled = true}}
	menus := [1]sdlhost.Menu{{text = "Counter", items = items[:]}}
	os.exit(sdlhost.run({
		title = "Application keys", width = 320, height = 180, user_data = &state,
		canvas = canvas, handle = handle, on_key = on_key, menus = menus[:],
		text_edit = {enabled = true, target_id = FIELD, on_commit = commit},
	}, opts))
}
