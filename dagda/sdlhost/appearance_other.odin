#+build !linux
#+build !darwin
#+build !windows
package sdlhost

import "dagda:dagda"

// Neutral fallback for targets outside Linux, macOS, and Windows (e.g. BSDs).
// Uses SDL's cross-platform system theme query when available and preserves
// DEFAULT_FONT_PATHS / DEFAULT_FALLBACK_FONT_PATHS for font selection.

@(private = "package")
platform_always_show_access_keys :: proc() -> bool {
	return false
}

@(private = "package")
platform_query_appearance :: proc() -> dagda.System_Appearance {
	out := dagda.appearance_default()
	out.color_scheme = appearance_sdl_color_scheme()
	out.scrollbar_style = .Overlay
	return dagda.appearance_normalize(out)
}

@(private = "package")
platform_system_fonts :: proc(follow_desktop := false, include_fallbacks := true) -> (list: Platform_Font_List, ok: bool) {
	_ = follow_desktop // the platform UI font is the desktop font here
	_ = include_fallbacks
	return {}, false
}
