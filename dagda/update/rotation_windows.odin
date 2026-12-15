#+build windows
package update

import "core:os"
import "core:path/filepath"
import win "core:sys/windows"

@(private)
State_Lock :: struct {
	handle: win.HANDLE,
	locked: bool,
}

@(private = "file")
is_not_found_error :: proc(e: win.DWORD) -> bool {
	return e == win.ERROR_FILE_NOT_FOUND || e == win.ERROR_PATH_NOT_FOUND
}

@(private)
check_state_file_security :: proc(path: string) -> (exists: bool, err: Error, detail: string) {
	if len(path) == 0 {
		return false, .None, ""
	}
	dir := filepath.dir(path)
	if len(dir) > 0 {
		wdir := win.utf8_to_wstring(dir, context.temp_allocator)
		dir_attrs := win.GetFileAttributesW(wdir)
		if dir_attrs == win.INVALID_FILE_ATTRIBUTES {
			if is_not_found_error(win.GetLastError()) {
				return false, .None, ""
			}
			return false, .State_Error, "cannot access update key state directory"
		}
		if dir_attrs & win.FILE_ATTRIBUTE_REPARSE_POINT != 0 || dir_attrs & win.FILE_ATTRIBUTE_DIRECTORY == 0 {
			return false, .State_Error, "update key state directory is not a directory"
		}
	}

	wpath := win.utf8_to_wstring(path, context.temp_allocator)
	attrs := win.GetFileAttributesW(wpath)
	if attrs == win.INVALID_FILE_ATTRIBUTES {
		if is_not_found_error(win.GetLastError()) {
			return false, .None, ""
		}
		return false, .State_Error, "cannot access saved update key state"
	}
	if attrs & win.FILE_ATTRIBUTE_REPARSE_POINT != 0 || attrs & win.FILE_ATTRIBUTE_DIRECTORY != 0 {
		return false, .State_Error, "saved update key state is not a regular file"
	}
	return true, .None, ""
}

@(private)
ensure_state_dir_for_write :: proc(dir: string) -> (err: Error, detail: string) {
	if len(dir) == 0 {
		return .State_Error, "cannot determine update key state directory"
	}
	wdir := win.utf8_to_wstring(dir, context.temp_allocator)
	attrs := win.GetFileAttributesW(wdir)
	if attrs == win.INVALID_FILE_ATTRIBUTES {
		if !is_not_found_error(win.GetLastError()) {
			return .State_Error, "cannot access update key state directory"
		}
		if os.make_directory_all(dir, {.Read_User, .Write_User, .Execute_User}) != nil {
			return .State_Error, "cannot create update key state directory"
		}
		attrs = win.GetFileAttributesW(wdir)
		if attrs == win.INVALID_FILE_ATTRIBUTES {
			return .State_Error, "cannot access update key state directory"
		}
	}
	if attrs & win.FILE_ATTRIBUTE_REPARSE_POINT != 0 || attrs & win.FILE_ATTRIBUTE_DIRECTORY == 0 {
		return .State_Error, "update key state directory is not a directory"
	}
	return .None, ""
}

@(private)
acquire_state_lock :: proc(dir: string) -> (lock: State_Lock, err: Error, detail: string) {
	lock_path, jerr := filepath.join({dir, KEY_STATE_LOCK_FILE}, context.temp_allocator)
	if jerr != nil {
		return {}, .State_Error, "cannot build update key state lock path"
	}
	wlock := win.utf8_to_wstring(lock_path, context.temp_allocator)
	// Refuse if lock_path already exists as a symlink/reparse point or directory.
	existing_attrs := win.GetFileAttributesW(wlock)
	if existing_attrs != win.INVALID_FILE_ATTRIBUTES {
		if existing_attrs & win.FILE_ATTRIBUTE_REPARSE_POINT != 0 || existing_attrs & win.FILE_ATTRIBUTE_DIRECTORY != 0 {
			return {}, .State_Error, "update key state lock file is not a regular file"
		}
	}
	h := win.CreateFileW(
		wlock,
		win.GENERIC_READ | win.GENERIC_WRITE,
		win.FILE_SHARE_READ | win.FILE_SHARE_WRITE,
		nil,
		win.OPEN_ALWAYS,
		win.FILE_ATTRIBUTE_NORMAL | win.FILE_FLAG_OPEN_REPARSE_POINT,
		nil,
	)
	if h == win.INVALID_HANDLE_VALUE {
		return {}, .State_Error, "cannot open update key state lock file"
	}
	info: win.BY_HANDLE_FILE_INFORMATION
	if !win.GetFileInformationByHandle(h, &info) ||
	   info.dwFileAttributes & win.FILE_ATTRIBUTE_REPARSE_POINT != 0 ||
	   info.dwFileAttributes & win.FILE_ATTRIBUTE_DIRECTORY != 0 {
		win.CloseHandle(h)
		return {}, .State_Error, "update key state lock file is not a regular file"
	}
	ov: win.OVERLAPPED
	if !win.LockFileEx(h, win.LOCKFILE_EXCLUSIVE_LOCK, 0, 1, 0, &ov) {
		win.CloseHandle(h)
		return {}, .State_Error, "cannot lock update key state"
	}
	return State_Lock{handle = h, locked = true}, .None, ""
}

@(private)
release_state_lock :: proc(lock: ^State_Lock) {
	if !lock.locked {
		return
	}
	ov: win.OVERLAPPED
	_ = win.UnlockFileEx(lock.handle, 0, 1, 0, &ov)
	_ = win.CloseHandle(lock.handle)
	lock^ = {}
}

@(private)
write_private_temp_file :: proc(tmp_path: string, data: []u8) -> bool {
	wpath := win.utf8_to_wstring(tmp_path, context.temp_allocator)
	h := win.CreateFileW(
		wpath,
		win.GENERIC_WRITE,
		0,
		nil,
		win.CREATE_NEW,
		win.FILE_ATTRIBUTE_NORMAL | win.FILE_FLAG_OPEN_REPARSE_POINT,
		nil,
	)
	if h == win.INVALID_HANDLE_VALUE {
		return false
	}
	off := 0
	for off < len(data) {
		written: win.DWORD
		if !win.WriteFile(h, raw_data(data[off:]), win.DWORD(len(data) - off), &written, nil) || written == 0 {
			win.CloseHandle(h)
			_ = os.remove(tmp_path)
			return false
		}
		off += int(written)
	}
	_ = win.FlushFileBuffers(h)
	if !win.CloseHandle(h) {
		_ = os.remove(tmp_path)
		return false
	}
	return true
}
