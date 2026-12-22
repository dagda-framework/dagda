package controls

import "dagda:dagda"
import "dagda:dagda/highlight"

// Scheme picks one of the two built-in token sets.
Scheme :: enum u8 {
	Light,
	Dark,
}

Color :: dagda.Color

// Tokens are the one set of named design values every control paints with:
// colours by purpose, never by control, and metrics in canvas units before
// `scale`. tokens() builds the light and dark sets from the same table, so a
// control that reads `text_muted` is correct in both.
Tokens :: struct {
	scheme: Scheme,
	scale:  f32,

	// Surfaces, back to front.
	sheet:          Color, // the window / canvas background
	surface:        Color, // panels, toolbars, lists
	surface_raised: Color, // dialogs and popovers
	surface_sunken: Color, // fields and slider tracks
	scrim:          Color, // behind a modal dialog

	border:        Color,
	border_strong: Color,

	text:           Color,
	text_muted:     Color,
	text_on_accent: Color,

	accent:         Color,
	accent_hover:   Color,
	accent_pressed: Color,

	control:         Color, // a neutral button face
	control_hover:   Color,
	control_pressed: Color,

	selection:      Color, // a selected row or tab
	selection_text: Color,
	hover:          Color, // a hovered row or quiet button

	danger:      Color,
	danger_text: Color, // text drawn on `danger`
	focus:       Color, // the keyboard focus ring

	// Metrics (canvas units, multiply by scale with `px`).
	font_body:  f32,
	font_small: f32,
	font_title: f32,
	radius:     f32,
	control_h:  f32, // buttons, fields, toolbar items
	row_h:      f32, // list and outline rows
	pad:        f32, // inner padding
	gap:        f32, // between controls
	indent:     f32, // per outline depth

	high_contrast: bool,

	// A face for each surface role (#314, skin.odin), appended last. nil,
	// the default and what tokens() returns, paints the flat colour above.
	surfaces: Token_Surfaces,

	// Syntax highlighting and diff colour tokens (#409), appended in v0.20.0.
	code: highlight.Theme,
	// Optional data-table colours. Omitted colours follow the base theme.
	table: Table_Colors,
	// Default corner curve for rounded controls and surfaces (#441).
	corner_style: dagda.Corner_Style,
	// Semantic status colours and overlay shadows for the component kit (#437).
	success:        Color,
	warning:        Color,
	shadow_raised:  dagda.Shadow,
	shadow_popover: dagda.Shadow,
}

@(private = "file")
rgb :: proc(hex: u32) -> Color {
	return {u8(hex >> 16), u8(hex >> 8), u8(hex), 255}
}

@(private = "file")
rgba :: proc(hex: u32, a: u8) -> Color {
	c := rgb(hex)
	c.a = a
	return c
}

