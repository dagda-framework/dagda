package dagda

import "core:math"

// System appearance and accessibility preferences (issue #170, coordinated
// with #161 reduced motion).
//
// Platform-neutral data model kept in dagda core so apps, tools, and
// js_wasm32 consumers can read and normalize appearance values without native
// dependencies.

Color_Scheme :: enum u8 {
	Unspecified,
	Light,
	Dark,
}

Contrast_Mode :: enum u8 {
	Normal,
	High,
}

// Scrollbar_Style reflects the desktop's scroll bar preference (#440):
//   - .Always:  classic always-visible scroll bars (zero value, and default
//               for headless snapshots so existing captures stay unchanged).
//   - .Overlay: thin overlay bars that appear while scrolling or hovering near
//               the edge, then fade out.
Scrollbar_Style :: enum u8 {
	Always,
	Overlay,
}

// Palette_Source says where a System_Appearance's desktop palette came
// from (#308). .Portal is reserved for a future portal that supplies a
// full palette; no platform backend sets it today, so off Omarchy a
// palette is either .Omarchy or absent (.None, desktop_palette nil).
Palette_Source :: enum u8 {
	None,
	Omarchy,
	Portal,
}

// Desktop_Palette is the desktop's semantic colour palette (#308):
// window is the window background, pane a raised panel or menu surface,
// hover the hovered row, border an outline, text the main text colour,
// dim_text secondary text, accent the accent colour, selection the
// selected row, and danger a destructive or error colour.
Desktop_Palette :: struct {
	window:   Color,
	pane:     Color,
	hover:    Color,
	border:   Color,
	text:     Color,
	dim_text: Color,
	accent:   Color,
	selection: Color,
	danger:   Color,
}

// System_Appearance describes the desktop's current appearance and
// accessibility preferences.
//
// Fields:
//   - color_scheme:   .Light, .Dark, or .Unspecified if the OS did not report one
//   - accent:         system accent colour when has_accent is true (otherwise default blue)
//   - has_accent:     true when the platform or override supplied an explicit accent colour
//   - text_scale:     user text scale multiplier (1.0 = 100%, clamped to [0.5, 4.0])
//   - contrast:       .Normal or .High (increased contrast)
//   - reduced_motion: true when the user prefers reduced motion (used by #161 transitions)
//   - locale:         BCP-47 locale tag (empty if unspecified or default)
//   - ui_font_family: the desktop's interface font family (#307), for example
//                     "Adwaita Sans"; empty when the platform does not report one
//   - ui_font_size:   that font's size in points, as the desktop states it
//                     (0 when it gives none); appearance_ui_font_px converts it
System_Appearance :: struct {
	color_scheme:   Color_Scheme,
	accent:         Color,
	has_accent:     bool,
	text_scale:     f32,
	contrast:       Contrast_Mode,
	reduced_motion: bool,
	locale:         string,
	// Desktop interface font (#307).
	ui_font_family: string,
	ui_font_size:   f32,
	// Desktop palette (#308), appended after the fields above as one
	// block. desktop_palette is nil when the desktop supplied no
	// palette; palette_source then is .None.
	desktop_palette: Maybe(Desktop_Palette),
	palette_source:  Palette_Source,
	// Desktop scroll bar visibility preference (#440): macOS "Show scroll
	// bars", Windows "Always show scrollbars", Linux overlay-scrolling.
	scrollbar_style: Scrollbar_Style,
	// Accessibility preference to disable window translucency/vibrancy (#439):
	// macOS "Reduce transparency", Windows "Transparency effects" off, or
	// DAGDA_REDUCE_TRANSPARENCY / driver prefer override.
	reduce_transparency: bool,
}

APPEARANCE_DEFAULT_ACCENT :: Color{52, 108, 194, 255}
APPEARANCE_MIN_TEXT_SCALE :: f32(0.5)
APPEARANCE_MAX_TEXT_SCALE :: f32(4.0)

appearance_default :: proc() -> System_Appearance {
	return {
		color_scheme        = .Dark,
		accent              = APPEARANCE_DEFAULT_ACCENT,
		has_accent          = false,
		text_scale          = 1.0,
		contrast            = .Normal,
		reduced_motion      = false,
		reduce_transparency = false,
	}
}

