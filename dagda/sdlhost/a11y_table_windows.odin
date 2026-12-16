#+build windows
package sdlhost

import "base:runtime"
import "core:sync"
import win "core:sys/windows"
import "dagda:dagda"

// Each interface has its own SDK-ordered vtable and delegates IUnknown to
// the node provider. Calls acquire the same snapshot lock as fragment navigation.
Win_Table_Interface :: struct {
	vtbl: rawptr,
	owner: ^Win_A11y_Node_Provider,
}

Win_Table_Unknown :: struct {
	QueryInterface: proc "system" (this: ^Win_Table_Interface, iid: win.REFIID, result: ^rawptr) -> win.HRESULT,
	AddRef: proc "system" (this: ^Win_Table_Interface) -> win.ULONG,
	Release: proc "system" (this: ^Win_Table_Interface) -> win.ULONG,
}

table_qi :: proc "system" (this: ^Win_Table_Interface, iid: win.REFIID, result: ^rawptr) -> win.HRESULT {
	context = runtime.default_context()
	return node_qi_impl(this.owner, iid, result)
}
table_ref :: proc "system" (this: ^Win_Table_Interface) -> win.ULONG {
	return node_add_ref_impl(this.owner)
}
table_release :: proc "system" (this: ^Win_Table_Interface) -> win.ULONG {
	context = runtime.default_context()
	return node_release_impl(this.owner)
}

IID_IGridProvider := win.IID{0xb17d6187, 0x0907, 0x464b, {0xa1, 0x68, 0x0e, 0xf1, 0x7a, 0x15, 0x72, 0xb1}}
UIA_GridPatternId :: i32(10006)
Win_Grid_VTable :: struct {
	using unknown: Win_Table_Unknown,
	GetItem: proc "system" (this: ^Win_Table_Interface, row, column: i32, result: ^^IRawElementProviderSimple) -> win.HRESULT,
	RowCount: proc "system" (this: ^Win_Table_Interface, result: ^i32) -> win.HRESULT,
	ColumnCount: proc "system" (this: ^Win_Table_Interface, result: ^i32) -> win.HRESULT,
}
win_Grid_vtbl := Win_Grid_VTable{
	unknown = {table_qi, table_ref, table_release},
	GetItem = uia_table_item,
	RowCount = uia_table_row_count,
	ColumnCount = uia_table_column_count,
}

IID_IGridItemProvider := win.IID{0xd02541f1, 0xfb81, 0x4d64, {0xae, 0x32, 0xf5, 0x20, 0xf8, 0xa6, 0xdb, 0xd1}}
UIA_GridItemPatternId :: i32(10007)
Win_GridItem_VTable :: struct {
	using unknown: Win_Table_Unknown,
	Row: proc "system" (this: ^Win_Table_Interface, result: ^i32) -> win.HRESULT,
	Column: proc "system" (this: ^Win_Table_Interface, result: ^i32) -> win.HRESULT,
	RowSpan: proc "system" (this: ^Win_Table_Interface, result: ^i32) -> win.HRESULT,
	ColumnSpan: proc "system" (this: ^Win_Table_Interface, result: ^i32) -> win.HRESULT,
	ContainingGrid: proc "system" (this: ^Win_Table_Interface, result: ^^IRawElementProviderSimple) -> win.HRESULT,
}
win_GridItem_vtbl := Win_GridItem_VTable{
	unknown = {table_qi, table_ref, table_release},
	Row = uia_table_row,
	Column = uia_table_column,
	RowSpan = uia_table_span,
	ColumnSpan = uia_table_span,
	ContainingGrid = uia_table_container,
}

IID_ITableProvider := win.IID{0x9c860395, 0x97b3, 0x490a, {0xb5, 0x2a, 0x85, 0x8c, 0xc2, 0x2a, 0xf1, 0x66}}
UIA_TablePatternId :: i32(10012)
Win_Table_VTable :: struct {
	using unknown: Win_Table_Unknown,
	GetRowHeaders: proc "system" (this: ^Win_Table_Interface, result: ^^UIA_SAFEARRAY) -> win.HRESULT,
	GetColumnHeaders: proc "system" (this: ^Win_Table_Interface, result: ^^UIA_SAFEARRAY) -> win.HRESULT,
	RowOrColumnMajor: proc "system" (this: ^Win_Table_Interface, result: ^i32) -> win.HRESULT,
}
win_Table_vtbl := Win_Table_VTable{
	unknown = {table_qi, table_ref, table_release},
	GetRowHeaders = uia_table_no_headers,
	GetColumnHeaders = uia_table_headers,
	RowOrColumnMajor = uia_table_row_major,
}

