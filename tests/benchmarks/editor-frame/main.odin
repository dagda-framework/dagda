package main

import "core:fmt"
import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

SHAPES :: 400
ROWS :: 1000
State :: struct {
	scene: string,
	elements: [ROWS]dagda.Canvas_Element,
	graphics: [SHAPES]sdlhost.Graphic,
	body: string,
	first_row: int,
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^State)(data)
	switch s.scene {
	case "text":
		s.elements[0].text = s.body
		return {size={800,500}, elements=s.elements[:1]}
	case "canvas":
		return {size={800,500}, elements=s.elements[:SHAPES]}
	case "outline":
		for &el, i in s.elements {
			el.bounds.y = f32(i - s.first_row)*30
		}
		return {size={800,500}, elements=s.elements[:]}
	}
	panic("unknown scene")
}

key :: proc(data: rawptr, key: sdlhost.Key, mods: sdlhost.Key_Mods, repeat: bool) -> bool {
	s := (^State)(data)
	if s.scene == "outline" {
		if key == .PageDown { s.first_row += 16; return true }
		if key == .PageUp { s.first_row -= 16; return true }
	}
	if s.scene == "canvas" && key == .Space {
		g := &s.graphics[0]
		g.fill.r = 255 - g.fill.r
		return true
	}
	return false
}

pointer :: proc(data: rawptr, ev: sdlhost.Pointer_Event) -> bool {
	if ev.phase != .Move || !ev.has_target || ev.target_id != 1 { return false }
	s := (^State)(data)
	s.elements[0].bounds.x = ev.point.x - 8
	return true
}

edit :: proc(data: rawptr, id: dagda.Object_Id, value: string) -> bool {
	s := (^State)(data)
	next := strings.clone(value)
	delete(s.body)
	s.body = next
	return true
}

present :: proc(data: rawptr) {
	s := (^State)(data)
	fmt.printf("MODEL first_row=%d shape_x=%.1f red=%d bytes=%d\n", s.first_row, s.elements[0].bounds.x,
		s.graphics[0].fill.r, len(s.body))
	_ = os.flush(os.stdout)
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok { os.exit(2) }
	scene := os.get_env("DAGDA_BENCH_SCENE", context.allocator)
	s := State{scene=scene}
	app := sdlhost.App{title="Dagda frame benchmark", width=800, height=500, user_data=&s,
		canvas=canvas, on_key=key, on_present=present}
	ids := [?]dagda.Object_Id{1}
	spans := [?]dagda.Text_Style_Span{{start=0, end=8, style={bold=true}}}
	rich := [?]dagda.Styled_Text_Entry{{id=1, spans=spans[:]}}
	switch scene {
	case "text":
		s.body = strings.clone("Quarterly report\nThe editable paragraph uses two styles.")
		s.elements[0] = {info={1,"paragraph"}, kind=.Label, bounds={20,20,760,200}}
		app.text_edit = {enabled=true, on_commit=edit}
		app.editable_text_targets, app.multiline_text_targets, app.styled_texts = ids[:], ids[:], rich[:]
	case "canvas":
		for &g, i in s.graphics {
			id := dagda.Object_Id(i+1)
			g = {id=id, fill={40,100,180,255}}
			s.elements[i] = {info={id,"shape"}, kind=.Rectangle, bounds={f32(i%20)*40+4,f32(i/20)*25+4,26,16}}
		}
		app.graphics, app.on_pointer = s.graphics[:], pointer
	case "outline":
		for &el, i in s.elements {
			el = {info={dagda.Object_Id(i+1),"outline.row"}, kind=.Label,
			      bounds={10,0,780,28}, text="Quarterly report outline"}
		}
	case: os.exit(2)
	}
	result := sdlhost.run(app, opts)
	if scene == "text" { delete(s.body) }
	delete(scene)
	os.exit(result)
}
