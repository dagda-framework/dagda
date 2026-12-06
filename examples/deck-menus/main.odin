// deck-menus is the fixture for checked menu items (#126).
//
// The Design menu offers two mutually exclusive themes, Light and Dark, and
// an ordinary command. The app owns the current theme and publishes it
// through App.menu_checks, so the labels never change. The window also has an
// editable title, so a test can type after a menu command and see that the
// field kept the keyboard. The app prints one line per activation or commit:
//
//	ACTION light origin=local
//	ACTION dark origin=driver
//	ACTION apply origin=local
//	COMMIT text=DeckX
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

TITLE_ID :: dagda.Object_Id(1)
STATUS_ID :: dagda.Object_Id(2)
LIGHT_ID :: dagda.Object_Id(10)
DARK_ID :: dagda.Object_Id(11)
APPLY_ID :: dagda.Object_Id(12)

Theme :: enum {
	Light,
	Dark,
}

Deck_App :: struct {
	theme:       Theme,
	applied:     int,
	title:       string,
	title_buf:   [128]u8,
	status:      [96]u8,
	elements:    [2]dagda.Canvas_Element,
	editable:    [1]dagda.Object_Id,
	design:      [3]sdlhost.Menu_Item,
	menus:       [1]sdlhost.Menu,
	checks:      [2]dagda.Menu_Check,
}

SIZE :: dagda.Size{width = 640, height = 360}

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	app := (^Deck_App)(user_data)
	// The current choice moves with the theme; the labels never change.
	app.checks = {
		{id = LIGHT_ID, checked = app.theme == .Light},
		{id = DARK_ID, checked = app.theme == .Dark},
	}
	status := fmt.bprintf(app.status[:], "theme=%s applied=%d", app.theme == .Light ? "light" : "dark", app.applied)
	app.elements = {
		{info = {id = TITLE_ID, role = "deck.title"}, kind = .Label, text = app.title, bounds = {40, 80, 560, 56}},
		{info = {id = STATUS_ID, role = "deck.status"}, kind = .Label, text = status, bounds = {40, 260, 560, 40}},
	}
	return {size = SIZE, elements = app.elements[:]}
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	app := (^Deck_App)(user_data)
	if action != .Activate {
		return false
	}
	name: string
	switch id {
	case LIGHT_ID:
		app.theme = .Light
		name = "light"
	case DARK_ID:
		app.theme = .Dark
		name = "dark"
	case APPLY_ID:
		app.applied += 1
		name = "apply"
	case:
		return false
	}
	origin := sdlhost.current_action_origin() == .Driver ? "driver" : "local"
	fmt.printf("ACTION %s origin=%s\n", name, origin)
	return true
}

commit :: proc(user_data: rawptr, field: dagda.Object_Id, new_text: string) -> bool {
	app := (^Deck_App)(user_data)
	if field != TITLE_ID || len(new_text) > len(app.title_buf) {
		return false
	}
	n := copy(app.title_buf[:], new_text)
	app.title = string(app.title_buf[:n])
	fmt.printf("COMMIT text=%s\n", app.title)
	return true
}

main :: proc() {
	app := Deck_App{theme = .Dark}
	n := copy(app.title_buf[:], "Deck")
	app.title = string(app.title_buf[:n])
	app.editable = {TITLE_ID}
	app.design = {
		{info = {id = LIGHT_ID, role = "design.theme.light"}, text = "Light", enabled = true},
		{info = {id = DARK_ID, role = "design.theme.dark"}, text = "Dark", enabled = true},
		{info = {id = APPLY_ID, role = "design.apply"}, text = "Apply to All Slides", enabled = true},
	}
	app.menus = {{text = "Design", items = app.design[:]}}

	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: deck-menus [--size WxH] [--control-stdin] [--socket PATH]")
		os.exit(2)
	}
	code := sdlhost.run({
		title                 = "Deck menus",
		width                 = i32(SIZE.width),
		height                = i32(SIZE.height),
		user_data             = &app,
		canvas                = canvas,
		handle                = handle,
		text_edit             = {enabled = true, on_commit = commit},
		editable_text_targets = app.editable[:],
		menus                 = app.menus[:],
		menu_checks           = app.checks[:],
	}, opts)
	if code != 0 {
		os.exit(code)
	}
}
