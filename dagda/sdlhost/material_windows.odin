#+build windows
package sdlhost

import win "core:sys/windows"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Windows 11 native window materials backend (#439).
//
// Applies Mica, Mica Alt (Tabbed), and Acrylic system backdrops via
// DwmSetWindowAttribute(DWMWA_SYSTEMBACKDROP_TYPE = 38) and extends the DWM
// frame into the client area (DwmExtendFrameIntoClientArea with -1 margins) so
// the backdrop is visible beneath transparent client pixels. Keeps
// DWMWA_USE_IMMERSIVE_DARK_MODE synchronized with the active color scheme.
//
// On Windows 10 or Windows 11 builds earlier than 22H2 (22621), DWM refuses
// DWMWA_SYSTEMBACKDROP_TYPE and this backend cleanly restores opaque margins
// and reports .None so the app falls back to readable opaque colours.

@(private = "file")
MAT_DWMWA_USE_IMMERSIVE_DARK_MODE_19 :: win.DWORD(19)
@(private = "file")
MAT_DWMWA_USE_IMMERSIVE_DARK_MODE :: win.DWORD(20)
@(private = "file")
MAT_DWMWA_SYSTEMBACKDROP_TYPE :: win.DWORD(38)

@(private = "file")
DWMSBT_NONE :: u32(1)
@(private = "file")
DWMSBT_MAINWINDOW :: u32(2) // Mica
@(private = "file")
DWMSBT_TRANSIENTWINDOW :: u32(3) // Acrylic
@(private = "file")
DWMSBT_TABBEDWINDOW :: u32(4) // Mica Alt

@(private = "package")
Material_Platform_State :: struct {
	extended_frame:     bool,
	previously_applied: bool,
}

@(private = "file")
material_win_hwnd :: proc(h: ^Host) -> win.HWND {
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
material_win_backdrop_type :: proc(m: dagda.Window_Material) -> u32 {
	switch m {
	case .None:
		return DWMSBT_NONE
	case .Mica, .Sidebar, .Window_Background:
		return DWMSBT_MAINWINDOW
	case .Mica_Alt:
		return DWMSBT_TABBEDWINDOW
	case .Acrylic, .Popover, .Hud:
		return DWMSBT_TRANSIENTWINDOW
	}
	return DWMSBT_NONE
}

@(private = "file")
material_win_set_dark :: proc(hwnd: win.HWND, dark: bool) {
	v := win.BOOL(dark)
	if !win.SUCCEEDED(win.DwmSetWindowAttribute(hwnd, MAT_DWMWA_USE_IMMERSIVE_DARK_MODE, &v, size_of(v))) {
		_ = win.DwmSetWindowAttribute(hwnd, MAT_DWMWA_USE_IMMERSIVE_DARK_MODE_19, &v, size_of(v))
	}
}

@(private = "package")
material_platform_apply :: proc(
	h: ^Host,
	requested: dagda.Window_Material,
	dark: bool,
	regions: []Material_Resolved_Region,
) -> (active: dagda.Window_Material, regions_active: bool) {
	_ = regions
	hwnd := material_win_hwnd(h)
	if hwnd == nil {
		return .None, false
	}
	// DWM DWMWA_SYSTEMBACKDROP_TYPE is strictly window-wide, so regions alone
	// on an opaque window (requested == .None) must not activate a window-wide
	// backdrop; leave them as readable opaque fallback.
	if requested == .None {
		material_platform_clear(h)
		return .None, false
	}

	// Keep DWM dark mode synced with the active color scheme unless App.palette
	// explicitly overrides title bar colours (handled by title_bar_color_sync).
	if !h.title_bar_color.last.set {
		material_win_set_dark(hwnd, dark)
	}

	// Extend DWM sheet of glass into the entire client area so transparent
	// renderer pixels reveal the system backdrop.
	margins := win.MARGINS{-1, -1, -1, -1}
	_ = win.DwmExtendFrameIntoClientArea(hwnd, &margins)
	h.material.platform.extended_frame = true

	backdrop := material_win_backdrop_type(requested)
	hr := win.DwmSetWindowAttribute(hwnd, MAT_DWMWA_SYSTEMBACKDROP_TYPE, &backdrop, size_of(backdrop))
	if !win.SUCCEEDED(hr) {
		// Windows 10 / unsupported build: restore frame margins and fall back to opaque.
		zero := win.MARGINS{0, 0, 0, 0}
		_ = win.DwmExtendFrameIntoClientArea(hwnd, &zero)
		h.material.platform.extended_frame = false
		return .None, false
	}
	h.material.platform.previously_applied = true
	return requested, false
}

@(private = "package")
material_platform_clear :: proc(h: ^Host) {
	if h == nil {
		return
	}
	if !h.material.platform.previously_applied && !h.material.platform.extended_frame {
		return
	}
	hwnd := material_win_hwnd(h)
	if hwnd != nil {
		if h.material.platform.previously_applied {
			none := DWMSBT_NONE
			_ = win.DwmSetWindowAttribute(hwnd, MAT_DWMWA_SYSTEMBACKDROP_TYPE, &none, size_of(none))
		}
		if h.material.platform.extended_frame {
			zero := win.MARGINS{0, 0, 0, 0}
			_ = win.DwmExtendFrameIntoClientArea(hwnd, &zero)
		}
	}
	h.material.platform.previously_applied = false
	h.material.platform.extended_frame = false
}

@(private = "package")
material_platform_destroy :: proc(h: ^Host) {
	material_platform_clear(h)
}
