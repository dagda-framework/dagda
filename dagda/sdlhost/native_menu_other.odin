#+build !darwin
package sdlhost

// No system menu bar outside macOS (#352): App.menus stay in the drawn bar
// and Native_Menu_State.eligible is never set.

@(private = "package")
native_menu_init :: proc(h: ^Host, video_driver: string) {
	_ = h
	_ = video_driver
}

@(private = "package")
native_menu_destroy :: proc(h: ^Host) {
	native_menu_state_destroy(&h.native_menu)
}

@(private = "package")
native_menu_sync :: proc(h: ^Host) {
	_ = h
}

@(private = "package")
native_menu_window_focused :: proc(h: ^Host) {
	_ = h
}

@(private = "package")
native_menu_poll :: proc(h: ^Host) -> bool {
	return native_menu_apply(h)
}
