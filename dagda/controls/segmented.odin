package controls

import "dagda:dagda"
import "dagda:dagda/icons"

// Segment is one choice in a segmented control: text, an icon, or both. An
// icon-only segment needs a name for screen readers and drivers.
Segment :: struct {
	info: dagda.Object_Info,
	text: string,
	icon: icons.Icon,
	name: string,
}

// segmented adds a row of mutually exclusive choices in one recessed track,
// the selected one raised on a control face (Light / Dark / System). It is
// one Tab stop; Left/Right move between segments. Activating a segment, or
// arrowing onto it, reports .Tab_Selected with its index, like a tab.
segmented :: proc(ui: ^Ui, info: dagda.Object_Info, rect: dagda.Rect, items: []Segment, selected: int) {
	t := ui.tokens
	m := control_begin(ui)
	defer control_end(ui, m)
	if !room(ui, len(items) + 2, 2) {
		return
	}
	add_shape(ui, info.id, info.role, .Rectangle, rect, t.surface, t.border, 1, px(t, t.radius), role_surface(t, t.surfaces.surface_sunken))
	scope := scope_open(ui, part_id(info.id, 1), info.role, .Toolbar)
	n := max(len(items), 1)
	inner := px(t, 2)
	w := (rect.width - 2 * inner) / f32(n)
	for item, i in items {
		on := i == selected
		r := dagda.Rect{rect.x + inner + f32(i) * w, rect.y + inner, w, rect.height - 2 * inner}
		if on {
			// The selected segment is raised a little above the track.
			// Inset like add_depth: the button's face covers the shape's edge.
			d := px(t, 1)
			sh := scale_shadow(t, t.shadow_control)
			sh.spread += d
			add_shape(ui, part_id(item.info.id, 9), "", .Rectangle, {r.x + d, r.y + d, max(r.width - 2 * d, 0), max(r.height - 2 * d, 0)}, t.control, radius = max(px(t, t.radius) - inner - d, 0), shadow = sh)
		}
		add_element(ui, item.info, .Button, r, item.text)
		st := button_style(t, .Quiet)
		st.corner_radius = max(px(t, t.radius) - inner, 0)
		st.hover = on ? t.control : t.hover
		st.pressed = on ? t.control : t.control_pressed
		if on {
			st.fill, st.border, st.text = t.control, t.control_border, t.text_heading
		} else {
			st.text = t.text_muted
		}
		if item.icon != .None {
			st.icon_image_id = icons.image_id(item.icon)
			st.icon_size = px(t, t.icon_size)
			st.icon_tint = on ? t.text_heading : t.text_muted
			st.icon_hover_tint = t.text_heading
		}
		add_button_style(ui, item.info.id, st)
		add_toggle(ui, item.info.id, on ? .On : .Off)
		add_hit(ui, {id = item.info.id, kind = .Tab, control = info.id, index = i, checked = on, name = "Segment"})
		scope_add(ui, scope, item.info.id, on)
		if len(item.text) == 0 {
			name := len(item.name) > 0 ? item.name : icons.name(item.icon)
			add_a11y(ui, {id = item.info.id, role = .Button, name = name})
		}
	}
}
