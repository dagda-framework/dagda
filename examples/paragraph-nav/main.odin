// paragraph-nav is the acceptance fixture for paragraph motion in editable
// text (#270). Ctrl+Up/Down (Option+Up/Down on macOS) move the caret to the
// start of the current, previous or next hard paragraph; with Shift they
// extend the selection from its anchor. The canvas has a soft-wrapped plain
// notes field, a styled body, a single-line title and a bidi field.
//
// The app prints one line per observable event:
//
//	SELECTION id=1 anchor=14 caret=10
//	COMPOSITION id=1 composing=true
//	KEY key=Up mods=...        (App.on_key: never for a consumed chord)
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

NOTES_ID :: dagda.Object_Id(1)
BODY_ID :: dagda.Object_Id(2)
TITLE_ID :: dagda.Object_Id(3)
BIDI_ID :: dagda.Object_Id(4)

NOTES_TEXT :: "Alpha one\nBravo paragraph that wraps across several visual lines in a narrow box\nCharlie three"
BODY_TEXT :: "Title in bold\nBody text, larger\nClosing line"
TITLE_TEXT :: "One line title"
BIDI_TEXT :: "Hello مرحبا بالعالم world\nשלום עולם again\nend"

State :: struct {
	elements:  [4]dagda.Canvas_Element,
	editable:  [4]dagda.Object_Id,
	multiline: [3]dagda.Object_Id,
	wrap:      [1]dagda.Object_Id,
	spans:     [3]dagda.Text_Style_Span,
	styled:    [1]dagda.Styled_Text_Entry,
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^State)(data)
	s.elements = {
		{info = {id = NOTES_ID, role = "para.notes"}, kind = .Label, text = NOTES_TEXT, bounds = {20, 20, 180, 220}},
		{info = {id = BODY_ID, role = "para.body"}, kind = .Label, text = BODY_TEXT, bounds = {220, 20, 400, 140}},
		{info = {id = TITLE_ID, role = "para.title"}, kind = .Label, text = TITLE_TEXT, bounds = {220, 180, 400, 40}},
		{info = {id = BIDI_ID, role = "para.bidi"}, kind = .Label, text = BIDI_TEXT, bounds = {220, 240, 400, 120}},
	}
	return {size = {640, 380}, elements = s.elements[:]}
}

// Edits are refused so the texts stay fixed: this fixture is about motion.
commit :: proc(data: rawptr, id: dagda.Object_Id, proposed: string) -> bool {
	return false
}

selection :: proc(data: rawptr, sel: sdlhost.Text_Selection) -> bool {
	if sel.active {
		fmt.printf("SELECTION id=%d anchor=%d caret=%d\n", u64(sel.id), sel.anchor, sel.caret)
	} else {
		fmt.println("SELECTION none")
	}
	_ = os.flush(os.stdout)
	return false
}

composition :: proc(data: rawptr, id: dagda.Object_Id, composing: bool) {
	fmt.printf("COMPOSITION id=%d composing=%v\n", u64(id), composing)
	_ = os.flush(os.stdout)
}

on_key :: proc(data: rawptr, key: sdlhost.Key, mods: sdlhost.Key_Mods, repeat: bool) -> bool {
	fmt.printf("KEY key=%v mods=%v\n", key, mods)
	_ = os.flush(os.stdout)
	return false
}

main :: proc() {
	state: State
	state.editable = {NOTES_ID, BODY_ID, TITLE_ID, BIDI_ID}
	state.multiline = {NOTES_ID, BODY_ID, BIDI_ID}
	state.wrap = {NOTES_ID}
	state.spans = {
		{start = 0, end = 5, style = {bold = true}},
		{start = 14, end = 31, style = {font_size = f32(22)}},
		{start = 32, end = 44, style = {italic = true}},
	}
	state.styled = {{id = BODY_ID, spans = state.spans[:]}}
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: paragraph-nav [--size WxH] [--control-stdin] [--socket PATH]")
		os.exit(2)
	}
	sdlhost.run(sdlhost.App{
		title                  = "Dagda — Paragraph navigation",
		width                  = 640,
		height                 = 380,
		user_data              = &state,
		canvas                 = canvas,
		on_key                 = on_key,
		on_composition         = composition,
		on_text_selection      = selection,
		text_edit              = {enabled = true, on_commit = commit},
		editable_text_targets  = state.editable[:],
		multiline_text_targets = state.multiline[:],
		wrap_text_targets      = state.wrap[:],
		styled_texts           = state.styled[:],
	}, opts)
}
