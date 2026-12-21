package sdlhost

import "core:fmt"
import "dagda:dagda"

// System title bar colours (#449).
//
// App.palette's title_bar, title_bar_text and title_bar_border colour the
// system title bar so it matches the app's theme:
//
//   - Windows 11: DWMWA_CAPTION_COLOR, DWMWA_TEXT_COLOR and
//     DWMWA_BORDER_COLOR, plus DWMWA_USE_IMMERSIVE_DARK_MODE so the window
//     buttons' glyphs are light on a dark bar. Windows 10 ignores the colours
//     but honours dark mode.
//   - macOS: the window's appearance (dark or light) follows title_bar, and
//     the title bar shows title_bar as its background.
//   - Linux and headless drivers: nothing; the desktop draws the bar.
//
// Nothing is applied while every field is nil, so an app that sets none
// keeps the system title bar exactly as before. Rewriting the palette and
// requesting a rebuild (as a theme switch does) restyles the bar at the
// next frame; clearing the fields puts the system colours back.

// Title_Bar_Colors is what the host wants the title bar to look like.
@(private = "package")
Title_Bar_Colors :: struct {
	set:        bool, // any field was given; false restores the system look
	caption:    dagda.Color,
	has_caption: bool,
	text:       dagda.Color,
	has_text:   bool,
	border:     dagda.Color,
	has_border: bool,
	dark:       bool, // light glyphs and dark appearance
}

@(private = "package")
Title_Bar_Color_State :: struct {
	applied:    bool, // last is on the window
	last:       Title_Bar_Colors,
	ever_set:   bool, // colours were applied once, so unset must restore
	accepted:   Title_Bar_Accepted, // what the platform took at the last apply
	hooked:     bool, // Windows: the window is subclassed to re-apply after SDL resets
}

// Title_Bar_Accepted records which parts of the last apply the platform
// took; `title-bar-color` reports the rest as refused.
@(private = "package")
Title_Bar_Accepted :: struct {
	caption, text, border, dark: bool,
}

// Title_Bar_Readback is what `title-bar-color` can say about one value.
@(private = "package")
Title_Bar_Readback :: enum u8 {
	Not_Asked,  // "-": the palette does not set it, or the platform has no title bar
	Refused,    // "x": the platform refused it (Windows 10 has no caption colours)
	Unreadable, // "?": accepted, but the platform cannot read it back
	Read,       // the value read back from the window now
}

@(private = "package")
Title_Bar_Color_Value :: struct {
	state: Title_Bar_Readback,
	color: dagda.Color,
}

// Title_Bar_Color_Report is read from the window when `title-bar-color` is
// asked, not remembered from the last apply, so it shows a reset made
// behind Dagda's back.
@(private = "package")
Title_Bar_Color_Report :: struct {
	platform: string, // "windows", "cocoa" or "none"
	caption:  Title_Bar_Color_Value,
	text:     Title_Bar_Color_Value,
	border:   Title_Bar_Color_Value,
	dark:     Title_Bar_Readback,
	dark_on:  bool,
}

// title_bar_readback_string formats one report value for `title-bar-color`.
@(private = "package")
title_bar_readback_string :: proc(v: Title_Bar_Color_Value, allocator := context.temp_allocator) -> string {
	switch v.state {
	case .Not_Asked:  return "-"
	case .Refused:    return "x"
	case .Unreadable: return "?"
	case .Read:       return fmt.aprintf("%02X%02X%02X", v.color.r, v.color.g, v.color.b, allocator = allocator)
	}
	return "-"
}

// title_bar_dark_string formats the dark-mode report value.
@(private = "package")
title_bar_dark_string :: proc(state: Title_Bar_Readback, on: bool) -> string {
	switch state {
	case .Not_Asked:  return "-"
	case .Refused:    return "x"
	case .Unreadable: return "?"
	case .Read:       return on ? "1" : "0"
	}
	return "-"
}

// title_bar_color_is_dark reports whether light text reads better on c:
// a Rec. 709 weighted sum of the gamma-encoded channels below one half (a
// cheap approximation of relative luminance, which would linearise first).
@(private = "package")
title_bar_color_is_dark :: proc(c: dagda.Color) -> bool {
	l := 0.2126 * f32(c.r) + 0.7152 * f32(c.g) + 0.0722 * f32(c.b)
	return l < 128
}

// title_bar_colors_want is what palette asks for; system_dark is the
// desktop's scheme, used for dark mode when only text or border is set.
@(private = "package")
title_bar_colors_want :: proc(palette: ^dagda.Palette, system_dark: bool) -> (want: Title_Bar_Colors) {
	want.dark = system_dark
	if palette == nil {
		return
	}
	if c, ok := palette.title_bar.?; ok {
		want.caption, want.has_caption = c, true
		want.dark = title_bar_color_is_dark(c)
		// Text defaults to black or white for contrast with the bar.
		want.text = want.dark ? dagda.Color{255, 255, 255, 255} : dagda.Color{0, 0, 0, 255}
		want.has_text = true
	}
	if c, ok := palette.title_bar_text.?; ok {
		want.text, want.has_text = c, true
	}
	if c, ok := palette.title_bar_border.?; ok {
		want.border, want.has_border = c, true
	}
	want.set = want.has_caption || want.has_text || want.has_border
	return
}

// title_bar_color_sync applies App.palette's title bar colours when they
// differ from what is on the window. Called once the appearance is known
// (appearance_init, before the window is first shown when colours are set)
// and before each present.
@(private = "package")
title_bar_color_sync :: proc(h: ^Host) {
	if h == nil || h.window == nil {
		return
	}
	want := title_bar_colors_want(h.app.palette, h.appearance.current.color_scheme == .Dark)
	st := &h.title_bar_color
	if !want.set && !st.ever_set {
		return // never touched: leave the system title bar alone
	}
	if st.applied && st.last == want {
		return
	}
	st.accepted = title_bar_color_platform_apply(h, want)
	st.last = want
	st.applied = true
	if want.set {
		st.ever_set = true
	}
}

// title_bar_color_invalidate makes the next frame apply the colours again,
// after Dagda's effective appearance changes (the system dark mode used when
// only text or border is set may have changed).
@(private = "package")
title_bar_color_invalidate :: proc(h: ^Host) {
	if h != nil {
		h.title_bar_color.applied = false
	}
}

// title_bar_color_wants_hidden_start reports whether a new window should be
// created hidden and shown only after title_bar_color_sync, so it never
// shows the system title bar colour first. Only where colours apply.
@(private = "package")
title_bar_color_wants_hidden_start :: proc(palette: ^dagda.Palette, headless: bool) -> bool {
	when ODIN_OS == .Windows || ODIN_OS == .Darwin {
		return !headless && title_bar_colors_want(palette, false).set
	} else {
		return false
	}
}
