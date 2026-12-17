package main

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/controls"
import "dagda:dagda/sdlhost"

COUNT :: 100_000
FILES :: 1
NAME :: 11
SIZE :: 12
NOTE :: 13
FLAG :: 14
BASE :: 1_000_000

File :: struct {
	id: dagda.Object_Id,
	kib: int,
	note: string,
	flagged: bool,
}

App :: struct {
	ui: controls.Ui,
	table: controls.Data_Table,
	files: []File,
	order: []dagda.Object_Id,
	position: []int,
	columns: [4]controls.Table_Column,
	opened: dagda.Object_Id,
	edit_context: [1]sdlhost.Key_Context,
	actions: [1]dagda.Named_Action,
	status: [128]u8,
}

row_id :: proc(data: rawptr, i: int) -> (dagda.Object_Id, bool) {
	s := (^App)(data)
	if i < 0 || i >= len(s.order) { return 0, false }
	return s.order[i], true
}

row_index :: proc(data: rawptr, id: dagda.Object_Id) -> (int, bool) {
	s := (^App)(data)
	if id < BASE || u64(id) - BASE >= u64(len(s.files)) { return 0, false }
	return s.position[int(id) - BASE], true
}

value :: proc(data: rawptr, row, col: dagda.Object_Id, buf: []u8) -> string {
	f := (^App)(data).files[int(row) - BASE]
	switch col {
	case NAME: return fmt.bprintf(buf, "Archive-%06d", int(f.id) - BASE)
	case SIZE: return fmt.bprintf(buf, "%d KiB", f.kib)
	case NOTE: return f.note
	}
	return ""
}

// A narrow usage bar below the right-aligned size. Its control-relative ID
// and scroll membership follow the cell through sorting and virtualisation.
build_cell :: proc(data: rawptr, ui: ^controls.Ui, row, col, cell: dagda.Object_Id, r: dagda.Rect) {
	if col == FLAG {
		flagged := (^App)(data).files[int(row) - BASE].flagged
		controls.checkbox(ui, {id = controls.part_id(cell, 0), role = "files.flag"}, r, "Flag", flagged ? .On : .Off)
	} else if col == SIZE {
		f := (^App)(data).files[int(row) - BASE]
		controls.panel(ui, controls.part_id(cell, 0), {r.x + 4, r.y + r.height - 4, (r.width - 8) * min(1, f32(f.kib) / 4096), 3}, "table.usage")
	}
}

build :: proc(data: rawptr) -> dagda.Canvas {
	s := (^App)(data)
	size, _ := sdlhost.current_viewport()
	controls.ui_begin(&s.ui, size)
	status := fmt.bprintf(s.status[:], "Files   /   %d records", len(s.order))
	if s.opened != 0 { status = fmt.bprintf(s.status[:], "Opened Archive-%06d", int(s.opened) - BASE) }
	controls.label(&s.ui, {id = 2, role = "files.status"}, {16, 8, max(0, size.width - 168), 32}, status, .Title)
	controls.data_table(&s.ui, &s.table, {id = FILES, role = "files.table"}, {16, 48, max(1, size.width - 32), max(48, size.height - 64)}, {
		rows = {row_count = len(s.order), row_height = 32, row_lookup_data = s, row_id_of = row_id, row_index_of = row_index},
		columns = s.columns[:], text = value, build_cell = build_cell, multiple = true, cell_cursor = true,
	})
	controls.button(&s.ui, {id = 3, role = "files.open"}, {max(16, size.width - 128), 8, 112, 32}, "Open file")
	s.edit_context[0] = {id = s.ui.reserved_id, name = "note"}
	if s.table.editing { s.edit_context[0].id = s.table.editor_id }
	return controls.ui_end(&s.ui)
}

less :: proc(a, b: dagda.Object_Id, data: rawptr) -> bool {
	s := (^App)(data)
	left, right := s.files[int(a) - BASE], s.files[int(b) - BASE]
	if s.table.info.sort == .Descending { left, right = right, left }
	switch s.table.info.sort_column {
	case SIZE: if left.kib != right.kib { return left.kib < right.kib }
	case FLAG: if left.flagged != right.flagged { return !left.flagged }
	case NOTE: if left.note != right.note { return left.note < right.note }
	}
	return left.id < right.id
}

sort_rows :: proc(s: ^App) {
	slice.sort_by_with_data(s.order, less, s)
	for id, i in s.order { s.position[int(id) - BASE] = i }
}