// appearance_normalize clamps text_scale to [0.5, 4.0] (defaulting non-finite
// or <= 0 to 1.0) and fills the default accent colour when has_accent is false.
appearance_normalize :: proc(a: System_Appearance) -> System_Appearance {
	out := a
	if math.is_nan(out.text_scale) || math.is_inf(out.text_scale) || out.text_scale <= 0 {
		out.text_scale = 1.0
	} else {
		out.text_scale = clamp(out.text_scale, APPEARANCE_MIN_TEXT_SCALE, APPEARANCE_MAX_TEXT_SCALE)
	}
	if !out.has_accent {
		out.accent = APPEARANCE_DEFAULT_ACCENT
	}
	if math.is_nan(out.ui_font_size) || math.is_inf(out.ui_font_size) || out.ui_font_size < 0 {
		out.ui_font_size = 0
	}
	return out
}

appearance_equal :: proc(a, b: System_Appearance) -> bool {
	pa, has_a := a.desktop_palette.?
	pb, has_b := b.desktop_palette.?
	palette_same := has_a == has_b && (!has_a || pa == pb)
	return a.color_scheme == b.color_scheme &&
	       a.has_accent == b.has_accent &&
	       a.accent == b.accent &&
	       a.text_scale == b.text_scale &&
	       a.contrast == b.contrast &&
	       a.reduced_motion == b.reduced_motion &&
	       a.locale == b.locale &&
	       a.ui_font_family == b.ui_font_family &&
	       a.ui_font_size == b.ui_font_size &&
	       a.palette_source == b.palette_source &&
	       a.scrollbar_style == b.scrollbar_style &&
	       a.reduce_transparency == b.reduce_transparency &&
	       palette_same
}

// appearance_ui_font_px converts ui_font_size from points to logical pixels
// (96 per inch, 72 points per inch), or returns 0 when no size is known.
appearance_ui_font_px :: proc(a: System_Appearance) -> f32 {
	if !(a.ui_font_size > 0) || math.is_inf(a.ui_font_size) {
		return 0
	}
	return a.ui_font_size * 96.0 / 72.0
}

palette_source_name :: proc(s: Palette_Source) -> string {
	switch s {
	case .None:    return "none"
	case .Omarchy: return "omarchy"
	case .Portal:  return "portal"
	}
	return "none"
}

scrollbar_style_name :: proc(s: Scrollbar_Style) -> string {
	switch s {
	case .Always:  return "always"
	case .Overlay: return "overlay"
	}
	return "always"
}

// color_relative_luminance is WCAG 2's relative luminance of an sRGB colour.
color_relative_luminance :: proc(c: Color) -> f64 {
	lin :: proc(v: u8) -> f64 {
		s := f64(v) / 255.0
		return s <= 0.04045 ? s / 12.92 : math.pow((s + 0.055) / 1.055, 2.4)
	}
	return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b)
}

// color_contrast_ratio is WCAG 2's contrast ratio of two colours, 1 to 21.
color_contrast_ratio :: proc(a, b: Color) -> f64 {
	x, y := color_relative_luminance(a) + 0.05, color_relative_luminance(b) + 0.05
	return max(x, y) / min(x, y)
}

DESKTOP_PALETTE_MIN_TEXT_CONTRAST :: f64(4.5)

// desktop_palette_fix_contrast returns p with its text colour adjusted
// when it falls below 4.5:1 against the window or pane colours it is
// drawn on (#308). The replacement is black or white, whichever gives
// the higher worst-case ratio; one of the two always reaches 4.5:1
// against a single background.
desktop_palette_fix_contrast :: proc(p: Desktop_Palette) -> Desktop_Palette {
	out := p
	needs_fix := color_contrast_ratio(out.text, out.window) < DESKTOP_PALETTE_MIN_TEXT_CONTRAST ||
		color_contrast_ratio(out.text, out.pane) < DESKTOP_PALETTE_MIN_TEXT_CONTRAST
	if !needs_fix {
		return out
	}
	worst :: proc(text: Color, p: Desktop_Palette) -> f64 {
		return min(color_contrast_ratio(text, p.window), color_contrast_ratio(text, p.pane))
	}
	black := Color{0, 0, 0, 255}
	white := Color{255, 255, 255, 255}
	out.text = worst(white, p) >= worst(black, p) ? white : black
	return out
}

color_scheme_name :: proc(s: Color_Scheme) -> string {
	switch s {
	case .Unspecified: return "unspecified"
	case .Light:       return "light"
	case .Dark:        return "dark"
	}
	return "unspecified"
}

contrast_mode_name :: proc(c: Contrast_Mode) -> string {
	switch c {
	case .Normal: return "normal"
	case .High:   return "high"
	}
	return "normal"
}
