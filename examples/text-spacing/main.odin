// text-spacing shows the run settings of rich text (#323): letter spacing
// (Text_Style.letter_spacing, points after every grapheme; negative
// tightens) and strikethrough, in a read-only label and an editable field.
//
//   spacing.reference  "Kerning WAVE tracking", no spans: the yardstick.
//   spacing.label      The same text: WAVE spaced +8pt, "tracking"
//                      tightened by -1pt and struck through.
//   spacing.field      An editable field: SPACED spaced +8pt, "struck"
//                      struck through. Text typed or composed at the end
//                      of a run takes the run's style, and the spans follow
//                      every commit (app_commit), as a document editor's do.
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

REFERENCE_ID :: dagda.Object_Id(1)
LABEL_ID     :: dagda.Object_Id(2)
FIELD_ID     :: dagda.Object_Id(3)

LABEL_TEXT :: "Kerning WAVE tracking"
FIELD_TEXT :: "Edit SPACED and struck words"

App :: struct {
	field:        string,
	elements:     [3]dagda.Canvas_Element,
	editable:     [1]dagda.Object_Id,
	label_styles: [2]dagda.Label_Style_Entry,
	label_spans:  [2]dagda.Text_Style_Span,
	field_spans:  [2]dagda.Text_Style_Span,
	styled:       [2]dagda.Styled_Text_Entry,
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^App)(data)
	a.styled = {
		{id = LABEL_ID, spans = a.label_spans[:]},
		{id = FIELD_ID, spans = a.field_spans[:]},
	}
	a.elements = {
		{info = {id = REFERENCE_ID, role = "spacing.reference"}, kind = .Label, text = LABEL_TEXT, bounds = {20, 20, 600, 48}},
		{info = {id = LABEL_ID, role = "spacing.label"}, kind = .Label, text = LABEL_TEXT, bounds = {20, 80, 600, 48}},
		{info = {id = FIELD_ID, role = "spacing.field"}, kind = .Label, text = a.field, bounds = {20, 150, 600, 48}},
	}
	return {size = {640, 220}, elements = a.elements[:]}
}

// app_commit keeps the field's spans on the same characters: text inserted
// at a span's end joins that span (it was typed in the span's style), text
// after a span moves it.
app_commit :: proc(data: rawptr, id: dagda.Object_Id, value: string) -> bool {
	a := (^App)(data)
	if id != FIELD_ID {
		return false
	}
	old := a.field
	prefix := 0
	for prefix < len(old) && prefix < len(value) && old[prefix] == value[prefix] {
		prefix += 1
	}
	delta := len(value) - len(old)
	for &sp in a.field_spans {
		if sp.start > prefix || (delta < 0 && sp.start >= prefix) {
			sp.start = max(sp.start + delta, prefix)
		}
		if sp.end >= prefix {
			sp.end = max(sp.end + delta, prefix)
		}
	}
	a.field = strings.clone(value)
	delete(old)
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
	a.label_styles = {
		{id = REFERENCE_ID, style = {font_size = 24, align = .Left, valign = .Middle}},
		{id = LABEL_ID, style = {font_size = 24, align = .Left, valign = .Middle}},
	}
	// "Kerning WAVE tracking": WAVE is [8, 12), tracking [13, 21).
	a.label_spans = {
		{start = 8, end = 12, style = {letter_spacing = 8}},
		{start = 13, end = 21, style = {letter_spacing = -1, strikethrough = true}},
	}
	// "Edit SPACED and struck words": SPACED is [5, 11), struck [16, 22).
	a.field_spans = {
		{start = 5, end = 11, style = {letter_spacing = 8}},
		{start = 16, end = 22, style = {strikethrough = true}},
	}
	fmt.println("READY")
	_ = os.flush(os.stdout)
	os.exit(sdlhost.run({
		title = "Text spacing", width = 640, height = 220, user_data = &a,
		canvas = canvas,
		editable_text_targets = a.editable[:],
		label_styles = a.label_styles[:],
		styled_texts = a.styled[:],
		text_edit = {enabled = true, on_commit = app_commit},
	}, opts))
}
