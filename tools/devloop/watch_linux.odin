#+build linux
package devloop

import "core:os"
import "core:strings"
import "core:sys/linux"
import "core:time"

Source_Watcher :: struct {
	fd:     linux.Fd,
	active: bool,
}

@(private = "file")
WATCH_MASK :: linux.Inotify_Event_Mask{
	.MODIFY,
	.CLOSE_WRITE,
	.MOVED_TO,
	.MOVED_FROM,
	.CREATE,
	.DELETE,
	.DELETE_SELF,
	.MOVE_SELF,
}

@(private = "file")
watcher_add_tree :: proc(fd: linux.Fd, dir: string, depth: int) -> bool {
	cpath := strings.clone_to_cstring(dir, context.temp_allocator)
	_, err := linux.inotify_add_watch(fd, cpath, WATCH_MASK)
	if err != .NONE {
		return false
	}
	if depth >= SOURCE_MAX_DEPTH {
		return true
	}
	entries, rerr := os.read_all_directory_by_path(dir, context.temp_allocator)
	if rerr != nil {
		return true
	}
	for e in entries {
		if e.type == .Directory && !source_dir_skipped(e.name) {
			_ = watcher_add_tree(fd, e.fullpath, depth + 1)
		}
	}
	return true
}

watcher_open :: proc(pkg_dir: string) -> Source_Watcher {
	fd, err := linux.inotify_init1({.NONBLOCK, .CLOEXEC})
	if err != .NONE {
		return {}
	}
	if !watcher_add_tree(fd, pkg_dir, 0) {
		_ = linux.close(fd)
		return {}
	}
	return {fd = fd, active = true}
}

watcher_refresh :: proc(w: ^Source_Watcher, pkg_dir: string) {
	if !w.active {
		return
	}
	_ = watcher_add_tree(w.fd, pkg_dir, 0)
}

watcher_close :: proc(w: ^Source_Watcher) {
	if w.active {
		_ = linux.close(w.fd)
		w^ = {}
	}
}

// watcher_wait blocks until a filesystem event arrives on w or timeout
// elapses (or a signal interrupts poll). Returns true when at least one
// inotify event was drained.
watcher_wait :: proc(w: ^Source_Watcher, timeout: time.Duration) -> bool {
	if !w.active {
		time.sleep(timeout)
		return false
	}
	ms := int(timeout / time.Millisecond)
	if ms < 1 {
		ms = 1
	}
	pfds := [1]linux.Poll_Fd{{fd = w.fd, events = {.IN}}}
	n, err := linux.poll(pfds[:], i32(ms))
	if err != .NONE || n <= 0 || (.IN not_in pfds[0].revents) {
		return false
	}
	// Drain all queued inotify events so the next wait blocks cleanly.
	buf: [4096]u8
	got := false
	for {
		nr, rerr := linux.read(w.fd, buf[:])
		if rerr != .NONE || nr <= 0 {
			break
		}
		got = true
	}
	return got
}
