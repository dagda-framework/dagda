#+test
package sdlhost

import "core:sync"
import "core:testing"
import sdl "vendor:sdl3"

@(test)
test_native_window_hidden :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO})) { return }
	defer sdl.Quit()
	w := sdl.CreateWindow("Native handle", 80, 64, {.HIDDEN})
	if !testing.expect(t, w != nil) { return }
	defer sdl.DestroyWindow(w)
	h := Host{window=w}
	prev := callback_host
	callback_host = &h
	defer callback_host = prev
	native := native_window()
	switch string(sdl.GetCurrentVideoDriver()) {
	case "cocoa": testing.expect(t, native.backend == .Cocoa && native.window != nil)
	case "windows": testing.expect(t, native.backend == .Win32 && native.window != nil)
	case "x11": testing.expect(t, native.backend == .X11 && native.xid != 0 && native.display != nil)
	case "wayland": testing.expect(t, native.backend == .Wayland && native.window != nil && native.display != nil)
	case "dummy", "offscreen": testing.expect_value(t, native, Native_Window{})
	}
}
