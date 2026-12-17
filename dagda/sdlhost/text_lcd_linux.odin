#+private
package sdlhost

import "core:dynlib"
import x "vendor:x11/xlib"
import sdl "vendor:sdl3"

// SDL exposes its X11 connection but not the XRandR output ID. Match the
// entire SDL display rectangle to a single active, unreflected CRTC. Two
// cloned outputs at the same coordinates may have different stripe layouts.
lcd_x11_order :: proc(window: ^sdl.Window, display: sdl.DisplayID) -> LCD_Order {
	props := sdl.GetWindowProperties(window)
	conn := (^x.Display)(sdl.GetPointerProperty(props, sdl.PROP_WINDOW_X11_DISPLAY_POINTER, nil))
	win := x.Window(sdl.GetNumberProperty(props, sdl.PROP_WINDOW_X11_WINDOW_NUMBER, 0))
	bounds: sdl.Rect
	if conn == nil || win == 0 || !sdl.GetDisplayBounds(display, &bounds) { return .Gray }

	lib, ok := dynlib.load_library("libXrandr.so.2")
	if !ok { return .Gray }
	defer dynlib.unload_library(lib)
	resources := cast(type_of(x.XRRGetScreenResources))dynlib.symbol_address(lib, "XRRGetScreenResourcesCurrent")
	free_resources := cast(type_of(x.XRRFreeScreenResources))dynlib.symbol_address(lib, "XRRFreeScreenResources")
	crtc_info := cast(type_of(x.XRRGetCrtcInfo))dynlib.symbol_address(lib, "XRRGetCrtcInfo")
	free_crtc := cast(type_of(x.XRRFreeCrtcInfo))dynlib.symbol_address(lib, "XRRFreeCrtcInfo")
	output_info := cast(type_of(x.XRRGetOutputInfo))dynlib.symbol_address(lib, "XRRGetOutputInfo")
	free_output := cast(type_of(x.XRRFreeOutputInfo))dynlib.symbol_address(lib, "XRRFreeOutputInfo")
	if resources == nil || free_resources == nil || crtc_info == nil || free_crtc == nil ||
	   output_info == nil || free_output == nil { return .Gray }

	res := resources(conn, win)
	if res == nil { return .Gray }
	defer free_resources(res)
	order: LCD_Order
	found := false
	for id in res.crtcs[:res.ncrtc] {
		crtc := crtc_info(conn, res, id)
		if crtc == nil { return .Gray }
		defer free_crtc(crtc)
		if crtc.mode == 0 { continue }
		rect := sdl.Rect{crtc.x, crtc.y, i32(crtc.width), i32(crtc.height)}
		overlap := intersect_sdl_rect(bounds, rect)
		if overlap.w == 0 || overlap.h == 0 { continue }
		if rect != bounds { return .Gray }
		if found || crtc.noutput != 1 || crtc.rotation != .Rotate_0 { return .Gray }
		found = true
		out := output_info(conn, res, crtc.outputs[0])
		if out == nil { return .Gray }
		defer free_output(out)
		#partial switch out.subpixel_order {
		case .HorizontalRGB: order = .RGB
		case .HorizontalBGR: order = .BGR
		}
	}
	return order
}
