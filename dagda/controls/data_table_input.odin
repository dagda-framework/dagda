package controls

import "dagda:dagda"
import "dagda:dagda/sdlhost"

@(private = "package")
table_select :: proc(t: ^Data_Table, row: dagda.Object_Id, column: int, mods: sdlhost.Key_Mods, mac := ODIN_OS == .Darwin, keyboard := false) {
	spec := t.model.rows
	toggle := mac ? .GUI in mods : .Ctrl in mods
	toggle = toggle && t.model.multiple
	extend := t.model.multiple && .Shift in mods && t.has_anchor
	if !toggle && !(mac && extend && !keyboard) { clear(&t.info.selected) }
	if extend {
		a, found := spec.row_index_of(spec.row_lookup_data, t.anchor)
		b, ok := spec.row_index_of(spec.row_lookup_data, row)
		if found && ok {
			for index in min(a, b) ..= max(a, b) {
				if id, exists := spec.row_id_of(spec.row_lookup_data, index); exists { t.info.selected[id] = true }
			}
		} else {
			t.info.selected[row] = true
			t.anchor = row
		}
	} else {
		if toggle && row in t.info.selected { delete_key(&t.info.selected, row) }
		else { t.info.selected[row] = true }
		t.anchor, t.has_anchor = row, true
	}
	t.cursor, t.has_cursor, t.cursor_column, t.editing = row, true, column, false
}

// Header activation reports a request. The application publishes the applied
// order in info.sort_column and info.sort after updating both lookup callbacks.
table_activate :: proc(t: ^Data_Table, id: dagda.Object_Id) -> Table_Event {
	hit, ok := t.hits[id]
	if !ok { return {} }
	switch hit.kind {
	case .Header:
		_ = sdlhost.request_focus(t.info.id)
		return {kind = .Sort, column = id, descending = t.info.sort_column == id && t.info.sort == .Ascending}
	case .Row:
		return {kind = .Activate, row = hit.row}
	case .Cell:
		mods, clicks := sdlhost.current_activation_click()
		table_select(t, hit.row, hit.column, mods)
		if clicks >= 2 {
			if t.model.columns[hit.column].editable { t.editing, t.focus_editor = true, true }
			else { return {kind = .Activate, row = hit.row} }
		}
		if !t.editing { _ = sdlhost.request_focus(t.info.id) }
		return {kind = .Changed}
	case .Divider, .Editor:
		return {}
	}
	return {}
}

table_pointer :: proc(t: ^Data_Table, ev: sdlhost.Pointer_Event) -> bool {
	if ev.phase == .Press {
		t.dragging = false
		hit, ok := t.hits[ev.target_id]
		if !ev.has_target || !ok { return false }
		if t.editing && hit.kind == .Editor && hit.row == t.cursor && hit.column == t.cursor_column && ev.modifiers != {} {
			table_select(t, hit.row, hit.column, ev.modifiers)
			return true
		}
		if hit.kind != .Divider { return false }
		id := t.model.columns[hit.column].id
		if sdlhost.current_pointer_clicks() >= 2 {
			t.override_width[id] = 0 // remeasure in the builder
			return true
		}
		t.dragging, t.drag_column = true, id
		t.drag_min = table_min_width(t.model.columns[hit.column])
		t.drag_width, t.drag_x = t.widths[hit.column], ev.point.x
		return false
	}
	if !t.dragging { return false }
	if ev.phase == .Cancel { t.dragging = false; return false }
	t.override_width[t.drag_column] = max(t.drag_min, t.drag_width + ev.point.x - t.drag_x)
	if ev.phase == .Release { t.dragging = false }
	return true
}

table_hover :: proc(t: ^Data_Table, ev: sdlhost.Hover_Change) -> bool {
	hit, ok := t.hits[ev.target_id]
	has := ev.has_target && ok && (hit.kind == .Row || hit.kind == .Cell)
	changed := has != t.has_hover || (has && hit.row != t.hover)
	t.has_hover, t.hover = has, hit.row
	return changed
}

table_key :: proc(t: ^Data_Table, key: sdlhost.Key, mods: sdlhost.Key_Mods) -> Table_Event {
	return table_key_for_focus(t, key, mods, ODIN_OS == .Darwin, sdlhost.current_focused_button())
}

@(private = "package")
table_key_for_focus :: proc(t: ^Data_Table, key: sdlhost.Key, mods: sdlhost.Key_Mods, mac: bool, focus: sdlhost.Focused_Button) -> Table_Event {
	spec := t.model.rows
	if spec.row_count == 0 || len(t.widths) == 0 { return {} }
	if !focus.focused || focus.id != t.info.id { return {} }
	index, ok := spec.row_index_of(spec.row_lookup_data, t.cursor)
	if !t.has_cursor || !ok { index = -1 }
	column := clamp(t.cursor_column, 0, len(t.widths) - 1)
	page := max(1, int(t.containers[0].viewport.height / max(1, dagda.virtual_list_estimated_height(spec))))
	#partial switch key {
	case .Space:
		if mac || mods != {.Ctrl} || index < 0 || !t.model.multiple { return {} }
		table_select(t, t.cursor, column, mods, mac)
		return {kind = .Changed}
	case .Down: index += 1
	case .Up: index -= 1
	case .PageDown: index += page
	case .PageUp: index -= page
	case .Home: index = 0
	case .End: index = spec.row_count - 1
	case .Left, .Right:
		if !t.model.cell_cursor { return {} }
		column = clamp(column + (key == .Left ? -1 : 1), 0, len(t.widths) - 1)
	case .Enter:
		if index >= 0 { return {kind = .Activate, row = t.cursor} }
		return {}
	case: return {}
	}
	index = clamp(index, 0, spec.row_count - 1)
	row, found := spec.row_id_of(spec.row_lookup_data, index)
	if !found { return {} }
	if !mac && .Ctrl in mods && .Shift not_in mods {
		t.cursor, t.has_cursor, t.cursor_column, t.editing = row, true, column, false
	} else {
		// Command does not toggle during keyboard movement.
		table_select(t, row, column, mods - {.GUI}, mac, keyboard = true)
	}
	x: f32
	for w in t.widths[:column] { x += w }
	y, h := sdlhost.scroll_row_metrics(t.containers[0].id, index, spec.row_height)
	_ = sdlhost.scroll_into_view(t.containers[0].id, {x, y, t.widths[column], h})
	return {kind = .Changed}
}

// End the inline editor when focus leaves its cell (including Escape or Tab).
table_focus_changed :: proc(t: ^Data_Table, ev: sdlhost.Focus_Change) -> bool {
	if !t.editing || ev.entered || ev.is_scope { return false }
	hit, ok := t.hits[ev.id]
	if !ok || hit.kind != .Editor || hit.row != t.cursor || hit.column != t.cursor_column { return false }
	t.editing = false
	return true
}
