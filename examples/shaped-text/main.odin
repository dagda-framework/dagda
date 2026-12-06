// shaped-text: the acceptance fixture for shaped and bidirectional text
// (issue #183). One editable single-line field starts with Latin, Arabic
// (contextual joining, right-to-left) and a combining mark (e + U+0301);
// typing Japanese through an input method composes CJK into it.
//
// Every visual and editing path — painting, caret, selection, hit testing,
// preedit and the IME anchor — uses the same shaped cluster geometry.
//
// Output lines (stdout): READY field=<id> click=<x>,<y> (a window point in
// the field to the right of the text, which puts the caret at the end),
// COMMIT text_hex=<UTF-8 hex> (each accepted edit), COMPOSITION <start|end>.
// Set DAGDA_EDIT_TRACE=<file|-> for per-frame caret / preedit / IME-area
// lines (see dagda/sdlhost/edit_trace.odin).
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

FIELD_ID :: dagda.Object_Id(1)
STATUS_ID :: dagda.Object_Id(2)
// "Hi مرحبا é " with é as e + U+0301 COMBINING ACUTE ACCENT.
INITIAL :: "Hi مرحبا é "
FIELD :: dagda.Rect{x = 60, y = 120, width = 840, height = 72}

State :: struct {
	text:     string,
	undo:     [dynamic]string,
	ids:      [1]dagda.Object_Id,
	elements: [2]dagda.Canvas_Element,
}

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^State)(user_data)
	s.elements = {
		{info = {id = FIELD_ID, role = "shaped.field"}, kind = .Label, text = s.text, bounds = FIELD},
		{
			info   = {id = STATUS_ID, role = "shaped.status"},
			kind   = .Label,
			text   = "Click the field, then type with a Japanese input method.",
			bounds = {x = 60, y = 240, width = 840, height = 48},
		},
	}
	return {size = {width = 960, height = 400}, elements = s.elements[:]}
}

hex :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for c in transmute([]u8)s {
		fmt.sbprintf(&b, "%02x", c)
	}
	return strings.to_string(b)
}

commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	s := (^State)(user_data)
	if id != FIELD_ID || !dagda.valid_single_line(new_text) || new_text == s.text {
		return false
	}
	append(&s.undo, s.text)
	s.text = strings.clone(new_text)
	fmt.printfln("COMMIT text_hex=%s", hex(s.text))
	_ = os.flush(os.stdout)
	return true
}

undo :: proc(user_data: rawptr, id: dagda.Object_Id) -> bool {
	s := (^State)(user_data)
	if id != FIELD_ID || len(s.undo) == 0 {
		return false
	}
	delete(s.text)
	s.text = pop(&s.undo)
	fmt.printfln("COMMIT text_hex=%s", hex(s.text))
	_ = os.flush(os.stdout)
	return true
}

composition :: proc(user_data: rawptr, field_id: dagda.Object_Id, composing: bool) {
	fmt.printfln("COMPOSITION %s field=%d", composing ? "start" : "end", u64(field_id))
	_ = os.flush(os.stdout)
}

on_ready :: proc(user_data: rawptr, h: sdlhost.Rebuild_Handle) {
	fmt.printfln("READY field=%d click=%d,%d initial_hex=%s", u64(FIELD_ID), int(FIELD.x + FIELD.width - 20), int(FIELD.y + FIELD.height / 2), hex(INITIAL))
	_ = os.flush(os.stdout)
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: shaped-text [--size WxH] [--socket PATH] [--control-stdin]")
		os.exit(2)
	}
	s := State{text = strings.clone(INITIAL), ids = {FIELD_ID}}
	defer {
		delete(s.text)
		for t in s.undo {
			delete(t)
		}
		delete(s.undo)
	}
	code := sdlhost.run({
		title                 = "Dagda — Shaped Text",
		width                 = 960,
		height                = 400,
		user_data             = &s,
		canvas                = canvas,
		on_ready              = on_ready,
		on_composition        = composition,
		text_edit             = {enabled = true, on_commit = commit, on_undo = undo},
		editable_text_targets = s.ids[:],
	}, opts)
	if code != 0 {
		os.exit(code)
	}
}
