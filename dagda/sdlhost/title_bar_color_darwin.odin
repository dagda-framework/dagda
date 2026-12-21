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
// have no macOS equivalent and are ignored; without title_bar nothing is
// changed.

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

@(private = "file")
tbc_ns_window :: proc(h: ^Host) -> Obj {
	if h == nil || h.window == nil || string(sdl.GetCurrentVideoDriver()) != "cocoa" {
		return nil
	}
	return (Obj)(sdl.GetPointerProperty(sdl.GetWindowProperties(h.window), sdl.PROP_WINDOW_COCOA_WINDOW_POINTER, nil))
}

@(private = "package")
title_bar_color_platform_apply :: proc(h: ^Host, want: Title_Bar_Colors) -> (acc: Title_Bar_Accepted) {
	window := tbc_ns_window(h)
	if window == nil {
		return
	}
	// host_render runs outside SDL's event-pump pool.
	NS.scoped_autoreleasepool()

	if !want.has_caption {
		// Text and border colours have no macOS equivalent, so without a
		// caption colour the window keeps (or gets back) the system look,
		// and its appearance (sheets, menus, IME window) is left alone.
		send(nil, window, "setAppearance:", Obj(nil))
		send(nil, window, "setTitlebarAppearsTransparent:", NS.BOOL(false))
		send(nil, window, "setBackgroundColor:", send(Obj, tbc_cls("NSColor"), "windowBackgroundColor"))
		return
	}

	name := want.dark ? "NSAppearanceNameDarkAqua" : "NSAppearanceNameAqua"
	appearance := send(Obj, tbc_cls("NSAppearance"), "appearanceNamed:", tbc_ns_str(name))
	if appearance != nil {
		send(nil, window, "setAppearance:", appearance)
		acc.dark = true
	}
	c := want.caption
	color := send(Obj, tbc_cls("NSColor"), "colorWithSRGBRed:green:blue:alpha:",
		f64(c.r) / 255, f64(c.g) / 255, f64(c.b) / 255, f64(1))
	if color != nil {
		send(nil, window, "setTitlebarAppearsTransparent:", NS.BOOL(true))
		send(nil, window, "setBackgroundColor:", color)
		acc.caption = true
	}
	return
}

// title_bar_color_platform_report: macOS takes the values as plain window
// properties; they are reported as accepted ("?"), not read back.
@(private = "package")
title_bar_color_platform_report :: proc(h: ^Host) -> (rep: Title_Bar_Color_Report) {
	rep.platform = "none"
	if tbc_ns_window(h) == nil {
		return
	}
	rep.platform = "cocoa"
	st := &h.title_bar_color
	if !st.ever_set || !st.last.has_caption {
		return
	}
	rep.caption.state = st.accepted.caption ? .Unreadable : .Refused
	rep.dark = st.accepted.dark ? .Unreadable : .Refused
	return
}

@(private = "package")
title_bar_color_platform_destroy :: proc(h: ^Host) {}
