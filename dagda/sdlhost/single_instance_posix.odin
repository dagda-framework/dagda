#+build !windows
package sdlhost

import "core:c"
import "core:strings"
import "core:sys/posix"

when ODIN_OS == .Darwin {
	foreign import si_libc "system:System"
} else {
	foreign import si_libc "system:c"
}

@(private = "file")
SI_LOCK_EX :: c.int(2)
@(private = "file")
SI_LOCK_NB :: c.int(4)

@(private = "file")
foreign si_libc {
	flock :: proc "c" (fd: posix.FD, operation: c.int) -> c.int ---
}

@(private = "package")
Instance_Lock :: struct {
	fd:   posix.FD,
	held: bool,
}

// instance_lock_try_acquire attempts to take an exclusive non-blocking OS file
// lock on path. acquired=true means this process owns the lock until
// instance_lock_release or process exit (including crash). acquired=false with
// err=false means another live process holds the lock.
@(private = "package")
instance_lock_try_acquire :: proc(path: string) -> (lock: Instance_Lock, acquired: bool, err: bool) {
	if len(path) == 0 {
		return {}, false, true
	}
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	fd := posix.open(cpath, {.RDWR, .CREAT, .CLOEXEC, .NOFOLLOW}, {.IRUSR, .IWUSR})
	if fd < 0 {
		return {}, false, true
	}
	if flock(fd, SI_LOCK_EX | SI_LOCK_NB) == 0 {
		return {fd = fd, held = true}, true, false
	}
	e := posix.errno()
	posix.close(fd)
	if e == .EWOULDBLOCK || e == .EAGAIN {
		return {}, false, false
	}
	return {}, false, true
}

@(private = "package")
instance_lock_release :: proc(lock: ^Instance_Lock) {
	if lock == nil || !lock.held {
		return
	}
	if lock.fd >= 0 {
		posix.close(lock.fd)
	}
	lock^ = {}
}

// instance_remove_stale_socket removes a leftover socket file at path after
// the caller has acquired the exclusive Instance_Lock. Only actual Unix domain
// sockets are unlinked (never regular files, directories, or symlinks).
@(private = "package")
instance_remove_stale_socket :: proc(path: string) {
	if len(path) == 0 {
		return
	}
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	st: posix.stat_t
	if posix.lstat(cpath, &st) != .OK {
		return
	}
	if posix.S_ISSOCK(st.st_mode) {
		_ = posix.unlink(cpath)
	}
}
