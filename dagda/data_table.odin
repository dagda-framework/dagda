package dagda

// Borrowed view of a table for inspect. Selection uses application row IDs,
// including rows currently outside the viewport.
Data_Table_Info :: struct {
	id: Object_Id,
	row_count, column_count: int,
	sort_column: Object_Id,
	sort: enum {None, Ascending, Descending},
	selected: map[Object_Id]bool,
}
