// format-shortcuts is the fixture for the Bold, Italic and Underline standard
// menu shortcuts.
//
// One window holds a single-line editable title and a status line, under a
// Format menu with Bold, Italic, Underline and Extra, bound through
// App.menu_shortcuts:
//
//	Bold       Cmd+B / Ctrl+B
//	Italic     Cmd+I / Ctrl+I
//	Underline  Cmd+U / Ctrl+U
//
// Optional environment flags let the e2e test exercise unbound, disabled, and
// colliding configurations:
//
//	FORMAT_UNBIND_UNDERLINE=1  leaves Underline unbound (.None)
//	FORMAT_DISABLE_ITALIC=1    disables Italic
//	FORMAT_COLLIDE_BOLD=1      binds Extra to .Bold as well (collision)
//
// The app owns the commands and prints one line for every activation and every
// committed edit:
//
//	READY
//	ACTION bold origin=local
//	COMMIT aXd
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

TITLE_ID :: dagda.Object_Id(1)
STATUS_ID :: dagda.Object_Id(2)
BOLD_ID :: dagda.Object_Id(50)
ITALIC_ID :: dagda.Object_Id(51)
UNDERLINE_ID :: dagda.Object_Id(52)
EXTRA_ID :: dagda.Object_Id(53)

SIZE :: dagda.Size{width = 640, height = 360}

Format_App :: struct {
	text:         string,
	buf:          [256]u8,
	counts:       [4]int,
	status:       [96]u8,
	elements:     [2]dagda.Canvas_Element,
	editable:     [1]dagda.Object_Id,
	format_items: [4]sdlhost.Menu_Item,
	menus:        [1]sdlhost.Menu,
	shortcuts:    [4]sdlhost.Menu_Shortcut,
}

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	app := (^Format_App)(user_data)
	status := fmt.bprintf(
		app.status[:],
		"bold=%d italic=%d underline=%d extra=%d",
		app.counts[0],
		app.counts[1],
		app.counts[2],
		app.counts[3],
	)
	app.elements = {
		{info = {id = TITLE_ID, role = "doc.title"}, kind = .Label, text = app.text, bounds = {40, 80, 560, 56}},
		{info = {id = STATUS_ID, role = "doc.status"}, kind = .Label, text = status, bounds = {40, 200, 560, 48}},
	}
	return {size = SIZE, elements = app.elements[:]}
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	app := (^Format_App)(user_data)
	if action != .Activate {
		return false
	}
	name: string
	slot: int
	switch id {
	case BOLD_ID:
		name, slot = "bold", 0
	case ITALIC_ID:
		name, slot = "italic", 1
	case UNDERLINE_ID:
		name, slot = "underline", 2
	case EXTRA_ID:
		name, slot = "extra", 3
	case:
		return false
	}
	app.counts[slot] += 1
	origin: string
	switch sdlhost.current_action_origin() {
	case .Local:
		origin = "local"
	case .Driver:
		origin = "driver"
	case .None:
		origin = "none"
	}
	fmt.printf("ACTION %s origin=%s\n", name, origin)
	return true
}

commit :: proc(user_data: rawptr, field: dagda.Object_Id, new_text: string) -> bool {
	app := (^Format_App)(user_data)
	if field != TITLE_ID || len(new_text) > len(app.buf) {
		return false
	}
	n := copy(app.buf[:], new_text)
	app.text = string(app.buf[:n])
	fmt.printf("COMMIT %s\n", app.text)
	return true
}

ready :: proc(_: rawptr, _: sdlhost.Rebuild_Handle) {
	fmt.println("READY")
}

env_enabled :: proc(name: string) -> bool {
	val, ok := os.lookup_env(name, context.temp_allocator)
	return ok && val == "1"
}

main :: proc() {
	state: Format_App
	n := copy(state.buf[:], "abcd")
	state.text = string(state.buf[:n])
	state.editable = {TITLE_ID}
	state.format_items = {
		{info = {id = BOLD_ID, role = "cmd.bold"}, text = "Bold", enabled = true},
		{info = {id = ITALIC_ID, role = "cmd.italic"}, text = "Italic", enabled = !env_enabled("FORMAT_DISABLE_ITALIC")},
		{info = {id = UNDERLINE_ID, role = "cmd.underline"}, text = "Underline", enabled = true},
		{info = {id = EXTRA_ID, role = "cmd.extra"}, text = "Extra", enabled = true},
	}
	state.menus = {{text = "Format", items = state.format_items[:]}}
	underline_sc: sdlhost.Standard_Shortcut = .None if env_enabled("FORMAT_UNBIND_UNDERLINE") else .Underline
	extra_sc: sdlhost.Standard_Shortcut = .Bold if env_enabled("FORMAT_COLLIDE_BOLD") else .None
	state.shortcuts = {
		{item_id = BOLD_ID, shortcut = .Bold},
		{item_id = ITALIC_ID, shortcut = .Italic},
		{item_id = UNDERLINE_ID, shortcut = underline_sc},
		{item_id = EXTRA_ID, shortcut = extra_sc},
	}
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: format-shortcuts [--size WxH] [--control-stdin] [--socket PATH]")
		os.exit(2)
	}
	app := sdlhost.App {
		title                 = "Format shortcuts",
		width                 = i32(SIZE.width),
		height                = i32(SIZE.height),
		user_data             = &state,
		canvas                = canvas,
		handle                = handle,
		on_ready              = ready,
		text_edit             = {enabled = true, on_commit = commit},
		editable_text_targets = state.editable[:],
		menus                 = state.menus[:],
		menu_shortcuts        = state.shortcuts[:],
	}
	os.exit(sdlhost.run(app, opts))
}
