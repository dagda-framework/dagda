// styled-text is a two-paragraph fixture demonstrating Dagda's unified styled
// text layout (App.styled_texts) across Edit mode and read-only Presentation
// mode:
//   - Paragraph 0 (Left): "Cafe\u0301" (decomposed grapheme at style boundary,
//     bold 18pt gold + underline) + " Big" (italic 34pt cyan)
//   - Paragraph 1 (Right): "Right" (bold+italic 20pt coral + underline)
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:unicode/utf8"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

BODY_ID :: dagda.Object_Id(1)

INITIAL_TEXT :: "Cafe\u0301 Big\nRight"

Styled_App :: struct {
	text:          string,
	present:       bool,
	editable_ids:  [1]dagda.Object_Id,
	multiline_ids: [1]dagda.Object_Id,
	spans:         [3]dagda.Text_Style_Span,
	aligns:        [2]dagda.Text_Paragraph_Align,
	styled_list:   [1]dagda.Styled_Text_Entry,
	elements:      [1]dagda.Canvas_Element,
}

app_init :: proc(a: ^Styled_App, present: bool) {
	a^ = {
		text          = strings.clone(INITIAL_TEXT),
		present       = present,
		editable_ids  = {BODY_ID},
		multiline_ids = {BODY_ID},
		spans         = {
			{start = 0, end = 6, style = {bold = true, underline = true, font_size = 18, color = dagda.Color{255, 210, 90, 255}}},
			{start = 6, end = 10, style = {italic = true, font_size = 34, color = dagda.Color{110, 220, 255, 255}}},
			{start = 11, end = 16, style = {bold = true, italic = true, underline = true, font_size = 20, color = dagda.Color{255, 130, 120, 255}}},
		},
		aligns        = {
			{paragraph = 0, align = .Left},
			{paragraph = 1, align = .Right},
		},
	}
	a.styled_list[0] = {
		id               = BODY_ID,
		spans            = a.spans[:],
		paragraph_aligns = a.aligns[:],
	}
}

app_destroy :: proc(a: ^Styled_App) {
	delete(a.text)
	a^ = {}
}

escape_text :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< len(s) {
		switch s[i] {
		case '\n': strings.write_string(&b, "\\n")
		case '\\': strings.write_string(&b, "\\\\")
		case:      strings.write_byte(&b, s[i])
		}
	}
	return strings.to_string(b)
}

app_commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	a := (^Styled_App)(user_data)
	if id != BODY_ID || !utf8.valid_string(new_text) || strings.contains_rune(new_text, '\r') || new_text == a.text {
		return false
	}
	delete(a.text)
	a.text = strings.clone(new_text)
	fmt.printf("COMMIT id=%d text=%s\n", u64(id), escape_text(a.text))
	_ = os.flush(os.stdout)
	return true
}

app_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^Styled_App)(user_data)
	a.elements[0] = {
		info   = {id = BODY_ID, role = "doc.body"},
		kind   = .Label,
		text   = a.text,
		bounds = {x = 20, y = 20, width = 440, height = 180},
	}
	return {size = {width = 480, height = 220}, elements = a.elements[:]}
}

main :: proc() {
	present, weights := false, false
	host_args: [dynamic]string
	for i := 1; i < len(os.args); i += 1 {
		if os.args[i] == "--present" {
			present = true
		} else if os.args[i] == "--weights" {
			weights = true
		} else {
			append(&host_args, os.args[i])
		}
	}
	opts, ok := sdlhost.parse_cli_args(host_args[:])
	if !ok {
		fmt.eprintln("usage: styled-text [--present] [--weights] [--size WxH] [--socket <path>] [--control-stdin]")
		os.exit(2)
	}

	state: Styled_App
	app_init(&state, present)
	defer app_destroy(&state)
	if weights {
		delete(state.text)
		state.text = strings.clone("HHHH\nHHHH\nHHHH\nHHHH")
		state.spans = {
			{start = 5, end = 9, style = {bold = true}},
			{start = 10, end = 14, style = {italic = true}},
			{start = 15, end = 19, style = {bold = true, italic = true}},
		}
		state.styled_list[0].paragraph_aligns = nil
	}

	app := sdlhost.App{
		title        = "Dagda — Styled Text",
		width        = 480,
		height       = 220,
		user_data    = &state,
		canvas       = app_canvas,
		styled_texts = state.styled_list[:],
	}
	if !present {
		app.text_edit = {enabled = true, on_commit = app_commit}
		app.editable_text_targets = state.editable_ids[:]
		app.multiline_text_targets = state.multiline_ids[:]
	}

	fmt.println("READY")
	_ = os.flush(os.stdout)
	if code := sdlhost.run(app, opts); code != 0 {
		os.exit(code)
	}
}