IID_ITableItemProvider := win.IID{0xb9734fa6, 0x771f, 0x4d78, {0x9c, 0x90, 0x25, 0x17, 0x99, 0x93, 0x49, 0xcd}}
UIA_TableItemPatternId :: i32(10013)
Win_TableItem_VTable :: struct {
	using unknown: Win_Table_Unknown,
	GetRowHeaderItems: proc "system" (this: ^Win_Table_Interface, result: ^^UIA_SAFEARRAY) -> win.HRESULT,
	GetColumnHeaderItems: proc "system" (this: ^Win_Table_Interface, result: ^^UIA_SAFEARRAY) -> win.HRESULT,
}
win_TableItem_vtbl := Win_TableItem_VTable{
	unknown = {table_qi, table_ref, table_release},
	GetRowHeaderItems = uia_table_no_headers,
	GetColumnHeaderItems = uia_table_headers,
}

IID_ISelectionItemProvider := win.IID{0x2acad808, 0xb2d4, 0x452d, {0xa4, 0x07, 0x91, 0xff, 0x1a, 0xd1, 0x67, 0xb2}}
UIA_SelectionItemPatternId :: i32(10010)
Win_SelectionItem_VTable :: struct {
	using unknown: Win_Table_Unknown,
	Select: proc "system" (this: ^Win_Table_Interface) -> win.HRESULT,
	AddToSelection: proc "system" (this: ^Win_Table_Interface) -> win.HRESULT,
	RemoveFromSelection: proc "system" (this: ^Win_Table_Interface) -> win.HRESULT,
	IsSelected: proc "system" (this: ^Win_Table_Interface, result: ^win.BOOL) -> win.HRESULT,
	SelectionContainer: proc "system" (this: ^Win_Table_Interface, result: ^^IRawElementProviderSimple) -> win.HRESULT,
}
win_SelectionItem_vtbl := Win_SelectionItem_VTable{
	unknown = {table_qi, table_ref, table_release},
	Select = uia_table_select,
	AddToSelection = uia_table_add_to_selection,
	RemoveFromSelection = uia_table_remove_from_selection,
	IsSelected = uia_table_selected,
	SelectionContainer = uia_table_container,
}

IID_ISelectionProvider := win.IID{0xfb8b03af, 0x3bdf, 0x48d4, {0xbd, 0x36, 0x1a, 0x65, 0x79, 0x3b, 0xe1, 0x68}}
UIA_SelectionPatternId :: i32(10001)
Win_Selection_VTable :: struct {
	using unknown: Win_Table_Unknown,
	GetSelection: proc "system" (this: ^Win_Table_Interface, result: ^^UIA_SAFEARRAY) -> win.HRESULT,
	CanSelectMultiple: proc "system" (this: ^Win_Table_Interface, result: ^win.BOOL) -> win.HRESULT,
	IsSelectionRequired: proc "system" (this: ^Win_Table_Interface, result: ^win.BOOL) -> win.HRESULT,
}
win_Selection_vtbl := Win_Selection_VTable{
	unknown = {table_qi, table_ref, table_release},
	GetSelection = uia_table_selection,
	CanSelectMultiple = uia_table_multi,
	IsSelectionRequired = uia_table_required,
}

uia_table_node_locked :: proc(s: ^Win_A11y_State, id: dagda.Object_Id) -> ^Win_A11y_Snapshot_Node {
	i, found := win_a11y_find_node_locked(s, id)
	return s.alive && found ? &s.nodes[i] : nil
}

uia_table_provider_locked :: proc(s: ^Win_A11y_State, id: dagda.Object_Id, result: ^^IRawElementProviderSimple) -> win.HRESULT {
	if _, exists := win_a11y_find_node_locked(s, id); !exists { return UIA_E_ELEMENTNOTAVAILABLE }
	p := win_a11y_get_or_create_provider_locked(s, id)
	if p == nil { return UIA_E_OUTOFMEMORY }
	_ = node_add_ref_impl(p)
	result^ = &p.simple
	return UIA_S_OK
}

