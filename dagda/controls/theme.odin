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
	// Depth for resting controls (buttons, the selected segment) and for
	// slider and switch thumbs. High contrast drops both (scale_shadow).
	shadow_control: dagda.Shadow,
	shadow_thumb:   dagda.Shadow,
	// The unfilled part of a slider track.
	track:          Color,
	// The size every bundled icon draws at in controls (logical points).
	icon_size:      f32,
	// Translucent surface fills for chrome over a native window material (#439).
	// Use material_color() / palette_for_material() so they automatically fall
	// back to readable opaque tokens when active material is .None,
	// reduce_transparency is true, high_contrast is true, or running headless.
	sheet_translucent:   Color, // subtle window tint over Mica / Window_Background
	surface_translucent: Color, // sidebar / toolbar / chrome panel over Sidebar / Acrylic
	raised_translucent:  Color, // popover / HUD / card over Popover / Hud
	// The default theme's type scale and quieter faces, appended last.
	text_heading:          Color, // page titles and section headings
	control_border:        Color, // a neutral button's resting edge
	danger_hover:          Color,
	danger_pressed:        Color,
	danger_subtle:         Color, // a tinted destructive button (Delete)
	danger_subtle_hover:   Color,
	danger_subtle_pressed: Color,
	danger_subtle_text:    Color, // its text and icon
	font_heading:          f32,   // section headings, Semibold
	font_control:          f32,   // buttons, tabs, toolbar and navigation
	// The edge of a slider's white thumb: firm enough to find the thumb on a
	// white sheet (3:1 against it and the track). Clear draws no edge.
	thumb_border:          Color,
	// How tightly the metrics above are set (with_density), appended last.
	density:               Density,
}

