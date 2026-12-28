#+build !windows
package driver

import "core:c"
import "core:sync"
import "core:sys/posix"
import "core:thread"

// A Waker lets the host loop sleep until a driver socket needs it instead of
// polling every 16 ms: a thread waits in poll() on the sockets server_poll
// would service (a new connection, a request, room for a pending reply), and
// any other sockets the host passes, and calls wake once, then waits until
// the host thread arms it again.
//
// The host thread calls waker_arm before each wait, after server_poll, with
// the server's current sockets. A changed set or a disarmed waker writes one
// byte to the control pipe so the thread polls the new set. Anything that
// becomes ready after server_poll read the sockets is still ready when the
// thread polls, so no request waits for a timeout.
Waker :: struct {
	active:  bool,
	pipe:    [2]posix.FD,
	thread:  ^thread.Thread,
	wake:    proc "contextless" (),
	mutex:   sync.Mutex,
	set:     [dynamic]posix.pollfd, // guarded by mutex
	armed:   bool, // guarded by mutex
	gen:     u64, // guarded by mutex; bumped on every arm
	stop:    bool, // guarded by mutex
	failed:  bool, // atomic; the thread's poll() failed and it has exited
	scratch: [dynamic]Socket_Poll_Request, // host thread only
}

waker_start :: proc(w: ^Waker, wake: proc "contextless" ()) -> bool {
	if w.active || wake == nil {
		return w.active
	}
	w.pipe = {-1, -1}
	if posix.pipe(&w.pipe) != .OK {
		return false
	}
	for fd in w.pipe {
		_ = posix.fcntl(fd, .SETFD, c.int(posix.FD_CLOEXEC))
		flags := posix.fcntl(fd, .GETFL)
		_ = posix.fcntl(fd, .SETFL, flags | c.int(posix.O_NONBLOCK))
	}
	w.wake = wake
	w.stop = false
	w.armed = false
	w.thread = thread.create(waker_main)
	if w.thread == nil {
		_ = posix.close(w.pipe[0])
		_ = posix.close(w.pipe[1])
		w.pipe = {-1, -1}
		return false
	}
	w.thread.data = w
	thread.start(w.thread)
	w.active = true
	return true
}

// waker_arm publishes the sockets srv waits on (srv may be nil), plus
// extra (other sockets the host services each pass, such as the
// accessibility bus), and reports whether the waker is live. False (never
// started, or its thread failed) means nothing will wake the loop for
// them, so the caller must poll. Host thread only.
waker_arm :: proc(w: ^Waker, srv: ^Server, extra: []Socket_Poll_Request = nil) -> bool {
	if !w.active || sync.atomic_load(&w.failed) {
		return false
	}
	clear(&w.scratch)
	if srv != nil && srv.active {
		server_wait_requests(srv, &w.scratch)
	}
	append(&w.scratch, ..extra)
	sync.mutex_lock(&w.mutex)
	same := w.armed && len(w.set) == len(w.scratch)
	if same {
		for req, i in w.scratch {
			if w.set[i].fd != req.fd || w.set[i].events != waker_events(req) {
				same = false
				break
			}
		}
	}
	if !same {
		clear(&w.set)
		for req in w.scratch {
			append(&w.set, posix.pollfd{fd = req.fd, events = waker_events(req)})
		}
		w.armed = true
		w.gen += 1
	}
	sync.mutex_unlock(&w.mutex)
	if !same {
		b := [1]u8{1}
		_ = posix.write(w.pipe[1], raw_data(b[:]), 1)
	}
	return true
}

waker_stop :: proc(w: ^Waker) {
	if !w.active {
		return
	}
	sync.mutex_lock(&w.mutex)
	w.stop = true
	sync.mutex_unlock(&w.mutex)
	b := [1]u8{1}
	_ = posix.write(w.pipe[1], raw_data(b[:]), 1)
	thread.join(w.thread)
	thread.destroy(w.thread)
	_ = posix.close(w.pipe[0])
	_ = posix.close(w.pipe[1])
	delete(w.set)
	delete(w.scratch)
	w^ = {}
}

@(private = "file")
waker_events :: proc(req: Socket_Poll_Request) -> posix.Poll_Event {
	ev: posix.Poll_Event
	if req.want_read {
		ev += {.IN}
	}
	if req.want_write {
		ev += {.OUT}
	}
	return ev
}

// waker_test_fail_poll makes the thread's next poll() count as failed, so a
// test can reach the fallback a real poll() error takes.
when ODIN_TEST {
	@(private = "package")
	waker_test_fail_poll: bool
}

@(private = "file")
waker_main :: proc(t: ^thread.Thread) {
	w := (^Waker)(t.data)
	pfds: [dynamic]posix.pollfd
	defer delete(pfds)
	for {
		sync.mutex_lock(&w.mutex)
		if w.stop {
			sync.mutex_unlock(&w.mutex)
			return
		}
		clear(&pfds)
		append(&pfds, posix.pollfd{fd = w.pipe[0], events = {.IN}})
		if w.armed {
			append(&pfds, ..w.set[:])
		}
		gen := w.gen
		sync.mutex_unlock(&w.mutex)

		n := posix.poll(raw_data(pfds), posix.nfds_t(len(pfds)), -1)
		forced := false
		when ODIN_TEST {
			forced = sync.atomic_load(&waker_test_fail_poll)
		}
		if n < 0 || forced {
			if !forced && posix.errno() == .EINTR {
				continue
			}
			sync.atomic_store(&w.failed, true)
			w.wake() // so the loop sees it and polls from now on
			return
		}
		if pfds[0].revents != {} {
			drain: [64]u8
			for posix.read(w.pipe[0], raw_data(drain[:]), len(drain)) > 0 {}
		}
		fired := false
		for pf in pfds[1:] {
			if pf.revents != {} {
				fired = true
				break
			}
		}
		if !fired {
			continue
		}
		// Disarm until the host thread has serviced the sockets, so a socket
		// that stays ready until then does not spin this thread.
		sync.mutex_lock(&w.mutex)
		if w.gen == gen {
			w.armed = false
		}
		sync.mutex_unlock(&w.mutex)
		w.wake()
	}
}
