#+build darwin
package devloop

import "base:runtime"
import "core:c"
import "core:os"
import "core:strings"
import "core:sys/kqueue"
import "core:sys/posix"
import "core:time"

// Each watched file or directory holds an fd while builds and the app start.
// GUI-launched macOS processes default to a soft limit of 256, so use at most
// a quarter of the current limit (files beyond it fall back to polling).
@(private = "file")
MAX_WATCH_FDS_CAP :: 256

@(private = "file")
max_watch_fds :: proc() -> int {
	lim: posix.rlimit
	if posix.getrlimit(.NOFILE, &lim) != .OK || lim.rlim_cur == posix.RLIM_INFINITY {
		return MAX_WATCH_FDS_CAP
	}
	return clamp(int(lim.rlim_cur / 4), 16, MAX_WATCH_FDS_CAP)
}

@(private = "file")
VNODE_FLAGS :: kqueue.VNode_Flags{
	.Delete,
	.Write,
	.Extend,
	.Attrib,
	.Rename,
	.Revoke,
}

Source_Watcher :: struct {
	kq:     kqueue.KQ,
	fds:    [dynamic]posix.FD,
	active: bool,
	max_fds: int,
}

@(private = "file")
watcher_add_path :: proc(w: ^Source_Watcher, path: string) -> bool {
	if len(w.fds) >= w.max_fds {
		return false
	}
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	fd := posix.open(cpath, {.CLOEXEC})
	if fd < 0 {
		return false
	}
	ev := kqueue.KEvent{
		ident  = uintptr(fd),
		filter = .VNode,
		flags  = {.Add, .Clear},
	}
	ev.fflags.vnode = VNODE_FLAGS
	changes := [1]kqueue.KEvent{ev}
	_, err := kqueue.kevent(w.kq, changes[:], nil, nil)
	if err != .NONE {
		_ = posix.close(fd)
		return false
	}
	append(&w.fds, fd)
	return true
}

@(private = "file")
watcher_add_tree :: proc(w: ^Source_Watcher, dir: string, depth: int) {
	if len(w.fds) >= w.max_fds {
		return
	}
	_ = watcher_add_path(w, dir)
	if depth >= SOURCE_MAX_DEPTH {
		return
	}
	entries, rerr := os.read_all_directory_by_path(dir, context.temp_allocator)
	if rerr != nil {
		return
	}
	for e in entries {
		if len(w.fds) >= w.max_fds {
			return
		}
		#partial switch e.type {
		case .Regular:
			if strings.has_suffix(e.name, ".odin") {
				_ = watcher_add_path(w, e.fullpath)
			}
		case .Directory:
			if !source_dir_skipped(e.name) {
				watcher_add_tree(w, e.fullpath, depth + 1)
			}
		}
	}
}

@(private = "file")
watcher_clear_fds :: proc(w: ^Source_Watcher) {
	for fd in w.fds {
		_ = posix.close(fd)
	}
	clear(&w.fds)
}

watcher_open :: proc(pkg_dir: string) -> Source_Watcher {
	kq, err := kqueue.kqueue()
	if err != .NONE {
		return {}
	}
	_ = posix.fcntl(kq, .SETFD, c.int(1)) // FD_CLOEXEC
	w := Source_Watcher{
		kq     = kq,
		fds    = make([dynamic]posix.FD, runtime.heap_allocator()),
		active = true,
		max_fds = max_watch_fds(),
	}
	watcher_add_tree(&w, pkg_dir, 0)
	if len(w.fds) == 0 {
		watcher_close(&w)
		return {}
	}
	return w
}

watcher_refresh :: proc(w: ^Source_Watcher, pkg_dir: string) {
	if !w.active {
		return
	}
	watcher_clear_fds(w)
	watcher_add_tree(w, pkg_dir, 0)
}

watcher_close :: proc(w: ^Source_Watcher) {
	if w.active {
		watcher_clear_fds(w)
		delete(w.fds)
		_ = posix.close(w.kq)
		w^ = {}
	}
}

// watcher_wait blocks until a kqueue vnode event arrives on w or timeout
// elapses (or a signal interrupts kevent). Returns true when at least one
// event was received.
watcher_wait :: proc(w: ^Source_Watcher, timeout: time.Duration) -> bool {
	if !w.active {
		time.sleep(timeout)
		return false
	}
	ns := max(i64(timeout), i64(time.Millisecond))
	ts := posix.timespec{
		tv_sec  = posix.time_t(ns / 1_000_000_000),
		tv_nsec = c.long(ns % 1_000_000_000),
	}
	events: [32]kqueue.KEvent
	n, err := kqueue.kevent(w.kq, nil, events[:], &ts)
	if err != .NONE || n <= 0 {
		return false
	}
	// Drain any further queued events without blocking.
	zero := posix.timespec{}
	for {
		more, merr := kqueue.kevent(w.kq, nil, events[:], &zero)
		if merr != .NONE || more <= 0 {
			break
		}
	}
	return true
}
