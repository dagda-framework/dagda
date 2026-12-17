#+build darwin
package main

import AK "vendor:darwin/AppKit"
import NS "core:sys/darwin/Foundation"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

view_pool :: proc() -> ^NS.AutoreleasePool { return NS.new(NS.AutoreleasePool) }

// An existing app supplies a view from its hierarchy. The example exercises
// presentation with a detached NSView, without ever creating an NSWindow.
detached_view :: proc() -> ^AK.ImageView {
	return NS.alloc(AK.ImageView)->initWithFrame({{0,0},{120,80}})
}

verify_view :: proc(e: ^sdlhost.Embedded_Canvas, view: ^AK.ImageView, expected: dagda.Color) {
	if !sdlhost.embed_present_image_view(e, view) { os.exit(1) }
	rep := (^AK.BitmapImageRep)(view->image()->representations()->firstObject())
	if rep == nil || rep->pixelsWide() != 240 || rep->pixelsHigh() != 160 { os.exit(1) }
	pixels := ([^]u8)(rep->bitmapData())
	offset := 32*rep->bytesPerRow()+32*4
	c := expected
	if pixels[offset] != c.r || pixels[offset+1] != c.g || pixels[offset+2] != c.b || pixels[offset+3] != c.a { os.exit(1) }
}
