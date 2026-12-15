// label-selection shows opt-in text selection and copy on read-only labels
// (#341): styled messages and a code block that people can drag across,
// double-click (word), triple-click (paragraph), extend with Shift+click and
// Shift+arrows, and copy via Primary+C or the context menu. A non-selectable
// heading and timestamp sit alongside them and stay inert.
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:unicode/utf8"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

HEADING_ID   :: dagda.Object_Id(1)
MSG_FIRST_ID :: dagda.Object_Id(10)
TIMESTAMP_ID :: dagda.Object_Id(11)
MSG_SEC_ID   :: dagda.Object_Id(12)
CODE_ID      :: dagda.Object_Id(13)
PASTE_ID     :: dagda.Object_Id(20)
CLEAR_ID     :: dagda.Object_Id(21)

MSG_FIRST_TEXT :: "Hello world from Dagda.\nSecond paragraph in message one."
TIMESTAMP_TEXT :: "10:42 AM"
MSG_SEC_TEXT   :: "Deploy finished cleanly at noon."
CODE_TEXT      :: "func main() {\n    return 0\n}"

PALETTE_SELECTION :: dagda.Color{58, 122, 214, 255}

Demo_App :: struct {
	paste_text:   string,
	elements:     [7]dagda.Canvas_Element,
	selectable:   [3]dagda.Object_Id,
	editable:     [1]dagda.Object_Id,
	multiline:    [1]dagda.Object_Id,
	wrap:         [3]dagda.Object_Id,
	first_spans:  [1]dagda.Text_Style_Span,
	styled:       [1]dagda.Styled_Text_Entry,
	label_styles: [5]dagda.Label_Style_Entry,
	a11y:         [4]sdlhost.Accessibility_Node,
	palette:      dagda.Palette,
}

demo_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^Demo_App)(user_data)
	a.elements = {
		{info = {id = HEADING_ID, role = "doc.heading"}, kind = .Label, text = "Channel Notes", bounds = {20, 12, 560, 32}},
		{info = {id = MSG_FIRST_ID, role = "msg.first"}, kind = .Label, text = MSG_FIRST_TEXT, bounds = {20, 52, 560, 76}},
		{info = {id = TIMESTAMP_ID, role = "msg.timestamp"}, kind = .Label, text = TIMESTAMP_TEXT, bounds = {20, 134, 560, 24}},
		{info = {id = MSG_SEC_ID, role = "msg.second"}, kind = .Label, text = MSG_SEC_TEXT, bounds = {20, 164, 560, 44}},
		{info = {id = CODE_ID, role = "msg.code"}, kind = .Label, text = CODE_TEXT, bounds = {20, 216, 560, 88}},
		{info = {id = PASTE_ID, role = "paste.box"}, kind = .Label, text = a.paste_text, bounds = {20, 314, 460, 74}},
		{info = {id = CLEAR_ID, role = "paste.clear"}, kind = .Button, text = "Clear", bounds = {490, 314, 90, 40}},
	}
	return {size = {600, 404}, elements = a.elements[:]}
}

demo_commit :: proc(user_data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	a := (^Demo_App)(user_data)
	if id != PASTE_ID || !utf8.valid_string(text) {
		return false
	}
	delete(a.paste_text)
	a.paste_text = strings.clone(text)
	return true
}

demo_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	a := (^Demo_App)(user_data)
	if id == CLEAR_ID && action == .Activate {
		delete(a.paste_text)
		a.paste_text = strings.clone("")
		return true
	}
	return false
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: label-selection [--size WxH] [--socket <path>] [--control-stdin]")
		os.exit(2)
	}
	state := Demo_App{
		paste_text = strings.clone(""),
		selectable = {MSG_FIRST_ID, MSG_SEC_ID, CODE_ID},
		editable   = {PASTE_ID},
		multiline  = {PASTE_ID},
		wrap       = {MSG_FIRST_ID, MSG_SEC_ID, CODE_ID},
		first_spans = {
			// "Dagda" in bytes 17..22 styled bold + accent colour.
			{start = 17, end = 22, style = {bold = true, color = dagda.Color{130, 210, 255, 255}}},
		},
		label_styles = {
			{id = HEADING_ID, style = {box = .None, align = .Left, valign = .Middle, font_size = 22}},
			{id = MSG_FIRST_ID, style = {align = .Left, valign = .Top, font_size = 18}},
			{id = TIMESTAMP_ID, style = {box = .None, align = .Left, valign = .Middle, font_size = 13, color = dagda.Color{150, 160, 178, 255}}},
			{id = MSG_SEC_ID, style = {align = .Left, valign = .Middle, font_size = 18}},
			{id = CODE_ID, style = {align = .Left, valign = .Top, font_size = 16}},
		},
		a11y = {
			{id = HEADING_ID, role = .Heading, level = 1},
			{id = MSG_FIRST_ID, name = "First message"},
			{id = MSG_SEC_ID, name = "Second message"},
			{id = PASTE_ID, name = "Paste box"},
		},
		palette = {
			field_selection = PALETTE_SELECTION,
		},
	}
	state.styled[0] = {id = MSG_FIRST_ID, spans = state.first_spans[:]}
	defer delete(state.paste_text)

	app := sdlhost.App{
		title                   = "Dagda — Label Selection",
		width                   = 600,
		height                  = 404,
		user_data               = &state,
		canvas                  = demo_canvas,
		handle                  = demo_handle,
		text_edit               = {enabled = true, on_commit = demo_commit},
		editable_text_targets   = state.editable[:],
		multiline_text_targets  = state.multiline[:],
		wrap_text_targets       = state.wrap[:],
		styled_texts            = state.styled[:],
		label_styles            = state.label_styles[:],
		selectable_text_targets = state.selectable[:],
		accessibility_nodes     = state.a11y[:],
		palette                 = &state.palette,
	}
	fmt.println("READY")
	_ = os.flush(os.stdout)
	if code := sdlhost.run(app, opts); code != 0 {
		os.exit(code)
	}
}
