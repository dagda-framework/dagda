// No hover callback, shape callback or edge zones. The fields extend under
// the menu so keyboard and driver actions can change what's under a still mouse.
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

State :: struct {
	moved, hidden, fullscreen: bool,
	handle: sdlhost.Rebuild_Handle,
	elements: [6]dagda.Canvas_Element,
}

canvas :: proc(ctx: rawptr) -> dagda.Canvas {
	s := (^State)(ctx)
	x: f32 = s.moved || s.fullscreen ? 430 : 0
	s.elements = {
		{info = {1, "title"}, kind = .Label, text = "One line", bounds = {x, 0, 310, 100}},
		{info = {2, "body"}, kind = .Label, text = "Two\nlines", bounds = {0, 140, 310, 100}},
		{info = {3, "move"}, kind = .Button, text = "Move title", bounds = {400, 150, 120, 48}},
		{info = {4, "status"}, kind = .Label, text = "Read only", bounds = {400, 220, 120, 48}},
		{info = {5, "bar"}, kind = .Button, text = "Toggle bar", bounds = {400, 280, 120, 48}},
		{info = {6, "fullscreen"}, kind = .Button, text = "Full screen", bounds = {400, 340, 120, 48}},
	}
	return {size = {960, 540}, elements = s.elements[:]}
}

action :: proc(ctx: rawptr, id: dagda.Object_Id, act: dagda.Action) -> bool {
	s := (^State)(ctx)
	if act != .Activate { return false }
	switch id {
	case 3: s.moved = !s.moved
	case 5: s.hidden = !s.hidden
	case 6:
		return sdlhost.request_fullscreen(s.handle, !s.fullscreen) == .Posted
	case: return false
	}
	return true
}

ready :: proc(ctx: rawptr, handle: sdlhost.Rebuild_Handle) {
	(^State)(ctx).handle = handle
	fmt.println("READY")
}

fullscreen :: proc(ctx: rawptr, active: bool) -> bool {
	(^State)(ctx).fullscreen = active
	return true
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok { os.exit(2) }
	s: State
	items := [?]sdlhost.Menu_Item{{info = {id = 10, role = "item"}, text = "Item", enabled = true}}
	menus := [?]sdlhost.Menu{{text = "File", items = items[:]}}
	editable := [?]dagda.Object_Id{1, 2}
	os.exit(sdlhost.run({
		canvas = canvas, user_data = &s, handle = action, on_ready = ready,
		menus = menus[:], menus_hidden = &s.hidden, on_fullscreen = fullscreen,
		text_edit = {enabled = true}, editable_text_targets = editable[:], multiline_text_targets = editable[1:],
	}, opts))
}
