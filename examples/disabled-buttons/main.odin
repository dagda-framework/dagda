// disabled-buttons shows a toolbar whose Undo and Redo are disabled while
// there is nothing to undo or redo (#243). Each stays one .Button with the
// same ID; the view only sets its disabled field.
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

STATUS_ID :: dagda.Object_Id(1)
UNDO_ID   :: dagda.Object_Id(2)
REDO_ID   :: dagda.Object_Id(3)
ADD_ID    :: dagda.Object_Id(4)

MAX_ITEMS :: 3

Disabled_App :: struct {
	items:      int, // items added and not undone
	redo:       int, // undone steps that Redo can bring back
	status_buf: [64]u8,
	styles:     [1]dagda.Button_Style_Entry,
	elements:   [4]dagda.Element,
}

app_view :: proc(user_data: rawptr) -> dagda.View {
	a := (^Disabled_App)(user_data)
	status := fmt.bprintf(a.status_buf[:], "Items: %d of %d", a.items, MAX_ITEMS)
	a.elements = {
		{info = {id = STATUS_ID, role = "doc.status"}, kind = .Label, text = status},
		{info = {id = UNDO_ID, role = "edit.undo"}, kind = .Button, text = "Undo", disabled = a.items == 0},
		{info = {id = REDO_ID, role = "edit.redo"}, kind = .Button, text = "Redo", disabled = a.redo == 0},
		{info = {id = ADD_ID, role = "doc.add"}, kind = .Button, text = "Add item", disabled = a.items == MAX_ITEMS},
	}
	return {elements = a.elements[:]}
}

app_action :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	a := (^Disabled_App)(user_data)
	if action != .Activate {
		return false
	}
	// The host never calls this for a disabled button; the guards below
	// only keep the model consistent.
	switch id {
	case UNDO_ID:
		if a.items == 0 { return false }
		a.items -= 1
		a.redo += 1
	case REDO_ID:
		if a.redo == 0 { return false }
		a.items += 1
		a.redo -= 1
	case ADD_ID:
		if a.items == MAX_ITEMS { return false }
		a.items += 1
		a.redo = 0
	case:
		return false
	}
	fmt.printf("ACTIVATE id=%d origin=%v\n", u64(id), sdlhost.current_action_origin())
	_ = os.flush(os.stdout)
	return true
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: disabled-buttons [--size WxH] [--socket <path>] [--control-stdin] [--snap PNG]")
		os.exit(2)
	}
	state: Disabled_App
	// Redo has its own face, and a disabled face of its own.
	state.styles = {{id = REDO_ID, style = {
		fill          = dagda.Color{30, 90, 60, 255},
		hover         = dagda.Color{40, 110, 75, 255},
		disabled_fill = dagda.Color{60, 60, 60, 255},
	}}}
	app := sdlhost.App{
		title         = "Dagda — Disabled Buttons",
		width         = 360,
		height        = 220,
		user_data     = &state,
		view          = app_view,
		handle        = app_action,
		button_styles = state.styles[:],
	}
	fmt.println("READY")
	_ = os.flush(os.stdout)
	if code := sdlhost.run(app, opts); code != 0 {
		os.exit(code)
	}
}
