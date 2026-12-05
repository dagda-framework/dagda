// chrome-focus demonstrates App.keep_text_focus_on_press: keeping text focus,
// caret, directional selection, and active IME preedit when the user clicks
// app chrome (a bottom status bar containing empty space and an actionable
// button), while clicks outside the opted-in region blur normally and clicks
// in another editable field follow existing field-switch and IME rules.
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

FIELD_1_ID :: dagda.Object_Id(1)
FIELD_2_ID :: dagda.Object_Id(2)
BAR_BTN_ID :: dagda.Object_Id(3)
STATUS_ID  :: dagda.Object_Id(4)

BAR_TOP_Y :: f32(440)

Chrome_App :: struct {
	field1:       string,
	field2:       string,
	rev1:         dagda.Revision,
	rev2:         dagda.Revision,
	clicks:       int,
	editable_ids: [2]dagda.Object_Id,
	status_buf:   [96]u8,
	elements:     [4]dagda.Canvas_Element,
}

app_init :: proc(a: ^Chrome_App, text1, text2: string) {
	a^ = {
		field1       = strings.clone(text1),
		field2       = strings.clone(text2),
		editable_ids = {FIELD_1_ID, FIELD_2_ID},
	}
}

app_destroy :: proc(a: ^Chrome_App) {
	delete(a.field1)
	delete(a.field2)
	a^ = {}
}

escape_text :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< len(s) {
		switch s[i] {
		case '\n': strings.write_string(&b, "\\n")
		case '\r': strings.write_string(&b, "\\r")
		case '\\': strings.write_string(&b, "\\\\")
		case:      strings.write_byte(&b, s[i])
		}
	}
	return strings.to_string(b)
}

app_commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	a := (^Chrome_App)(user_data)
	if !dagda.valid_single_line(new_text) {
		return false
	}
	switch id {
	case FIELD_1_ID:
		if new_text == a.field1 { return false }
		delete(a.field1)
		a.field1 = strings.clone(new_text)
		a.rev1 += 1
		fmt.printf("COMMIT id=%d rev=%d text=%s\n", u64(id), u64(a.rev1), escape_text(a.field1))
		_ = os.flush(os.stdout)
		return true
	case FIELD_2_ID:
		if new_text == a.field2 { return false }
		delete(a.field2)
		a.field2 = strings.clone(new_text)
		a.rev2 += 1
		fmt.printf("COMMIT id=%d rev=%d text=%s\n", u64(id), u64(a.rev2), escape_text(a.field2))
		_ = os.flush(os.stdout)
		return true
	}
	return false
}

app_action :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	a := (^Chrome_App)(user_data)
	if id == BAR_BTN_ID && action == .Activate {
		a.clicks += 1
		fmt.printf("ACTIVATE id=%d origin=%v\n", u64(id), sdlhost.current_action_origin())
		_ = os.flush(os.stdout)
		return true
	}
	return false
}

app_composition :: proc(user_data: rawptr, id: dagda.Object_Id, composing: bool) {
	_ = user_data
	fmt.printf("COMPOSITION id=%d composing=%v\n", u64(id), composing)
	_ = os.flush(os.stdout)
}

// App-owned chrome region policy: keep text focus when pressing anywhere inside
// the bottom status bar (y >= BAR_TOP_Y), whether on empty bar space or on its
// actionable button.
app_keep_focus :: proc(user_data: rawptr, hit: sdlhost.Hover_Event) -> bool {
	_ = user_data
	keep := hit.point.y >= BAR_TOP_Y
	fmt.printf("KEEP_FOCUS has_target=%v target=%d keep=%v\n", hit.has_target, u64(hit.target_id), keep)
	_ = os.flush(os.stdout)
	return keep
}

app_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^Chrome_App)(user_data)
	status := fmt.bprintf(a.status_buf[:], "Status bar (clicks=%d)", a.clicks)
	a.elements = {
		{info = {id = FIELD_1_ID, role = "field.primary"}, kind = .Label, text = a.field1, bounds = {x = 80, y = 60, width = 800, height = 64}},
		{info = {id = FIELD_2_ID, role = "field.secondary"}, kind = .Label, text = a.field2, bounds = {x = 80, y = 160, width = 800, height = 64}},
		// Status-bar chrome region: y >= 440. Left side is empty space (x=80..360),
		// middle is status label, right side is an actionable button.
		{info = {id = STATUS_ID, role = "bar.status"}, kind = .Label, text = status, bounds = {x = 380, y = 456, width = 300, height = 56}},
		{info = {id = BAR_BTN_ID, role = "bar.action"}, kind = .Button, text = "Toggle", bounds = {x = 720, y = 456, width = 160, height = 56}},
	}
	return {size = {width = 960, height = 540}, elements = a.elements[:]}
}

main :: proc() {
	text1 := "abcd"
	text2 := "second"
	host_args: [dynamic]string
	for i := 1; i < len(os.args); i += 1 {
		switch {
		case os.args[i] == "--text1" && i + 1 < len(os.args):
			i += 1
			text1 = os.args[i]
		case os.args[i] == "--text2" && i + 1 < len(os.args):
			i += 1
			text2 = os.args[i]
		case:
			append(&host_args, os.args[i])
		}
	}
	opts, ok := sdlhost.parse_cli_args(host_args[:])
	if !ok {
		fmt.eprintln("usage: chrome-focus [--text1 <text>] [--text2 <text>] [--size WxH] [--socket <path>] [--control-stdin]")
		os.exit(2)
	}

	state: Chrome_App
	app_init(&state, text1, text2)
	defer app_destroy(&state)

	app := sdlhost.App{
		title                    = "Dagda — Chrome Focus",
		width                    = 960,
		height                   = 540,
		user_data                = &state,
		canvas                   = app_canvas,
		handle                   = app_action,
		text_edit                = {enabled = true, on_commit = app_commit},
		editable_text_targets    = state.editable_ids[:],
		on_composition           = app_composition,
		keep_text_focus_on_press = app_keep_focus,
	}
	fmt.println("READY")
	_ = os.flush(os.stdout)
	if code := sdlhost.run(app, opts); code != 0 {
		os.exit(code)
	}
}
