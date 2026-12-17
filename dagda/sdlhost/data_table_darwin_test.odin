#+test
#+build darwin
package sdlhost

import "core:testing"
import "base:intrinsics"
import "dagda:dagda"
import objc "core:sys/darwin/ObjectiveC"
import NS "core:sys/darwin/Foundation"

@(test)
test_table_ax_roles :: proc(t: ^testing.T) {
	cases := []struct {role: Accessibility_Role, ax: ^NS.String} {
		{.Table, NS.AT("AXTable")},
		{.Column_Header, NS.AT("AXButton")},
		{.Row, NS.AT("AXRow")},
		{.Cell, NS.AT("AXCell")},
	}
	for item in cases {
		n := A11y_Model_Node{key={kind=.Element}, node={role=item.role}}
		testing.expect(t, ns_equal(role_string(mac_role(&n)), (^NS.Object)(item.ax)))
	}

	h: Host
	h.frame.elements = []dagda.Resolved_Element{
		{info = {id = 1}}, {info = {id = 2}}, {info = {id = 3}}, {info = {id = 4}}, {info = {id = 5}}, {info = {id = 6}},
	}
	h.app.accessibility_nodes = []Accessibility_Node{
		{id = 1, role = .Table, table = {table_id = 1, row_count = 100000, column_count = 1}},
		{id = 2, role = .Table_Header, parent = 1},
		{id = 3, role = .Column_Header, parent = 2, table = {table_id = 1}},
		{id = 4, role = .Row, parent = 1, table = {row = 90000, selected = true}},
		{id = 5, role = .Cell, parent = 4, table = {row = 90000, column = 0}},
		{id = 6, role = .Row, parent = 1, table = {row = 90001}},
	}
	st := &h.a11y
	_ = a11y_model_update(&h, &st.model)
	defer a11y_model_destroy(&st.model)
	defer delete(st.elements)
	for &n in st.model.nodes { st.elements[n.key] = role_string(mac_role(&n)) }
	table := a11y_model_find(&st.model, {1, .Element})
	row := a11y_model_find(&st.model, {4, .Element})
	cell := a11y_model_find(&st.model, {5, .Element})
	testing.expect_value(t, ax_table_number(table, objc.sel_registerName("accessibilityRowCount")), 100000)
	testing.expect_value(t, ax_table_number(table, objc.sel_registerName("accessibilityColumnCount")), 1)
	testing.expect_value(t, row.parent, table.key)
	testing.expect_value(t, cell.parent, row.key)
	testing.expect(t, row.table.selected && row.table.row == cell.table.row)
	testing.expect_value(t, ax_table_number(row, objc.sel_registerName("accessibilityIndex")), 90000)
	testing.expect_value(t, ax_cell_range(cell, objc.sel_registerName("accessibilityRowIndexRange")), NS.Range{90000, 1})
	testing.expect_value(t, ax_cell_range(cell, objc.sel_registerName("accessibilityColumnIndexRange")), NS.Range{0, 1})
	for selected in ([?]bool{false, true}) {
		rows := ax_table_members(st, table, false, selected)
		testing.expect_value(t, intrinsics.objc_send(int, rows, "count"), selected ? 1 : 2)
		testing.expect(t, ns_equal(intrinsics.objc_send(^NS.Object, rows, "firstObject"), st.elements[row.key]))
	}
	cols := ax_table_members(st, table, true, false)
	testing.expect_value(t, intrinsics.objc_send(int, cols, "count"), 1)
	testing.expect(t, ns_equal(intrinsics.objc_send(^NS.Object, cols, "firstObject"), (^NS.Object)(NS.AT("AXColumn"))))
	header := a11y_model_find(&st.model, {3, .Element})
	testing.expect_value(t, header.parent, A11y_Key{2, .Element})
}
