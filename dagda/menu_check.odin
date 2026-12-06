package dagda

// Menu_Check binds an optional checked state to an app-owned menu item ID in
// a borrowed table (sdlhost.App.menu_checks), so menu item declarations keep
// their existing shape, positional literals included. Use it for a menu item
// that shows whether it is the current choice (one of several themes or
// layouts) or whether an option is on.
//
// checked = nil leaves a slot unbound, so a fixed-size backing array can
// clear an entry in place (Object_Id 0 is valid). An item with no bound entry
// is an ordinary command: it keeps its present appearance and inspect output.
// An entry with checked = false marks the item as checkable but not chosen.
Menu_Check :: struct {
	id:      Object_Id,
	checked: Maybe(bool),
}

// menu_check_of returns the resolved checked state for a menu item, or
// (false, false) for an ordinary command or any other element. The host
// resolves App.menu_checks on each driver-frame sync, keeping only IDs of
// current menu bar and context menu items with an explicit state; the first
// bound entry wins for an ID listed twice. Painting and driver inspect read
// the same rule.
menu_check_of :: proc(frame: Frame, id: Object_Id) -> (checked: bool, ok: bool) {
	return menu_check_lookup(frame.menu_checks, id)
}

// menu_check_lookup applies the first-bound-entry rule to a table.
menu_check_lookup :: proc(table: []Menu_Check, id: Object_Id) -> (checked: bool, ok: bool) {
	for entry in table {
		if entry.id == id {
			if v, has := entry.checked.?; has {
				return v, true
			}
		}
	}
	return false, false
}
