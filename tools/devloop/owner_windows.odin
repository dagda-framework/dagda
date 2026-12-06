#+build windows
package devloop

import win "core:sys/windows"

// One `dagda dev` per project: .dagda/dev/owner.lock opened with no sharing
// for this process's lifetime. Windows closes the handle when the process
// exits for any reason, crash included, so a stale file never blocks the
// next run. The handle is not inheritable, so the app does not hold it.
@(private = "file")
owner_handle: win.HANDLE

acquire_owner :: proc(path: string) -> (ok: bool, holder: int) {
	h := win.CreateFileW(win.utf8_to_wstring(path, context.temp_allocator), win.GENERIC_READ | win.GENERIC_WRITE, 0, nil, win.OPEN_ALWAYS, win.FILE_ATTRIBUTE_NORMAL, nil)
	if h == win.INVALID_HANDLE_VALUE {
		return false, -1
	}
	owner_handle = h
	return true, 0
}
