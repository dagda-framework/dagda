#+build darwin
package sdlhost

import "base:intrinsics"
import "base:runtime"
import NS "core:sys/darwin/Foundation"
import "dagda:dagda"
import sdl "vendor:sdl3"

// macOS custom title bar (#448):
//
// - Sets NSWindowStyleMaskFullSizeContentView, titlebarAppearsTransparent = YES,
//   and titleVisibility = NSWindowTitleHidden so the app draws behind the
//   transparent title bar.
// - Keeps the system traffic lights (close, miniaturize, zoom) by default and
//   measures their inset into title_bar_insets.left so the app leaves room, or
//   hides them when App.title_bar_hide_traffic_lights is true.
// - Uses SDL_SetWindowHitTest to report .Drag regions as SDL_HITTEST_DRAGGABLE;
//   macOS keeps its own native resize edges.

@(private = "file")
TB_NSWindowStyleMaskFullSizeContentView :: NS.UInteger(1 << 15)
@(private = "file")
TB_NSWindowTitleHidden :: NS.Integer(1)
@(private = "file")
TB_NSWindowCloseButton :: NS.UInteger(0)
@(private = "file")
TB_NSWindowMiniaturizeButton :: NS.UInteger(1)
@(private = "file")
TB_NSWindowZoomButton :: NS.UInteger(2)

@(private = "file")
TB_DEFAULT_TRAFFIC_LIGHTS_INSET :: f32(78)

@(private = "file")
tb_objc_send :: intrinsics.objc_send

@(private = "file")
title_bar_darwin_hit_test :: proc "c" (win: ^sdl.Window, area: ^sdl.Point, data: rawptr) -> sdl.HitTestResult {
	context = runtime.default_context()
	h := (^Host)(data)
	if h == nil || !h.title_bar.active || h.fullscreen || area == nil {
		return .NORMAL
	}
	p := dagda.Point{x = f32(area.x), y = f32(area.y)}
	// macOS provides native window resize borders even with FullSizeContentView.
	hit := title_bar_hit_test(h, p, check_resize = false)
	if hit == .Drag {
		return .DRAGGABLE
	}
	return .NORMAL
}

@(private = "package")
title_bar_platform_init :: proc(h: ^Host, video_driver: string) {
	if h == nil {
		return
	}
	// Until the window is set up the system title bar is what the user sees.
	h.title_bar.active = false
	h.title_bar.system_window_buttons = true
	h.title_bar.insets = {}
	if h.window == nil || video_driver != "cocoa" {
		return
	}
	props := sdl.GetWindowProperties(h.window)
	if props == 0 {
		return
	}
	ns_win := (^NS.Object)(sdl.GetPointerProperty(props, sdl.PROP_WINDOW_COCOA_WINDOW_POINTER, nil))
	if ns_win == nil {
		return
	}

	mask := tb_objc_send(NS.UInteger, ns_win, "styleMask")
	tb_objc_send(nil, ns_win, "setStyleMask:", mask | TB_NSWindowStyleMaskFullSizeContentView)
	tb_objc_send(nil, ns_win, "setTitlebarAppearsTransparent:", NS.BOOL(true))
	tb_objc_send(nil, ns_win, "setTitleVisibility:", TB_NSWindowTitleHidden)

	h.title_bar.active = true
	if h.app.title_bar_hide_traffic_lights {
		for btn_id in ([3]NS.UInteger{TB_NSWindowCloseButton, TB_NSWindowMiniaturizeButton, TB_NSWindowZoomButton}) {
			btn := tb_objc_send(^NS.Object, ns_win, "standardWindowButton:", btn_id)
			if btn != nil {
				tb_objc_send(nil, btn, "setHidden:", NS.BOOL(true))
			}
		}
		h.title_bar.system_window_buttons = false
		h.title_bar.insets = {}
	} else {
		left_inset := TB_DEFAULT_TRAFFIC_LIGHTS_INSET
		close_btn := tb_objc_send(^NS.Object, ns_win, "standardWindowButton:", TB_NSWindowCloseButton)
		zoom_btn := tb_objc_send(^NS.Object, ns_win, "standardWindowButton:", TB_NSWindowZoomButton)
		if zoom_btn != nil {
			zframe := tb_objc_send(NS.Rect, zoom_btn, "frame")
			right_edge := f32(zframe.origin.x + zframe.size.width)
			lead := f32(8)
			if close_btn != nil {
				cframe := tb_objc_send(NS.Rect, close_btn, "frame")
				if cframe.origin.x > 0 {
					lead = f32(cframe.origin.x)
				}
			}
			if right_edge > 0 {
				left_inset = right_edge + lead
			}
		}
		h.title_bar.system_window_buttons = true
		h.title_bar.insets = {left = left_inset}
	}

	if sdl.SetWindowHitTest(h.window, title_bar_darwin_hit_test, h) {
		h.title_bar.platform_installed = true
	}
}

@(private = "package")
title_bar_platform_destroy :: proc(h: ^Host) {
	if h == nil || !h.title_bar.platform_installed {
		return
	}
	if h.window != nil {
		_ = sdl.SetWindowHitTest(h.window, nil, nil)
	}
	h.title_bar.platform_installed = false
}
