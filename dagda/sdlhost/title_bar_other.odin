#+build !windows
#+build !darwin
package sdlhost

// On Linux (X11/Wayland), stage 1 of #448 keeps the system title bar in
// .Custom mode; headless/dummy drivers are handled in title_bar_init before
// reaching here so tests and --snap exercise custom title bar regions.
@(private = "package")
title_bar_platform_init :: proc(h: ^Host, video_driver: string) {
	if h == nil {
		return
	}
	h.title_bar.active = false
	h.title_bar.system_window_buttons = true
	h.title_bar.insets = {}
}

@(private = "package")
title_bar_platform_destroy :: proc(h: ^Host) {
	_ = h
}
