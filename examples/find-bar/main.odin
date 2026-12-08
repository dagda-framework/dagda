// find-bar is the fixture for setting a field's selection from app code and
// restoring it after a non-modal panel (#290, docs/text-selection.md).
//
// A long multiline document field and a find bar:
//
//   - Primary+F saves the document's text focus (sdlhost.save_text_focus:
//     field, selection, scroll and text revision), shows the bar and moves
//     text focus to its search field.
//   - F3 selects the next match in the document with
//     sdlhost.request_text_selection (forward: anchor at the match start);
//     Shift+F3 the previous one, selected backward (anchor at its end).
//   - Primary+F again, or the Done button, closes the bar and puts the
//     document's selection and scroll position back with
//     sdlhost.restore_text_snapshot.
//   - Replace (Primary+H) replaces the current match with "aim": the text's revision
//     changes, so a later restore clamps to the new text.
//
// Escape, Enter and Shift+Enter in the search field belong to #289; this
// example uses F3 / Shift+F3 and Primary+F until then.
//
// Prints READY, then
//
//	SELECTION id=<id> anchor=<a> caret=<c>   (App.on_text_selection)
//	FIND open=<0|1> match=<index or -> of <count>
//
// Drivers read and set selections with {"op":"text-selection"} and
// {"op":"text-select","id":N,"anchor":A,"caret":C}.
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

DOC_ID :: dagda.Object_Id(10)
FIND_ID :: dagda.Object_Id(20)
DONE_ID :: dagda.Object_Id(21)
STATUS_ID :: dagda.Object_Id(30)

DOC_MAX :: 8192
FIND_MAX :: 128

KEYMAP :: `{"bindings": [
	{"keys": "primary-f", "action": "find.toggle"},
	{"keys": "f3", "action": "find.next"},
	{"keys": "shift-f3", "action": "find.previous"},
	{"keys": "primary-h", "action": "find.replace"}
]}`

Find_App :: struct {
	doc:        string,
	doc_buf:    [DOC_MAX]u8,
	version:    u64,
	query:      string,
	query_buf:  [FIND_MAX]u8,
	open:       bool,
	saved:      sdlhost.Text_Focus_Snapshot,
	has_saved:  bool,
	match:      int, // index of the selected match, or -1
	status:     string,
	status_buf: [200]u8,
	elements:   [4]dagda.Canvas_Element,
	editable:   [2]dagda.Object_Id,
	multi:      [1]dagda.Object_Id,
	actions:    [4]dagda.Named_Action,
}

// matches fills starts with the byte offsets of query in doc, ASCII case
// folded, and returns how many there are.
matches :: proc(app: ^Find_App, starts: []int) -> int {
	n := 0
	q := app.query
	if len(q) == 0 {
		return 0
	}
	for i := 0; i + len(q) <= len(app.doc) && n < len(starts); i += 1 {
		if strings.equal_fold(app.doc[i:i + len(q)], q) {
			starts[n] = i
			n += 1
			i += len(q) - 1
		}
	}
	return n
}

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	app := (^Find_App)(user_data)
	starts: [256]int
	count := matches(app, starts[:])
	if app.match >= 0 {
		app.status = fmt.bprintf(app.status_buf[:], "open=%d match=%d of %d version=%d", int(app.open), app.match + 1, count, app.version)
	} else {
		app.status = fmt.bprintf(app.status_buf[:], "open=%d match=- of %d version=%d", int(app.open), count, app.version)
	}
	n := 0
	app.elements[n] = {info = {id = DOC_ID, role = "doc.body"}, kind = .Label, text = app.doc, bounds = {20, 20, 460, 200}}
	n += 1
	if app.open {
		app.elements[n] = {info = {id = FIND_ID, role = "find.query"}, kind = .Label, text = app.query, bounds = {20, 240, 300, 34}}
		app.elements[n + 1] = {info = {id = DONE_ID, role = "find.done"}, kind = .Button, text = "Done", bounds = {330, 240, 90, 34}}
		n += 2
	}
	app.elements[n] = {info = {id = STATUS_ID, role = "find.status"}, kind = .Label, text = app.status, bounds = {20, 290, 460, 30}}
	n += 1
	return {size = {500, 330}, elements = app.elements[:n]}
}

open_bar :: proc(app: ^Find_App) -> bool {
	app.saved, app.has_saved = sdlhost.save_text_focus()
	app.open = true
	app.match = -1
	// The search field enters the canvas on this rebuild; the request is
	// checked against that frame when it applies.
	ok := sdlhost.request_text_focus(FIND_ID)
	fmt.printfln("FIND open=1 saved=%v focus=%v", app.has_saved, ok)
	return true
}

