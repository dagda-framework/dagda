package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/driver"
import "dagda:dagda/sdlhost"

TITLE_ID :: dagda.Object_Id(10)
AGENT_STATUS_ID :: dagda.Object_Id(20)
APPLY_BTN_ID :: dagda.Object_Id(30)

State :: struct {
	title:        string,
	title_buf:    [128]u8,
	revision:     dagda.Revision,
	agent_count:  int,
	status_buf:   [64]u8,
	elements:     [3]dagda.Canvas_Element,
	edits:        [1]dagda.Advertised_Edit,
	grants:       [2]driver.Token_Grant,
	allowed_edit: [1]string,
}

build_canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^State)(data)
	status := fmt.bprintf(s.status_buf[:], "Agents connected: %d", s.agent_count)
	s.elements = {
		{info = {id = TITLE_ID, role = "doc.title"}, kind = .Label, text = s.title, bounds = {20, 20, 440, 36}},
		{info = {id = AGENT_STATUS_ID, role = "agent.status"}, kind = .Label, text = status, bounds = {20, 72, 440, 28}},
		{info = {id = APPLY_BTN_ID, role = "doc.apply"}, kind = .Button, text = "Apply", bounds = {20, 116, 120, 34}},
	}
	return {size = {480, 180}, elements = s.elements[:]}
}

on_edit :: proc(data: rawptr, target: dagda.Action_Target, edit: string, arg: dagda.Edit_Argument) -> dagda.Edit_Result {
	s := (^State)(data)
	if target.id != TITLE_ID || edit != "set_title" || arg.kind != .Text {
		return .Not_Handled
	}
	if len(arg.text) > len(s.title_buf) {
		return .Wrong_Argument
	}
	copy(s.title_buf[:], arg.text)
	s.title = string(s.title_buf[:len(arg.text)])
	s.revision += 1
	return .Applied
}

revision_of :: proc(data: rawptr, id: dagda.Object_Id) -> (dagda.Revision, bool) {
	s := (^State)(data)
	if id == TITLE_ID {
		return s.revision, true
	}
	return 0, false
}

on_clients :: proc(data: rawptr, count: int) -> bool {
	s := (^State)(data)
	if s.agent_count != count {
		s.agent_count = count
		return true
	}
	return false
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: driver-permissions [--socket PATH] [--auth-token-file PATH] [--control-stdin]")
		os.exit(2)
	}

	st := State{
		revision     = 1,
		edits        = {{object_id = TITLE_ID, edit = "set_title", argument = .Text}},
		allowed_edit = {"doc.title"},
	}
	n := copy(st.title_buf[:], "Initial Title")
	st.title = string(st.title_buf[:n])

	// Optional env-configured tokens for scoped clients alongside the per-launch token file.
	edit_token, has_edit_tok := os.lookup_env_alloc("DAGDA_EDIT_TOKEN", context.allocator)
	preview_token, has_prev_tok := os.lookup_env_alloc("DAGDA_PREVIEW_TOKEN", context.allocator)

	grant_count := 0
	if has_edit_tok && len(edit_token) > 0 {
		st.grants[grant_count] = {token = edit_token, scopes = {.Inspect, .Edit}}
		grant_count += 1
	}
	if has_prev_tok && len(preview_token) > 0 {
		st.grants[grant_count] = {token = preview_token, scopes = {.Inspect, .Preview}}
		grant_count += 1
	}

	app := sdlhost.App{
		title            = "Driver Permissions",
		width            = 480,
		height           = 180,
		user_data        = &st,
		canvas           = build_canvas,
		edits             = {
			edits       = st.edits[:],
			handler     = on_edit,
			user_data   = &st,
			revision_of = revision_of,
		},
		driver_policy    = {
			enabled            = true,
			tokens             = st.grants[:grant_count],
			token_file_scopes  = {.Inspect},
			allowed_edit_roles = st.allowed_edit[:],
		},
		on_driver_clients = on_clients,
	}
	code := sdlhost.run(app, opts)
	if has_edit_tok { delete(edit_token) }
	if has_prev_tok { delete(preview_token) }
	os.exit(code)
}
