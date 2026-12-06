#+build !windows
package devloop

import "core:strings"
import "core:sys/posix"

// One `dagda dev` per project: an exclusive fcntl lock on
// .dagda/dev/owner.lock, held by this process for its lifetime. The kernel
// drops it when the process exits for any reason, crash included, so a
// stale lock never blocks the next run. Record locks are not inherited by
// the app it starts, and the descriptor is close-on-exec.
@(private = "file")
owner_fd: posix.FD = -1

acquire_owner :: proc(path: string) -> (ok: bool, holder: int) {
	fd := posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.RDWR, .CREAT, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 {
		return false, -1
	}
	lk := posix.flock{l_type = .WRLCK}
	if posix.fcntl(fd, .SETLK, &lk) == -1 {
		q := posix.flock{l_type = .WRLCK}
		holder = -1
		if posix.fcntl(fd, .GETLK, &q) != -1 && q.l_type != .UNLCK {
			holder = int(q.l_pid)
		}
		posix.close(fd)
		return false, holder
	}
	owner_fd = fd
	return true, 0
}
