package controls

import "core:fmt"
import "dagda:dagda"
import "dagda:dagda/icons"

// Sidebar (#437): skin-driven navigation sidebar with collapsible sections
// (using bundled chevron vector icons from dagda/icons), selectable rows with
// active/hover/focus styling and optional leading icons & trailing badges,
// vertical focus-scope keyboard navigation, and Navigation / Button /
// List_Item accessibility roles.

Sidebar :: struct {
	info:          dagda.Object_Info,
	rect:          dagda.Rect,
	y:             f32,
	scope:         Scope_Ref,
	section_count: int,
	row_count:     int,
}

// sidebar_begin paints the sidebar background surface and opens a vertical
// Toolbar focus scope so the entire sidebar is one Tab stop with Up/Down/Home/
// End keyboard navigation across section headers and visible rows.
sidebar_begin :: proc(ui: ^Ui, info: dagda.Object_Info, rect: dagda.Rect, title := "") -> Sidebar {
	t := ui.tokens
	m := control_begin(ui)
	// A full-height surface with one divider on its right edge.
	add_shape(ui, info.id, info.role, .Rectangle, rect, t.surface, surface = role_surface(t, t.surfaces.surface))
	line := max(px(t, 1), 1)
	add_shape(ui, part_id(info.id, 3), "", .Rectangle, {rect.x + rect.width - line, rect.y, line, rect.height}, t.border)
	add_a11y(ui, {id = info.id, role = .Navigation, name = len(title) > 0 ? title : "Sidebar"})
	scope := scope_open(ui, part_id(info.id, 1), info.role, .Toolbar, .Vertical)
	y := rect.y + px(t, 8)
	if len(title) > 0 {
		th := px(t, 24)
		label(ui, {id = part_id(info.id, 2), role = "sidebar.title"}, {rect.x + px(t, 12), y, max(rect.width - px(t, 24), 0), th}, title, .Small)
		y += th + px(t, 4)
	}
	if !control_end(ui, m) {
		scope = {}
	}
	return {info = info, rect = rect, y = y, scope = scope}
}

// sidebar_section adds a collapsible section header with a skin-tinted chevron
// vector icon (Chevron_Down when expanded, Chevron_Right when collapsed).
// Activating it, or pressing Left/Right while focused, reports .Row_Expanded
// through controls.activate / controls.key with item = info.id and
// checked = new expanded state. Returns expanded so callers can guard child
// rows with `if sidebar_section(...) { ... }`.
sidebar_section :: proc(ui: ^Ui, sb: ^Sidebar, info: dagda.Object_Info, title: string, expanded: bool) -> bool {
	t := ui.tokens
	if sb.section_count > 0 {
		sb.y += px(t, 6)
	}
	pad_x := px(t, 6)
	h := px(t, 26)
	r := dagda.Rect{sb.rect.x + pad_x, sb.y, max(sb.rect.width - 2 * pad_x, 0), h}
	sb.y += h + px(t, 2)

	m := control_begin(ui)
	if !room(ui, 1) {
		control_end(ui, m)
		return expanded
	}
	add_element(ui, info, .Button, r, title)
	st := button_style(t, .Quiet)
	st.align = .Left
	st.inset = px(t, 6)
	st.font_size = px(t, t.font_small)
	st.text = t.text_muted
	st.corner_radius = px(t, 4)
	st.icon_image_id = icons.image_id(expanded ? .Chevron_Down : .Chevron_Right)
	st.icon_size = px(t, 14)
	st.icon_tint = t.text_muted
	st.icon_hover_tint = t.text
	add_button_style(ui, info.id, st)
	add_hit(ui, {id = info.id, kind = .Sidebar_Section, control = sb.info.id, index = sb.section_count, checked = expanded})
	name_buf: [128]u8
	sec_name := keep_text(ui, fmt.bprintf(name_buf[:], "%s, %s", title, expanded ? "expanded" : "collapsed"))
	add_a11y(ui, {id = info.id, role = .Button, name = sec_name, parent = sb.info.id})
	scope_add(ui, sb.scope, info.id, sb.section_count == 0 && sb.row_count == 0)
	if control_end(ui, m) {
		sb.section_count += 1
	}
	return expanded
}

// sidebar_row adds a selectable navigation row inside the sidebar. Activating
// it or arrowing onto it reports .Row_Selected through controls.activate /
// controls.focus_changed with item = info.id.
sidebar_row :: proc(
	ui: ^Ui,
	sb: ^Sidebar,
	info: dagda.Object_Info,
	text: string,
	ic := icons.Icon.None,
	selected := false,
	badge := "",
) {
	t := ui.tokens
	pad_x := px(t, 10)
	h := px(t, t.row_h)
	r := dagda.Rect{sb.rect.x + pad_x, sb.y, max(sb.rect.width - 2 * pad_x - max(px(t, 1), 1), 0), h}
	sb.y += h + px(t, 2)

	m := control_begin(ui)
	if !room(ui, 3, 1) {
		control_end(ui, m)
		return
	}
	add_element(ui, info, .Button, r, text)
	st := button_style(t, .Quiet, selected)
	st.align = .Left
	st.inset = px(t, 10)
	st.corner_radius = px(t, t.radius)
	if ic != .None {
		st.icon_image_id = icons.image_id(ic)
		st.icon_size = px(t, t.icon_size)
		if selected {
			st.icon_tint = t.selection_text
			st.icon_hover_tint = t.selection_text
		} else {
			st.icon_tint = t.text_muted
			st.icon_hover_tint = t.text
		}
	}
	add_button_style(ui, info.id, st)
	add_hit(ui, {id = info.id, kind = .Row, control = sb.info.id, index = sb.row_count, checked = selected})
	add_a11y(ui, {id = info.id, role = .List_Item, name = text, parent = sb.info.id})
	scope_add(ui, sb.scope, info.id, selected)

	// Optional trailing badge count / label.
	if len(badge) > 0 {
		bw := max(f32(len(badge)) * px(t, t.font_small) * 0.65 + px(t, 10), px(t, 22))
		br := dagda.Rect{r.x + r.width - bw - px(t, 6), r.y, bw, h}
		add_element(ui, {id = part_id(info.id, 2), role = "sidebar.badge"}, .Label, br, badge)
		add_label_style(ui, part_id(info.id, 2), {
			box       = .None,
			color     = selected ? t.selection_text : t.text_muted,
			font_size = px(t, t.font_small),
			align     = .Right,
			valign    = .Middle,
		})
	}

	if control_end(ui, m) {
		sb.row_count += 1
	}
}

// sidebar_group adds a group heading between rows: small muted text that is
// not focusable and does not collapse (use sidebar_section for that).
sidebar_group :: proc(ui: ^Ui, sb: ^Sidebar, info: dagda.Object_Info, title: string) {
	t := ui.tokens
	sb.y += px(t, 10)
	h := px(t, 22)
	label(ui, info, {sb.rect.x + px(t, 20), sb.y, max(sb.rect.width - px(t, 40), 0), h}, title, .Caption)
	sb.y += h + px(t, 2)
}

// sidebar_skip moves the next row down by v canvas units, to leave room for
// a header the app draws (a wordmark, a search field).
sidebar_skip :: proc(ui: ^Ui, sb: ^Sidebar, v: f32) {
	sb.y += px(ui.tokens, v)
}

sidebar_end :: proc(ui: ^Ui, sb: ^Sidebar) {}
