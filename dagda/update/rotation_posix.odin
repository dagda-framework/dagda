#+build darwin, linux, freebsd, openbsd, netbsd
package update

import "core:c"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/posix"

@(private)
State_Lock :: struct {
	fd:     posix.FD,
	locked: bool,
}

@(private = "file")
trim_trailing_slash :: proc(dir: string) -> string {
	d := dir
	for len(d) > 1 && d[len(d) - 1] == '/' {
		d = d[:len(d) - 1]
	}
	return d
}

@(private)
check_state_file_security :: proc(path: string) -> (exists: bool, err: Error, detail: string) {
	dir := trim_trailing_slash(filepath.dir(path))
	if len(dir) > 0 {
		dir_c := strings.clone_to_cstring(dir, context.temp_allocator)
		dir_st: posix.stat_t
		if posix.lstat(dir_c, &dir_st) != .OK {
			if posix.errno() == .ENOENT {
				return false, .None, ""
			}
			return false, .State_Error, "cannot access update key state directory"
		}
		if !posix.S_ISDIR(dir_st.st_mode) {
			return false, .State_Error, "update key state directory is not a directory"
		}
		euid := posix.geteuid()
		if dir_st.st_uid != euid {
			return false, .State_Error, "update key state directory is not owned by the current user"
		}
		if .IWGRP in dir_st.st_mode || .IWOTH in dir_st.st_mode {
			return false, .State_Error, "update key state directory is writable by group or others"
		}
	}

	path_c := strings.clone_to_cstring(path, context.temp_allocator)
	st: posix.stat_t
	if posix.lstat(path_c, &st) != .OK {
		if posix.errno() == .ENOENT {
			return false, .None, ""
		}
		return false, .State_Error, "cannot access saved update key state"
	}
	if !posix.S_ISREG(st.st_mode) {
		return false, .State_Error, "saved update key state is not a regular file"
	}
	euid := posix.geteuid()
	if st.st_uid != euid {
		return false, .State_Error, "saved update key state is not owned by the current user"
	}
	if .IWGRP in st.st_mode || .IWOTH in st.st_mode {
		return false, .State_Error, "saved update key state is writable by group or others"
	}
	return true, .None, ""
}

@(private)
ensure_state_dir_for_write :: proc(dir: string) -> (err: Error, detail: string) {
	clean_dir := trim_trailing_slash(dir)
	if len(clean_dir) == 0 {
		return .State_Error, "cannot determine update key state directory"
	}
	dir_c := strings.clone_to_cstring(clean_dir, context.temp_allocator)
	st: posix.stat_t
	if posix.lstat(dir_c, &st) != .OK {
		if posix.errno() != .ENOENT {
			return .State_Error, "cannot access update key state directory"
		}
		if os.make_directory_all(clean_dir, {.Read_User, .Write_User, .Execute_User}) != nil {
			return .State_Error, "cannot create update key state directory"
		}
		_ = posix.chmod(dir_c, posix.S_IRWXU)
		if posix.lstat(dir_c, &st) != .OK {
			return .State_Error, "cannot access update key state directory"
		}
	}
	if !posix.S_ISDIR(st.st_mode) {
		return .State_Error, "update key state directory is not a directory"
	}
	if st.st_uid != posix.geteuid() {
		return .State_Error, "update key state directory is not owned by the current user"
	}
	if .IWGRP in st.st_mode || .IWOTH in st.st_mode {
		return .State_Error, "update key state directory is writable by group or others"
	}
	return .None, ""
}

@(private)
acquire_state_lock :: proc(dir: string) -> (lock: State_Lock, err: Error, detail: string) {
	lock_path, jerr := filepath.join({dir, KEY_STATE_LOCK_FILE}, context.temp_allocator)
	if jerr != nil {
		return {}, .State_Error, "cannot build update key state lock path"
	}
	lock_c := strings.clone_to_cstring(lock_path, context.temp_allocator)
	fd := posix.open(lock_c, {.RDWR, .CREAT, .NOFOLLOW, .CLOEXEC}, posix.mode_t{.IRUSR, .IWUSR})
	if fd < 0 {
		return {}, .State_Error, "cannot open update key state lock file"
	}
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || !posix.S_ISREG(st.st_mode) {
		_ = posix.close(fd)
		return {}, .State_Error, "update key state lock file is not a regular file"
	}
	if st.st_uid != posix.geteuid() {
		_ = posix.close(fd)
		return {}, .State_Error, "update key state lock file is not owned by the current user"
	}
	if .IWGRP in st.st_mode || .IWOTH in st.st_mode {
		_ = posix.close(fd)
		return {}, .State_Error, "update key state lock file is writable by group or others"
	}
	fl := posix.flock {
		l_type   = .WRLCK,
		l_whence = c.short(posix.Whence.SET),
		l_start  = 0,
		l_len    = 0,
	}
	for {
		if posix.fcntl(fd, .SETLKW, &fl) == 0 {
			break
		}
		if posix.errno() != .EINTR {
			_ = posix.close(fd)
			return {}, .State_Error, "cannot lock update key state"
		}
	}
	return State_Lock{fd = fd, locked = true}, .None, ""
}

@(private)
release_state_lock :: proc(lock: ^State_Lock) {
	if !lock.locked {
		return
	}
	fl := posix.flock {
		l_type   = .UNLCK,
		l_whence = c.short(posix.Whence.SET),
		l_start  = 0,
		l_len    = 0,
	}
	_ = posix.fcntl(lock.fd, .SETLK, &fl)
	_ = posix.close(lock.fd)
	lock^ = {}
}

@(private)
write_private_temp_file :: proc(tmp_path: string, data: []u8) -> bool {
	tmp_c := strings.clone_to_cstring(tmp_path, context.temp_allocator)
	fd := posix.open(tmp_c, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, posix.mode_t{.IRUSR, .IWUSR})
	if fd < 0 {
		return false
	}
	written := 0
	for written < len(data) {
		rem := len(data) - written
		n := posix.write(fd, raw_data(data[written:]), c.size_t(rem))
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			_ = posix.close(fd)
			_ = os.remove(tmp_path)
			return false
		}
		written += int(n)
	}
	_ = posix.fsync(fd)
	if posix.close(fd) != .OK {
		_ = os.remove(tmp_path)
		return false
	}
	return true
}
