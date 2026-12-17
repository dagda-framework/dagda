#+build !linux
#+build !darwin
package devloop

import "core:time"

Source_Watcher :: struct {
	active: bool,
}

watcher_open :: proc(pkg_dir: string) -> Source_Watcher {
	return {}
}

watcher_refresh :: proc(w: ^Source_Watcher, pkg_dir: string) {
}

watcher_close :: proc(w: ^Source_Watcher) {
	w^ = {}
}

watcher_wait :: proc(w: ^Source_Watcher, timeout: time.Duration) -> bool {
	time.sleep(timeout)
	return false
}
