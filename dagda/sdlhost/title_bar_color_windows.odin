#+build windows
package sdlhost

import "base:runtime"
import win "core:sys/windows"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Windows backend for the system title bar colours (#449).
//
// SDL owns DWMWA_USE_IMMERSIVE_DARK_MODE too: on every WM_SETTINGCHANGE
// "ImmersiveColorSet" (a theme switch, but also an accent colour change,
// which sends no SDL event) it sets it back from the system theme. Once
// colours are set, the window is subclassed so the app's dark mode is put
// back straight after SDL's.
//
// DWM accepts the caption, text and border colours but does not read them
// back (DwmGetWindowAttribute returns E_INVALIDARG for 34-36 on Windows 11),
// so `title-bar-color` reports them as "?" once accepted. Dark mode reads
// back.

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

@(private = "file")
TBC_SUBCLASS_ID :: win.UINT_PTR(0xDA6DA449)
@(private = "file")
TBC_WM_SETTINGCHANGE :: win.UINT(0x001A)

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
	if h == nil || h.window == nil || string(sdl.GetCurrentVideoDriver()) != "windows" {
		return nil
	}
	props := sdl.GetWindowProperties(h.window)
	if props == 0 {
		return nil
	}
	return win.HWND(sdl.GetPointerProperty(props, sdl.PROP_WINDOW_WIN32_HWND_POINTER, nil))
}

@(private = "file")
title_bar_win_set_dark :: proc "contextless" (hwnd: win.HWND, dark: bool) -> bool {
	v := win.BOOL(dark)
	return win.SUCCEEDED(win.DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, &v, size_of(v))) ||
	       win.SUCCEEDED(win.DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE_19, &v, size_of(v)))
}

@(private = "file")
title_bar_win_get_dark :: proc(hwnd: win.HWND) -> (dark: bool, ok: bool) {
	v: win.BOOL
	if win.SUCCEEDED(win.DwmGetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, &v, size_of(v))) ||
	   win.SUCCEEDED(win.DwmGetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE_19, &v, size_of(v))) {
		return v != false, true
	}
	return false, false
}

@(private = "file")
title_bar_win_set_color :: proc(hwnd: win.HWND, attr: win.DWORD, value: u32) -> bool {
	v := value
	return win.SUCCEEDED(win.DwmSetWindowAttribute(hwnd, attr, &v, size_of(v)))
}

// title_bar_win_is_immersive_color_set reports whether a WM_SETTINGCHANGE
// lParam names "ImmersiveColorSet", the change SDL answers by resetting dark
// mode.
@(private = "file")
title_bar_win_is_immersive_color_set :: proc "contextless" (lparam: win.LPARAM) -> bool {
	if lparam == 0 {
		return false
	}
	want := win.L("ImmersiveColorSet")
	got := ([^]u16)(uintptr(lparam))
	want_units := ([^]u16)(want)
	for i := 0; ; i += 1 {
		if got[i] != want_units[i] {
			return false
		}
		if want_units[i] == 0 {
			return true
		}
	}
}

@(private = "file")
title_bar_win_subclass_proc :: proc "system" (
	hwnd: win.HWND,
	msg: win.UINT,
	wparam: win.WPARAM,
	lparam: win.LPARAM,
	subclass_id: win.UINT_PTR,
	ref_data: win.DWORD_PTR,
) -> win.LRESULT {
	// SDL's handler runs first and sets dark mode from the system theme.
	res := win.DefSubclassProc(hwnd, msg, wparam, lparam)
	if msg == TBC_WM_SETTINGCHANGE && wparam == 0 && title_bar_win_is_immersive_color_set(lparam) {
		context = runtime.default_context()
		h := (^Host)(uintptr(ref_data))
		if h != nil && h.title_bar_color.applied && h.title_bar_color.last.set {
			_ = title_bar_win_set_dark(hwnd, h.title_bar_color.last.dark)
		}
	}
	return res
}

@(private = "package")
title_bar_color_platform_apply :: proc(h: ^Host, want: Title_Bar_Colors) -> (acc: Title_Bar_Accepted) {
	hwnd := title_bar_win_hwnd(h)
	if hwnd == nil {
		return
	}
	dark := want.dark
	if !want.set {
		// Back to what SDL itself sets: the real system theme, not Dagda's
		// overrides.
		dark = sdl.GetSystemTheme() == .DARK
	}
	acc.dark = title_bar_win_set_dark(hwnd, dark)
	caption := want.has_caption ? title_bar_colorref(want.caption) : DWMWA_COLOR_DEFAULT
	text := want.has_text ? title_bar_colorref(want.text) : DWMWA_COLOR_DEFAULT
	border := want.has_border ? title_bar_colorref(want.border) : DWMWA_COLOR_DEFAULT
	acc.caption = title_bar_win_set_color(hwnd, DWMWA_CAPTION_COLOR, caption)
	acc.text = title_bar_win_set_color(hwnd, DWMWA_TEXT_COLOR, text)
	acc.border = title_bar_win_set_color(hwnd, DWMWA_BORDER_COLOR, border)
	if want.set && !h.title_bar_color.hooked {
		win.SetWindowSubclass(hwnd, title_bar_win_subclass_proc, TBC_SUBCLASS_ID, win.DWORD_PTR(uintptr(h)))
		h.title_bar_color.hooked = true
	}
	return
}

// title_bar_color_platform_report reads what the window has now.
@(private = "package")
title_bar_color_platform_report :: proc(h: ^Host) -> (rep: Title_Bar_Color_Report) {
	rep.platform = "none"
	hwnd := title_bar_win_hwnd(h)
	if hwnd == nil {
		return
	}
	rep.platform = "windows"
	st := &h.title_bar_color
	color :: proc(hwnd: win.HWND, attr: win.DWORD, asked, accepted: bool, applied: bool) -> Title_Bar_Color_Value {
		if !applied || !asked {
			return {state = .Not_Asked}
		}
		if !accepted {
			return {state = .Refused}
		}
		back: u32
		if win.SUCCEEDED(win.DwmGetWindowAttribute(hwnd, attr, &back, size_of(back))) {
			return {state = .Read, color = title_bar_from_colorref(back)}
		}
		return {state = .Unreadable}
	}
	rep.caption = color(hwnd, DWMWA_CAPTION_COLOR, st.last.has_caption, st.accepted.caption, st.ever_set)
	rep.text = color(hwnd, DWMWA_TEXT_COLOR, st.last.has_text, st.accepted.text, st.ever_set)
	rep.border = color(hwnd, DWMWA_BORDER_COLOR, st.last.has_border, st.accepted.border, st.ever_set)
	if dark, ok := title_bar_win_get_dark(hwnd); ok {
		rep.dark, rep.dark_on = .Read, dark
	} else {
		rep.dark = .Unreadable
	}
	return
}

@(private = "package")
title_bar_color_platform_destroy :: proc(h: ^Host) {
	if h == nil || !h.title_bar_color.hooked {
		return
	}
	h.title_bar_color.hooked = false
	if hwnd := title_bar_win_hwnd(h); hwnd != nil {
		_ = RemoveWindowSubclass(hwnd, title_bar_win_subclass_proc, TBC_SUBCLASS_ID)
	}
}
