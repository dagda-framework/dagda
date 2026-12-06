// focus-scopes is the fixture for focus scopes, tab order and the focused
// path (#179, docs/focus-scopes.md).
//
// A document window: a title field, a formatting toolbar (one Tab stop; Left
// and Right move inside it, Home and End go to its ends, Space or Enter
// toggles), and an Export button. Export opens a modal dialog with a name
// field and OK and Cancel: Tab stays inside it, presses outside it do
// nothing, and closing it (OK, Cancel, or Escape from a button; a focused
// field keeps Escape for itself) returns focus to Export.
//
// The status line shows the formatting, the last export, and the focused
// path innermost first, as App.on_focus_change sees it. Drivers read the same
// path with {"op":"focus"}:
//
//	dagda-client SOCKET raw '{"op":"focus"}'
//
// Prints READY once its first frame is built.
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

TITLE_ID :: dagda.Object_Id(1)
BOLD_ID :: dagda.Object_Id(2)
ITALIC_ID :: dagda.Object_Id(3)
UNDERLINE_ID :: dagda.Object_Id(4)
EXPORT_ID :: dagda.Object_Id(6)
STATUS_ID :: dagda.Object_Id(7)
FOCUS_ID :: dagda.Object_Id(8)
TOOLBAR_ID :: dagda.Object_Id(20)
DIALOG_ID :: dagda.Object_Id(50) // the modal scope, and the dialog's panel
NAME_ID :: dagda.Object_Id(51)
OK_ID :: dagda.Object_Id(52)
CANCEL_ID :: dagda.Object_Id(53)
DIALOG_TITLE_ID :: dagda.Object_Id(54)

TEXT_MAX :: 128

Focus_App :: struct {
	title:        string,
	title_buf:    [TEXT_MAX]u8,
	name:         string,
	name_buf:     [TEXT_MAX]u8,
	exported:     string,
	exported_buf: [TEXT_MAX]u8,
	bold:         bool,
	italic:       bool,
	underline:    bool,
	dialog:       bool,
	focus_text:   string,
	focus_buf:    [256]u8,
	status:       string,
	status_buf:   [512]u8,
	focus_line:   string,
	focus_line_buf: [300]u8,
	graphics:     [1]sdlhost.Graphic,
	elements:     [13]dagda.Canvas_Element,
	editable:     [2]dagda.Object_Id,
	toolbar:      [3]dagda.Object_Id,
	dialog_ids:   [4]dagda.Object_Id,
	scopes:       [2]dagda.Focus_Scope,
	toggles:      [3]dagda.Toggle_Button,
}

