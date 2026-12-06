// styled-edit keeps app-owned style runs and paragraph alignment in step with
// Dagda's editing session (issue #102).
//
// Dagda owns the session: the live directional selection
// (App.on_text_selection), each edit's replaced range and inserted text
// (App.on_text_before_commit), the commit (on_commit), and the composition
// lifecycle (App.on_composition). The app owns the spans, the typing style,
// paragraph attributes and undo/redo history (model.odin). It publishes the
// model to Dagda's styled text layout (App.styled_texts, #101) on every build,
// so the editable field paints, hit-tests and places the caret with the
// app's runs and paragraph alignment.
//
// The Bold toolbar button keeps text focus and shows Off, On or Mixed for the
// live selection. Center aligns the caret's paragraph. "Italic Sales" (the first word) is a
// style-only change used to rebuild during a composition. Primary+Z undoes
// and primary+Shift+Z (Ctrl+Y on Windows) redoes whole transactions.
//
// stdout lines (for the acceptance test):
//   READY
//   PROPOSE <source> <lo> <hi> <inserted>
//   COMMIT <model>
//   COMPOSITION start|end
//   BOLD <anchor> <caret> <model>
//   UNDO <model> / REDO <model>
// The "doc.model" label shows the model as described by describe().
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

DOC :: dagda.Object_Id(0)
BOLD :: dagda.Object_Id(10)
CENTER :: dagda.Object_Id(11)
ITALIC_SALES :: dagda.Object_Id(12)
MODEL :: dagda.Object_Id(20)
STATUS :: dagda.Object_Id(21)

TOOLBAR_Y :: f32(380)

Pending :: struct {
	valid:    bool,
	lo, hi:   int,
	inserted: string,
}

App_State :: struct {
	doc:       Doc,
	sel:       sdlhost.Text_Selection,
	pending:   Pending,
	model:     string,
	status:    string,
	editable:  [1]dagda.Object_Id,
	toggles:   [1]dagda.Toggle_Button,
	// #101 layout input, rebuilt from the model in every build.
	styled:    [1]dagda.Styled_Text_Entry,
	spans:     [dynamic]dagda.Text_Style_Span,
	aligns:    [dynamic]dagda.Text_Paragraph_Align,
	elements:  [6]dagda.Canvas_Element,
}

say :: proc(format: string, args: ..any) {
	fmt.printf(format, ..args)
	fmt.println()
	_ = os.flush(os.stdout)
}

sel_range :: proc(s: ^App_State) -> (lo, hi: int, ok: bool) {
	if !s.sel.active || s.sel.id != DOC { return 0, 0, false }
	// The observation can be one rebuild behind the text (Backspace at the
	// end, undo to a shorter document): reconcile it with the model as it is
	// now, on grapheme boundaries.
	a, c := clamp_offset(&s.doc, s.sel.anchor), clamp_offset(&s.doc, s.sel.caret)
	return min(a, c), max(a, c), true
}

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^App_State)(user_data)
	delete(s.model)
	delete(s.status)
	s.model = describe(&s.doc)
	bold: dagda.Toggle_State = .Off
	if lo, hi, ok := sel_range(s); ok {
		bold = dagda.Toggle_State(range_state(&s.doc, lo, hi, .Bold))
		s.status = fmt.aprintf("sel %d-%d%s", s.sel.anchor, s.sel.caret, s.sel.composing ? " ime" : "")
	} else {
		s.status = strings.clone("sel none")
	}
	s.toggles = {{id = BOLD, state = bold}}
	publish_styles(s)
	s.elements = {
		{info = {id = DOC, role = "doc.body"}, kind = .Label, text = s.doc.text, bounds = {x = 40, y = 40, width = 640, height = 200}},
		{info = {id = MODEL, role = "doc.model"}, kind = .Label, text = s.model, bounds = {x = 40, y = 260, width = 640, height = 40}},
		{info = {id = STATUS, role = "doc.status"}, kind = .Label, text = s.status, bounds = {x = 40, y = 310, width = 640, height = 40}},
		{info = {id = BOLD, role = "fmt.bold"}, kind = .Button, text = "Bold", bounds = {x = 40, y = 396, width = 120, height = 44}},
		{info = {id = CENTER, role = "fmt.center"}, kind = .Button, text = "Center", bounds = {x = 180, y = 396, width = 120, height = 44}},
		{info = {id = ITALIC_SALES, role = "fmt.italic_sales"}, kind = .Button, text = "Italic Sales", bounds = {x = 320, y = 396, width = 160, height = 44}},
	}
	return {size = {width = 720, height = 460}, elements = s.elements[:]}
}