uia_table_item :: proc "system" (this: ^Win_Table_Interface, row, column: i32, result: ^^IRawElementProviderSimple) -> win.HRESULT {
	if result == nil { return UIA_E_POINTER }
	result^ = nil
	context = runtime.default_context()
	s := this.owner.state
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	n := uia_table_node_locked(s, this.owner.node_id)
	if n == nil { return UIA_E_ELEMENTNOTAVAILABLE }

	if row < 0 || column < 0 || int(row) >= n.table.row_count || int(column) >= n.table.column_count { return UIA_E_INVALIDARG }
	for cell in s.nodes {
		if cell.role == .Cell && cell.table.table_id == n.id && cell.table.row == int(row) && cell.table.column == int(column) {
			return uia_table_provider_locked(s, cell.id, result)
		}
	}
	return UIA_E_ELEMENTNOTAVAILABLE // unmaterialized virtual row
}

uia_table_position :: proc(this: ^Win_Table_Interface) -> (Accessibility_Table_Position, bool) {
	s := this.owner.state
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if n := uia_table_node_locked(s, this.owner.node_id); n != nil { return n.table, true }
	return {}, false
}

uia_table_row_count :: proc "system" (this: ^Win_Table_Interface, result: ^i32) -> win.HRESULT {
	if result == nil { return UIA_E_POINTER }
	result^ = 0
	context = runtime.default_context()
	pos, ok := uia_table_position(this)
	if !ok { return UIA_E_ELEMENTNOTAVAILABLE }
	result^ = i32(pos.row_count)
	return UIA_S_OK
}

uia_table_column_count :: proc "system" (this: ^Win_Table_Interface, result: ^i32) -> win.HRESULT {
	if result == nil { return UIA_E_POINTER }
	result^ = 0
	context = runtime.default_context()
	pos, ok := uia_table_position(this)
	if !ok { return UIA_E_ELEMENTNOTAVAILABLE }
	result^ = i32(pos.column_count)
	return UIA_S_OK
}

uia_table_row :: proc "system" (this: ^Win_Table_Interface, result: ^i32) -> win.HRESULT {
	if result == nil { return UIA_E_POINTER }
	result^ = 0
	context = runtime.default_context()
	pos, ok := uia_table_position(this)
	if !ok { return UIA_E_ELEMENTNOTAVAILABLE }
	result^ = i32(pos.row)
	return UIA_S_OK
}

uia_table_column :: proc "system" (this: ^Win_Table_Interface, result: ^i32) -> win.HRESULT {
	if result == nil { return UIA_E_POINTER }
	result^ = 0
	context = runtime.default_context()
	pos, ok := uia_table_position(this)
	if !ok { return UIA_E_ELEMENTNOTAVAILABLE }
	result^ = i32(pos.column)
	return UIA_S_OK
}

uia_table_span :: proc "system" (this: ^Win_Table_Interface, result: ^i32) -> win.HRESULT {
	if result == nil { return UIA_E_POINTER }
	result^ = 0
	context = runtime.default_context()
	_, ok := uia_table_position(this)
	if !ok { return UIA_E_ELEMENTNOTAVAILABLE }
	result^ = 1
	return UIA_S_OK
}



uia_table_container :: proc "system" (this: ^Win_Table_Interface, result: ^^IRawElementProviderSimple) -> win.HRESULT {
	if result == nil { return UIA_E_POINTER }
	result^ = nil
	context = runtime.default_context()
	s := this.owner.state
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	n := uia_table_node_locked(s, this.owner.node_id)
	if n == nil { return UIA_E_ELEMENTNOTAVAILABLE }
	return uia_table_provider_locked(s, n.table.table_id, result)
}

uia_table_no_headers :: proc "system" (this: ^Win_Table_Interface, result: ^^UIA_SAFEARRAY) -> win.HRESULT {
	if result == nil { return UIA_E_POINTER }
	result^ = nil
	context = runtime.default_context()
	s := this.owner.state
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	n := uia_table_node_locked(s, this.owner.node_id)
	if n == nil { return UIA_E_ELEMENTNOTAVAILABLE }
	result^ = uia_make_empty_safearray(UIA_VT_UNKNOWN)
	return result^ != nil ? UIA_S_OK : UIA_E_OUTOFMEMORY
}

uia_table_headers :: proc "system" (this: ^Win_Table_Interface, result: ^^UIA_SAFEARRAY) -> win.HRESULT {
	if result == nil { return UIA_E_POINTER }
	result^ = nil
	context = runtime.default_context()
	s := this.owner.state
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	n := uia_table_node_locked(s, this.owner.node_id)
	if n == nil { return UIA_E_ELEMENTNOTAVAILABLE }
	providers: [dynamic]^IRawElementProviderSimple
	defer delete(providers)
	for item in s.nodes {
		if item.role == .Column_Header && item.table.table_id == n.table.table_id && (n.role == .Table || item.table.column == n.table.column) {
			p := win_a11y_get_or_create_provider_locked(s, item.id)
			if p == nil { return UIA_E_OUTOFMEMORY }
			append(&providers, &p.simple)
		}
	}
	result^ = uia_provider_array(providers[:])
	return result^ != nil ? UIA_S_OK : UIA_E_OUTOFMEMORY
}

