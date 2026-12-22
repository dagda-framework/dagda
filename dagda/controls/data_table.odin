package controls

import "core:fmt"
import "core:slice"
import "core:unicode/utf8"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

Table_Colors :: struct {
	row, stripe, hover, selection, selection_text, grid: Maybe(Color),
}

Table_Column :: struct {
	id: dagda.Object_Id,
	title: string,
	mode: enum {Fixed, Flex, Fit},
	width: f32, // fixed width or flexible minimum
	fit_sample: string, // app-supplied widest representative value
	align: dagda.Label_H_Align,
	editable: bool,
	min_width: f32, // explicit resize minimum; Flex also respects width
}

Table_Model :: struct {
	rows: dagda.Virtual_List_Spec,
	columns: []Table_Column,
	// Text may use the supplied scratch buffer; the control copies it before returning.
	text: proc(data: rawptr, row, column: dagda.Object_Id, scratch: []u8) -> string,
	// Add custom controls over the cell, in body content coordinates.
	build_cell: proc(data: rawptr, ui: ^Ui, row, column, cell: dagda.Object_Id, rect: dagda.Rect),
	multiple, cell_cursor: bool,
	data_generation: u64, // bump when changed values should invalidate automatic fits
}

Table_Event :: struct {
	kind: enum {None, Changed, Sort, Activate},
	row, column: dagda.Object_Id,
	descending: bool,
}

Table_Hit :: struct {
	kind: enum {Row, Cell, Header, Divider, Editor, Part},
	row: dagda.Object_Id,
	column: int,
}

Data_Table :: struct {
	info: dagda.Data_Table_Info,
	containers: [2]dagda.Scroll_Container, // body and stationary header clip
	model: Table_Model,
	anchor, cursor, hover: dagda.Object_Id,
	has_anchor, has_cursor, has_hover: bool,
	cursor_column: int,
	editing, focus_editor: bool,
	editor_id: dagda.Object_Id,
	override_width: map[dagda.Object_Id]f32,
	widths: [dynamic]f32,
	hits: map[dagda.Object_Id]Table_Hit,
	children, headers: [dynamic]dagda.Object_Id,
	dragging: bool,
	drag_column: dagda.Object_Id,
	drag_x, drag_width, drag_min: f32,
	fit_widths: map[dagda.Object_Id]f32,
	cursor_part, cursor_toggle: Maybe(dagda.Object_Id),
}

table_destroy :: proc(t: ^Data_Table) {
	delete(t.info.selected)
	delete(t.override_width)
	delete(t.fit_widths)
	delete(t.widths)
	delete(t.hits)
	delete(t.children)
	delete(t.headers)
	t^ = {}
}

table_min_width :: proc(c: Table_Column) -> f32 {
	return max(40, c.min_width, c.mode == .Flex ? c.width : 0)
}

@(private = "file")
table_fit :: proc(ui: ^Ui, c: Table_Column, model: Table_Model, vis: dagda.Virtual_Row_Range) -> f32 {
	size := px(ui.tokens, ui.tokens.font_body)
	w := max(sdlhost.measure_text(c.title, size).width + 36, sdlhost.measure_text(c.fit_sample, size).width + 20, 40)
	for i in vis.first ..< vis.first + vis.count {
		if row, ok := model.rows.row_id_of(model.rows.row_lookup_data, i); ok {
			buf: [1024]u8
			text := model.text(model.rows.row_lookup_data, row, c.id, buf[:])
			w = max(w, sdlhost.measure_text(text, size).width + 20)
		}
	}
	return w
}

@(private = "file")
table_text :: proc(ui: ^Ui, s: string, width: f32) -> string {
	size := px(ui.tokens, ui.tokens.font_body)
	if sdlhost.measure_text(s, size).width <= width { return keep_text(ui, s) }
	dots := sdlhost.measure_text("…", size).width
	if dots > width { return "" }
	end := 0
	it := utf8.decode_grapheme_iterator_make(s)
	for {
		cluster, pos, ok := utf8.decode_grapheme_iterate(&it)
		if !ok { break }
		next := pos.byte_index + len(cluster)
		if sdlhost.measure_text(s[:next], size).width + dots > width { break }
		end = next
	}
	buf := ui.text[ui.text_side][ui.text_used:]
	if len(buf) < end + len("…") { full(ui); return "" }
	copy(buf, s[:end])
	copy(buf[end:], "…")
	ui.text_used += end + len("…")
	return string(buf[:end + len("…")])
}