apply :: proc(s: ^App, ev: controls.Table_Event) -> bool {
	switch ev.kind {
	case .None: return false
	case .Sort:
		s.table.info.sort_column = ev.column
		s.table.info.sort = ev.descending ? .Descending : .Ascending
		sort_rows(s)
	case .Activate: s.opened = ev.row
	case .Changed:
	}
	return true
}

handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	s := (^App)(data)
	if id == 3 && action == .Activate && s.table.has_cursor {
		return apply(s, {kind = .Activate, row = s.table.cursor})
	}
	if part, ok := s.table.hits[id]; ok && part.kind == .Part && s.columns[part.column].id == FLAG && action == .Activate {
		file := &s.files[int(part.row) - BASE]
		file.flagged = !file.flagged
		return true
	}
	return action == .Activate && apply(s, controls.table_activate(&s.table, id))
}

key :: proc(data: rawptr, k: sdlhost.Key, mods: sdlhost.Key_Mods, repeat: bool) -> bool {
	s := (^App)(data)
	return apply(s, controls.table_key(&s.table, k, mods))
}

pointer :: proc(data: rawptr, ev: sdlhost.Pointer_Event) -> bool {
	return controls.table_pointer(&(^App)(data).table, ev)
}

hover :: proc(data: rawptr, ev: sdlhost.Hover_Change) -> bool {
	return controls.table_hover(&(^App)(data).table, ev)
}

claim_modified :: proc(data: rawptr, hit: sdlhost.Hover_Event, mods: sdlhost.Key_Mods) -> bool {
	s := (^App)(data)
	when ODIN_OS == .Darwin { primary := .GUI in mods } else { primary := .Ctrl in mods }
	return s.table.editing && hit.target_id == s.table.editor_id && (primary || .Shift in mods)
}

focus_changed :: proc(data: rawptr, ev: sdlhost.Focus_Change) -> bool {
	return controls.table_focus_changed(&(^App)(data).table, ev)
}

finish_edit :: proc(data: rawptr, inv: sdlhost.Action_Invocation) -> bool {
	s := (^App)(data)
	if inv.name != "note.finish" || !s.table.editing { return false }
	s.table.editing = false
	_ = sdlhost.request_focus(s.table.info.id)
	return true
}

commit :: proc(data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	s := (^App)(data)
	if !s.table.editing || id != s.table.editor_id { return false }
	f := &s.files[int(s.table.cursor) - BASE]
	next := strings.clone(text)
	delete(f.note)
	f.note = next
	if s.table.info.sort_column == NOTE { sort_rows(s) }
	return true
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok { os.exit(2) }
	s: App
	s.files = make([]File, COUNT)
	s.order = make([]dagda.Object_Id, COUNT)
	s.position = make([]int, COUNT)
	next_id := dagda.Object_Id(BASE)
	for &f, i in s.files {
		f.id = next_id
		next_id += 1
		f.kib = (i * 7919)%4096 + 1
		if i == 500 { f.kib = 2_000_000_000 } // an outlier outside the initial fit window
		pos := COUNT - 1 - i
		s.order[pos], s.position[i] = f.id, pos
	}
	s.columns = {
		{id = NAME, title = "File name", mode = .Flex, width = 220},
		{id = SIZE, title = "Size", mode = .Fit, align = .Right},
		{id = NOTE, title = "Notes", width = 180, editable = true},
		{id = FLAG, title = "Flag", width = 100},
	}
	ok = controls.ui_init(&s.ui, .Light)
	if !ok { os.exit(1) }
	s.actions[0] = {name = "note.finish", label = "Finish editing note"}
	app := sdlhost.App{
		title = "File inventory", width = 720, height = 440, user_data = &s, canvas = build, handle = handle,
		claim_modified_press = claim_modified, on_pointer = pointer, on_key = key, on_focus_change = focus_changed, on_hover_change = hover, text_edit = {on_commit = commit},
		actions = s.actions[:], on_action = finish_edit, key_contexts = s.edit_context[:],
		keymap = `{"bindings":[{"keys":"enter","action":"note.finish","context":"note"},{"keys":"escape","action":"note.finish","context":"note"}]}`,
		scroll_containers = s.table.containers[:], data_tables = ([^]dagda.Data_Table_Info)(&s.table.info)[:1],
	}
	controls.attach(&s.ui, &app)
	code := sdlhost.run(app, opts)
	controls.table_destroy(&s.table)
	controls.ui_destroy(&s.ui)
	for f in s.files { delete(f.note) }
	delete(s.files)
	delete(s.order)
	delete(s.position)
	os.exit(code)
}