set_text :: proc(buf: []u8, text: string) -> string {
	return string(buf[:copy(buf, text)])
}

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	app := (^Focus_App)(user_data)
	app.status = fmt.bprintf(app.status_buf[:], "bold=%v italic=%v underline=%v dialog=%v exported=%s",
		int(app.bold), int(app.italic), int(app.underline), int(app.dialog), len(app.exported) > 0 ? app.exported : "-")
	app.focus_line = fmt.bprintf(app.focus_line_buf[:], "focus=%s", app.focus_text)
	state :: proc(on: bool) -> dagda.Toggle_State { return on ? .On : .Off }
	app.toggles = {{BOLD_ID, state(app.bold)}, {ITALIC_ID, state(app.italic)}, {UNDERLINE_ID, state(app.underline)}}
	n := 0
	add :: proc(app: ^Focus_App, n: ^int, id: dagda.Object_Id, role: string, kind: dagda.Element_Kind, text: string, r: dagda.Rect) {
		app.elements[n^] = {info = {id = id, role = role}, kind = kind, text = text, bounds = r}
		n^ += 1
	}
	add(app, &n, TITLE_ID, "doc.title", .Label, app.title, {20, 20, 400, 36})
	add(app, &n, BOLD_ID, "tool.bold", .Button, "Bold", {20, 70, 90, 34})
	add(app, &n, ITALIC_ID, "tool.italic", .Button, "Italic", {116, 70, 90, 34})
	add(app, &n, UNDERLINE_ID, "tool.underline", .Button, "Underline", {212, 70, 110, 34})
	add(app, &n, EXPORT_ID, "doc.export", .Button, "Export…", {340, 70, 100, 34})
	add(app, &n, STATUS_ID, "doc.status", .Label, app.status, {20, 330, 600, 30})
	add(app, &n, FOCUS_ID, "doc.focus", .Label, app.focus_line, {20, 370, 600, 30})
	if app.dialog {
		add(app, &n, DIALOG_ID, "dialog.panel", .Rectangle, "", {120, 130, 400, 180})
		add(app, &n, DIALOG_TITLE_ID, "dialog.heading", .Label, "Export as", {140, 140, 360, 30})
		add(app, &n, NAME_ID, "dialog.name", .Label, app.name, {140, 180, 360, 36})
		add(app, &n, OK_ID, "dialog.ok", .Button, "OK", {300, 250, 96, 34})
		add(app, &n, CANCEL_ID, "dialog.cancel", .Button, "Cancel", {404, 250, 96, 34})
	}
	return {size = {640, 410}, elements = app.elements[:n]}
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	app := (^Focus_App)(user_data)
	switch id {
	case BOLD_ID:      app.bold = !app.bold
	case ITALIC_ID:    app.italic = !app.italic
	case UNDERLINE_ID: app.underline = !app.underline
	case EXPORT_ID:
		app.name = set_text(app.name_buf[:], app.title)
		app.dialog = true
	case OK_ID:
		app.exported = set_text(app.exported_buf[:], app.name)
		app.dialog = false
	case CANCEL_ID:
		app.dialog = false
	case:
		return false
	}
	return true
}

commit :: proc(user_data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	app := (^Focus_App)(user_data)
	if len(text) > TEXT_MAX {
		return false
	}
	switch id {
	case TITLE_ID: app.title = set_text(app.title_buf[:], text)
	case NAME_ID:  app.name = set_text(app.name_buf[:], text)
	case:          return false
	}
	return true
}

on_key :: proc(user_data: rawptr, key: sdlhost.Key, mods: sdlhost.Key_Mods, repeat: bool) -> bool {
	app := (^Focus_App)(user_data)
	if key == .Escape && app.dialog {
		app.dialog = false
		return true
	}
	return false
}

// on_focus_change keeps the status line's focused path current. It reads the
// whole path (innermost first) rather than replaying each change.
on_focus_change :: proc(user_data: rawptr, change: sdlhost.Focus_Change) -> bool {
	app := (^Focus_App)(user_data)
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
	return true
}

main :: proc() {
	app := new(Focus_App)
	app.title = set_text(app.title_buf[:], "Quarterly review")
	app.focus_text = "-"
	app.graphics = {{id = DIALOG_ID, fill = {38, 44, 58, 255}, stroke = {118, 176, 255, 255}, stroke_width = 1, corner_radius = 6}}
	app.editable = {TITLE_ID, NAME_ID}
	app.toolbar = {BOLD_ID, ITALIC_ID, UNDERLINE_ID}
	app.dialog_ids = {DIALOG_TITLE_ID, NAME_ID, OK_ID, CANCEL_ID}
	app.scopes = {
		{id = TOOLBAR_ID, role = "doc.toolbar", kind = .Toolbar, members = app.toolbar[:]},
		{id = DIALOG_ID, role = "dialog.export", kind = .Modal, members = app.dialog_ids[:], initial = NAME_ID, has_initial = true},
	}

	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: focus-scopes [--size WxH] [--control-stdin] [--socket PATH] [--snap PNG]")
		os.exit(2)
	}
	fmt.println("READY")
	os.exit(sdlhost.run({
		title                 = "Dagda — Focus scopes",
		width                 = 640,
		height                = 410,
		user_data             = app,
		canvas                = canvas,
		handle                = handle,
		on_key                = on_key,
		text_edit             = {enabled = true, on_commit = commit},
		editable_text_targets = app.editable[:],
		focus_scopes          = app.scopes[:],
		on_focus_change       = on_focus_change,
		toggle_buttons        = app.toggles[:],
		graphics              = app.graphics[:],
	}, opts))
}
