package main

// Fast dev-loop example (#185): combines app state persistence
// (on_save_dev_state / on_restore_dev_state) with host-owned focus and
// caret/selection restoration across `dagda dev` reloads, and supports
// `--timing` / `DAGDA_TIMING=1` startup phase measurements.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

ID_HEADING   :: dagda.Object_Id(1)
ID_COUNT     :: dagda.Object_Id(2)
ID_INCREMENT :: dagda.Object_Id(3)
ID_NOTE      :: dagda.Object_Id(4)

App_State :: struct {
	count:     int,
	note:      string,
	count_buf: [64]u8,
	elements:  [4]dagda.Canvas_Element,
	edit_ids:  [1]dagda.Object_Id,
}

app_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^App_State)(user_data)
	count_text := fmt.bprintf(s.count_buf[:], "Count: %d", s.count)
	vp, ok := sdlhost.current_viewport()
	size := ok ? vp : dagda.Size{420, 240}
	s.elements[0] = {info = {id = ID_HEADING, role = "fast_reload.heading"}, kind = .Label, text = "Fast Reload"}
	s.elements[1] = {info = {id = ID_COUNT, role = "fast_reload.count"}, kind = .Label, text = count_text}
	s.elements[2] = {info = {id = ID_INCREMENT, role = "fast_reload.increment"}, kind = .Button, text = "Increment"}
	s.elements[3] = {info = {id = ID_NOTE, role = "fast_reload.note"}, kind = .Label, text = s.note}
	canvas := dagda.Canvas{size = size, elements = s.elements[:]}
	items := [?]dagda.Layout_Node{
		dagda.layout_element(0, width = dagda.layout_percent(100), height = dagda.layout_fixed(32)),
		dagda.layout_element(1, width = dagda.layout_percent(100), height = dagda.layout_fixed(28)),
		dagda.layout_element(2, width = dagda.layout_percent(100), height = dagda.layout_fixed(36)),
		dagda.layout_element(3, width = dagda.layout_percent(100), height = dagda.layout_fixed(38)),
	}
	root := dagda.layout_column(items[:], gap = 8, padding = dagda.layout_padding_all(16))
	_ = sdlhost.layout_canvas(&canvas, root)
	return canvas
}

app_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	s := (^App_State)(user_data)
	if id == ID_INCREMENT && action == .Activate {
		s.count += 1
		return true
	}
	return false
}

app_commit_text :: proc(user_data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	s := (^App_State)(user_data)
	if id != ID_NOTE {
		return false
	}
	delete(s.note)
	s.note = strings.clone(text)
	return true
}

save_dev_state :: proc(user_data: rawptr, out: ^[dynamic]u8) {
	s := (^App_State)(user_data)
	encoded := fmt.tprintf("%d\n%s", s.count, s.note)
	append(out, ..transmute([]u8)encoded)
}

restore_dev_state :: proc(user_data: rawptr, data: []u8) {
	s := (^App_State)(user_data)
	raw := string(data)
	nl := strings.index_byte(raw, '\n')
	if nl < 0 {
		return
	}
	if n, ok := strconv.parse_int(raw[:nl]); ok {
		s.count = n
	}
	delete(s.note)
	s.note = strings.clone(raw[nl + 1:])
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: fast-reload [--timing] [--socket PATH] [--snap PNG] [--tree JSON]")
		os.exit(2)
	}
	state := App_State{
		note     = strings.clone("Initial note"),
		edit_ids = {ID_NOTE},
	}
	defer delete(state.note)
	app := sdlhost.App{
		title                 = "Dagda — Fast Reload",
		width                 = 420,
		height                = 240,
		user_data             = &state,
		canvas                = app_canvas,
		handle                = app_handle,
		text_edit             = {enabled = true, target_id = ID_NOTE, on_commit = app_commit_text},
		editable_text_targets = state.edit_ids[:],
		on_save_dev_state     = save_dev_state,
		on_restore_dev_state  = restore_dev_state,
	}
	if code := sdlhost.run(app, opts); code != 0 {
		os.exit(code)
	}
}
