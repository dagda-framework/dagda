// shaped-text: the acceptance fixture for shaped and bidirectional text
// (issue #183). One editable single-line field starts with Latin, Arabic
// (contextual joining, right-to-left) and a combining mark (e + U+0301);
// typing Japanese through an input method composes CJK into it.
//
// Every visual and editing path — painting, caret, selection, hit testing,
// preedit and the IME anchor — uses the same shaped cluster geometry.
//
// A second, narrow field opts into soft wrapping (App.wrap_text_targets): one
// paragraph of Latin, Arabic (with the lam-alef ligature) and a combining
// mark that breaks into several visual lines, while the first field keeps
// the default single line that scrolls horizontally.
//
// Output lines (stdout): READY field=<id> click=<x>,<y> (a window point in
// the field to the right of the text, which puts the caret at the end)
// wrap_field=<id> wrap_rect=<x>,<y>,<w>,<h> wrap_hex=<UTF-8 hex>,
// COMMIT [field=<id>] text_hex=<UTF-8 hex> (each accepted edit), COMPOSITION
// <start|end>.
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
WRAP_ID :: dagda.Object_Id(3)
// One paragraph, left-to-right from "Hi"; السلام contains the mandatory
// lam-alef ligature, and é is e + U+0301.
WRAP_INITIAL :: "Hi there مرحبا office السلام e\u0301 café ok"
WRAP_FIELD :: dagda.Rect{x = 60, y = 320, width = 300, height = 200}

State :: struct {
	text:      string,
	undo:      [dynamic]string,
	wrap:      string,
	wrap_undo: [dynamic]string,
	ids:       [2]dagda.Object_Id,
	wrap_ids:  [1]dagda.Object_Id,
	elements:  [3]dagda.Canvas_Element,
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
		{info = {id = WRAP_ID, role = "shaped.wrapped"}, kind = .Label, text = s.wrap, bounds = WRAP_FIELD},
	}
	return {size = {width = 960, height = 560}, elements = s.elements[:]}
}

hex :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for c in transmute([]u8)s {
		fmt.sbprintf(&b, "%02x", c)
	}
	return strings.to_string(b)
}

field_of :: proc(s: ^State, id: dagda.Object_Id) -> (text: ^string, undo: ^[dynamic]string, ok: bool) {
	switch id {
	case FIELD_ID: return &s.text, &s.undo, true
	case WRAP_ID:  return &s.wrap, &s.wrap_undo, true
	}
	return nil, nil, false
}

print_commit :: proc(id: dagda.Object_Id, text: string) {
	if id == FIELD_ID {
		fmt.printfln("COMMIT text_hex=%s", hex(text))
	} else {
		fmt.printfln("COMMIT field=%d text_hex=%s", u64(id), hex(text))
	}
	_ = os.flush(os.stdout)
}

commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	s := (^State)(user_data)
	text, history, ok := field_of(s, id)
	if !ok || !dagda.valid_single_line(new_text) || new_text == text^ {
		return false
	}
	append(history, text^)
	text^ = strings.clone(new_text)
	print_commit(id, text^)
	return true
}

undo :: proc(user_data: rawptr, id: dagda.Object_Id) -> bool {
	s := (^State)(user_data)
	text, history, ok := field_of(s, id)
	if !ok || len(history) == 0 {
		return false
	}
	delete(text^)
	text^ = pop(history)
	print_commit(id, text^)
	return true
}

composition :: proc(user_data: rawptr, field_id: dagda.Object_Id, composing: bool) {
	fmt.printfln("COMPOSITION %s field=%d", composing ? "start" : "end", u64(field_id))
	_ = os.flush(os.stdout)
}

on_ready :: proc(user_data: rawptr, h: sdlhost.Rebuild_Handle) {
	r := WRAP_FIELD
	fmt.printfln("READY field=%d click=%d,%d initial_hex=%s wrap_field=%d wrap_rect=%d,%d,%d,%d wrap_hex=%s",
		u64(FIELD_ID), int(FIELD.x + FIELD.width - 20), int(FIELD.y + FIELD.height / 2), hex(INITIAL),
		u64(WRAP_ID), int(r.x), int(r.y), int(r.width), int(r.height), hex(WRAP_INITIAL))
	_ = os.flush(os.stdout)
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: shaped-text [--size WxH] [--socket PATH] [--control-stdin]")
		os.exit(2)
	}
	s := State{text = strings.clone(INITIAL), wrap = strings.clone(WRAP_INITIAL), ids = {FIELD_ID, WRAP_ID}, wrap_ids = {WRAP_ID}}
	defer {
		delete(s.text)
		delete(s.wrap)
		for t in s.undo {
			delete(t)
		}
		for t in s.wrap_undo {
			delete(t)
		}
		delete(s.undo)
		delete(s.wrap_undo)
	}
	code := sdlhost.run({
		title                 = "Dagda — Shaped Text",
		width                 = 960,
		height                = 560,
		user_data             = &s,
		canvas                = canvas,
		on_ready              = on_ready,
		on_composition        = composition,
		text_edit             = {enabled = true, on_commit = commit, on_undo = undo},
		editable_text_targets = s.ids[:],
		wrap_text_targets     = s.wrap_ids[:],
	}, opts)
	if code != 0 {
		os.exit(code)
	}
}
