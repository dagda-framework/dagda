package dagda

import "core:strings"

// Omarchy theme colours (#308): parsing of
// <state>/omarchy/current/theme/colors.toml into a Desktop_Palette.
//
// The mapping follows Strata's Omarchy mapping: window uses background,
// pane uses dark_background, hover uses lighter_background, border uses
// muted, selection uses selection, accent uses accent, and danger uses
// red. Any missing value is derived from background and foreground. A
// file that is half-written or invalid does not parse, so the caller can
// keep the last valid palette.

@(private = "file")
omarchy_hex :: proc(s: string) -> (Color, bool) {
	t := strings.trim_space(s)
	if strings.has_prefix(t, "#") {
		t = t[1:]
	}
	if len(t) != 6 && len(t) != 8 {
		return {}, false
	}
	nibble :: proc(c: u8) -> (u8, bool) {
		switch {
		case c >= '0' && c <= '9': return c - '0', true
		case c >= 'a' && c <= 'f': return c - 'a' + 10, true
		case c >= 'A' && c <= 'F': return c - 'A' + 10, true
		}
		return 0, false
	}
	byte_at :: proc(t: string, i: int) -> (u8, bool) {
		hi, ok_hi := nibble(t[i])
		lo, ok_lo := nibble(t[i + 1])
		return hi << 4 | lo, ok_hi && ok_lo
	}
	r, ok_r := byte_at(t, 0)
	g, ok_g := byte_at(t, 2)
	b, ok_b := byte_at(t, 4)
	a: u8 = 255
	ok_a := true
	if len(t) == 8 {
		a, ok_a = byte_at(t, 6)
	}
	if !ok_r || !ok_g || !ok_b || !ok_a {
		return {}, false
	}
	return {r, g, b, a}, true
}

// color_mix blends a toward b by t (0 keeps a, 1 gives b); alpha from a.
color_mix :: proc(a, b: Color, t: f32) -> Color {
	m :: proc(x, y: u8, t: f32) -> u8 {
		return u8(clamp(f32(x) + (f32(y) - f32(x)) * t + 0.5, 0, 255))
	}
	return {m(a.r, b.r, t), m(a.g, b.g, t), m(a.b, b.b, t), a.a}
}

@(private = "file")
Omarchy_Colors :: struct {
	mode:             string,
	has_mode:         bool,
	background:       Maybe(Color),
	foreground:       Maybe(Color),
	dark_background:  Maybe(Color),
	lighter_background: Maybe(Color),
	muted:            Maybe(Color),
	accent:           Maybe(Color),
	selection:        Maybe(Color),
	dark_foreground:  Maybe(Color),
	red:              Maybe(Color),
}

// omarchy_parse_colors_toml parses the text of an Omarchy colors.toml.
// ok is false for a half-written or invalid file: a malformed line, an
// invalid colour for a known key, a mode that is not dark or light, or a
// missing background or foreground. Unknown keys are ignored.
omarchy_parse_colors_toml :: proc(text: string) -> (palette: Desktop_Palette, scheme: Color_Scheme, ok: bool) {
	colors: Omarchy_Colors
	rest := text
	for len(rest) > 0 {
		line: string
		if nl := strings.index_byte(rest, '\n'); nl >= 0 {
			line, rest = rest[:nl], rest[nl + 1:]
		} else {
			line, rest = rest, ""
		}
		trimmed := strings.trim_space(line)
		if len(trimmed) == 0 || strings.has_prefix(trimmed, "#") || strings.has_prefix(trimmed, "[") {
			continue
		}
		eq := strings.index_byte(trimmed, '=')
		if eq <= 0 {
			return {}, .Unspecified, false
		}
		key := strings.trim_space(trimmed[:eq])
		raw := strings.trim_space(trimmed[eq + 1:])
		// A trailing comment outside the quoted value is allowed.
		value: string
		if strings.has_prefix(raw, "\"") {
			end := strings.index_byte(raw[1:], '"')
			if end < 0 {
				return {}, .Unspecified, false
			}
			value = raw[1:1 + end]
			tail := strings.trim_space(raw[1 + end + 1:])
			if len(tail) > 0 && !strings.has_prefix(tail, "#") {
				return {}, .Unspecified, false
			}
		} else if strings.has_prefix(raw, "'") {
			end := strings.index_byte(raw[1:], '\'')
			if end < 0 {
				return {}, .Unspecified, false
			}
			value = raw[1:1 + end]
		} else {
			// Bare values (numbers, booleans) only occur for keys we ignore.
			switch key {
			case "mode", "background", "foreground", "dark_background", "lighter_background",
			     "muted", "accent", "selection", "dark_foreground", "red":
				return {}, .Unspecified, false
			}
			continue
		}
		switch key {
		case "mode":
			colors.mode, colors.has_mode = value, true
		case "background", "foreground", "dark_background", "lighter_background",
		     "muted", "accent", "selection", "dark_foreground", "red":
			c, valid := omarchy_hex(value)
			if !valid {
				return {}, .Unspecified, false
			}
			switch key {
			case "background":        colors.background = c
			case "foreground":        colors.foreground = c
			case "dark_background":   colors.dark_background = c
			case "lighter_background": colors.lighter_background = c
			case "muted":             colors.muted = c
			case "accent":            colors.accent = c
			case "selection":         colors.selection = c
			case "dark_foreground":   colors.dark_foreground = c
			case "red":               colors.red = c
			}
		}
	}

	bg, has_bg := colors.background.?
	fg, has_fg := colors.foreground.?
	if !has_bg || !has_fg {
		return {}, .Unspecified, false
	}
	if colors.has_mode {
		switch colors.mode {
		case "dark":  scheme = .Dark
		case "light": scheme = .Light
		case: return {}, .Unspecified, false
		}
	} else {
		scheme = color_relative_luminance(bg) < 0.5 ? .Dark : .Light
	}

	black := Color{0, 0, 0, 255}
	palette.window = bg
	palette.pane = colors.dark_background.? or_else color_mix(bg, black, 0.18)
	palette.hover = colors.lighter_background.? or_else color_mix(bg, fg, 0.12)
	palette.border = colors.muted.? or_else color_mix(bg, fg, 0.28)
	palette.text = fg
	palette.dim_text = colors.dark_foreground.? or_else color_mix(fg, bg, 0.38)
	palette.accent = colors.accent.? or_else fg
	palette.selection = colors.selection.? or_else color_mix(bg, palette.accent, 0.45)
	palette.danger = colors.red.? or_else Color{214, 69, 69, 255}
	return desktop_palette_fix_contrast(palette), scheme, true
}

// omarchy_appearance applies a parsed colors.toml text to base: the
// scheme comes from mode, the accent from the palette, and the palette
// itself is stored with source .Omarchy. On a half-written or invalid
// file it returns base unchanged and ok=false, so a caller holding the
// previous appearance keeps the last valid palette.
omarchy_appearance :: proc(base: System_Appearance, colors_toml: string) -> (out: System_Appearance, ok: bool) {
	palette, scheme, parsed := omarchy_parse_colors_toml(colors_toml)
	if !parsed {
		return base, false
	}
	out = base
	out.color_scheme = scheme
	out.desktop_palette = palette
	out.palette_source = .Omarchy
	out.accent = palette.accent
	out.has_accent = true
	return appearance_normalize(out), true
}
