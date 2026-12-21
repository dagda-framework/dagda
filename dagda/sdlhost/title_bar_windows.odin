#+build windows
package sdlhost

import "base:runtime"
import "core:c"
import win "core:sys/windows"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Windows custom title bar (#448):
//
// - Keeps WS_THICKFRAME, WS_MAXIMIZEBOX, WS_MINIMIZEBOX, WS_CAPTION, WS_SYSMENU
//   so Aero Snap, DWM drop shadow, minimize/maximize animations, and Windows 11
//   rounded corners stay intact.
// - Removes the system caption area via WM_NCCALCSIZE (insetting the client
//   area by the frame thickness when maximized so it does not overhang the
//   monitor).
// - Restores the DWM shadow and rounded corners with DwmExtendFrameIntoClientArea.
// - Answers WM_NCHITTEST from title_bar_hit_test: HTCAPTION for drag regions,
//   resize edges, and HTMAXBUTTON for the maximize button (enabling the
//   Windows 11 snap layout flyout on hover).
// - Handles non-client mouse messages over HTMAXBUTTON (WM_NCMOUSEMOVE,
//   WM_NCMOUSELEAVE, WM_NCLBUTTONDOWN, WM_NCLBUTTONUP) and routes clicks
//   through the same action_dispatch_trampoline path as normal clicks and driver
//   invokes.

foreign import dwmapi "system:Dwmapi.lib"
foreign import user32_tb "system:User32.lib"

@(private = "file")
DWM_MARGINS :: struct {
	cxLeftWidth:    c.int,
	cxRightWidth:   c.int,
	cyTopHeight:    c.int,
	cyBottomHeight: c.int,
}

@(private = "file")
NCCALCSIZE_PARAMS_TB :: struct {
	rgrc:  [3]win.RECT,
	lppos: rawptr,
}

@(private = "file")
TRACKMOUSEEVENT_TB :: struct {
	cbSize:      win.DWORD,
	dwFlags:     win.DWORD,
	hwndTrack:   win.HWND,
	dwHoverTime: win.DWORD,
}

@(default_calling_convention = "system")
foreign dwmapi {
	DwmExtendFrameIntoClientArea :: proc(hwnd: win.HWND, pMarInset: ^DWM_MARGINS) -> win.HRESULT ---
}

@(default_calling_convention = "system")
foreign user32_tb {
	IsZoomed :: proc(hwnd: win.HWND) -> win.BOOL ---
	ScreenToClient :: proc(hwnd: win.HWND, lpPoint: ^win.POINT) -> win.BOOL ---
	GetDpiForWindow :: proc(hwnd: win.HWND) -> win.UINT ---
	GetSystemMetricsForDpi :: proc(nIndex: c.int, dpi: win.UINT) -> c.int ---
	TrackMouseEvent :: proc(lpEventTrack: ^TRACKMOUSEEVENT_TB) -> win.BOOL ---
}

@(private = "file")
TITLE_BAR_SUBCLASS_ID :: win.UINT_PTR(0xDA6DA448)

@(private = "file")
TB_WM_NCCALCSIZE :: win.UINT(0x0083)
@(private = "file")
TB_WM_NCHITTEST :: win.UINT(0x0084)
@(private = "file")
TB_WM_NCMOUSEMOVE :: win.UINT(0x00A0)
@(private = "file")
TB_WM_NCLBUTTONDOWN :: win.UINT(0x00A1)
@(private = "file")
TB_WM_NCLBUTTONUP :: win.UINT(0x00A2)
@(private = "file")
TB_WM_NCLBUTTONDBLCLK :: win.UINT(0x00A3)
@(private = "file")
TB_WM_NCMOUSELEAVE :: win.UINT(0x02A2)
@(private = "file")
TB_WM_DWMCOMPOSITIONCHANGED :: win.UINT(0x031E)

@(private = "file")
TB_HTCLIENT :: win.LRESULT(1)
@(private = "file")
TB_HTCAPTION :: win.LRESULT(2)
@(private = "file")
TB_HTMAXBUTTON :: win.LRESULT(9)
@(private = "file")
TB_HTLEFT :: win.LRESULT(10)
@(private = "file")
TB_HTRIGHT :: win.LRESULT(11)
@(private = "file")
TB_HTTOP :: win.LRESULT(12)
@(private = "file")
TB_HTTOPLEFT :: win.LRESULT(13)
@(private = "file")
TB_HTTOPRIGHT :: win.LRESULT(14)
@(private = "file")
TB_HTBOTTOM :: win.LRESULT(15)
@(private = "file")
TB_HTBOTTOMLEFT :: win.LRESULT(16)
@(private = "file")
TB_HTBOTTOMRIGHT :: win.LRESULT(17)

@(private = "file")
TB_SM_CXFRAME :: c.int(32)
@(private = "file")
TB_SM_CYFRAME :: c.int(33)
@(private = "file")
TB_SM_CXPADDEDBORDER :: c.int(92)

@(private = "file")
TB_TME_LEAVE :: win.DWORD(0x00000002)
@(private = "file")
TB_TME_NONCLIENT :: win.DWORD(0x00000010)

@(private = "file")
title_bar_win_extend_frame :: proc "contextless" (hwnd: win.HWND) {
	margins := DWM_MARGINS{0, 0, 1, 0}
	_ = DwmExtendFrameIntoClientArea(hwnd, &margins)
}

@(private = "file")
title_bar_win_dpi :: proc "contextless" (hwnd: win.HWND) -> win.UINT {
	dpi := GetDpiForWindow(hwnd)
	return dpi > 0 ? dpi : 96
}

@(private = "file")
title_bar_win_hit_to_lresult :: proc "contextless" (hit: Title_Bar_Hit) -> win.LRESULT {
	switch hit {
	case .Client:              return TB_HTCLIENT
	case .Drag:                return TB_HTCAPTION
	case .Maximize_Button:     return TB_HTMAXBUTTON
	case .Resize_Left:         return TB_HTLEFT
	case .Resize_Right:        return TB_HTRIGHT
	case .Resize_Top:          return TB_HTTOP
	case .Resize_Top_Left:     return TB_HTTOPLEFT
	case .Resize_Top_Right:    return TB_HTTOPRIGHT
	case .Resize_Bottom:       return TB_HTBOTTOM
	case .Resize_Bottom_Left:  return TB_HTBOTTOMLEFT
	case .Resize_Bottom_Right: return TB_HTBOTTOMRIGHT
	}
	return TB_HTCLIENT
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
	context = runtime.default_context()
	h := (^Host)(uintptr(ref_data))
	if h == nil || !h.title_bar.active {
		return win.DefSubclassProc(hwnd, msg, wparam, lparam)
	}

	switch msg {
	case TB_WM_DWMCOMPOSITIONCHANGED:
		title_bar_win_extend_frame(hwnd)

	case TB_WM_NCCALCSIZE:
		if !h.fullscreen {
			if wparam != 0 {
				params := (^NCCALCSIZE_PARAMS_TB)(uintptr(lparam))
				if params != nil && IsZoomed(hwnd) != false {
					dpi := title_bar_win_dpi(hwnd)
					pad := GetSystemMetricsForDpi(TB_SM_CXPADDEDBORDER, dpi)
					fx := GetSystemMetricsForDpi(TB_SM_CXFRAME, dpi) + pad
					fy := GetSystemMetricsForDpi(TB_SM_CYFRAME, dpi) + pad
					params.rgrc[0].left += fx
					params.rgrc[0].right -= fx
					params.rgrc[0].top += fy
					params.rgrc[0].bottom -= fy
				}
			}
			return 0
		}

	case TB_WM_NCHITTEST:
		if h.fullscreen {
			return TB_HTCLIENT
		}
		// Extract signed 16-bit screen coordinates (supports negative multi-monitor coords).
		sx := i32(i16(u16(uintptr(lparam) & 0xFFFF)))
		sy := i32(i16(u16((uintptr(lparam) >> 16) & 0xFFFF)))
		pt := win.POINT{x = sx, y = sy}
		if ScreenToClient(hwnd, &pt) == false {
			return win.DefSubclassProc(hwnd, msg, wparam, lparam)
		}
		scale := window_content_scale(h.window)
		if scale <= 0 {
			scale = 1
		}
		lp := dagda.Point{x = f32(pt.x) / scale, y = f32(pt.y) / scale}
		hit := title_bar_hit_test(h, lp, check_resize = true)
		return title_bar_win_hit_to_lresult(hit)

	case TB_WM_NCMOUSEMOVE:
		if win.LRESULT(wparam) == TB_HTMAXBUTTON {
			if max_id, ok := title_bar_maximize_button_id(h); ok {
				if !h.has_hovered || h.hovered_id != max_id {
					h.has_hovered = true
					h.hovered_id = max_id
					h.needs_redraw = true
				}
				if !h.title_bar.win_nc_tracking {
					tme := TRACKMOUSEEVENT_TB{
						cbSize    = size_of(TRACKMOUSEEVENT_TB),
						dwFlags   = TB_TME_LEAVE | TB_TME_NONCLIENT,
						hwndTrack = hwnd,
					}
					if TrackMouseEvent(&tme) != false {
						h.title_bar.win_nc_tracking = true
					}
				}
			}
		} else {
			if max_id, ok := title_bar_maximize_button_id(h); ok {
				if h.has_hovered && h.hovered_id == max_id {
					h.has_hovered = false
					h.hovered_id = 0
					h.needs_redraw = true
				}
			}
			if h.title_bar.win_max_pressed {
				h.title_bar.win_max_pressed = false
				h.has_pressed = false
				h.pressed_id = 0
				h.needs_redraw = true
			}
		}

	case TB_WM_NCMOUSELEAVE:
		h.title_bar.win_nc_tracking = false
		if max_id, ok := title_bar_maximize_button_id(h); ok {
			if h.has_hovered && h.hovered_id == max_id {
				h.has_hovered = false
				h.hovered_id = 0
				h.needs_redraw = true
			}
			if h.title_bar.win_max_pressed || (h.has_pressed && h.pressed_id == max_id) {
				h.title_bar.win_max_pressed = false
				h.has_pressed = false
				h.pressed_id = 0
				h.needs_redraw = true
			}
		}

	case TB_WM_NCLBUTTONDOWN:
		if win.LRESULT(wparam) == TB_HTMAXBUTTON {
			if max_id, ok := title_bar_maximize_button_id(h); ok {
				h.title_bar.win_max_pressed = true
				h.has_pressed = true
				h.pressed_id = max_id
				h.needs_redraw = true
			}
			// Consume so DefWindowProc does not enter its modal caption-button loop.
			return 0
		}

	case TB_WM_NCLBUTTONUP:
		if win.LRESULT(wparam) == TB_HTMAXBUTTON {
			was_pressed := h.title_bar.win_max_pressed
			h.title_bar.win_max_pressed = false
			h.has_pressed = false
			h.pressed_id = 0
			h.needs_redraw = true
			if was_pressed {
				if max_id, ok := title_bar_maximize_button_id(h); ok {
					h.title_bar.has_pending_activate = true
					h.title_bar.pending_activate_id = max_id
				}
			}
			return 0
		}

	case TB_WM_NCLBUTTONDBLCLK:
		if win.LRESULT(wparam) == TB_HTMAXBUTTON {
			return 0
		}
	}

	return win.DefSubclassProc(hwnd, msg, wparam, lparam)
}

@(private = "package")
title_bar_platform_init :: proc(h: ^Host, video_driver: string) {
	if h == nil || h.window == nil || video_driver != "windows" {
		h.title_bar.active = false
		h.title_bar.system_window_buttons = true
		return
	}
	props := sdl.GetWindowProperties(h.window)
	if props == 0 {
		return
	}
	hwnd := win.HWND(sdl.GetPointerProperty(props, sdl.PROP_WINDOW_WIN32_HWND_POINTER, nil))
	if hwnd == nil {
		return
	}

	// Remember where the client area is before the caption goes: once
	// WM_NCCALCSIZE makes the whole window client, the window must shrink to
	// this rectangle, or the app gets the old frame added to App.width and
	// App.height (and its content jumps up and left).
	client: win.RECT
	client_origin: win.POINT
	keep_client := win.GetClientRect(hwnd, &client) != false && win.ClientToScreen(hwnd, &client_origin) != false
	keep_client = keep_client && client.right > 0 && client.bottom > 0 && IsZoomed(hwnd) == false

	// Ensure standard frame style flags are present so Aero Snap, shadow,
	// animations, and Windows 11 rounded corners work.
	style := win.GetWindowLongW(hwnd, win.GWL_STYLE)
	want := i32(win.WS_CAPTION | win.WS_SYSMENU | win.WS_MINIMIZEBOX)
	if !h.app.fixed_size {
		want |= i32(win.WS_THICKFRAME | win.WS_MAXIMIZEBOX)
	}
	if (style & want) != want {
		win.SetWindowLongW(hwnd, win.GWL_STYLE, style | want)
	}

	h.title_bar.win_hwnd = rawptr(hwnd)
	h.title_bar.active = true
	h.title_bar.system_window_buttons = false
	h.title_bar.insets = {}

	win.SetWindowSubclass(hwnd, title_bar_win_subclass_proc, TITLE_BAR_SUBCLASS_ID, win.DWORD_PTR(uintptr(h)))
	h.title_bar.platform_installed = true
	title_bar_win_extend_frame(hwnd)
	win.SetWindowPos(
		hwnd,
		nil,
		0, 0, 0, 0,
		win.SWP_FRAMECHANGED | win.SWP_NOMOVE | win.SWP_NOSIZE | win.SWP_NOZORDER | win.SWP_NOACTIVATE,
	)
	if keep_client {
		win.SetWindowPos(
			hwnd,
			nil,
			client_origin.x, client_origin.y, client.right, client.bottom,
			win.SWP_NOZORDER | win.SWP_NOACTIVATE,
		)
	}
}

@(private = "package")
title_bar_platform_destroy :: proc(h: ^Host) {
	if h == nil || !h.title_bar.platform_installed {
		return
	}
	hwnd := win.HWND(h.title_bar.win_hwnd)
	if hwnd != nil {
		_ = RemoveWindowSubclass(hwnd, title_bar_win_subclass_proc, TITLE_BAR_SUBCLASS_ID)
	}
	h.title_bar.platform_installed = false
	h.title_bar.win_hwnd = nil
}
