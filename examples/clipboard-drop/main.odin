package main

import "core:fmt"
import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

ID_FIELD  :: dagda.Object_Id(1)
ID_PASTE  :: dagda.Object_Id(2)
ID_STATUS :: dagda.Object_Id(3)
ID_ZONE   :: dagda.Object_Id(10)

App_State :: struct {
	field_text:   string,
	status_text:  string,
	editable_ids: [1]dagda.Object_Id,
	elements:     [4]dagda.Canvas_Element,
}

bytes_hex :: proc(data: []u8) -> string {
	b := strings.builder_make(context.temp_allocator)
	for c in data {
		fmt.sbprintf(&b, "%02x", c)
	}
	return strings.to_string(b)
}

build_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^App_State)(user_data)
	s.elements = {
		{info = {id = ID_FIELD, role = "editor.title"}, kind = .Label, text = s.field_text, bounds = {20, 20, 320, 40}},
		{info = {id = ID_PASTE, role = "cmd.paste"}, kind = .Button, text = "Paste", bounds = {360, 20, 100, 40}},
		{info = {id = ID_ZONE, role = "drop.zone"}, kind = .Rectangle, bounds = {20, 80, 440, 140}},
		{info = {id = ID_STATUS, role = "status.text"}, kind = .Label, text = s.status_text, bounds = {20, 236, 440, 44}},
	}
	return {size = {480, 300}, elements = s.elements[:]}
}

on_commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	s := (^App_State)(user_data)
	if id != ID_FIELD || !dagda.valid_single_line(new_text) {
		return false
	}
	delete(s.field_text)
	s.field_text = strings.clone(new_text)
	fmt.printfln("TEXT_COMMIT %s", s.field_text)
	_ = os.flush(os.stdout)
	return true
}

paste_image_from_clipboard :: proc(s: ^App_State) -> bool {
	has_png := sdlhost.has_clipboard_data(sdlhost.MIME_IMAGE_PNG)
	has_jpeg := sdlhost.has_clipboard_data(sdlhost.MIME_IMAGE_JPEG)
	has_missing := sdlhost.has_clipboard_data("image/webp")

	mime := ""
	if has_png {
		mime = sdlhost.MIME_IMAGE_PNG
	} else if has_jpeg {
		mime = sdlhost.MIME_IMAGE_JPEG
	} else {
		fmt.printfln("PASTE_EMPTY has_png=%v has_jpeg=%v has_missing=%v", has_png, has_jpeg, has_missing)
		_ = os.flush(os.stdout)
		return false
	}

	raw, ok := sdlhost.clipboard_data(mime)
	if !ok {
		return false
	}
	defer delete(raw)

	delete(s.status_text)
	s.status_text = fmt.aprintf("Pasted %s (%d bytes)", mime, len(raw))
	fmt.printfln("PASTE mime=%s len=%d hex=%s has_png=%v has_jpeg=%v has_missing=%v",
		mime, len(raw), bytes_hex(raw), has_png, has_jpeg, has_missing)
	_ = os.flush(os.stdout)
	return true
}

on_paste :: proc(user_data: rawptr) -> bool {
	return paste_image_from_clipboard((^App_State)(user_data))
}

on_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	s := (^App_State)(user_data)
	if id == ID_PASTE && action == .Activate {
		if sdlhost.current_text_command_state().has_field {
			return sdlhost.invoke_text_command(.Paste)
		}
		return paste_image_from_clipboard(s)
	}
	return false
}

on_drop_hover :: proc(user_data: rawptr, ev: sdlhost.Drop_Hover_Event) -> bool {
	_ = user_data
	fmt.printfln("HOVER phase=%v target=%d has_target=%v in_canvas=%v point=%.2f,%.2f",
		ev.phase, u64(ev.target_id), ev.has_target, ev.in_canvas, ev.point.x, ev.point.y)
	_ = os.flush(os.stdout)
	return false
}

on_file_drop :: proc(user_data: rawptr, ev: sdlhost.File_Drop_Event) -> bool {
	s := (^App_State)(user_data)
	path := len(ev.paths) > 0 ? ev.paths[0] : ""
	delete(s.status_text)
	s.status_text = fmt.aprintf("Dropped on %d: %s", u64(ev.target_id), path)
	fmt.printfln("DROP count=%d target=%d has_target=%v in_canvas=%v point=%.2f,%.2f path=%s",
		len(ev.paths), u64(ev.target_id), ev.has_target, ev.in_canvas, ev.point.x, ev.point.y, path)
	_ = os.flush(os.stdout)
	return true
}

on_ready :: proc(user_data: rawptr, handle: sdlhost.Rebuild_Handle) {
	_ = user_data
	_ = handle
	fmt.println("READY")
	_ = os.flush(os.stdout)
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: clipboard-drop [--socket <path>] [--control-stdin]")
		os.exit(2)
	}
	state := App_State{
		field_text   = strings.clone("Init"),
		status_text  = strings.clone("Ready"),
		editable_ids = {ID_FIELD},
	}
	defer {
		delete(state.field_text)
		delete(state.status_text)
	}
	code := sdlhost.run({
		title                 = "Dagda — Clipboard & Drop",
		width                 = 480,
		height                = 300,
		user_data             = &state,
		canvas                = build_canvas,
		handle                = on_handle,
		on_paste              = on_paste,
		on_drop_hover         = on_drop_hover,
		on_file_drop          = on_file_drop,
		on_ready              = on_ready,
		text_edit             = {enabled = true, on_commit = on_commit},
		editable_text_targets = state.editable_ids[:],
	}, opts)
	if code != 0 {
		os.exit(code)
	}
}
