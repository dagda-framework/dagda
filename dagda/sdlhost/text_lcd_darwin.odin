#+private
package sdlhost

import "base:intrinsics"
import CG "core:sys/darwin/CoreGraphics"
import NS "core:sys/darwin/Foundation"
import sdl "vendor:sdl3"

// SDL's Cocoa driver doesn't populate the SDL display orientation fields.
// NSScreen identifies the native display currently hosting this window.
lcd_cocoa_unrotated :: proc(window: ^sdl.Window) -> bool {
	props := sdl.GetWindowProperties(window)
	native := (^NS.Object)(sdl.GetPointerProperty(props, sdl.PROP_WINDOW_COCOA_WINDOW_POINTER, nil))
	if native == nil { return false }
	send :: intrinsics.objc_send
	screen := send(^NS.Object, native, "screen")
	info := send(^NS.Object, screen, "deviceDescription")
	number := send(^NS.Object, info, "objectForKey:", NS.AT("NSScreenNumber"))
	if number == nil { return false }
	id := send(u32, number, "unsignedIntValue")
	return id != 0 && CG.DisplayRotation(CG.DirectDisplayID(id)) == 0
}
