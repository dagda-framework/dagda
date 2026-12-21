#+build !windows
#+build !darwin
package sdlhost

// Linux and other platforms: the desktop draws the title bar (#449).
@(private = "package")
title_bar_color_platform_apply :: proc(h: ^Host, want: Title_Bar_Colors) -> Title_Bar_Accepted {
	_, _ = h, want
	return {}
}

@(private = "package")
title_bar_color_platform_report :: proc(h: ^Host) -> Title_Bar_Color_Report {
	_ = h
	return {platform = "none"}
}

@(private = "package")
title_bar_color_platform_destroy :: proc(h: ^Host) {
	_ = h
}
