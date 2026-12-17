package sdlhost

import sdl "vendor:sdl3"

Native_Window :: struct {
	backend: enum {None, Cocoa, Win32, X11, Wayland},
	window: rawptr, // NSWindow*, HWND or wl_surface*
	display: rawptr, // Display* or wl_display*
	xid: u64, // X11 Window is an integer resource ID
}

// Borrow the current callback's window. Host thread only. The zero value
// means the current driver or callback has no supported native window.
native_window :: proc() -> Native_Window {
	h := callback_host
	if h == nil || h.window == nil { return {} }
	props := sdl.GetWindowProperties(h.window)
	if props == 0 { return {} }
	switch string(sdl.GetCurrentVideoDriver()) {
	case "cocoa":
		if p := sdl.GetPointerProperty(props, sdl.PROP_WINDOW_COCOA_WINDOW_POINTER, nil); p != nil {
			return {backend=.Cocoa, window=p}
		}
	case "windows":
		if p := sdl.GetPointerProperty(props, sdl.PROP_WINDOW_WIN32_HWND_POINTER, nil); p != nil {
			return {backend=.Win32, window=p}
		}
	case "x11":
		display := sdl.GetPointerProperty(props, sdl.PROP_WINDOW_X11_DISPLAY_POINTER, nil)
		xid := sdl.GetNumberProperty(props, sdl.PROP_WINDOW_X11_WINDOW_NUMBER, 0)
		if display != nil && xid != 0 { return {backend=.X11, display=display, xid=u64(xid)} }
	case "wayland":
		display := sdl.GetPointerProperty(props, sdl.PROP_WINDOW_WAYLAND_DISPLAY_POINTER, nil)
		surface := sdl.GetPointerProperty(props, sdl.PROP_WINDOW_WAYLAND_SURFACE_POINTER, nil)
		if display != nil && surface != nil { return {backend=.Wayland, display=display, window=surface} }
	}
	return {}
}
