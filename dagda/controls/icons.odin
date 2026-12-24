package controls

import "dagda:dagda"
import "dagda:dagda/icons"

// Skin-tinted vector icon controls (#442).
//
// Icons come from `dagda:dagda/icons`, render as vectors at any display scale
// through `sdlhost`'s built-in SVG icon resolver, and take their colours from
// the active skin's `Tokens` (text, muted, accent, danger), with hover and
// disabled states.

Icon_Tone :: enum u8 {
	Text,
	Muted,
	Accent,
	Danger,
}

// icon_color resolves a semantic icon tone against the active skin's tokens,
// accounting for hover and disabled states.
icon_color :: proc(t: Tokens, tone: Icon_Tone, hovered := false, disabled := false) -> Color {
	if disabled {
		c := t.text_muted
		c.a = u8(max(int(c.a) / 2, 96))
		return c
	}
	switch tone {
	case .Text:
		return hovered ? t.accent : t.text
	case .Muted:
		return hovered ? t.text : t.text_muted
	case .Accent:
		return hovered ? t.accent_hover : t.accent
	case .Danger:
		return t.danger
	}
	return t.text
}

// icon draws a standalone bundled vector icon tinted from the active skin.
icon :: proc(
	ui: ^Ui,
	id: dagda.Object_Id,
	rect: dagda.Rect,
	ic: icons.Icon,
	tone := Icon_Tone.Text,
	role := "icon",
	hovered := false,
	disabled := false,
) {
	if ic == .None {
		return
	}
	m := control_begin(ui)
	defer control_end(ui, m)
	if !room(ui, 1, 1) {
		return
	}
	add_element(ui, {id = id, role = role}, .Image, rect)
	ui.graphics[ui.n_graphics] = {
		id         = id,
		image_id   = icons.image_id(ic),
		image_fit  = .Fit,
		image_tint = icon_color(ui.tokens, tone, hovered, disabled),
	}
	ui.n_graphics += 1
}

// icon_by_name looks up a bundled icon by name (or alias) and draws it tinted
// from the active skin. Returns false when the name is unknown.
icon_by_name :: proc(
	ui: ^Ui,
	id: dagda.Object_Id,
	rect: dagda.Rect,
	icon_name: string,
	tone := Icon_Tone.Text,
	role := "icon",
	hovered := false,
	disabled := false,
) -> bool {
	ic, ok := icons.by_name(icon_name)
	if !ok {
		return false
	}
	icon(ui, id, rect, ic, tone, role, hovered, disabled)
	return true
}

@(private = "file")
apply_button_icon :: proc(s: ^dagda.Button_Style, t: Tokens, v: Button_Variant, selected: bool, ic: icons.Icon, tone: Icon_Tone, icon_size: f32) {
	if ic == .None {
		return
	}
	s.icon_image_id = icons.image_id(ic)
	s.icon_size = px(t, icon_size > 0 ? icon_size : t.icon_size)
	// Primary, Danger, and selected faces paint their own high-contrast text
	// colour; leave icon_tint nil so the icon matches the button text.
	if !selected && (v == .Standard || v == .Quiet) {
		s.icon_tint = icon_color(t, tone, hovered = false, disabled = false)
		s.icon_hover_tint = icon_color(t, tone, hovered = true, disabled = false)
		s.icon_disabled_tint = icon_color(t, tone, hovered = false, disabled = true)
	} else {
		s.icon_disabled_tint = icon_color(t, tone, hovered = false, disabled = true)
	}
}

// icon_button adds a push button with a skin-tinted vector icon (icon-only
// when text is empty, or leading icon + text). Hover and disabled states are
// handled automatically by the host.
icon_button :: proc(
	ui: ^Ui,
	info: dagda.Object_Info,
	rect: dagda.Rect,
	ic: icons.Icon,
	text := "",
	variant := Button_Variant.Standard,
	tone := Icon_Tone.Text,
	disabled := false,
	icon_size: f32 = 0, // 0: Tokens.icon_size
	accessible_name := "",
	trailing := false,
) {
	m := control_begin(ui)
	defer control_end(ui, m)
	if !room(ui, 2, 1) {
		return
	}
	s := button_style(ui.tokens, variant)
	if !disabled {
		add_depth(ui, info.id, rect, s, variant)
	}
	add_element(ui, info, .Button, rect, text)
	if disabled && ui.n_elements > 0 {
		ui.elements[ui.n_elements - 1].disabled = true
	}
	apply_button_icon(&s, ui.tokens, variant, false, ic, tone, icon_size)
	s.icon_trailing = trailing
	add_button_style(ui, info.id, s)
	add_hit(ui, {id = info.id, kind = .Button, control = info.id})
	if len(text) == 0 {
		a11y_name := len(accessible_name) > 0 ? accessible_name : icons.name(ic)
		if len(a11y_name) > 0 {
			add_a11y(ui, {id = info.id, role = .Button, name = a11y_name})
		}
	}
	scope_add(ui, {}, info.id)
}

// toolbar_icon_button adds a toolbar item with a bundled vector icon
// (icon-only when text is empty, or icon + label), tinted from the active skin
// with hover, toggled, and disabled states.
toolbar_icon_button :: proc(
	ui: ^Ui,
	tb: ^Toolbar,
	info: dagda.Object_Info,
	ic: icons.Icon,
	text := "",
	toggled: Maybe(bool) = nil,
	tone := Icon_Tone.Text,
	width: f32 = 0,
	disabled := false,
	icon_size: f32 = 0, // 0: Tokens.icon_size
	accessible_name := "",
) -> (rect: dagda.Rect, ok: bool) {
	t := ui.tokens
	icon_size := icon_size > 0 ? icon_size : t.icon_size
	h := px(t, t.control_h) - px(t, 4)
	w: f32
	if width > 0 {
		w = px(t, width)
	} else if len(text) == 0 {
		w = max(h, px(t, icon_size) + px(t, 12))
	} else {
		w = toolbar_measure(t, text) + px(t, icon_size) + px(t, 6)
	}
	if tb.hidden > 0 || tb.x + w > tb.rect.x + tb.rect.width - px(t, 6) {
		tb.hidden += 1
		return {}, false
	}
	r := dagda.Rect{tb.x, tb.rect.y + (tb.rect.height - h) / 2, w, h}
	m := control_begin(ui)
	if !room(ui, 1) {
		control_end(ui, m)
		return r, false
	}
	on, is_toggle := toggled.?
	add_element(ui, info, .Button, r, text)
	if disabled && ui.n_elements > 0 {
		ui.elements[ui.n_elements - 1].disabled = true
	}
	s := button_style(t, .Quiet, on)
	apply_button_icon(&s, t, .Quiet, on, ic, tone, icon_size)
	add_button_style(ui, info.id, s)
	if is_toggle {
		add_toggle(ui, info.id, on ? .On : .Off)
		add_hit(ui, {id = info.id, kind = .Toggle, control = tb.info.id, index = tb.count, checked = on})
	} else {
		add_hit(ui, {id = info.id, kind = .Button, control = tb.info.id, index = tb.count})
	}
	if len(text) == 0 {
		a11y_name := len(accessible_name) > 0 ? accessible_name : icons.name(ic)
		if len(a11y_name) > 0 {
			add_a11y(ui, {id = info.id, role = .Button, name = a11y_name})
		}
	}
	scope_add(ui, tb.scope, info.id, tb.count == 0)
	if !control_end(ui, m) {
		return r, false
	}
	tb.x += w + px(t, 4)
	tb.count += 1
	return r, true
}
