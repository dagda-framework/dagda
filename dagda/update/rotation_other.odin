#+build !darwin
#+build !linux
#+build !freebsd
#+build !openbsd
#+build !netbsd
#+build !windows
package update

import "core:os"
import "core:path/filepath"

@(private)
State_Lock :: struct {
	locked: bool,
}

@(private)
check_state_file_security :: proc(path: string) -> (exists: bool, err: Error, detail: string) {
	if len(path) == 0 {
		return false, .None, ""
	}
	fi, serr := os.stat(path, context.temp_allocator)
	if serr != nil {
		if serr == .Not_Exist {
			return false, .None, ""
		}
		return false, .State_Error, "cannot access saved update key state"
	}
	if fi.type != .Regular {
		return false, .State_Error, "saved update key state is not a regular file"
	}
	return true, .None, ""
}

@(private)
ensure_state_dir_for_write :: proc(dir: string) -> (err: Error, detail: string) {
	if len(dir) == 0 {
		return .State_Error, "cannot determine update key state directory"
	}
	if !os.is_dir(dir) {
		if os.make_directory_all(dir, {.Read_User, .Write_User, .Execute_User}) != nil {
			return .State_Error, "cannot create update key state directory"
		}
	}
	return .None, ""
}

@(private)
acquire_state_lock :: proc(dir: string) -> (lock: State_Lock, err: Error, detail: string) {
	_ = dir
	// Cross-process locking on non-POSIX hosts is reinforced by atomic temp-file
	// rename + monotonic re-read-and-merge; intra-process serialization is
	// provided by key_state_mu.
	return State_Lock{locked = true}, .None, ""
}

@(private)
release_state_lock :: proc(lock: ^State_Lock) {
	lock^ = {}
}

@(private)
write_private_temp_file :: proc(tmp_path: string, data: []u8) -> bool {
	if os.write_entire_file(tmp_path, data) != nil {
		_ = os.remove(tmp_path)
		return false
	}
	_ = os.chmod(tmp_path, {.Read_User, .Write_User})
	return true
}
