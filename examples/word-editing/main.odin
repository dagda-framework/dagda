// word-editing is the fixture for word movement and word deletion (#218).
//
// A single-line field and a multiline field with mixed Latin, Arabic,
// accented and CJK text. In either field (Option instead of Ctrl on macOS):
//
//	Ctrl+Left / Ctrl+Right            previous word start / next word end
//	Ctrl+Shift+Left / Right           extend the selection by words
//	Ctrl+Backspace / Ctrl+Delete      delete a word (one undo)
//	Ctrl+Home / Ctrl+End              start / end of the text
//	                                  (Command+Home/End or Up/Down on macOS)
//	Double-click / triple-click       select the word / the line (drag extends)
//	Ctrl+Z                            undo the last edit (Command+Z on macOS)
//
// Each field keeps its own undo history. The app prints one line per change:
//
//	READY single=<x>,<y> multi=<x>,<y>   click points right of each text
//	COMMIT field=<id> text_hex=<UTF-8>
//	UNDO field=<id> text_hex=<UTF-8>
//
// Run with DAGDA_EDIT_TRACE=- for the caret and selection after every frame
// (docs/multiline-text.md), as tests/e2e_word_editing.py does.
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

SINGLE_ID :: dagda.Object_Id(1)
MULTI_ID :: dagda.Object_Id(2)
HINT_ID :: dagda.Object_Id(3)

SINGLE_TEXT :: "Quarterly review — café notes"
MULTI_TEXT :: "Hello مرحبا بالعالم world\nnaïve 日本 test, done."

SIZE :: dagda.Size{width = 640, height = 300}
SINGLE_BOUNDS :: dagda.Rect{20, 60, 600, 44}
MULTI_BOUNDS :: dagda.Rect{20, 130, 600, 110}

HISTORY :: 16
TEXT_MAX :: 512

Field :: struct {
	buf:     [TEXT_MAX]u8,
	text:    string,
	history: [HISTORY][TEXT_MAX]u8,
	lens:    [HISTORY]int,
	depth:   int,
}

Word_App :: struct {
	single:    Field,
	multi:     Field,
	elements:  [3]dagda.Canvas_Element,
	editable:  [2]dagda.Object_Id,
	multiline: [1]dagda.Object_Id,
}

field_set :: proc(f: ^Field, text: string) -> bool {
	if len(text) > TEXT_MAX {
		return false
	}
	n := copy(f.buf[:], text)
	f.text = string(f.buf[:n])
	return true
}

field_of :: proc(app: ^Word_App, id: dagda.Object_Id) -> ^Field {
	switch id {
	case SINGLE_ID: return &app.single
	case MULTI_ID:  return &app.multi
	}
	return nil
}

hex :: proc(s: string) -> string {
	if len(s) == 0 {
		return "-"
	}
	return fmt.tprintf("%x", transmute([]u8)s)
}

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	app := (^Word_App)(user_data)
	app.elements = {
		{info = {id = HINT_ID, role = "word.hint"}, kind = .Label, text = "Words: Ctrl+Left/Right, Ctrl+Backspace/Delete (Option on macOS)", bounds = {20, 16, 600, 32}},
		{info = {id = SINGLE_ID, role = "word.single"}, kind = .Label, text = app.single.text, bounds = SINGLE_BOUNDS},
		{info = {id = MULTI_ID, role = "word.multi"}, kind = .Label, text = app.multi.text, bounds = MULTI_BOUNDS},
	}
	return {size = SIZE, elements = app.elements[:]}
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	return false
}

// commit accepts every edit and pushes the previous text, so one edit (a
// whole word deleted with one key) is one undo step.
commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	app := (^Word_App)(user_data)
	f := field_of(app, id)
	if f == nil || len(new_text) > TEXT_MAX {
		return false
	}
	if f.depth == HISTORY {
		for i in 1 ..< HISTORY {
			f.history[i - 1] = f.history[i]
			f.lens[i - 1] = f.lens[i]
		}
		f.depth -= 1
	}
	f.lens[f.depth] = copy(f.history[f.depth][:], f.text)
	f.depth += 1
	_ = field_set(f, new_text)
	fmt.printf("COMMIT field=%d text_hex=%s\n", u64(id), hex(f.text))
	return true
}

field_undo :: proc(user_data: rawptr, id: dagda.Object_Id) -> bool {
	app := (^Word_App)(user_data)
	f := field_of(app, id)
	if f == nil || f.depth == 0 {
		return false
	}
	f.depth -= 1
	tmp: [TEXT_MAX]u8
	n := copy(tmp[:], f.history[f.depth][:f.lens[f.depth]])
	_ = field_set(f, string(tmp[:n]))
	fmt.printf("UNDO field=%d text_hex=%s\n", u64(id), hex(f.text))
	return true
}

main :: proc() {
	// Large (per-field histories): on the heap; freed at process exit.
	app := new(Word_App)
	_ = field_set(&app.single, SINGLE_TEXT)
	_ = field_set(&app.multi, MULTI_TEXT)
	app.editable = {SINGLE_ID, MULTI_ID}
	app.multiline = {MULTI_ID}

	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: word-editing [--size WxH] [--control-stdin] [--socket PATH] [--snap PNG]")
		os.exit(2)
	}
	fmt.printf("READY single=%d,%d multi=%d,%d\n",
		int(SINGLE_BOUNDS.x + SINGLE_BOUNDS.width - 10), int(SINGLE_BOUNDS.y + SINGLE_BOUNDS.height / 2),
		int(MULTI_BOUNDS.x + MULTI_BOUNDS.width - 10), int(MULTI_BOUNDS.y + 12))
	os.exit(sdlhost.run({
		title                  = "Dagda — Word editing",
		width                  = i32(SIZE.width),
		height                 = i32(SIZE.height),
		user_data              = app,
		canvas                 = canvas,
		handle                 = handle,
		text_edit              = {enabled = true, on_commit = commit, on_undo = field_undo},
		editable_text_targets  = app.editable[:],
		multiline_text_targets = app.multiline[:],
	}, opts))
}
