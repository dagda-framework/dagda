#+build !linux
package sdlhost

import "dagda:dagda"

// Omarchy themes are a Linux desktop state layout (#308); elsewhere the
// watcher is inert and the appearance keeps its platform palette source.

@(private = "package")
omarchy_watch_init :: proc(s: ^Appearance_State) {
	_ = s
}

@(private = "package")
omarchy_watch_seed :: proc(s: ^Appearance_State) {
	_ = s
}

@(private = "package")
omarchy_apply_appearance :: proc(s: ^Appearance_State, base: dagda.System_Appearance) -> dagda.System_Appearance {
	_ = s
	return base
}

@(private = "package")
omarchy_poll_generation :: proc(h: ^Host, now_ms: u64) -> bool {
	_ = h
	_ = now_ms
	return false
}
