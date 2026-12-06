#+build !windows
package main

import "core:sys/posix"

@(private = "file")
on_signal :: proc "c" (_: posix.Signal) {
	mark_cancelled()
}

install_signals :: proc() {
	act: posix.sigaction_t
	act.sa_handler = on_signal
	_ = posix.sigaction(.SIGINT, &act, nil)
	_ = posix.sigaction(.SIGTERM, &act, nil)
	ign: posix.sigaction_t
	ign.sa_handler = transmute(proc "c" (posix.Signal))posix.SIG_IGN
	_ = posix.sigaction(.SIGPIPE, &ign, nil)
}
