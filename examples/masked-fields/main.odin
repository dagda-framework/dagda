// masked-fields demonstrates masked password fields (#347):
//   - Bullet-per-grapheme rendering with an app-controlled reveal toggle
//   - Copy and cut disabled; paste allowed
//   - No plain text leaked to driver inspect/tree, accessibility, traces, or dagda verify
//   - macOS secure event input active while the password field has focus
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

TITLE_ID      :: dagda.Object_Id(1)
USER_LABEL_ID :: dagda.Object_Id(2)
USER_FIELD_ID :: dagda.Object_Id(3)
PASS_LABEL_ID :: dagda.Object_Id(4)
PASS_FIELD_ID :: dagda.Object_Id(5)
REVEAL_BTN_ID :: dagda.Object_Id(6)
SUBMIT_BTN_ID :: dagda.Object_Id(7)
STATUS_ID     :: dagda.Object_Id(8)

App_State :: struct {
	username:     string,
	username_buf: [128]u8,
	password:     string,
	password_buf: [128]u8,
	revealed:     bool,
	status:       string,
	status_buf:   [160]u8,
	elements:     [8]dagda.Canvas_Element,
	editable:     [2]dagda.Object_Id,
	masked:       [1]dagda.Masked_Field,
	placeholders: [2]sdlhost.Text_Placeholder,
	toggles:      [1]dagda.Toggle_Button,
	a11y:         [3]sdlhost.Accessibility_Node,
	label_styles: [4]dagda.Label_Style_Entry,
}

copy_into :: proc(dst: []u8, src: string) -> string {
	n := min(len(src), len(dst))
	copy(dst[:n], src[:n])
	return string(dst[:n])
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^App_State)(data)
	s.masked[0] = {id = PASS_FIELD_ID, revealed = s.revealed}
	s.toggles[0] = {id = REVEAL_BTN_ID, state = s.revealed ? dagda.Toggle_State.On : dagda.Toggle_State.Off}
	s.a11y[0] = {id = TITLE_ID, role = .Heading, level = 1}
	s.a11y[1] = {id = USER_FIELD_ID, role = .Text_Field, name = "Username"}
	s.a11y[2] = {id = PASS_FIELD_ID, role = .Text_Field, name = "Password"}
	s.label_styles[0] = {id = TITLE_ID, style = {box = .None, font_size = 24, align = .Left}}
	s.label_styles[1] = {id = USER_LABEL_ID, style = {box = .None, font_size = 16, align = .Left}}
	s.label_styles[2] = {id = PASS_LABEL_ID, style = {box = .None, font_size = 16, align = .Left}}
	s.label_styles[3] = {id = STATUS_ID, style = {box = .None, font_size = 16, align = .Left}}

	s.elements = {
		{info = {id = TITLE_ID, role = "form.title"}, kind = .Label, text = "Sign in", bounds = {24, 16, 552, 36}},
		{info = {id = USER_LABEL_ID, role = "form.user_label"}, kind = .Label, text = "Username", bounds = {24, 62, 552, 24}},
		{info = {id = USER_FIELD_ID, role = "form.username"}, kind = .Label, text = s.username, bounds = {24, 90, 552, 42}},
		{info = {id = PASS_LABEL_ID, role = "form.pass_label"}, kind = .Label, text = "Password", bounds = {24, 144, 552, 24}},
		{info = {id = PASS_FIELD_ID, role = "form.password"}, kind = .Label, text = s.password, bounds = {24, 172, 432, 42}},
		{info = {id = REVEAL_BTN_ID, role = "form.reveal"}, kind = .Button, text = s.revealed ? "Hide" : "Show", bounds = {468, 172, 108, 42}},
		{info = {id = SUBMIT_BTN_ID, role = "form.submit"}, kind = .Button, text = "Sign in", bounds = {24, 228, 160, 42}},
		{info = {id = STATUS_ID, role = "form.status"}, kind = .Label, text = s.status, bounds = {24, 280, 552, 28}},
	}
	return {size = {600, 320}, elements = s.elements[:]}
}

on_commit :: proc(data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	s := (^App_State)(data)
	switch id {
	case USER_FIELD_ID:
		if len(new_text) > len(s.username_buf) {
			return false
		}
		s.username = copy_into(s.username_buf[:], new_text)
		return true
	case PASS_FIELD_ID:
		if len(new_text) > len(s.password_buf) {
			return false
		}
		s.password = copy_into(s.password_buf[:], new_text)
		return true
	}
	return false
}

handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate {
		return false
	}
	s := (^App_State)(data)
	switch id {
	case REVEAL_BTN_ID:
		s.revealed = !s.revealed
		s.status = fmt.bprintf(s.status_buf[:], "Password %s", s.revealed ? "revealed" : "hidden")
		return true
	case SUBMIT_BTN_ID:
		n := dagda.grapheme_count(s.password)
		s.status = fmt.bprintf(s.status_buf[:], "Submitted (length %d)", n)
		return true
	}
	return false
}

keep_focus :: proc(_: rawptr, hit: sdlhost.Hover_Event) -> bool {
	return hit.has_target && hit.target_id == REVEAL_BTN_ID
}

on_ready :: proc(_: rawptr, _: sdlhost.Rebuild_Handle) {
	fmt.println("READY")
	_ = os.flush(os.stdout)
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		os.exit(2)
	}
	state: App_State
	state.status = copy_into(state.status_buf[:], "Ready")
	state.editable = {USER_FIELD_ID, PASS_FIELD_ID}
	state.masked = {{id = PASS_FIELD_ID, revealed = false}}
	state.placeholders = {
		{id = USER_FIELD_ID, text = "Enter username"},
		{id = PASS_FIELD_ID, text = "Enter password"},
	}

	app := sdlhost.App{
		title                    = "Masked Fields",
		width                    = 600,
		height                   = 320,
		user_data                = &state,
		canvas                   = canvas,
		handle                   = handle,
		text_edit                = {enabled = true, on_commit = on_commit},
		editable_text_targets    = state.editable[:],
		masked_fields            = state.masked[:],
		text_placeholders        = state.placeholders[:],
		toggle_buttons           = state.toggles[:],
		accessibility_nodes      = state.a11y[:],
		label_styles             = state.label_styles[:],
		keep_text_focus_on_press = keep_focus,
		on_ready                 = on_ready,
	}
	os.exit(sdlhost.run(app, opts))
}