// Density picks how tightly controls are set. Comfortable is the default
// (32-point controls and rows). Compact is for dense professional tools,
// such as a spreadsheet's formula bar or an inspector: 26-point controls,
// 24-point rows, tighter padding and one point smaller control text. The
// colours do not change.
Density :: enum u8 {
	Comfortable,
	Compact,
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
// density sets the metrics tighter (with_density).
tokens :: proc(scheme: Scheme, scale: f32 = 1, high_contrast := false, density := Density.Comfortable) -> Tokens {
	s := scale
	if !(s > 0) || s > 16 {
		s = 1
	}
	t := Tokens{
		scheme     = scheme,
		scale      = s,
		font_body    = 14,
		font_small   = 12,
		font_title   = 24,
		font_heading = 15,
		font_control = 13,
		radius       = 6,
		control_h    = 32,
		row_h        = 32,
		icon_size    = 16,
		pad        = 12,
		gap        = 8,
		indent     = 18,
	}
	switch scheme {
	case .Light:
		// Neutral surfaces: a white canvas, a grey sidebar and status strip,
		// and white fields. Dividers are quiet (decorative); control edges
		// are strong enough (3:1) to find without a label. A slider's unfilled
		// track is quieter: its thumb (edged) and accent fill carry the value.
		t.sheet = rgb(0xFFFFFF)
		t.surface = rgb(0xF4F5F7)
		t.surface_raised = rgb(0xFFFFFF)
		t.surface_sunken = rgb(0xFFFFFF)
		t.scrim = rgba(0x0F172A, 110)
		t.border = rgb(0xE3E5EA)
		t.border_strong = rgb(0x777F8D)
		t.text_heading = rgb(0x151820)
		t.text = rgb(0x282D37)
		t.text_muted = rgb(0x616978)
		t.text_on_accent = rgb(0xFFFFFF)
		// White text on the accent and on each of its states meets WCAG AA.
		t.accent = rgb(0x235FE4)
		t.accent_hover = rgb(0x1F56CF)
		t.accent_pressed = rgb(0x1B4CB8)
		t.control = rgb(0xFFFFFF)
		t.control_hover = rgb(0xF3F4F6)
		t.control_pressed = rgb(0xE9EBEF)
		t.control_border = rgb(0xD3D6DC)
		t.selection = rgb(0xE2EAFF)
		t.selection_text = rgb(0x1D55CE)
		t.hover = rgb(0xF1F2F5)
		t.danger = rgb(0xCC3336)
		t.danger_hover = rgb(0xB72D30)
		t.danger_pressed = rgb(0xA2282A)
		t.danger_text = rgb(0xFFFFFF)
		t.danger_subtle = rgb(0xFFF0F1)
		t.danger_subtle_hover = rgb(0xFFE3E6)
		t.danger_subtle_pressed = rgb(0xFFD5DA)
		t.danger_subtle_text = rgb(0xBC233B)
		t.thumb_border = rgb(0x667080)
		t.focus = rgb(0x235FE4)
		t.success = rgb(0x15803D)
		t.warning = rgb(0xB45309)
		t.shadow_raised = {offset = {0, 8}, blur = 22, color = rgba(0x0F172A, 48)}
		t.shadow_popover = {offset = {0, 4}, blur = 14, color = rgba(0x0F172A, 38)}
		t.shadow_control = {offset = {0, 1}, blur = 2, color = rgba(0x101828, 22)}
		t.shadow_thumb = {offset = {0, 1}, blur = 3, color = rgba(0x101828, 64)}
		t.track = rgb(0xCDD1D8)
		t.sheet_translucent = rgba(0xFFFFFF, 234)
		t.surface_translucent = rgba(0xF4F5F7, 242)
		t.raised_translucent = rgba(0xFFFFFF, 240)
	case .Dark:
		t.sheet = rgb(0x16181C)
		t.surface = rgb(0x1E2026)
		t.surface_raised = rgb(0x25282F)
		t.surface_sunken = rgb(0x101216)
		t.scrim = rgba(0x000000, 140)
		t.border = rgb(0x30333A)
		t.border_strong = rgb(0x737E90)
		t.text_heading = rgb(0xF6F7FB)
		t.text = rgb(0xE3E6ED)
		t.text_muted = rgb(0xA2A9B8)
		t.text_on_accent = rgb(0xFFFFFF)
		t.accent = rgb(0x326AE8)
		t.accent_hover = rgb(0x2D60D4)
		t.accent_pressed = rgb(0x2856BE)
		t.control = rgb(0x31343B)
		t.control_hover = rgb(0x3A3D45)
		t.control_pressed = rgb(0x2B2E35)
		t.control_border = rgb(0x41444C)
		t.selection = rgb(0x243860)
		t.selection_text = rgb(0x99BAFF)
		t.hover = rgb(0x262930)
		t.danger = rgb(0xEF5350)
		// Dark text on red: every state keeps 4.5:1, so pressed darkens less.
		t.danger_hover = rgb(0xE54B48)
		t.danger_pressed = rgb(0xD94542)
		t.danger_text = rgb(0x120606)
		t.danger_subtle = rgb(0x3F252C)
		t.danger_subtle_hover = rgb(0x4A2A33)
		t.danger_subtle_pressed = rgb(0x55303A)
		t.danger_subtle_text = rgb(0xFF919B)
		t.focus = rgb(0x60A5FA)
		t.success = rgb(0x4ADE80)
		t.warning = rgb(0xFBBF24)
		t.shadow_raised = {offset = {0, 10}, blur = 26, color = rgba(0x000000, 132)}
		t.shadow_popover = {offset = {0, 6}, blur = 18, color = rgba(0x000000, 112)}
		t.shadow_control = {offset = {0, 1}, blur = 2, color = rgba(0x000000, 110)}
		t.shadow_thumb = {offset = {0, 1}, blur = 3, color = rgba(0x000000, 150)}
		t.track = rgb(0x474B55)
		t.sheet_translucent = rgba(0x16181C, 228)
		t.surface_translucent = rgba(0x1E2026, 232)
		t.raised_translucent = rgba(0x25282F, 238)
	}
	if high_contrast {
		t.high_contrast = true
		t.border = t.border_strong
		t.control_border = t.border_strong
		t.thumb_border = t.border_strong
		t.track = t.border_strong
		t.text_muted = t.text
		t.sheet_translucent = t.sheet
		t.surface_translucent = t.surface
		t.raised_translucent = t.surface_raised
	}
	t.code = scheme == .Light ? highlight.theme_light(high_contrast) : highlight.theme_dark(high_contrast)
	return with_density(t, density)
}

// with_density returns t with its metrics set for density. It works on any
// token set, a skin's included, by scaling the metrics it has: Compact sets
// control_h to 13/16 of it (32 to 26), row_h to 3/4 (32 to 24), pad to 2/3,
// gap to 3/4, indent to 7/9, and takes one point off radius, font_body,
// font_control and font_small and two off font_heading and icon_size. Tokens already at a density are
// changed only by a different one, so applying it twice is safe; going back
// to Comfortable reverses Compact.
with_density :: proc(t: Tokens, density: Density) -> Tokens {
	out := t
	if out.density == density {
		return out
	}
	Metric :: struct {
		v:     ^f32,
		ratio: f32,
		delta: f32,
	}
	metrics := [?]Metric{
		{&out.control_h, 13.0 / 16, 0},
		{&out.row_h, 3.0 / 4, 0},
		{&out.pad, 2.0 / 3, 0},
		{&out.gap, 3.0 / 4, 0},
		{&out.indent, 7.0 / 9, 0},
		{&out.radius, 1, 1},
		{&out.font_body, 1, 1},
		{&out.font_control, 1, 1},
		{&out.font_small, 1, 1},
		{&out.font_heading, 1, 2},
		{&out.icon_size, 1, 2},
	}
	to_compact := density == .Compact
	for m in metrics {
		if to_compact {
			m.v^ = max(m.v^ * m.ratio - m.delta, 0)
		} else {
			m.v^ = (m.v^ + m.delta) / m.ratio
		}
	}
	out.density = density
	return out
}

// dense is a length that differs by density, in scaled units: comfortable
// at Comfortable, compact at Compact.
@(private = "package")
dense :: proc(t: Tokens, comfortable, compact: f32) -> f32 {
	return px(t, t.density == .Compact ? compact : comfortable)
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
		// A translucent neutral thumb over whatever the page shows, with
		// no track at rest; it darkens while dragged.
		scrollbar_track        = Color{},
		// Alpha 140 keeps the thumb at 3:1 against the sheet and surface
		// (WCAG 1.4.11) in both schemes.
		scrollbar_thumb        = Color{t.text.r, t.text.g, t.text.b, t.high_contrast ? 255 : 140},
		scrollbar_thumb_active = Color{t.text.r, t.text.g, t.text.b, t.high_contrast ? 255 : 190},
	}
}

