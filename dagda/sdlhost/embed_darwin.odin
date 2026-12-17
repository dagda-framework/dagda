#+build darwin
package sdlhost

import NS "core:sys/darwin/Foundation"
import AK "vendor:darwin/AppKit"
import sdl "vendor:sdl3"

// Publish the last completed step to a host-owned NSImageView. AppKit owns
// a copy so a subsequent step or destruction of the surface is safe.
embed_present_image_view :: proc(e: ^Embedded_Canvas, view: ^AK.ImageView) -> bool {
	if e == nil || view == nil || e.host.frame_serial == 0 { return false }
	s := e.surface
	rep := NS.alloc(AK.BitmapImageRep)->initWithBitmapDataPlanes(nil, NS.Integer(s.w), NS.Integer(s.h),
		8, 4, true, false, AK.DeviceRGBColorSpace, AK.BitmapFormat{.AlphaNonpremultiplied}, NS.Integer(s.w)*4, 32)
	if rep == nil { return false }
	defer rep->release()
	if !sdl.LockSurface(s) { return false }
	ok := sdl.ConvertPixels(s.w, s.h, s.format, s.pixels, s.pitch, .RGBA32,
		rep->bitmapData(), i32(rep->bytesPerRow()))
	sdl.UnlockSurface(s)
	if !ok { return false }
	image := NS.alloc(AK.Image)->initWithSize({f64(e.host.viewport.width), f64(e.host.viewport.height)})
	if image == nil { return false }
	defer image->release()
	image->addRepresentation(rep)
	view->setImage(image)
	return true
}
