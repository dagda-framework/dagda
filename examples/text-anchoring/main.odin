// text-anchoring shows vertical anchoring of rich text (#323): labels at
// Label_V_Align.Top, .Middle and .Bottom, and editable rich-text fields
// anchored the same way through Field_Style.valign, as a slide's text boxes
// anchor their text.
//
//   anchor.label.top / .middle / .bottom   three wrapped labels
//   anchor.field.top / .middle / .bottom   three wrapped editable fields
//
// A bottom-anchored field grows upward as it gets more lines, and a field
// whose text no longer fits starts at the top and scrolls as before.
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

LABEL_TEXT :: "Anchored label\non two lines"
FIELD_TEXT :: "Edit me"

App :: struct {
	fields:       [3]string,
	elements:     [6]dagda.Canvas_Element,
	editable:     [3]dagda.Object_Id,
	wrap:         [6]dagda.Object_Id,
	spans:        [1]dagda.Text_Style_Span,
	styled:       [6]dagda.Styled_Text_Entry,
	label_styles: [3]dagda.Label_Style_Entry,
	field_styles: [3]dagda.Field_Style,
}

ROLES := [6]string{"anchor.label.top", "anchor.label.middle", "anchor.label.bottom", "anchor.field.top", "anchor.field.middle", "anchor.field.bottom"}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^App)(data)
	for i in 0 ..< 6 {
		id := dagda.Object_Id(i + 1)
		col := f32(i % 3)
		row := f32(i / 3)
		text := i < 3 ? LABEL_TEXT : a.fields[i - 3]
		a.elements[i] = {info = {id = id, role = ROLES[i]}, kind = .Label, text = text, bounds = {20 + col * 210, 20 + row * 200, 190, 180}}
		a.styled[i] = {id = id, spans = a.spans[:]}
	}
	return {size = {650, 420}, elements = a.elements[:]}
}

app_commit :: proc(data: rawptr, id: dagda.Object_Id, value: string) -> bool {
	a := (^App)(data)
	i := int(id) - 4
	if i < 0 || i >= 3 {
		return false
	}
	delete(a.fields[i])
	a.fields[i] = strings.clone(value)
	fmt.printf("COMMIT %d %s\n", int(id), value)
	_ = os.flush(os.stdout)
	return true
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok { os.exit(2) }
	a: App
	for i in 0 ..< 3 {
		a.fields[i] = strings.clone(FIELD_TEXT)
	}
	a.editable = {4, 5, 6}
	a.wrap = {1, 2, 3, 4, 5, 6}
	a.spans = {{start = 0, end = 4, style = {bold = true}}}
	anchors := [3]dagda.Label_V_Align{.Top, .Middle, .Bottom}
	for i in 0 ..< 3 {
		a.label_styles[i] = {id = dagda.Object_Id(i + 1), style = {font_size = 18, align = .Left, valign = anchors[i]}}
		a.field_styles[i] = {id = dagda.Object_Id(i + 4), font_size = 18, valign = anchors[i]}
	}
	fmt.println("READY")
	_ = os.flush(os.stdout)
	os.exit(sdlhost.run({
		title = "Text anchoring", width = 650, height = 420, user_data = &a,
		canvas = canvas,
		editable_text_targets = a.editable[:],
		multiline_text_targets = a.editable[:],
		wrap_text_targets = a.wrap[:],
		styled_texts = a.styled[:],
		label_styles = a.label_styles[:],
		field_styles = a.field_styles[:],
		text_edit = {enabled = true, on_commit = app_commit},
	}, opts))
}
