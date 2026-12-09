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
}

APPEARANCE_DEFAULT_ACCENT :: Color{52, 108, 194, 255}
APPEARANCE_MIN_TEXT_SCALE :: f32(0.5)
APPEARANCE_MAX_TEXT_SCALE :: f32(4.0)

appearance_default :: proc() -> System_Appearance {
	return {
		color_scheme   = .Dark,
		accent         = APPEARANCE_DEFAULT_ACCENT,
		has_accent     = false,
		text_scale     = 1.0,
		contrast       = .Normal,
		reduced_motion = false,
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
	return a.color_scheme == b.color_scheme &&
	       a.has_accent == b.has_accent &&
	       a.accent == b.accent &&
	       a.text_scale == b.text_scale &&
	       a.contrast == b.contrast &&
	       a.reduced_motion == b.reduced_motion &&
	       a.locale == b.locale &&
	       a.ui_font_family == b.ui_font_family &&
	       a.ui_font_size == b.ui_font_size
}

// appearance_ui_font_px converts ui_font_size from points to logical pixels
// (96 per inch, 72 points per inch), or returns 0 when no size is known.
appearance_ui_font_px :: proc(a: System_Appearance) -> f32 {
	if !(a.ui_font_size > 0) || math.is_inf(a.ui_font_size) {
		return 0
	}
	return a.ui_font_size * 96.0 / 72.0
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
