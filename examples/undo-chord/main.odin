// undo-chord is the fixture for the built-in Undo chord in tooltips (#127).
//
// Like a deck editor, it has a toolbar Undo button whose tooltip names the
// Edit > Undo command, an Edit menu with Undo and Save, an app-level undo
// history behind App.on_undo, and an editable title with its own field undo.
// Edit > Undo is bound to Standard_Shortcut.Undo for display, so the tooltip
// and the menu row show Ctrl+Z (Cmd+Z on macOS) while the key keeps the host's
// route. The app prints one line per callback:
//
//	APP_UNDO stamps=1      App.on_undo (primary+Z outside the field)
//	FIELD_UNDO             the title field's own undo
//	ACTION undo origin=local|driver
//	ACTION stamp origin=local
//	COMMIT text=DeckX
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

TITLE_ID :: dagda.Object_Id(1)
STATUS_ID :: dagda.Object_Id(2)
UNDO_BUTTON_ID :: dagda.Object_Id(3)
STAMP_BUTTON_ID :: dagda.Object_Id(4)
SAVE_BUTTON_ID :: dagda.Object_Id(5)
UNDO_CMD :: dagda.Object_Id(10)
SAVE_CMD :: dagda.Object_Id(11)

Undo_App :: struct {
	stamps:    int,
	saves:     int,
	title:     string,
	title_buf: [128]u8,
	prev_buf:  [128]u8,
	prev_len:  int,
	has_prev:  bool,
	status:    [96]u8,
	elements:  [5]dagda.Canvas_Element,
	editable:  [1]dagda.Object_Id,
	edit:      [2]sdlhost.Menu_Item,
	menus:     [1]sdlhost.Menu,
	shortcuts: [2]sdlhost.Menu_Shortcut,
	tips:      [3]dagda.Tooltip,
}

SIZE :: dagda.Size{width = 640, height = 360}

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	app := (^Undo_App)(user_data)
	status := fmt.bprintf(app.status[:], "stamps=%d saves=%d", app.stamps, app.saves)
	app.elements = {
		{info = {id = UNDO_BUTTON_ID, role = "toolbar.undo"}, kind = .Button, text = "Undo", bounds = {20, 48, 90, 36}},
		{info = {id = STAMP_BUTTON_ID, role = "toolbar.stamp"}, kind = .Button, text = "Stamp", bounds = {120, 48, 90, 36}},
		{info = {id = SAVE_BUTTON_ID, role = "toolbar.save"}, kind = .Button, text = "Save", bounds = {220, 48, 90, 36}},
		{info = {id = TITLE_ID, role = "deck.title"}, kind = .Label, text = app.title, bounds = {20, 120, 600, 56}},
		{info = {id = STATUS_ID, role = "deck.status"}, kind = .Label, text = status, bounds = {20, 260, 600, 40}},
	}
	return {size = SIZE, elements = app.elements[:]}
}

origin :: proc() -> string {
	return sdlhost.current_action_origin() == .Driver ? "driver" : "local"
}

// app_undo pops the app-level history (stamps) once.
app_undo :: proc(app: ^Undo_App) -> bool {
	if app.stamps == 0 {
		return false
	}
	app.stamps -= 1
	return true
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	app := (^Undo_App)(user_data)
	if action != .Activate {
		return false
	}
	switch id {
	case UNDO_CMD, UNDO_BUTTON_ID:
		ok := app_undo(app)
		fmt.printf("ACTION undo origin=%s stamps=%d\n", origin(), app.stamps)
		return ok
	case STAMP_BUTTON_ID:
		app.stamps += 1
		fmt.printf("ACTION stamp origin=%s\n", origin())
		return true
	case SAVE_CMD, SAVE_BUTTON_ID:
		app.saves += 1
		fmt.printf("ACTION save origin=%s\n", origin())
		return true
	}
	return false
}

on_undo :: proc(user_data: rawptr) -> bool {
	app := (^Undo_App)(user_data)
	ok := app_undo(app)
	fmt.printf("APP_UNDO stamps=%d\n", app.stamps)
	return ok
}

commit :: proc(user_data: rawptr, field: dagda.Object_Id, new_text: string) -> bool {
	app := (^Undo_App)(user_data)
	if field != TITLE_ID || len(new_text) > len(app.title_buf) {
		return false
	}
	app.prev_len = copy(app.prev_buf[:], app.title)
	app.has_prev = true
	n := copy(app.title_buf[:], new_text)
	app.title = string(app.title_buf[:n])
	fmt.printf("COMMIT text=%s\n", app.title)
	return true
}

field_undo :: proc(user_data: rawptr, field: dagda.Object_Id) -> bool {
	app := (^Undo_App)(user_data)
	fmt.println("FIELD_UNDO")
	if field != TITLE_ID || !app.has_prev {
		return false
	}
	n := copy(app.title_buf[:], app.prev_buf[:app.prev_len])
	app.title = string(app.title_buf[:n])
	app.has_prev = false
	return true
}

main :: proc() {
	app: Undo_App
	n := copy(app.title_buf[:], "Deck")
	app.title = string(app.title_buf[:n])
	app.stamps = 2
	app.editable = {TITLE_ID}
	app.edit = {
		{info = {id = UNDO_CMD, role = "edit.undo"}, text = "Undo", enabled = true},
		{info = {id = SAVE_CMD, role = "edit.save"}, text = "Save", enabled = true},
	}
	app.menus = {{text = "Edit", items = app.edit[:]}}
	// .Undo labels Edit > Undo and its tooltips; the key stays the host's.
	app.shortcuts = {{item_id = UNDO_CMD, shortcut = .Undo}, {item_id = SAVE_CMD, shortcut = .Save}}
	app.tips = {
		{id = UNDO_BUTTON_ID, text = "Undo", command = UNDO_CMD},
		{id = SAVE_BUTTON_ID, text = "Save", command = SAVE_CMD},
		{id = STAMP_BUTTON_ID, text = "Add a stamp"},
	}

	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: undo-chord [--size WxH] [--control-stdin] [--socket PATH]")
		os.exit(2)
	}
	code := sdlhost.run({
		title                 = "Undo chord",
		width                 = i32(SIZE.width),
		height                = i32(SIZE.height),
		user_data             = &app,
		canvas                = canvas,
		handle                = handle,
		on_undo               = on_undo,
		text_edit             = {enabled = true, on_commit = commit, on_undo = field_undo},
		editable_text_targets = app.editable[:],
		menus                 = app.menus[:],
		menu_shortcuts        = app.shortcuts[:],
		tooltips              = app.tips[:],
	}, opts)
	if code != 0 {
		os.exit(code)
	}
}
