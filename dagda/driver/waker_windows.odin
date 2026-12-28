#+build windows
package driver

// Windows has no Waker yet: waker_start fails and the host keeps polling the
// driver sockets every 16 ms.
Waker :: struct {
	active: bool,
}

waker_start :: proc(w: ^Waker, wake: proc "contextless" ()) -> bool {
	return false
}

waker_arm :: proc(w: ^Waker, srv: ^Server, extra: []Socket_Poll_Request = nil) -> bool {
	return false
}

waker_stop :: proc(w: ^Waker) {}
