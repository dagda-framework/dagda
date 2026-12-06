#+build !windows
package devloop

import "core:sync"
import "core:sys/posix"

@(private = "file")
interrupted: bool

@(private = "file")
on_interrupt :: proc "c" (_: posix.Signal) {
	sync.atomic_store_explicit(&interrupted, true, .Release)
}

// Ctrl+C and SIGTERM end `dagda dev` after the app has closed: the app, in
// the same process group, gets the same Ctrl+C and saves its state.
@(private)
interrupt_install :: proc() {
	act: posix.sigaction_t
	act.sa_handler = on_interrupt
	_ = posix.sigaction(.SIGINT, &act, nil)
	_ = posix.sigaction(.SIGTERM, &act, nil)
}

@(private)
interrupt_seen :: proc() -> bool {
	return sync.atomic_load_explicit(&interrupted, .Acquire)
}
