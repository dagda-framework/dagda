#+build !linux
#+build !darwin
#+build !windows
package sdlhost

@(private = "package")
Notification_Platform_State :: struct {}

@(private = "package")
notification_platform_request_permission :: proc(h: ^Host) -> Notification_Error {
	_ = h
	return .Unavailable
}

@(private = "package")
notification_platform_post :: proc(h: ^Host, n: Notification) -> Notification_Error {
	_, _ = h, n
	return .Unavailable
}

@(private = "package")
notification_platform_withdraw :: proc(h: ^Host, id: string) {
	_, _ = h, id
}

@(private = "package")
notification_platform_set_badge :: proc(h: ^Host, badge: Unread_Badge) -> bool {
	_, _ = h, badge
	return false
}

@(private = "package")
notification_platform_poll :: proc(h: ^Host) {
	_ = h
}

@(private = "package")
notification_platform_destroy :: proc(h: ^Host) {
	_ = h
}
