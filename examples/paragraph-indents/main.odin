package main

import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

// Paragraph indents (#263, part 1): an editable bulleted paragraph with a
// 36pt left indent and a -18pt first-line (hanging) indent — the bullet
// sits at 18pt and every wrapped line starts at 36pt — above a read-only
// RTL paragraph whose indent mirrors to the right. Indents live in the
// separate App.paragraph_indents table, keyed by element ID + paragraph
// index; Styled_Text_Entry is untouched.

State :: struct {
	text:     string,
	elements: [3]dagda.Canvas_Element,
	editable: [1]dagda.Object_Id,
	wrap:     [2]dagda.Object_Id,
	indents:  [2]dagda.Paragraph_Indent,
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^State)(data)
	s.elements = {
		{info = {id = 1, role = "doc.bullets"}, kind = .Label, text = s.text, bounds = {20, 20, 440, 125}},
		{info = {id = 2, role = "doc.rtl"}, kind = .Label, text = "مرحبا بالعالم هذا نص عربي طويل للفقرة الأولى مع التفاف", bounds = {20, 165, 440, 90}},
		{info = {id = 3, role = "doc.plain"}, kind = .Label, text = "Plain reference line", bounds = {20, 275, 440, 40}},
	}
	return {size = {480, 340}, elements = s.elements[:]}
}

commit :: proc(data: rawptr, id: dagda.Object_Id, value: string) -> bool {
	s := (^State)(data)
	if id != 1 {
		return false
	}
	delete(s.text)
	s.text = strings.clone(value)
	return true
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok { os.exit(2) }
	s: State
	s.text = strings.clone("• Revenue grew strongly this quarter and kept growing across every region and segment we report\n• Costs fell")
	s.editable = {1}
	s.wrap = {1, 2}
	s.indents = {
		{id = 1, paragraph = 0, left = 36, first_line = -18},
		{id = 2, paragraph = 0, left = 36, first_line = 0},
	}
	os.exit(sdlhost.run({
		title = "Paragraph indents", width = 480, height = 340, user_data = &s,
		canvas = canvas, editable_text_targets = s.editable[:],
		multiline_text_targets = s.editable[:], wrap_text_targets = s.wrap[:],
		paragraph_indents = s.indents[:],
		text_edit = {enabled = true, on_commit = commit},
	}, opts))
}
