// paragraph-spacing shows the paragraph settings of rich text (#323):
// justified alignment (Label_H_Align.Justify), line spacing as a multiple of
// the line height, and space before and after a paragraph
// (App.paragraph_spacings, dagda.Paragraph_Spacing), in a read-only label
// and an editable field.
//
//   para.label  Three paragraphs: a title with 16pt after it, a justified
//               paragraph at single spacing, and a left-aligned paragraph
//               at double spacing with 10pt before it.
//   para.field  An editable, justified paragraph at 1.5 line spacing with
//               8pt before and after. Spacing and alignment are keyed by
//               paragraph index, so text typed into the paragraph keeps
//               them.
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

LABEL_ID :: dagda.Object_Id(1)
FIELD_ID :: dagda.Object_Id(2)

LABEL_TEXT :: "Paragraph spacing\n" +
	"Justified text stretches every wrapped line to the full width of its box by widening the spaces between words, and leaves the last line of the paragraph alone.\n" +
	"Double line spacing puts two line heights between baselines, here with ten points before the paragraph."
FIELD_TEXT :: "Edit this justified paragraph: its spaces widen, and the caret and the selection follow them."

App :: struct {
	field:        string,
	elements:     [2]dagda.Canvas_Element,
	editable:     [1]dagda.Object_Id,
	wrap:         [2]dagda.Object_Id,
	label_styles: [1]dagda.Label_Style_Entry,
	label_aligns: [3]dagda.Text_Paragraph_Align,
	field_aligns: [1]dagda.Text_Paragraph_Align,
	styled:       [2]dagda.Styled_Text_Entry,
	spacings:     [4]dagda.Paragraph_Spacing,
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^App)(data)
	a.styled = {
		{id = LABEL_ID, paragraph_aligns = a.label_aligns[:]},
		{id = FIELD_ID, paragraph_aligns = a.field_aligns[:]},
	}
	a.elements = {
		{info = {id = LABEL_ID, role = "para.label"}, kind = .Label, text = LABEL_TEXT, bounds = {20, 20, 600, 270}},
		{info = {id = FIELD_ID, role = "para.field"}, kind = .Label, text = a.field, bounds = {20, 305, 600, 170}},
	}
	return {size = {640, 495}, elements = a.elements[:]}
}

app_commit :: proc(data: rawptr, id: dagda.Object_Id, value: string) -> bool {
	a := (^App)(data)
	if id != FIELD_ID {
		return false
	}
	delete(a.field)
	a.field = strings.clone(value)
	fmt.printf("COMMIT %s\n", a.field)
	_ = os.flush(os.stdout)
	return true
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok { os.exit(2) }
	a: App
	a.field = strings.clone(FIELD_TEXT)
	a.editable = {FIELD_ID}
	a.wrap = {LABEL_ID, FIELD_ID}
	a.label_styles = {{id = LABEL_ID, style = {font_size = 18, align = .Left, valign = .Top}}}
	a.label_aligns = {{paragraph = 0, align = .Left}, {paragraph = 1, align = .Justify}, {paragraph = 2, align = .Left}}
	a.field_aligns = {{paragraph = 0, align = .Justify}}
	a.spacings = {
		{id = LABEL_ID, paragraph = 0, space_after = 16},
		{id = LABEL_ID, paragraph = 2, line_spacing = 2, space_before = 10},
		{id = FIELD_ID, paragraph = 0, line_spacing = 1.5, space_before = 8, space_after = 8},
		{},
	}
	fmt.println("READY")
	_ = os.flush(os.stdout)
	os.exit(sdlhost.run({
		title = "Paragraph spacing", width = 640, height = 495, user_data = &a,
		canvas = canvas,
		editable_text_targets = a.editable[:],
		multiline_text_targets = a.editable[:],
		wrap_text_targets = a.wrap[:],
		label_styles = a.label_styles[:],
		styled_texts = a.styled[:],
		paragraph_spacings = a.spacings[:3],
		text_edit = {enabled = true, on_commit = app_commit},
	}, opts))
}
