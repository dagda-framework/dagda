// region-focus is the fixture for keyboard focus on request (#284,
// docs/focus-scopes.md): F6 and Shift+F6 move between the window's regions
// with sdlhost.request_focus, through the same focus model Tab uses.
//
// Regions, in F6 order:
//
//   - the canvas: one focusable slide (a button);
//   - the notes field: an editable field;
//   - the side list: a vertical Toolbar scope of row buttons (Up and Down
//     move inside it; row 3 is disabled, so it is skipped);
//   - the rail: a Group scope of two buttons, one of which opens a modal
//     Settings dialog.
//
// F6 from a region focuses the next region's remembered member (the list's
// last row, the rail's last button), else its first; Shift+F6 goes back.
// While Settings is open, a request outside it is refused and focus stays
// in the dialog; during an IME composition every request is refused.
//
// Prints READY, then for every request
//
//	REQUEST target=<id> ok=<true|false>
//
// and for every focus change, as App.on_focus_change reports it,
//
//	FOCUS path=<roles innermost first, joined by <, or ->
//
// Drivers can do the same with {"op":"focus-set","id":N}:
//
//	dagda-client SOCKET raw '{"op":"focus-set","id":30}'
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

CANVAS_ID :: dagda.Object_Id(1)
NOTES_ID :: dagda.Object_Id(2)
ROW1_ID :: dagda.Object_Id(11)
ROW2_ID :: dagda.Object_Id(12)
ROW3_ID :: dagda.Object_Id(13) // disabled
ROW4_ID :: dagda.Object_Id(14)
SHARE_ID :: dagda.Object_Id(21)
SETTINGS_ID :: dagda.Object_Id(22)
STATUS_ID :: dagda.Object_Id(5)
LIST_ID :: dagda.Object_Id(30)  // vertical Toolbar scope
RAIL_ID :: dagda.Object_Id(40)  // Group scope
DIALOG_ID :: dagda.Object_Id(50) // modal scope and its panel
CLOSE_ID :: dagda.Object_Id(52)
DIALOG_TITLE_ID :: dagda.Object_Id(53)

REGIONS :: [4]dagda.Object_Id{CANVAS_ID, NOTES_ID, LIST_ID, RAIL_ID}

KEYMAP :: `{"bindings": [
	{"keys": "f6", "action": "region.next"},
	{"keys": "shift-f6", "action": "region.prev"}
]}`

Region_App :: struct {
	notes:      string,
	notes_buf:  [256]u8,
	dialog:     bool,
	shared:     int,
	picked:     dagda.Object_Id,
	focus_text: string,
	focus_buf:  [256]u8,
	status:     string,
	status_buf: [400]u8,
	elements:   [14]dagda.Canvas_Element,
	editable:   [1]dagda.Object_Id,
	rows:       [4]dagda.Object_Id,
	rail:       [2]dagda.Object_Id,
	dialog_ids: [2]dagda.Object_Id,
	scopes:     [3]dagda.Focus_Scope,
	actions:    [2]dagda.Named_Action,
	graphics:   [1]sdlhost.Graphic,
}

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	app := (^Region_App)(user_data)
	app.status = fmt.bprintf(app.status_buf[:], "focus=%s picked=%d shared=%d dialog=%d",
		app.focus_text, u64(app.picked), app.shared, int(app.dialog))
	n := 0
	add :: proc(app: ^Region_App, n: ^int, el: dagda.Canvas_Element) {
		app.elements[n^] = el
		n^ += 1
	}
	add(app, &n, {info = {id = CANVAS_ID, role = "canvas.slide"}, kind = .Button, text = "Slide 1", bounds = {20, 20, 360, 200}})
	add(app, &n, {info = {id = NOTES_ID, role = "notes"}, kind = .Label, text = app.notes, bounds = {20, 240, 360, 36}})
	rows := [4]string{"Title", "Picture", "Chart (locked)", "Caption"}
	roles := [4]string{"list.row1", "list.row2", "list.row3", "list.row4"}
	for id, i in app.rows {
		add(app, &n, {info = {id = id, role = roles[i]}, kind = .Button, text = rows[i],
			bounds = {400, 20 + f32(i) * 40, 150, 32}, disabled = id == ROW3_ID})
	}
	add(app, &n, {info = {id = SHARE_ID, role = "rail.share"}, kind = .Button, text = "Share", bounds = {570, 20, 110, 32}})
	add(app, &n, {info = {id = SETTINGS_ID, role = "rail.settings"}, kind = .Button, text = "Settings…", bounds = {570, 60, 110, 32}})
	add(app, &n, {info = {id = STATUS_ID, role = "status"}, kind = .Label, text = app.status, bounds = {20, 300, 660, 30}})
	if app.dialog {
		add(app, &n, {info = {id = DIALOG_ID, role = "dialog.panel"}, kind = .Rectangle, bounds = {180, 90, 340, 150}})
		add(app, &n, {info = {id = DIALOG_TITLE_ID, role = "dialog.heading"}, kind = .Label, text = "Settings", bounds = {200, 100, 300, 30}})
		add(app, &n, {info = {id = CLOSE_ID, role = "dialog.close"}, kind = .Button, text = "Close", bounds = {400, 190, 100, 34}})
	}
	return {size = {700, 340}, elements = app.elements[:n]}
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	app := (^Region_App)(user_data)
	switch id {
	case CANVAS_ID, ROW1_ID, ROW2_ID, ROW4_ID: app.picked = id
	case SHARE_ID:    app.shared += 1
	case SETTINGS_ID: app.dialog = true
	case CLOSE_ID:    app.dialog = false
	case:             return false
	}
	return true
}

