// spell-check is the example for spell checking in editable fields (#158,
// docs/spelling.md).
//
// Two fields opt in through App.spell_check: a single-line title and a
// multiline body. Misspelled words get a wavy red underline. To fix one:
//
//	right-click it                       open its suggestions
//	Shift+F10 or the Menu key            the same, for the word at the caret
//	Up / Down, Enter (or click a row)    choose a suggestion, Ignore, or
//	                                     Add to Dictionary
//	Escape                               close without changing anything
//
// The checker is the platform's (Enchant, NSSpellChecker, or the Windows
// spell checker) when it has English, else the bundled list
// (spelldict.EN_US). DAGDA_SPELL_PROVIDER=bundled forces the bundled list, as
// the tests do. "Dagda" is in the app's own dictionary.
//
// The "Collaborator edit" button stands in for a remote change: it rewrites
// the body and bumps its revision, which the host reads through
// App.text_version_of. A spelling menu opened before the change cannot write
// into the new text.
//
// The app prints one line per event, for tests/e2e_spell_check.py:
//
//	READY title=<x>,<y> body=<x>,<y>        points inside each field's first word
//	PROPOSAL field=<id> source=<source> range=<start>,<end> inserted=<text>
//	COMMIT field=<id> rev=<n> text=<quoted>
//	REMOTE rev=<n> text=<quoted>
//	ADD_WORD field=<id> word=<word> origin=<origin>
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"
import "dagda:dagda/spelldict"

TITLE_ID :: dagda.Object_Id(1)
BODY_ID :: dagda.Object_Id(2)
REMOTE_ID :: dagda.Object_Id(3)
HINT_ID :: dagda.Object_Id(4)

TITLE_TEXT :: "Recieve the quarterly report"
BODY_TEXT :: "Teh draft is ready for Dagda.\nDefinately review the speling."
REMOTE_PREFIX :: "Update from Ana: "

SIZE :: dagda.Size{width = 640, height = 340}
TITLE_BOUNDS :: dagda.Rect{20, 60, 600, 44}
BODY_BOUNDS :: dagda.Rect{20, 124, 600, 120}
REMOTE_BOUNDS :: dagda.Rect{20, 270, 220, 44}

TEXT_MAX :: 1024

Field :: struct {
	buf:      [TEXT_MAX]u8,
	text:     string,
	revision: u64,
}

Spell_App :: struct {
	title:     Field,
	body:      Field,
	elements:  [4]dagda.Canvas_Element,
	editable:  [2]dagda.Object_Id,
	multiline: [1]dagda.Object_Id,
	spelled:   [2]dagda.Object_Id,
	words:     [1]string,
}

field_set :: proc(f: ^Field, text: string) -> bool {
	if len(text) > TEXT_MAX {
		return false
	}
	tmp: [TEXT_MAX]u8
	n := copy(tmp[:], text)
	copy(f.buf[:], tmp[:n])
	f.text = string(f.buf[:n])
	f.revision += 1
	return true
}

field_of :: proc(app: ^Spell_App, id: dagda.Object_Id) -> ^Field {
	switch id {
	case TITLE_ID: return &app.title
	case BODY_ID:  return &app.body
	}
	return nil
}

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	app := (^Spell_App)(user_data)
	app.elements = {
		{info = {id = HINT_ID, role = "spell.hint"}, kind = .Label, text = "Right-click a misspelled word, or Shift+F10 at the caret", bounds = {20, 16, 600, 32}},
		{info = {id = TITLE_ID, role = "spell.title"}, kind = .Label, text = app.title.text, bounds = TITLE_BOUNDS},
		{info = {id = BODY_ID, role = "spell.body"}, kind = .Label, text = app.body.text, bounds = BODY_BOUNDS},
		{info = {id = REMOTE_ID, role = "spell.remote"}, kind = .Button, text = "Collaborator edit", bounds = REMOTE_BOUNDS},
	}
	return {size = SIZE, elements = app.elements[:]}
}

// handle: the collaborator button rewrites the body, as a remote edit would.
handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	app := (^Spell_App)(user_data)
	if id != REMOTE_ID || action != .Activate {
		return false
	}
	buf: [TEXT_MAX]u8
	text := fmt.bprintf(buf[:], "%s%s", REMOTE_PREFIX, app.body.text)
	if !field_set(&app.body, text) {
		return false
	}
	fmt.printf("REMOTE rev=%d text=%q\n", app.body.revision, app.body.text)
	return true
}

before_commit :: proc(user_data: rawptr, p: sdlhost.Text_Edit_Proposal) -> sdlhost.Text_Edit_Decision {
	fmt.printf("PROPOSAL field=%d source=%v range=%d,%d inserted=%s\n", u64(p.field_id), p.source, p.range_start, p.range_end, p.inserted_text)
	return {}
}

commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	app := (^Spell_App)(user_data)
	f := field_of(app, id)
	if f == nil || !field_set(f, new_text) {
		return false
	}
	fmt.printf("COMMIT field=%d rev=%d text=%q\n", u64(id), f.revision, f.text)
	return true
}

version_of :: proc(user_data: rawptr, id: dagda.Object_Id) -> (u64, bool) {
	app := (^Spell_App)(user_data)
	if f := field_of(app, id); f != nil {
		return f.revision, true
	}
	return 0, false
}

add_word :: proc(user_data: rawptr, id: dagda.Object_Id, word: string) {
	// A real app would save the word with the person's settings and list it
	// in App.spell_check.words next time.
	fmt.printf("ADD_WORD field=%d word=%s origin=%v\n", u64(id), word, sdlhost.current_action_origin())
}

main :: proc() {
	app := new(Spell_App)
	_ = field_set(&app.title, TITLE_TEXT)
	_ = field_set(&app.body, BODY_TEXT)
	app.editable = {TITLE_ID, BODY_ID}
	app.multiline = {BODY_ID}
	app.spelled = {TITLE_ID, BODY_ID}
	app.words = {"Dagda"}

	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: spell-check [--size WxH] [--control-stdin] [--socket PATH] [--snap PNG]")
		os.exit(2)
	}
	fmt.printf("READY title=%d,%d body=%d,%d\n",
		int(TITLE_BOUNDS.x + 18), int(TITLE_BOUNDS.y + TITLE_BOUNDS.height / 2),
		int(BODY_BOUNDS.x + 14), int(BODY_BOUNDS.y + 16))
	os.exit(sdlhost.run({
		title                  = "Dagda — Spell check",
		width                  = i32(SIZE.width),
		height                 = i32(SIZE.height),
		user_data              = app,
		canvas                 = canvas,
		handle                 = handle,
		text_edit              = {enabled = true, on_commit = commit},
		editable_text_targets  = app.editable[:],
		multiline_text_targets = app.multiline[:],
		on_text_before_commit  = before_commit,
		text_version_of        = version_of,
		spell_check            = {
			targets     = app.spelled[:],
			language    = spelldict.EN_US_LANGUAGE,
			fallback    = spelldict.EN_US,
			words       = app.words[:],
			on_add_word = add_word,
		},
	}, opts))
}
