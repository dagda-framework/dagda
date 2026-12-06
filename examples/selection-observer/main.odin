// selection-observer shows App.on_text_selection driving a formatting toolbar.
//
// The headline (element ID 0) is editable. The toolbar's Bold button keeps
// text focus through App.keep_text_focus_on_press, and the toolbar status
// label repaints with the observed selection, so its text always matches the
// field's live selection without any edit being committed.
//
// Done is an ordinary button, so pressing it blurs the field. The acceptance
// test invokes Refresh (a rebuild with nothing changed) and Remove (takes the
// headline out of the frame and puts it back) through the driver.
//
// stdout lines:
//   READY
//   SELECTION <active> <id> <anchor> <caret> <composing> <preedit_start> <preedit_end>
//   BOLD <id> <anchor> <caret>       (selection seen by the toolbar command)
//   COMMIT <id> <text>
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

HEADLINE :: dagda.Object_Id(0)
NOTES :: dagda.Object_Id(1)
BOLD :: dagda.Object_Id(2)
STATUS :: dagda.Object_Id(3)
OUT :: dagda.Object_Id(4)
REFRESH :: dagda.Object_Id(5)
REMOVE :: dagda.Object_Id(6)

TOOLBAR_Y :: f32(400)

State :: struct {
	headline:  string,
	notes:     string,
	removed:   bool,
	selection: sdlhost.Text_Selection,
	status:    string,
	editable:  [2]dagda.Object_Id,
	elements:  [7]dagda.Canvas_Element,
}

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^State)(user_data)
	delete(s.status)
	sel := s.selection
	switch {
	case !sel.active:
		s.status = strings.clone("No selection")
	case sel.anchor == sel.caret:
		s.status = fmt.aprintf("Caret %d", sel.caret)
	case:
		s.status = fmt.aprintf("Selected %d-%d", sel.anchor, sel.caret)
	}
	n := 0
	add :: proc(s: ^State, n: ^int, el: dagda.Canvas_Element) {
		s.elements[n^] = el
		n^ += 1
	}
	if !s.removed {
		add(s, &n, {info = {id = HEADLINE, role = "headline"}, kind = .Label, text = s.headline, bounds = {x = 40, y = 40, width = 560, height = 80}})
	}
	add(s, &n, {info = {id = NOTES, role = "notes"}, kind = .Label, text = s.notes, bounds = {x = 40, y = 150, width = 560, height = 80}})
	add(s, &n, {info = {id = OUT, role = "out"}, kind = .Button, text = "Done", bounds = {x = 40, y = 260, width = 120, height = 40}})
	add(s, &n, {info = {id = REFRESH, role = "refresh"}, kind = .Button, text = "Refresh", bounds = {x = 200, y = 260, width = 120, height = 40}})
	add(s, &n, {info = {id = REMOVE, role = "remove"}, kind = .Button, text = "Remove", bounds = {x = 360, y = 260, width = 120, height = 40}})
	add(s, &n, {info = {id = BOLD, role = "toolbar.bold"}, kind = .Button, text = "Bold", bounds = {x = 40, y = 416, width = 120, height = 44}})
	add(s, &n, {info = {id = STATUS, role = "toolbar.status"}, kind = .Label, text = s.status, bounds = {x = 200, y = 416, width = 400, height = 44}})
	return {size = {width = 640, height = 480}, elements = s.elements[:n]}
}

on_selection :: proc(user_data: rawptr, sel: sdlhost.Text_Selection) -> bool {
	s := (^State)(user_data)
	s.selection = sel
	fmt.printf("SELECTION %v %d %d %d %v %d %d\n", sel.active, sel.id, sel.anchor, sel.caret, sel.composing, sel.preedit_start, sel.preedit_end)
	_ = os.flush(os.stdout)
	return true // repaint the toolbar status
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	s := (^State)(user_data)
	switch id {
	case BOLD:
		// A formatting command reads the live selection; this example only reports it.
		if f, ok := sdlhost.saved_text_focus(); ok {
			fmt.printf("BOLD %d %d %d\n", f.id, f.anchor, f.caret)
			_ = os.flush(os.stdout)
		}
		return true
	case REFRESH, OUT:
		return true
	case REMOVE:
		s.removed = !s.removed
		return true
	}
	return false
}

commit :: proc(user_data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	s := (^State)(user_data)
	target := id == HEADLINE ? &s.headline : &s.notes
	delete(target^)
	target^ = strings.clone(text)
	fmt.printf("COMMIT %d %s\n", id, text)
	_ = os.flush(os.stdout)
	return true
}

keep_focus :: proc(user_data: rawptr, hit: sdlhost.Hover_Event) -> bool {
	return hit.point.y >= TOOLBAR_Y // the toolbar keeps the field's caret and selection
}

on_ready :: proc(user_data: rawptr, h: sdlhost.Rebuild_Handle) {
	fmt.println("READY")
	_ = os.flush(os.stdout)
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: selection-observer [--size WxH] [--control-stdin] [--socket PATH]")
		os.exit(2)
	}
	s := State{
		headline = strings.clone("Sales grew 20%"),
		notes    = strings.clone("Notes"),
		editable = {HEADLINE, NOTES},
	}
	code := sdlhost.run({
		title                    = "Selection Observer",
		width                    = 640,
		height                   = 480,
		user_data                = &s,
		canvas                   = canvas,
		handle                   = handle,
		on_ready                 = on_ready,
		text_edit                = {enabled = true, on_commit = commit},
		editable_text_targets    = s.editable[:],
		keep_text_focus_on_press = keep_focus,
		on_text_selection        = on_selection,
	}, opts)
	delete(s.headline)
	delete(s.notes)
	delete(s.status)
	os.exit(code)
}