// Material_Surface_Role names a surface sitting over a native window material (#439).
Material_Surface_Role :: enum u8 {
	Sheet,   // window background (sheet_translucent -> sheet)
	Surface, // sidebar / toolbar / chrome panel (surface_translucent -> surface)
	Raised,  // popover / HUD / floating card (raised_translucent -> surface_raised)
}

// material_color resolves a surface fill for a window material and
// accessibility state (#439). Returns the translucent fill only when
// active_material != .None, !reduce_transparency, and !t.high_contrast;
// otherwise returns the readable opaque fallback (a = 255).
material_color :: proc(
	t: Tokens,
	role: Material_Surface_Role,
	active_material: dagda.Window_Material,
	reduce_transparency := false,
) -> Color {
	opaque: Color
	translucent: Color
	switch role {
	case .Sheet:
		opaque = t.sheet
		translucent = t.sheet_translucent
	case .Surface:
		opaque = t.surface
		translucent = t.surface_translucent
	case .Raised:
		opaque = t.surface_raised
		translucent = t.raised_translucent
	}
	// If a custom skin left the translucent token zeroed, derive a balanced
	// alpha from its opaque colour.
	if translucent.a == 0 && translucent.r == 0 && translucent.g == 0 && translucent.b == 0 {
		translucent = opaque
		switch role {
		case .Sheet:   translucent.a = 234
		case .Surface: translucent.a = 236
		case .Raised:  translucent.a = 240
		}
	}
	if active_material == .None || reduce_transparency || t.high_contrast {
		opaque.a = 255
		return opaque
	}
	return translucent
}

// palette_for_material maps tokens onto the host's window palette with
// translucent sheet/chrome fills when a live window material is active (#439).
// When active_material is .None, reduce_transparency is true, or high_contrast
// is true (including headless/--snap runs), returns the exact opaque palette_of(t).
palette_for_material :: proc(
	t: Tokens,
	active_material: dagda.Window_Material,
	reduce_transparency := false,
) -> dagda.Palette {
	p := palette_of(t)
	if active_material != .None && !reduce_transparency && !t.high_contrast {
		sheet := material_color(t, .Sheet, active_material, reduce_transparency)
		p.background = sheet
		p.letterbox = sheet
		p.sheet = sheet
		p.chrome_bar = material_color(t, .Surface, active_material, reduce_transparency)
		p.chrome_surface = material_color(t, .Raised, active_material, reduce_transparency)
	}
	return p
}