close_bar :: proc(app: ^Find_App) -> bool {
	app.open = false
	app.match = -1
	if app.has_saved {
		ok := sdlhost.restore_text_snapshot(app.saved)
		fmt.printfln("FIND open=0 restored=%v", ok)
	} else {
		fmt.println("FIND open=0 restored=false")
	}
	app.has_saved = false
	return true
}

select_match :: proc(app: ^Find_App, step: int) -> bool {
	starts: [256]int
	count := matches(app, starts[:])
	if count == 0 {
		fmt.println("FIND match=- of 0")
		return true
	}
	app.match = app.match < 0 ? (step > 0 ? 0 : count - 1) : (app.match + step + count) % count
	s := starts[app.match]
	e := s + len(app.query)
	// Forward from the start for Next, backward from the end for Previous.
	ok := step > 0 ? sdlhost.request_text_selection(DOC_ID, s, e) : sdlhost.request_text_selection(DOC_ID, e, s)
	fmt.printfln("FIND match=%d of %d ok=%v", app.match + 1, count, ok)
	return true
}

replace_match :: proc(app: ^Find_App) -> bool {
	starts: [256]int
	count := matches(app, starts[:])
	if app.match < 0 || app.match >= count {
		return false
	}
	s := starts[app.match]
	repl := "aim"
	if len(app.doc) - len(app.query) + len(repl) > DOC_MAX {
		return false
	}
	b: [DOC_MAX]u8
	n := copy(b[:], app.doc[:s])
	n += copy(b[n:], repl)
	n += copy(b[n:], app.doc[s + len(app.query):])
	app.doc = string(app.doc_buf[:copy(app.doc_buf[:], string(b[:n]))])
	app.version += 1
	fmt.printfln("FIND replaced=%d version=%d", app.match + 1, app.version)
	return true
}

on_action :: proc(user_data: rawptr, inv: sdlhost.Action_Invocation) -> bool {
	app := (^Find_App)(user_data)
	switch inv.name {
	case "find.toggle":   return app.open ? close_bar(app) : open_bar(app)
	case "find.next":     return app.open && select_match(app, 1)
	case "find.previous": return app.open && select_match(app, -1)
	case "find.replace":  return app.open && replace_match(app)
	}
	return false
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	app := (^Find_App)(user_data)
	if id == DONE_ID && app.open {
		return close_bar(app)
	}
	return false
}

commit :: proc(user_data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	app := (^Find_App)(user_data)
	switch id {
	case DOC_ID:
		if len(text) > DOC_MAX {
			return false
		}
		app.doc = string(app.doc_buf[:copy(app.doc_buf[:], text)])
		app.version += 1
	case FIND_ID:
		if len(text) > FIND_MAX {
			return false
		}
		app.query = string(app.query_buf[:copy(app.query_buf[:], text)])
		app.match = -1
	case:
		return false
	}
	return true
}

text_version_of :: proc(user_data: rawptr, id: dagda.Object_Id) -> (u64, bool) {
	return (^Find_App)(user_data).version, id == DOC_ID
}

on_text_selection :: proc(user_data: rawptr, sel: sdlhost.Text_Selection) -> bool {
	if sel.active {
		fmt.printfln("SELECTION id=%d anchor=%d caret=%d", u64(sel.id), sel.anchor, sel.caret)
	} else {
		fmt.println("SELECTION none")
	}
	return false
}

main :: proc() {
	app := new(Find_App)
	b := strings.builder_from_bytes(app.doc_buf[:])
	strings.write_string(&b, "Café 👨‍👩‍👧 quarterly plan")
	for i in 2 ..= 40 {
		fmt.sbprintf(&b, "\nLine %d of the plan review", i)
	}
	app.doc = strings.to_string(b)
	app.query = string(app.query_buf[:copy(app.query_buf[:], "plan")])
	app.version = 1
	app.match = -1
	app.editable = {DOC_ID, FIND_ID}
	app.multi = {DOC_ID}
	app.actions = {
		{name = "find.toggle", label = "Find"},
		{name = "find.next", label = "Find Next"},
		{name = "find.previous", label = "Find Previous"},
		{name = "find.replace", label = "Replace"},
	}
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: find-bar [--size WxH] [--control-stdin] [--socket PATH] [--snap PNG]")
		os.exit(2)
	}
	fmt.println("READY")
	os.exit(sdlhost.run({
		title                  = "Dagda — Find bar",
		width                  = 500,
		height                 = 330,
		user_data              = app,
		canvas                 = canvas,
		handle                 = handle,
		text_edit              = {enabled = true, on_commit = commit},
		editable_text_targets  = app.editable[:],
		multiline_text_targets = app.multi[:],
		text_version_of        = text_version_of,
		on_text_selection      = on_text_selection,
		actions                = app.actions[:],
		on_action              = on_action,
		keymap                 = KEYMAP,
	}, opts))
}
