#+build windows
package driver

import "core:os"
import "core:path/filepath"
import win "core:sys/windows"

@(private = "package")
registry_default_dir :: proc(allocator := context.allocator) -> (dir: string, ok: bool) {
	tmp, err := os.temp_directory(context.temp_allocator)
	if err != nil || len(tmp) == 0 {
		return "", false
	}
	d, jerr := filepath.join({tmp, "dagda"}, allocator)
	return d, jerr == nil
}

// On Windows the default directory is under the per-user %TEMP%, whose ACL
// already restricts it to the user; the check is that it is a directory and
// not a reparse point.
@(private = "package")
registry_dir_safe :: proc(dir: string, create: bool) -> bool {
	if create {
		_ = os.make_directory(dir)
	}
	wdir := win.utf8_to_wstring(dir, context.temp_allocator)
	attrs := win.GetFileAttributesW(wdir)
	if attrs == win.INVALID_FILE_ATTRIBUTES {
		return false
	}
	return attrs & win.FILE_ATTRIBUTE_DIRECTORY != 0 && attrs & win.FILE_ATTRIBUTE_REPARSE_POINT == 0
}

@(private = "package")
registry_write_private :: proc(path: string, data: []u8) -> bool {
	wpath := win.utf8_to_wstring(path, context.temp_allocator)
	h := win.CreateFileW(wpath, win.GENERIC_WRITE, 0, nil, win.CREATE_NEW, win.FILE_ATTRIBUTE_NORMAL | win.FILE_FLAG_OPEN_REPARSE_POINT, nil)
	if h == win.INVALID_HANDLE_VALUE {
		return false
	}
	defer win.CloseHandle(h)
	off := 0
	for off < len(data) {
		written: win.DWORD
		if !win.WriteFile(h, raw_data(data[off:]), win.DWORD(len(data) - off), &written, nil) || written == 0 {
			return false
		}
		off += int(written)
	}
	return true
}

@(private = "package")
process_exists :: proc(pid: int) -> bool {
	h := win.OpenProcess(win.PROCESS_QUERY_LIMITED_INFORMATION, false, win.DWORD(pid))
	if h == nil {
		// Access denied still means it exists.
		return win.GetLastError() == win.ERROR_ACCESS_DENIED
	}
	defer win.CloseHandle(h)
	code: win.DWORD
	if !win.GetExitCodeProcess(h, &code) {
		return true
	}
	return code == 259 // STILL_ACTIVE
}
