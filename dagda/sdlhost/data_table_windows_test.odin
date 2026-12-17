#+test
#+build windows
package sdlhost

import "core:testing"
import win "core:sys/windows"

foreign import table_test_oleaut32 "system:OleAut32.lib"
foreign table_test_oleaut32 {
	@(link_name = "SafeArrayGetElement")
	table_array_element :: proc "system" (sa: ^UIA_SAFEARRAY, index: ^i32, value: rawptr) -> win.HRESULT ---
}

@(test)
test_table_uia_roles :: proc(t: ^testing.T) {
	cases := []struct {role: Accessibility_Role, control_type: i32, aria: string} {
		{.Table, 50036, "table"},
		{.Table_Header, 50034, "header"},
		{.Column_Header, 50035, "columnheader"},
		{.Row, 50029, "row"},
		{.Cell, 50029, "cell"},
	}
	for item in cases {
		role := win_a11y_map_role(item.role)
		testing.expect_value(t, win_a11y_control_type(role, {}), item.control_type)
		testing.expect_value(t, win_a11y_aria_role(role, {}), item.aria)
	}

	s := win_a11y_state_create(nil, "Inventory", load_uia = false)
	defer win_a11y_state_teardown(s)
	nodes := []Win_A11y_Node_Input{
		{id = 1, role = .Table, table = {table_id = 1, row_count = 100000, column_count = 1}},
		{id = 2, role = .Table_Header, parent = 1},
		{id = 3, role = .Column_Header, parent = 2, table = {table_id = 1}},
		{id = 4, role = .Row, parent = 1, table = {table_id = 1, row = 90000, selected = true}},
		{id = 5, role = .Cell, parent = 4, table = {table_id = 1, row = 90000}},
	}
	testing.expect(t, win_a11y_update_snapshot(s, "Inventory", nodes, false, 0))
	p := win_a11y_get_or_create_provider_locked(s, 1)
	grid: ^win.IUnknown
	testing.expect_value(t, p.simple.vtbl.GetPatternProvider(&p.simple, UIA_GridPatternId, &grid), UIA_S_OK)
	testing.expect(t, grid == (^win.IUnknown)(&p.grid))
	defer _ = win_Grid_vtbl.Release(&p.grid)
	count: i32
	testing.expect_value(t, win_Grid_vtbl.RowCount(&p.grid, &count), UIA_S_OK)
	testing.expect_value(t, count, 100000)
	testing.expect_value(t, win_Grid_vtbl.ColumnCount(&p.grid, &count), UIA_S_OK)
	testing.expect_value(t, count, 1)
	cell: ^IRawElementProviderSimple
	testing.expect_value(t, win_Grid_vtbl.GetItem(&p.grid, 90000, 0, &cell), UIA_S_OK)
	defer _ = cell.vtbl.Release(cell)
	c := win_a11y_get_or_create_provider_locked(s, 5)
	testing.expect(t, cell == &c.simple)
	row := win_a11y_get_or_create_provider_locked(s, 4)
	parent: ^IRawElementProviderFragment
	testing.expect_value(t, c.fragment.vtbl.Navigate(&c.fragment, .Parent, &parent), UIA_S_OK)
	testing.expect(t, parent == &row.fragment)
	defer _ = parent.vtbl.Release(parent)
	child: ^IRawElementProviderFragment
	testing.expect_value(t, row.fragment.vtbl.Navigate(&row.fragment, .FirstChild, &child), UIA_S_OK)
	testing.expect(t, child == &c.fragment)
	defer _ = child.vtbl.Release(child)
	// Discover every pattern through the COM entry point used by clients.
	patterns := []struct {node: ^Win_A11y_Node_Provider, id: i32, iface: ^Win_Table_Interface}{
		{p, UIA_TablePatternId, &p.table}, {p, UIA_SelectionPatternId, &p.selection},
		{c, UIA_GridItemPatternId, &c.grid_item}, {c, UIA_TableItemPatternId, &c.table_item},
		{row, UIA_SelectionItemPatternId, &row.selection_item},
	}
	for pattern in patterns {
		unk: ^win.IUnknown
		testing.expect_value(t, pattern.node.simple.vtbl.GetPatternProvider(&pattern.node.simple, pattern.id, &unk), UIA_S_OK)
		testing.expect(t, unk == (^win.IUnknown)(pattern.iface))
		if unk != nil { _ = table_release(pattern.iface) }
	}
	header := win_a11y_get_or_create_provider_locked(s, 3)
	group := win_a11y_get_or_create_provider_locked(s, 2)
	header_parent: ^IRawElementProviderFragment
	testing.expect_value(t, header.fragment.vtbl.Navigate(&header.fragment, .Parent, &header_parent), UIA_S_OK)
	testing.expect(t, header_parent == &group.fragment)
	defer if header_parent != nil { _ = header_parent.vtbl.Release(header_parent) }
	selected: win.BOOL
	testing.expect_value(t, win_SelectionItem_vtbl.IsSelected(&row.selection_item, &selected), UIA_S_OK)
	testing.expect(t, bool(selected))
	headers: ^UIA_SAFEARRAY
	testing.expect_value(t, win_Table_vtbl.GetColumnHeaders(&p.table, &headers), UIA_S_OK)
	testing.expect(t, headers != nil)
	defer uia_destroy_provider_array(headers)
	index: i32
	first: ^IRawElementProviderSimple
	testing.expect_value(t, table_array_element(headers, &index, &first), UIA_S_OK)
	testing.expect(t, first == &header.simple)
	defer if first != nil { _ = first.vtbl.Release(first) }
}