uia_table_row_major :: proc "system" (this: ^Win_Table_Interface, result: ^i32) -> win.HRESULT {
	if result == nil { return UIA_E_POINTER }
	result^ = 0
	context = runtime.default_context()
	_, ok := uia_table_position(this)
	if !ok { return UIA_E_ELEMENTNOTAVAILABLE }
	result^ = 0
	return UIA_S_OK
}

uia_table_queue_selection :: proc(this: ^Win_Table_Interface, kind: Win_A11y_Command_Kind) -> win.HRESULT {
	pos, ok := uia_table_position(this)
	if !ok { return UIA_E_ELEMENTNOTAVAILABLE }
	if kind == .Add_Row && pos.selected || kind == .Remove_Row && !pos.selected { return UIA_S_OK }
	if !pos.multiple && (kind == .Remove_Row || kind == .Add_Row && pos.has_selection) { return UIA_E_INVALIDOPERATION }
	cmd := Win_A11y_Command{kind = kind, id = this.owner.node_id}
	return win_a11y_enqueue_command(this.owner.state, cmd) ? UIA_S_OK : UIA_E_ELEMENTNOTAVAILABLE
}

uia_table_select :: proc "system" (this: ^Win_Table_Interface) -> win.HRESULT {
	context = runtime.default_context()
	return uia_table_queue_selection(this, .Select_Row)
}

uia_table_add_to_selection :: proc "system" (this: ^Win_Table_Interface) -> win.HRESULT {
	context = runtime.default_context()
	return uia_table_queue_selection(this, .Add_Row)
}

uia_table_remove_from_selection :: proc "system" (this: ^Win_Table_Interface) -> win.HRESULT {
	context = runtime.default_context()
	return uia_table_queue_selection(this, .Remove_Row)
}

uia_table_selected :: proc "system" (this: ^Win_Table_Interface, result: ^win.BOOL) -> win.HRESULT {
	if result == nil { return UIA_E_POINTER }
	result^ = false
	context = runtime.default_context()
	pos, ok := uia_table_position(this)
	if !ok { return UIA_E_ELEMENTNOTAVAILABLE }
	result^ = win.BOOL(pos.selected)
	return UIA_S_OK
}

uia_table_selection :: proc "system" (this: ^Win_Table_Interface, result: ^^UIA_SAFEARRAY) -> win.HRESULT {
	if result == nil { return UIA_E_POINTER }
	result^ = nil
	context = runtime.default_context()
	s := this.owner.state
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	n := uia_table_node_locked(s, this.owner.node_id)
	if n == nil { return UIA_E_ELEMENTNOTAVAILABLE }
	providers: [dynamic]^IRawElementProviderSimple
	defer delete(providers)
	for item in s.nodes {
		if item.role == .Row && item.table.table_id == n.id && item.table.selected {
			p := win_a11y_get_or_create_provider_locked(s, item.id)
			if p == nil { return UIA_E_OUTOFMEMORY }
			append(&providers, &p.simple)
		}
	}
	result^ = uia_provider_array(providers[:])
	return result^ != nil ? UIA_S_OK : UIA_E_OUTOFMEMORY
}

uia_table_multi :: proc "system" (this: ^Win_Table_Interface, result: ^win.BOOL) -> win.HRESULT {
	if result == nil { return UIA_E_POINTER }
	result^ = false
	context = runtime.default_context()
	pos, ok := uia_table_position(this)
	if !ok { return UIA_E_ELEMENTNOTAVAILABLE }
	result^ = win.BOOL(pos.multiple)
	return UIA_S_OK
}

uia_table_required :: proc "system" (this: ^Win_Table_Interface, result: ^win.BOOL) -> win.HRESULT {
	if result == nil { return UIA_E_POINTER }
	result^ = false
	context = runtime.default_context()
	pos, ok := uia_table_position(this)
	if !ok { return UIA_E_ELEMENTNOTAVAILABLE }
	result^ = win.BOOL(!pos.multiple && pos.has_selection)
	return UIA_S_OK
}
