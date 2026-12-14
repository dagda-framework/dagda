package main

import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

SAMPLE :: "😀   👨‍👩‍👧‍👦   👍🏽   🇯🇵   ❤️"
FAMILY :: "👨‍👩‍👧‍👦"

Demo :: struct {
	field: string,
	elements: [3]dagda.Canvas_Element,
	styled: [1]dagda.Styled_Text_Entry,
	spans: [1]dagda.Text_Style_Span,
	labels: [1]dagda.Label_Style_Entry,
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	d := (^Demo)(data)
	d.elements = {
		{info = {id = 1, role = "emoji.sample"}, kind = .Label, text = SAMPLE, bounds = {16, 8, 368, 54}},
		{info = {id = 2, role = "emoji.styled"}, kind = .Label, text = SAMPLE, bounds = {16, 70, 368, 54}},
		{info = {id = 3, role = "emoji.field"}, kind = .Label, text = d.field, bounds = {16, 132, 368, 50}},
	}
	return {size = {400, 192}, elements = d.elements[:]}
}

commit :: proc(data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	d := (^Demo)(data)
	if id != 3 || !dagda.valid_single_line(text) { return false }
	next, err := strings.clone(text)
	if err != nil { return false }
	delete(d.field)
	d.field = next
	return true
}

reset :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	return id == 4 && action == .Activate && commit(data, 3, "A" + FAMILY + "B")
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok { os.exit(2) }
	d := Demo{field = strings.clone("A" + FAMILY + "B")}
	defer delete(d.field)
	d.labels = {{id = 1, style = {font_size = f32(32), color = dagda.Color{0, 255, 0, 255}}}}
	d.spans = {{start = 0, end = len(SAMPLE), style = {font_size = 32, color = dagda.Color{255, 0, 0, 128}}}}
	d.styled = {{id = 2, spans = d.spans[:]}}
	editable := [?]dagda.Object_Id{3}
	items := [?]sdlhost.Menu_Item{{info = {id = 4, role = "emoji.reset"}, text = "😀 Reset field", enabled = true}}
	menus := [?]sdlhost.Context_Menu{{target_id = 1, items = items[:]}}
	code := sdlhost.run({title = "Colour emoji", width = 400, height = 192, canvas = canvas,
		user_data = &d, handle = reset, context_menus = menus[:], styled_texts = d.styled[:], label_styles = d.labels[:], editable_text_targets = editable[:], text_edit = {enabled = true, on_commit = commit}}, opts)
	if code != 0 { os.exit(code) }
}
