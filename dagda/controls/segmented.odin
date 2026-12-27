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
	// A disabled segment is shown faded and cannot be chosen; the selected
	// segment can be disabled too, and stays shown as selected.
	disabled: bool,
}

// segmented adds a row of mutually exclusive choices in one recessed track,
// the selected one raised on a control face (Light / Dark / System). It is
// one Tab stop; Left/Right move between segments. Activating a segment, or
// arrowing onto it, reports .Tab_Selected with its index, like a tab.
// disabled turns off every segment; Segment.disabled turns off one.
segmented :: proc(ui: ^Ui, info: dagda.Object_Info, rect: dagda.Rect, items: []Segment, selected: int, disabled := false) {
	t := ui.tokens
	m := control_begin(ui)
	defer control_end(ui, m)
	if !room(ui, len(items) + 2, 2) {
		return
	}
	add_shape(ui, info.id, info.role, .Rectangle, rect, faded(t.surface, disabled), faded(t.border, disabled), 1, px(t, t.radius), disabled ? nil : role_surface(t, t.surfaces.surface_sunken))
	scope := scope_open(ui, part_id(info.id, 1), info.role, .Toolbar)
	n := max(len(items), 1)
	inner := px(t, 2)
	w := (rect.width - 2 * inner) / f32(n)
	for item, i in items {
		on := i == selected
		d := disabled || item.disabled
		r := dagda.Rect{rect.x + inner + f32(i) * w, rect.y + inner, w, rect.height - 2 * inner}
		if on {
			// The selected segment is raised a little above the track.
			// Inset like add_depth: the button's face covers the shape's edge.
			e := px(t, 1)
			sh := d ? dagda.Shadow{} : scale_shadow(t, t.shadow_control)
			sh.spread += e
			add_shape(ui, part_id(item.info.id, 9), "", .Rectangle, {r.x + e, r.y + e, max(r.width - 2 * e, 0), max(r.height - 2 * e, 0)}, faded(t.control, d), radius = max(px(t, t.radius) - inner - e, 0), shadow = sh)
		}
		add_element(ui, item.info, .Button, r, item.text)
		disable_last(ui, d)
		st := button_style(t, .Quiet)
		st.corner_radius = max(px(t, t.radius) - inner, 0)
		st.hover = on ? t.control : t.hover
		st.pressed = on ? t.control : t.control_pressed
		if on {
			st.fill, st.border, st.text = t.control, t.control_border, t.text_heading
		} else {
			st.text = t.text_muted
		}
		if on {
			// A disabled selected segment keeps its raised face, faded.
			st.disabled_fill, st.disabled_border = fade(t.control, DISABLED_ALPHA), fade(t.control_border, DISABLED_ALPHA)
		}
		if item.icon != .None {
			st.icon_image_id = icons.image_id(item.icon)
			st.icon_size = px(t, t.icon_size)
			st.icon_tint = on ? t.text_heading : t.text_muted
			st.icon_hover_tint = t.text_heading
		}
		add_button_style(ui, item.info.id, st)
		add_toggle(ui, item.info.id, on ? .On : .Off)
		add_hit(ui, {id = item.info.id, kind = .Tab, control = info.id, index = i, checked = on, name = "Segment", disabled = d})
		if !d {
			scope_add(ui, scope, item.info.id, on)
		}
		if len(item.text) == 0 {
			name := len(item.name) > 0 ? item.name : icons.name(item.icon)
			add_a11y(ui, {id = item.info.id, role = .Button, name = name})
		}
	}
}
