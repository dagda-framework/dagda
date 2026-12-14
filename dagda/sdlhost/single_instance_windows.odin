#+build windows
package sdlhost

import win "core:sys/windows"

@(private = "package")
Instance_Lock :: struct {
	handle: win.HANDLE,
	held:   bool,
}

// instance_lock_try_acquire attempts to open path exclusively (dwShareMode=0).
// The OS kernel holds the exclusive lock until instance_lock_release or
// process exit (including crash). acquired=false with err=false means another
// live process currently holds the lock.
@(private = "package")
instance_lock_try_acquire :: proc(path: string) -> (lock: Instance_Lock, acquired: bool, err: bool) {
	if len(path) == 0 {
		return {}, false, true
	}
	wpath := win.utf8_to_wstring(path, context.temp_allocator)
	if wpath == nil {
		return {}, false, true
	}
	h := win.CreateFileW(
		wpath,
		win.GENERIC_READ | win.GENERIC_WRITE,
		0,
		nil,
		win.OPEN_ALWAYS,
		win.FILE_ATTRIBUTE_NORMAL | win.FILE_FLAG_OPEN_REPARSE_POINT,
		nil,
	)
	if h != win.INVALID_HANDLE_VALUE {
		return {handle = h, held = true}, true, false
	}
	if win.GetLastError() == win.ERROR_SHARING_VIOLATION {
		return {}, false, false
	}
	return {}, false, true
}

@(private = "package")
instance_lock_release :: proc(lock: ^Instance_Lock) {
	if lock == nil || !lock.held {
		return
	}
	if lock.handle != nil && lock.handle != win.INVALID_HANDLE_VALUE {
		_ = win.CloseHandle(lock.handle)
	}
	lock^ = {}
}

// instance_remove_stale_socket removes a leftover AF_UNIX socket file at path
// after the caller has acquired the exclusive Instance_Lock.
@(private = "package")
instance_remove_stale_socket :: proc(path: string) {
	if len(path) == 0 {
		return
	}
	wpath := win.utf8_to_wstring(path, context.temp_allocator)
	if wpath == nil {
		return
	}
	_ = win.DeleteFileW(wpath)
}