// tokens returns the token set for a scheme at a UI scale (1 = 100%). A scale
// that is not a positive finite number is treated as 1. high_contrast (the
// system's contrast preference, #170) draws every outline in the strong
// border colour and secondary text in the body text colour.
tokens :: proc(scheme: Scheme, scale: f32 = 1, high_contrast := false) -> Tokens {
	s := scale
	if !(s > 0) || s > 16 {
		s = 1
	}
	t := Tokens{
		scheme     = scheme,
		scale      = s,
		font_body  = 15,
		font_small = 13,
		font_title = 18,
		radius     = 6,
		control_h  = 32,
		row_h      = 28,
		pad        = 12,
		gap        = 8,
		indent     = 18,
	}
	switch scheme {
	case .Light:
		t.sheet = rgb(0xF4F5F7)
		t.surface = rgb(0xFFFFFF)
		t.surface_raised = rgb(0xFFFFFF)
		t.surface_sunken = rgb(0xECEEF2)
		t.scrim = rgba(0x0F172A, 110)
		t.border = rgb(0xD5D9E0)
		t.border_strong = rgb(0x737D8D)
		t.text = rgb(0x1B2230)
		t.text_muted = rgb(0x5B6474)
		t.text_on_accent = rgb(0xFFFFFF)
		t.accent = rgb(0x2563EB)
		t.accent_hover = rgb(0x1D4FD8)
		t.accent_pressed = rgb(0x1E40AF)
		t.control = rgb(0xFFFFFF)
		t.control_hover = rgb(0xF0F2F5)
		t.control_pressed = rgb(0xE3E7ED)
		t.selection = rgb(0xDBE7FE)
		t.selection_text = rgb(0x1E3A8A)
		t.hover = rgb(0xEEF1F5)
		t.danger = rgb(0xC62828)
		t.danger_text = rgb(0xFFFFFF)
		t.focus = rgb(0x2563EB)
		t.success = rgb(0x15803D)
		t.warning = rgb(0xB45309)
		t.shadow_raised = {offset = {0, 8}, blur = 22, color = rgba(0x0F172A, 48)}
		t.shadow_popover = {offset = {0, 4}, blur = 14, color = rgba(0x0F172A, 38)}
	case .Dark:
		t.sheet = rgb(0x16191F)
		t.surface = rgb(0x1E222A)
		t.surface_raised = rgb(0x262B35)
		t.surface_sunken = rgb(0x12151A)
		t.scrim = rgba(0x000000, 140)
		t.border = rgb(0x343B48)
		t.border_strong = rgb(0x76829A)
		t.text = rgb(0xE8ECF2)
		t.text_muted = rgb(0x9AA4B5)
		t.text_on_accent = rgb(0xFFFFFF)
		t.accent = rgb(0x2F6BE0)
		t.accent_hover = rgb(0x2A62D0)
		t.accent_pressed = rgb(0x2456BA)
		t.control = rgb(0x2A303B)
		t.control_hover = rgb(0x333A47)
		t.control_pressed = rgb(0x232832)
		t.selection = rgb(0x1E3A6E)
		t.selection_text = rgb(0xDCE8FF)
		t.hover = rgb(0x262C36)
		t.danger = rgb(0xEF5350)
		t.danger_text = rgb(0x1B0A0A)
		t.focus = rgb(0x60A5FA)
		t.success = rgb(0x4ADE80)
		t.warning = rgb(0xFBBF24)
		t.shadow_raised = {offset = {0, 10}, blur = 26, color = rgba(0x000000, 132)}
		t.shadow_popover = {offset = {0, 6}, blur = 18, color = rgba(0x000000, 112)}
	}
	if high_contrast {
		t.high_contrast = true
		t.border = t.border_strong
		t.text_muted = t.text
	}
	t.code = scheme == .Light ? highlight.theme_light(high_contrast) : highlight.theme_dark(high_contrast)
	return t
}

// scheme_for is the scheme that follows the system appearance (#170): light
// when the system asks for light, dark otherwise (dark is also what headless
// runs pin to).
scheme_for :: proc(a: dagda.System_Appearance) -> Scheme {
	return a.color_scheme == .Light ? .Light : .Dark
}

// px scales a metric token (or any canvas-unit length) by the token scale.
px :: proc(t: Tokens, v: f32) -> f32 {
	return v * t.scale
}

// scale_shadow scales a token shadow's offset, blur and spread by the token
// scale. High-contrast themes omit soft drop shadows so borders stay crisp.
scale_shadow :: proc(t: Tokens, s: dagda.Shadow) -> dagda.Shadow {
	if s.color.a == 0 || t.high_contrast {
		return {}
	}
	out := s
	out.offset = {s.offset.x * t.scale, s.offset.y * t.scale}
	out.blur = s.blur * t.scale
	out.spread = s.spread * t.scale
	return out
}

// palette_of maps tokens onto the host's window palette, so the sheet,
// unstyled labels and buttons, the focus ring and editable fields follow the
// theme too, not only the controls built here.
palette_of :: proc(t: Tokens) -> dagda.Palette {
	return {
		background         = t.sheet,
		letterbox          = t.sheet,
		sheet              = t.sheet,
		label_text         = t.text,
		label_fill         = t.surface,
		label_border       = t.border,
		button_fill        = t.control,
		button_hover       = t.control_hover,
		button_pressed     = t.control_pressed,
		button_border      = t.border,
		button_text        = t.text,
		focus_ring         = t.focus,
		field_text         = t.text,
		field_background   = t.surface_sunken,
		field_caret        = t.text,
		field_selection    = t.selection,
		field_focus_border = t.accent,
		// Menus, popups, dropdowns, colour pickers and toggles (#238).
		chrome_bar            = t.surface,
		chrome_surface        = t.surface_raised,
		chrome_border         = t.border,
		chrome_text           = t.text,
		chrome_highlight      = t.selection,
		chrome_highlight_text = t.selection_text,
		accent                = t.accent,
		// Scrollbars (#340).
		scrollbar_track        = t.surface_sunken,
		scrollbar_thumb        = t.border_strong,
		scrollbar_thumb_active = t.accent,
	}
}
