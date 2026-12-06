#+build !windows
package driver

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/posix"

@(private = "package")
registry_default_dir :: proc(allocator := context.allocator) -> (dir: string, ok: bool) {
	if xdg, found := os.lookup_env_alloc("XDG_RUNTIME_DIR", context.temp_allocator); found && len(xdg) > 0 {
		d, err := filepath.join({xdg, "dagda"}, allocator)
		return d, err == nil
	}
	tmp, err := os.temp_directory(context.temp_allocator)
	if err != nil || len(tmp) == 0 {
		tmp = "/tmp"
	}
	d, jerr := filepath.join({tmp, fmt.tprintf("dagda-%d", posix.geteuid())}, allocator)
	return d, jerr == nil
}

// registry_dir_safe creates dir 0700 when create is set, and accepts it only
// as a real directory (not a symlink) owned by this user with no group or
// other permissions.
@(private = "package")
registry_dir_safe :: proc(dir: string, create: bool) -> bool {
	cdir := strings.clone_to_cstring(dir, context.temp_allocator)
	if create {
		if posix.mkdir(cdir, {.IRUSR, .IWUSR, .IXUSR}) != .OK && posix.errno() != .EEXIST {
			return false
		}
	}
	st: posix.stat_t
	if posix.lstat(cdir, &st) != .OK {
		return false
	}
	if !posix.S_ISDIR(st.st_mode) || posix.S_ISLNK(st.st_mode) {
		return false
	}
	if st.st_uid != posix.geteuid() {
		return false
	}
	if st.st_mode & (posix.S_IRWXG | posix.S_IRWXO) != {} {
		return false
	}
	return true
}

// registry_write_private creates path exclusively with mode 0600 and writes data.
@(private = "package")
registry_write_private :: proc(path: string, data: []u8) -> bool {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	fd := posix.open(cpath, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW}, posix.mode_t{.IRUSR, .IWUSR})
	if fd < 0 {
		return false
	}
	defer posix.close(fd)
	off := 0
	for off < len(data) {
		n := posix.write(fd, raw_data(data[off:]), uint(len(data)) - uint(off))
		if n <= 0 {
			return false
		}
		off += int(n)
	}
	return true
}

@(private = "package")
process_exists :: proc(pid: int) -> bool {
	if posix.kill(posix.pid_t(pid), posix.Signal(0)) == .OK {
		return true
	}
	// EPERM: it exists but belongs to someone else.
	return posix.errno() == .EPERM
}
