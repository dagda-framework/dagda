// file-shortcuts is the fixture for the New, Open, Save and Save As standard
// menu shortcuts.
//
// One window holds a single-line editable title and a status line, under a
// File menu with New, Open..., Save and Save As..., each bound to its
// platform shortcut through App.menu_shortcuts:
//
//	New      Cmd+N        / Ctrl+N
//	Open...  Cmd+O        / Ctrl+O
//	Save     Cmd+S        / Ctrl+S
//	Save As  Cmd+Shift+S  / Ctrl+Shift+S
//
// The app owns the commands. In this fixture each one only counts and
// prints, so the document always stays open and the title keeps its text.
// It prints one line for every activation and every committed edit, so a
// script can check which item ran, how often, from where, and what the
// focused field holds afterwards:
//
//	READY
//	ACTION save_as id=43 origin=local
//	COMMIT text=abXcd
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

TITLE_ID :: dagda.Object_Id(1)
STATUS_ID :: dagda.Object_Id(2)
NEW_ID :: dagda.Object_Id(40)
OPEN_ID :: dagda.Object_Id(41)
SAVE_ID :: dagda.Object_Id(42)
SAVE_AS_ID :: dagda.Object_Id(43)

SIZE :: dagda.Size{width = 640, height = 360}

Doc_App :: struct {
	text:        string,
	buf:         [256]u8,
	counts:      [4]int,
	status:      [160]u8,
	last_dialog: string,
	dialog_buf:  [128]u8,
	elements:    [2]dagda.Canvas_Element,
	editable:    [1]dagda.Object_Id,
	file_items:  [4]sdlhost.Menu_Item,
	menus:       [1]sdlhost.Menu,
	shortcuts:   [4]sdlhost.Menu_Shortcut,
}

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	app := (^Doc_App)(user_data)
	status := len(app.last_dialog) > 0 \
		? fmt.bprintf(app.status[:], "new=%d open=%d save=%d save_as=%d | %s", app.counts[0], app.counts[1], app.counts[2], app.counts[3], app.last_dialog) \
		: fmt.bprintf(app.status[:], "new=%d open=%d save=%d save_as=%d", app.counts[0], app.counts[1], app.counts[2], app.counts[3])
	app.elements = {
		{info = {id = TITLE_ID, role = "doc.title"}, kind = .Label, text = app.text, bounds = {40, 80, 560, 56}},
		{info = {id = STATUS_ID, role = "doc.status"}, kind = .Label, text = status, bounds = {40, 200, 560, 48}},
	}
	return {size = SIZE, elements = app.elements[:]}
}

on_file_dialog :: proc(user_data: rawptr, res: sdlhost.File_Dialog_Result) -> bool {
	app := (^Doc_App)(user_data)
	kind_str := res.kind == .Open ? "open" : "save"
	status_str: string
	switch res.status {
	case .Ok:        status_str = "ok"
	case .Cancelled: status_str = "cancelled"
	case .Error:     status_str = "error"
	}
	joined := strings.join(res.paths, ",", context.temp_allocator)
	if res.status == .Error {
		fmt.printf("DIALOG %s status=error error=%s\n", kind_str, res.error_message)
		app.last_dialog = fmt.bprintf(app.dialog_buf[:], "%s:error", kind_str)
	} else {
		fmt.printf("DIALOG %s status=%s paths=%s\n", kind_str, status_str, joined)
		app.last_dialog = fmt.bprintf(app.dialog_buf[:], "%s:%s", kind_str, status_str)
	}
	_ = os.flush(os.stdout)
	return true
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	app := (^Doc_App)(user_data)
	if action != .Activate {
		return false
	}
	name: string
	slot: int
	switch id {
	case NEW_ID:
		name, slot = "new", 0
	case OPEN_ID:
		name, slot = "open", 1
	case SAVE_ID:
		name, slot = "save", 2
	case SAVE_AS_ID:
		name, slot = "save_as", 3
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
	fmt.printf("ACTION %s id=%d origin=%s\n", name, u64(id), origin)
	_ = os.flush(os.stdout)
	filters := [2]sdlhost.File_Dialog_Filter{
		{name = "Documents", pattern = "txt;md;vdeck"},
		{name = "All files", pattern = "*"},
	}
	if id == OPEN_ID {
		_ = sdlhost.show_open_dialog({
			title        = "Open Document",
			filters      = filters[:],
			default_name = "untitled.txt",
			allow_many   = true,
		}, on_file_dialog, app)
	} else if id == SAVE_AS_ID {
		_ = sdlhost.show_save_dialog({
			title        = "Save Document As",
			filters      = filters[:],
			default_name = "untitled.txt",
		}, on_file_dialog, app)
	}
	return true
}

commit :: proc(user_data: rawptr, field: dagda.Object_Id, new_text: string) -> bool {
	app := (^Doc_App)(user_data)
	if field != TITLE_ID || len(new_text) > len(app.buf) {
		return false
	}
	n := copy(app.buf[:], new_text)
	app.text = string(app.buf[:n])
	fmt.printf("COMMIT text=%s\n", app.text)
	return true
}

ready :: proc(_: rawptr, _: sdlhost.Rebuild_Handle) {
	fmt.println("READY")
	_ = os.flush(os.stdout)
}

main :: proc() {
	state: Doc_App
	n := copy(state.buf[:], "abcd")
	state.text = string(state.buf[:n])
	state.editable = {TITLE_ID}
	state.file_items = {
		{info = {id = NEW_ID, role = "cmd.new"}, text = "New", enabled = true},
		{info = {id = OPEN_ID, role = "cmd.open"}, text = "Open...", enabled = true},
		{info = {id = SAVE_ID, role = "cmd.save"}, text = "Save", enabled = true},
		{info = {id = SAVE_AS_ID, role = "cmd.save_as"}, text = "Save As...", enabled = true},
	}
	state.menus = {{text = "File", items = state.file_items[:]}}
	state.shortcuts = {
		{item_id = NEW_ID, shortcut = .New},
		{item_id = OPEN_ID, shortcut = .Open},
		{item_id = SAVE_ID, shortcut = .Save},
		{item_id = SAVE_AS_ID, shortcut = .Save_As},
	}
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: file-shortcuts [--size WxH] [--control-stdin] [--socket PATH]")
		os.exit(2)
	}
	app := sdlhost.App {
		title                 = "File shortcuts",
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