// publish_styles hands the model to the #101 layout: one span per styled
// run and one alignment per paragraph. Spans sit on run boundaries, which
// the model keeps on grapheme boundaries of the committed text (see
// snap_runs_to_graphemes and clamp_offset).
publish_styles :: proc(s: ^App_State) {
	clear(&s.spans)
	clear(&s.aligns)
	at := 0
	for r in s.doc.runs {
		if r.style != {} {
			st: dagda.Text_Style
			if .Bold in r.style { st.bold = true }
			if .Italic in r.style { st.italic = true }
			append(&s.spans, dagda.Text_Style_Span{start = at, end = at + r.length, style = st})
		}
		at += r.length
	}
	for a, i in s.doc.paras {
		align := [Align]dagda.Label_H_Align{.Left = .Left, .Center = .Center, .Right = .Right}
		append(&s.aligns, dagda.Text_Paragraph_Align{paragraph = i, align = align[a]})
	}
	s.styled = {{id = DOC, spans = s.spans[:], paragraph_aligns = s.aligns[:]}}
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	s := (^App_State)(user_data)
	if action != .Activate { return false }
	switch id {
	case BOLD:
		lo, hi, ok := sel_range(s)
		if !ok { return false }
		_ = toggle_flag(&s.doc, lo, hi, .Bold)
		say("BOLD %d %d %s", s.sel.anchor, s.sel.caret, describe(&s.doc, context.temp_allocator))
		return true
	case CENTER:
		lo, _, ok := sel_range(s)
		if !ok { return false }
		set_align(&s.doc, lo, .Center)
		return true
	case ITALIC_SALES:
		// Style only: the committed text and selection do not change.
		_ = toggle_flag(&s.doc, 0, first_word_end(s.doc.text), .Italic)
		say("STYLE %s", describe(&s.doc, context.temp_allocator))
		return true
	}
	return false
}

on_selection :: proc(user_data: rawptr, sel: sdlhost.Text_Selection) -> bool {
	s := (^App_State)(user_data)
	s.sel = sel
	// A pending typing style belongs to the caret where it was set: moving
	// away (even back again) or selecting drops it; a repaint or a
	// composition at that caret keeps it.
	clear_typing_if_moved(&s.doc, sel.active && sel.id == DOC, sel.anchor, sel.caret)
	return true // repaint the Bold state and status
}

before_commit :: proc(user_data: rawptr, p: sdlhost.Text_Edit_Proposal) -> sdlhost.Text_Edit_Decision {
	s := (^App_State)(user_data)
	delete(s.pending.inserted)
	s.pending = {valid = true, lo = p.range_start, hi = p.range_end, inserted = strings.clone(p.inserted_text)}
	say("PROPOSE %v %d %d %s", p.source, p.range_start, p.range_end, p.inserted_text)
	return {} // accept
}

commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	s := (^App_State)(user_data)
	if id != DOC { return false }
	cur := s.doc.text
	p := s.pending
	s.pending.valid = false
	lo, hi, inserted := p.lo, p.hi, p.inserted
	expected := p.valid && p.lo <= p.hi && p.hi <= len(cur) ? strings.concatenate({cur[:p.lo], p.inserted, cur[p.hi:]}, context.temp_allocator) : ""
	if !p.valid || expected != new_text {
		// No matching proposal: derive the replaced range from the bytes.
		pre := 0
		for pre < len(cur) && pre < len(new_text) && cur[pre] == new_text[pre] { pre += 1 }
		suf := 0
		for suf < len(cur) - pre && suf < len(new_text) - pre && cur[len(cur) - 1 - suf] == new_text[len(new_text) - 1 - suf] { suf += 1 }
		lo, hi, inserted = pre, len(cur) - suf, new_text[pre:len(new_text) - suf]
	}
	replace(&s.doc, lo, hi, inserted)
	say("COMMIT %s", describe(&s.doc, context.temp_allocator))
	return true
}

composition :: proc(user_data: rawptr, id: dagda.Object_Id, composing: bool) {
	say("COMPOSITION %s", composing ? "start" : "end")
}

text_undo :: proc(user_data: rawptr, id: dagda.Object_Id) -> bool {
	s := (^App_State)(user_data)
	if !undo(&s.doc) { return false }
	say("UNDO %s", describe(&s.doc, context.temp_allocator))
	return true
}

text_redo :: proc(user_data: rawptr, id: dagda.Object_Id) -> bool {
	s := (^App_State)(user_data)
	if !redo(&s.doc) { return false }
	say("REDO %s", describe(&s.doc, context.temp_allocator))
	return true
}

keep_focus :: proc(user_data: rawptr, hit: sdlhost.Hover_Event) -> bool {
	return hit.point.y >= TOOLBAR_Y
}

on_ready :: proc(user_data: rawptr, h: sdlhost.Rebuild_Handle) {
	say("READY")
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: styled-edit [--size WxH] [--control-stdin] [--socket PATH]")
		os.exit(2)
	}
	s: App_State
	doc_init(&s.doc, "Sales grew 20%")
	_ = toggle_flag(&s.doc, 11, 14, .Bold) // only "20%" is bold
	for &u in s.doc.undo { snapshot_destroy(&u) }
	clear(&s.doc.undo) // the starting document is not an undoable step
	s.editable = {DOC}
	code := sdlhost.run({
		title                    = "Styled Edit",
		width                    = 720,
		height                   = 460,
		user_data                = &s,
		canvas                   = canvas,
		handle                   = handle,
		on_ready                 = on_ready,
		text_edit                = {enabled = true, on_commit = commit, on_undo = text_undo},
		on_text_redo             = text_redo,
		editable_text_targets    = s.editable[:],
		multiline_text_targets   = s.editable[:],
		toggle_buttons           = s.toggles[:],
		styled_texts             = s.styled[:],
		keep_text_focus_on_press = keep_focus,
		on_text_selection        = on_selection,
		on_text_before_commit    = before_commit,
		on_composition           = composition,
	}, opts)
	doc_destroy(&s.doc)
	delete(s.pending.inserted)
	delete(s.spans)
	delete(s.aligns)
	delete(s.model)
	delete(s.status)
	os.exit(code)
}
