#+build darwin
package sdlhost

import "base:intrinsics"
import NS "core:sys/darwin/Foundation"
import objc "core:sys/darwin/ObjectiveC"
import sdl "vendor:sdl3"

// macOS backend for the system title bar colours (#449): the window's
// appearance follows the bar's lightness (dark or light traffic-light
// glyphs and title text), and a set title_bar colour shows through a
// transparent title bar as the window background. Text and border colours
// have no macOS equivalent and are ignored.

@(private = "file")
Obj :: ^NS.Object

@(private = "file")
send :: intrinsics.objc_send

@(private = "file")
tbc_cls :: proc "contextless" (name: cstring) -> Obj {
	return (Obj)(objc.objc_lookUpClass(name))
}

@(private = "file")
tbc_ns_str :: proc "contextless" (s: string) -> Obj {
	str := send(Obj, tbc_cls("NSString"), "alloc")
	if str == nil {
		return nil
	}
	str = send(Obj, str, "initWithBytes:length:encoding:", raw_data(s), NS.UInteger(len(s)), NS.UInteger(4) /* UTF-8 */)
	if str == nil {
		return nil
	}
	return send(Obj, str, "autorelease")
}

@(private = "package")
title_bar_color_platform_apply :: proc(h: ^Host, want: Title_Bar_Colors) {
	rep := &h.title_bar_color.report
	rep^ = {platform = "none"}
	if string(sdl.GetCurrentVideoDriver()) != "cocoa" {
		return
	}
	window := (Obj)(sdl.GetPointerProperty(sdl.GetWindowProperties(h.window), sdl.PROP_WINDOW_COCOA_WINDOW_POINTER, nil))
	if window == nil {
		return
	}
	rep.platform = "cocoa"

	if !want.set {
		// Back to the system look.
		send(nil, window, "setAppearance:", Obj(nil))
		send(nil, window, "setTitlebarAppearsTransparent:", NS.BOOL(false))
		send(nil, window, "setBackgroundColor:", send(Obj, tbc_cls("NSColor"), "windowBackgroundColor"))
		return
	}

	name := want.dark ? "NSAppearanceNameDarkAqua" : "NSAppearanceNameAqua"
	appearance := send(Obj, tbc_cls("NSAppearance"), "appearanceNamed:", tbc_ns_str(name))
	if appearance != nil {
		send(nil, window, "setAppearance:", appearance)
		rep.dark_ok, rep.dark = true, want.dark
	}
	if want.has_caption {
		c := want.caption
		color := send(Obj, tbc_cls("NSColor"), "colorWithSRGBRed:green:blue:alpha:",
			f64(c.r) / 255, f64(c.g) / 255, f64(c.b) / 255, f64(1))
		if color != nil {
			send(nil, window, "setTitlebarAppearsTransparent:", NS.BOOL(true))
			send(nil, window, "setBackgroundColor:", color)
			rep.caption_ok, rep.caption = true, c
		}
	} else {
		send(nil, window, "setTitlebarAppearsTransparent:", NS.BOOL(false))
	}
}
