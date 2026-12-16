#+test
package controls

import "core:testing"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

table_test_model :: proc() -> Data_Table {
	t: Data_Table
	t.model.multiple, t.model.cell_cursor = true, true
	t.model.rows = {
		row_count = 6, row_height = 20,
		row_id_of = proc(_: rawptr, i: int) -> (dagda.Object_Id, bool) { return dagda.Object_Id(100-i), i >= 0 && i < 6 },
		row_index_of = proc(_: rawptr, id: dagda.Object_Id) -> (int, bool) { return 100-int(id), id >= 95 && id <= 100 },
	}
	append(&t.widths, 50, 40)
	t.containers[0].viewport.height = 40
	return t
}

@(test)
test_table_select :: proc(t: ^testing.T) {
	for mac in ([?]bool{true, false}) {
		table := table_test_model()
		defer table_destroy(&table)
		primary: sdlhost.Key_Mods = mac ? {.GUI} : {.Ctrl}
		table_select(&table, 100, 0, {}, mac)
		table_select(&table, 98, 0, {.Shift}, mac)
		table_select(&table, 99, 0, primary, mac)
		testing.expect(t, table.anchor == 99 && 99 not_in table.info.selected)
		table_select(&table, 97, 1, {.Shift}, mac)
		testing.expect_value(t, 100 in table.info.selected, mac)
		for id in 97 ..= 99 { testing.expect(t, dagda.Object_Id(id) in table.info.selected) }
		table_select(&table, 100, 0, primary + {.Shift}, mac)
		testing.expect_value(t, len(table.info.selected), 4)
	}
}

@(test)
test_table_key :: proc(t: ^testing.T) {
	for mac in ([?]bool{true, false}) {
		table := table_test_model()
		defer table_destroy(&table)
		testing.expect(t, table_key(&table, .Down, {}).kind == .None) // outside host key dispatch
		focus := sdlhost.Focused_Button{focused = true, id = table.info.id}
		testing.expect(t, table_key_for_focus(&table, .Down, {}, mac, sdlhost.Focused_Button{}).kind == .None)
		testing.expect(t, table_key_for_focus(&table, .Down, {}, mac, focus).kind == .Changed)
		mods: sdlhost.Key_Mods = mac ? {.GUI} : {.Ctrl}
		_ = table_key_for_focus(&table, .Down, mods, mac, focus)
		testing.expect_value(t, table.cursor, dagda.Object_Id(99))
		testing.expect_value(t, 99 in table.info.selected, mac)
		testing.expect_value(t, 100 in table.info.selected, !mac)
		if !mac {
			_ = table_key_for_focus(&table, .Space, {.Ctrl}, mac, focus)
			testing.expect(t, 99 in table.info.selected && 100 in table.info.selected)
			_ = table_key_for_focus(&table, .Space, {.Ctrl}, mac, focus)
			testing.expect(t, 99 not_in table.info.selected)
		}
		_ = table_key_for_focus(&table, .PageDown, {.Shift}, mac, focus)
		testing.expect(t, 97 in table.info.selected && 98 in table.info.selected && 99 in table.info.selected)
		_ = table_key_for_focus(&table, .Right, {}, mac, focus)
		testing.expect_value(t, table.cursor_column, 1)
		testing.expect_value(t, table_key_for_focus(&table, .Enter, {}, mac, focus).row, table.cursor)
	}
}

@(test)
test_table_fit_generation_and_refit :: proc(t: ^testing.T) {
	ui: Ui
	testing.expect(t, ui_init(&ui, .Light))
	defer ui_destroy(&ui)
	table := table_test_model()
	defer table_destroy(&table)
	calls := 0
	cols := [?]Table_Column{{id = 10, mode = .Fit}}
	model := table.model
	model.columns = cols[:]
	model.rows.row_lookup_data = &calls
	model.text = proc(data: rawptr, row, col: dagda.Object_Id, buf: []u8) -> string {
		(^int)(data)^ += 1
		return "value"
	}
	build :: proc(ui: ^Ui, table: ^Data_Table, model: Table_Model) {
		ui_begin(ui, {200, 180})
		data_table(ui, table, {id = 1}, {0, 0, 200, 180}, model)
		_ = ui_end(ui)
	}
	build(&ui, &table, model)
	first := calls
	calls = 0
	build(&ui, &table, model)
	testing.expect(t, calls > 0 && first == 2*calls) // fit and render vs render alone
	model.data_generation += 1
	calls = 0
	build(&ui, &table, model)
	testing.expect_value(t, calls, first)
	table.override_width[10] = 200
	table_refit(&table, 10)
	calls = 0
	build(&ui, &table, model)
	testing.expect_value(t, calls, first)
	testing.expect(t, 10 not_in table.override_width)
}
