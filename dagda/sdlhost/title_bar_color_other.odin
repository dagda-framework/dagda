#+build !windows
#+build !darwin
package sdlhost

// Linux and other platforms: the desktop draws the title bar (#449).
@(private = "package")
title_bar_color_platform_apply :: proc(h: ^Host, want: Title_Bar_Colors) {
	_ = want
	h.title_bar_color.report = {platform = "none"}
}
