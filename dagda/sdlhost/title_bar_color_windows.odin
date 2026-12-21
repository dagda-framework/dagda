#+build windows
package sdlhost

import win "core:sys/windows"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Windows backend for the system title bar colours (#449).

@(private = "file")
DWMWA_USE_IMMERSIVE_DARK_MODE_19 :: win.DWORD(19) // Windows 10 before 20H1
@(private = "file")
DWMWA_USE_IMMERSIVE_DARK_MODE :: win.DWORD(20)
@(private = "file")
DWMWA_BORDER_COLOR :: win.DWORD(34)
@(private = "file")
DWMWA_CAPTION_COLOR :: win.DWORD(35)
@(private = "file")
DWMWA_TEXT_COLOR :: win.DWORD(36)
@(private = "file")
DWMWA_COLOR_DEFAULT :: u32(0xFFFFFFFF)

// title_bar_colorref packs c as a Win32 COLORREF (0x00BBGGRR).
@(private = "package")
title_bar_colorref :: proc(c: dagda.Color) -> u32 {
	return u32(c.r) | u32(c.g) << 8 | u32(c.b) << 16
}

@(private = "file")
title_bar_from_colorref :: proc(v: u32) -> dagda.Color {
	return {u8(v), u8(v >> 8), u8(v >> 16), 255}
}

@(private = "file")
title_bar_win_hwnd :: proc(h: ^Host) -> win.HWND {
	if string(sdl.GetCurrentVideoDriver()) != "windows" {
		return nil
	}
	props := sdl.GetWindowProperties(h.window)
	if props == 0 {
		return nil
	}
	return win.HWND(sdl.GetPointerProperty(props, sdl.PROP_WINDOW_WIN32_HWND_POINTER, nil))
}

@(private = "file")
title_bar_win_set_color :: proc(hwnd: win.HWND, attr: win.DWORD, value: u32) -> (got: dagda.Color, ok: bool) {
	v := value
	if !win.SUCCEEDED(win.DwmSetWindowAttribute(hwnd, attr, &v, size_of(v))) {
		return {}, false // Windows 10: colour attributes are not supported
	}
	back: u32
	if !win.SUCCEEDED(win.DwmGetWindowAttribute(hwnd, attr, &back, size_of(back))) {
		return title_bar_from_colorref(value), true
	}
	return title_bar_from_colorref(back), true
}

@(private = "package")
title_bar_color_platform_apply :: proc(h: ^Host, want: Title_Bar_Colors) {
	rep := &h.title_bar_color.report
	rep^ = {platform = "none"}
	hwnd := title_bar_win_hwnd(h)
	if hwnd == nil {
		return
	}
	rep.platform = "windows"

	dark := win.BOOL(want.dark)
	if win.SUCCEEDED(win.DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, &dark, size_of(dark))) ||
	   win.SUCCEEDED(win.DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE_19, &dark, size_of(dark))) {
		rep.dark_ok, rep.dark = true, want.dark
	}
	caption := want.has_caption ? title_bar_colorref(want.caption) : DWMWA_COLOR_DEFAULT
	text := want.has_text ? title_bar_colorref(want.text) : DWMWA_COLOR_DEFAULT
	border := want.has_border ? title_bar_colorref(want.border) : DWMWA_COLOR_DEFAULT
	rep.caption, rep.caption_ok = title_bar_win_set_color(hwnd, DWMWA_CAPTION_COLOR, caption)
	rep.text, rep.text_ok = title_bar_win_set_color(hwnd, DWMWA_TEXT_COLOR, text)
	rep.border, rep.border_ok = title_bar_win_set_color(hwnd, DWMWA_BORDER_COLOR, border)
	// Only report colours that were asked for; defaults read back as white.
	rep.caption_ok = rep.caption_ok && want.has_caption
	rep.text_ok = rep.text_ok && want.has_text
	rep.border_ok = rep.border_ok && want.has_border
}