commit :: proc(user_data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	app := (^Region_App)(user_data)
	if id != NOTES_ID || len(text) > len(app.notes_buf) {
		return false
	}
	app.notes = string(app.notes_buf[:copy(app.notes_buf[:], text)])
	return true
}

// region_of is the index in REGIONS of the region holding keyboard focus,
// read from the focused path (innermost first), or -1.
region_of :: proc() -> int {
	path, focused := sdlhost.current_focus_path()
	if !focused {
		return -1
	}
	regions := REGIONS
	for e in path.entries[:path.count] {
		for r, i in regions {
			if e.id == r {
				return i
			}
		}
	}
	return -1
}

on_action :: proc(user_data: rawptr, inv: sdlhost.Action_Invocation) -> bool {
	regions := REGIONS
	step: int
	switch inv.name {
	case "region.next": step = 1
	case "region.prev": step = -1
	case:               return false
	}
	r := region_of()
	if r < 0 {
		r = step > 0 ? -1 : 0
	}
	target := regions[(r + step + len(regions)) % len(regions)]
	ok := sdlhost.request_focus(target)
	fmt.printfln("REQUEST target=%d ok=%v", u64(target), ok)
	return ok
}

on_focus_change :: proc(user_data: rawptr, change: sdlhost.Focus_Change) -> bool {
	app := (^Region_App)(user_data)
	path, focused := sdlhost.current_focus_path()
	b := strings.builder_from_bytes(app.focus_buf[:])
	if !focused {
		strings.write_string(&b, "-")
	}
	for e, i in path.entries[:path.count] {
		if i > 0 {
			strings.write_byte(&b, '<')
		}
		strings.write_string(&b, e.role)
	}
	text := strings.to_string(b)
	if text == app.focus_text {
		return false
	}
	app.focus_text = text
	fmt.printfln("FOCUS path=%s", text)
	return true
}

main :: proc() {
	app := new(Region_App)
	app.notes = string(app.notes_buf[:copy(app.notes_buf[:], "Speaker notes")])
	app.focus_text = "-"
	app.editable = {NOTES_ID}
	app.rows = {ROW1_ID, ROW2_ID, ROW3_ID, ROW4_ID}
	app.rail = {SHARE_ID, SETTINGS_ID}
	app.dialog_ids = {DIALOG_TITLE_ID, CLOSE_ID}
	app.scopes = {
		{id = LIST_ID, role = "list", kind = .Toolbar, axis = .Vertical, members = app.rows[:]},
		{id = RAIL_ID, role = "rail", kind = .Group, members = app.rail[:]},
		{id = DIALOG_ID, role = "dialog", kind = .Modal, members = app.dialog_ids[:], initial = CLOSE_ID, has_initial = true},
	}
	app.actions = {{name = "region.next", label = "Next Region"}, {name = "region.prev", label = "Previous Region"}}
	app.graphics = {
		{id = DIALOG_ID, fill = {38, 44, 58, 255}, stroke = {118, 176, 255, 255}, stroke_width = 1, corner_radius = 6},
	}

	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: region-focus [--size WxH] [--control-stdin] [--socket PATH] [--snap PNG]")
		os.exit(2)
	}
	fmt.println("READY")
	os.exit(sdlhost.run({
		title                 = "Dagda — Region focus (F6)",
		width                 = 700,
		height                = 340,
		user_data             = app,
		canvas                = canvas,
		handle                = handle,
		text_edit             = {enabled = true, on_commit = commit},
		editable_text_targets = app.editable[:],
		focus_scopes          = app.scopes[:],
		on_focus_change       = on_focus_change,
		actions               = app.actions[:],
		on_action             = on_action,
		keymap                = KEYMAP,
		graphics              = app.graphics[:],
	}, opts))
}