@(private = "file")
table_face :: proc(ui: ^Ui, id: dagda.Object_Id, role: string, rect: dagda.Rect, text: string, fill, ink: Color, align: dagda.Label_H_Align, border: Color) {
	add_element(ui, {id = id, role = role}, .Button, rect, text, .Child)
	add_button_style(ui, id, {fill = fill, hover = fill, pressed = fill, border = border, text = ink, corner_radius = 0, font_size = px(ui.tokens, ui.tokens.font_body), align = align, inset = 8})
}

// Call between ui_begin and ui_end. The two containers and info are borrowed
// by the host for the run. Row lookup must work in both directions after sorting.
data_table :: proc(ui: ^Ui, t: ^Data_Table, info: dagda.Object_Info, rect: dagda.Rect, model: Table_Model) -> bool {
	assert(model.rows.row_id_of != nil && model.rows.row_index_of != nil && model.text != nil)
	m := control_begin(ui)
	if t.model.data_generation != model.data_generation { clear(&t.fit_widths) }
	t.cursor_part, t.cursor_toggle = nil, nil
	t.model = model
	t.info.id, t.info.row_count, t.info.column_count = info.id, model.rows.row_count, len(model.columns)
	clear(&t.children)
	clear(&t.headers)
	clear(&t.hits)
	resize(&t.widths, len(model.columns))
	tok := ui.tokens
	grid := tok.table.grid.? or_else tok.border
	base := tok.table.row.? or_else tok.surface
	stripe := tok.table.stripe.? or_else tok.sheet
	header_h := px(tok, tok.control_h)
	body := dagda.Rect{rect.x, rect.y + header_h, rect.width, max(rect.height - header_h, 0)}
	body_id := part_id(info.id, 1)
	vis := sdlhost.scroll_virtual_rows(body_id, body.height, model.rows)
	total: f32 = 0
	flex := 0
	for col, i in model.columns {
		w := max(col.width, table_min_width(col))
		if override, ok := t.override_width[col.id]; ok {
			if override == 0 {
				override = max(table_fit(ui, col, model, vis), table_min_width(col))
				t.override_width[col.id] = override
			}
			w = max(override, table_min_width(col))
		} else if col.mode == .Fit {
			fitted, cached := t.fit_widths[col.id]
			if !cached {
				fitted = table_fit(ui, col, model, vis)
				t.fit_widths[col.id] = fitted
			}
			w = max(fitted, table_min_width(col))
		} else if col.mode == .Flex { flex += 1 }
		t.widths[i] = w
		total += w
	}
	if flex > 0 && total < body.width {
		extra := (body.width - total) / f32(flex)
		for col, i in model.columns {
			if col.mode == .Flex && col.id not_in t.override_width { t.widths[i] += extra }
		}
		total = body.width
	}
	add_element(ui, info, .Label, rect, focus = .Composite)
	add_a11y(ui, {id = info.id, role = .Table, name = info.role, table = {table_id = info.id, row_count = model.rows.row_count, column_count = len(model.columns), multiple = model.multiple, has_selection = len(t.info.selected) > 0}})
	header_id := part_id(info.id, 3)
	add_element(ui, {id = header_id, role = "table.header_group"}, .Label, {0, 0, rect.width, header_h})
	append(&t.headers, header_id)
	add_a11y(ui, {id = header_id, role = .Table_Header, parent = info.id, name = "Column headers"})
	off, _ := sdlhost.scroll_offset_of(body_id)
	over := sdlhost.scroll_overscroll_of(body_id)
	x := -(clamp(off.x, 0, max(total - body.width, 0)) + over.x)
	for col, i in model.columns {
		w := t.widths[i]
		title := col.title
		buf: [1024]u8
		if col.id == t.info.sort_column && t.info.sort != .None {
			title = fmt.bprintf(buf[:], "%s %s", title, t.info.sort == .Ascending ? "↑" : "↓")
		}
		table_face(ui, col.id, "table.header", {x, 0, w - 6, header_h}, table_text(ui, title, w - 22), tok.surface_raised, tok.text, col.align, grid)
		add_a11y(ui, {id = col.id, role = .Column_Header, parent = header_id, table = {table_id = info.id, column = i}, name = col.title})
		grip := part_id(col.id, 0)
		add_element(ui, {id = grip, role = "table.divider"}, .Label, {x + w - 6, 0, 6, header_h})
		add_a11y(ui, {id = grip, parent = header_id, name = "Resize column"})
		append(&t.headers, col.id, grip)
		t.hits[col.id] = {kind = .Header, column = i}
		t.hits[grip] = {kind = .Divider, column = i}
		x += w
	}
	for index in vis.first ..< vis.first + vis.count {
		row, ok := model.rows.row_id_of(model.rows.row_lookup_data, index)
		if !ok { full(ui); break }
		y, h := sdlhost.scroll_row_metrics(body_id, index, model.rows.row_height)
		fill := index % 2 == 0 ? base : stripe
		if t.has_hover && t.hover == row { fill = tok.table.hover.? or_else tok.hover }
		ink := tok.text
		if row in t.info.selected {
			fill = tok.table.selection.? or_else tok.selection
			ink = tok.table.selection_text.? or_else tok.selection_text
		}
		start := ui.n_elements
		table_face(ui, row, "table.row", {0, y, total, h}, "", fill, ink, .Left, grid)
		name_buf: [64]u8
		add_a11y(ui, {id = row, role = .Row, parent = info.id, table = {table_id = info.id, row = index, selected = row in t.info.selected, multiple = model.multiple, has_selection = len(t.info.selected) > 0}, name = keep_text(ui, fmt.bprintf(name_buf[:], "Row %d", index + 1))})
		t.hits[row] = {kind = .Row, row = row}
		x = 0
		for col, i in model.columns {
			cell := part_id(row, u64(col.id))
			r := dagda.Rect{x, y, t.widths[i], h}
			scratch: [1024]u8
			value := model.text(model.rows.row_lookup_data, row, col.id, scratch[:])
			current := t.has_cursor && t.cursor == row && t.cursor_column == i
			table_face(ui, cell, "table.cell", r, table_text(ui, value, r.width - 18), fill, ink, col.align, t.has_cursor && t.cursor == row && (!model.cell_cursor || current) ? tok.focus : grid)
			add_a11y(ui, {id = cell, role = .Cell, parent = row, table = {table_id = info.id, row = index, column = i}, name = keep_text(ui, value)})
			t.hits[cell] = {kind = .Cell, row = row, column = i}
			if current && t.editing && col.editable {
				t.editor_id = part_id(cell, 1)
				add_element(ui, {id = t.editor_id, role = "table.editor"}, .Label, r, keep_text(ui, value))
				add_a11y(ui, {id = t.editor_id, role = .Text_Field, parent = cell, name = col.title})
				t.hits[t.editor_id] = {kind = .Editor, row = row, column = i}
				if ui.n_edit_targets < len(ui.edit_targets) {
					ui.edit_targets[ui.n_edit_targets] = t.editor_id
					ui.n_edit_targets += 1
					if t.focus_editor {
						_ = sdlhost.request_text_focus(t.editor_id)
						t.focus_editor = false
					}
				} else { full(ui) }
			} else if model.build_cell != nil {
				start_custom, start_a11y := ui.n_elements, ui.n_a11y
				start_toggles, start_fields := ui.n_toggles, ui.n_edit_targets
				model.build_cell(model.rows.row_lookup_data, ui, row, col.id, cell, r)
				for &part in ui.elements[start_custom:ui.n_elements] {
					field := slice.contains(ui.edit_targets[start_fields:ui.n_edit_targets], part.info.id)
					if model.cell_cursor && (part.kind == .Button || field) && !part.disabled && part.focus != .Child {
						part.focus, part.focus_owner = .Composite_Part, info.id
						t.hits[part.info.id] = {kind = .Part, row = row, column = i}
						if current {
							if t.cursor_part == nil { t.cursor_part = part.info.id }
							for toggle in ui.toggles[start_toggles:ui.n_toggles] {
								if toggle.id == part.info.id && t.cursor_toggle == nil { t.cursor_toggle = part.info.id }
							}
						}
					} else { part.focus = .Child }
					declared := false
					for &node in ui.a11y[start_a11y:ui.n_a11y] {
						if node.id == part.info.id {
							if node.parent == nil { node.parent = cell }
							declared = true
							break
						}
					}
					if !declared { add_a11y(ui, {id = part.info.id, parent = cell}) }
				}
			}
			x += r.width
		}
		for el in ui.elements[start:ui.n_elements] { append(&t.children, el.info.id) }
	}
	t.containers[0] = {id = body_id, role = "table.scroll", viewport = body, content_size = {total, vis.total_height}, child_ids = t.children[:], virtual_list = model.rows}
	t.containers[1] = {id = part_id(info.id, 2), role = "table.headers", viewport = {rect.x, rect.y, rect.width, header_h}, content_size = {rect.width, header_h}, child_ids = t.headers[:]}
	if !control_end(ui, m) {
		t.containers = {}
		clear(&t.hits)
		return false
	}
	return true
}
