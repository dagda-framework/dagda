#+build windows
package sdlhost

import "core:strings"
import win "core:sys/windows"

// Windows backend for open_url, open_path and reveal_in_file_manager (#433):
// ShellExecuteW and SHOpenFolderAndSelectItems. Both may use COM, so each
// worker thread initialises a single-threaded apartment for the call.

foreign import open_shell32 "system:Shell32.lib"

@(private = "file", default_calling_convention = "system")
foreign open_shell32 {
	@(link_name = "ILCreateFromPathW")
	open_il_create_from_path :: proc(path: win.LPCWSTR) -> rawptr ---
	@(link_name = "ILFree")
	open_il_free :: proc(pidl: rawptr) ---
	@(link_name = "SHOpenFolderAndSelectItems")
	open_sh_open_folder_and_select :: proc(folder: rawptr, count: win.UINT, items: rawptr, flags: win.DWORD) -> win.HRESULT ---
}

// open_com_begin initialises COM on this thread and reports whether
// open_com_end must balance it.
@(private = "file")
open_com_begin :: proc() -> bool {
	hr := win.CoInitializeEx(nil, win.COINIT(u32(win.COINIT.APARTMENTTHREADED) | u32(win.COINIT.DISABLE_OLE1DDE)))
	return hr >= 0 // S_OK or S_FALSE (already initialised)
}

@(private = "file")
open_com_end :: proc(initialised: bool) {
	if initialised {
		win.CoUninitialize()
	}
}

@(private = "file")
open_shell_execute :: proc(target: string) -> bool {
	com := open_com_begin()
	defer open_com_end(com)
	wtarget := win.utf8_to_wstring(target, context.temp_allocator)
	if wtarget == nil {
		return false
	}
	// nil verb: the target's default action, as a double-click would do.
	r := win.ShellExecuteW(nil, nil, wtarget, nil, nil, win.SW_SHOWNORMAL)
	return uintptr(rawptr(r)) > 32
}

@(private = "package")
platform_open_url :: proc(url: string) -> bool {
	return open_shell_execute(url)
}

@(private = "package")
platform_open_path :: proc(path: string) -> bool {
	native, _ := strings.replace_all(path, "/", "\\", context.temp_allocator)
	return open_shell_execute(native)
}

@(private = "package")
platform_reveal :: proc(path: string) -> bool {
	com := open_com_begin()
	defer open_com_end(com)
	native, _ := strings.replace_all(path, "/", "\\", context.temp_allocator)
	wpath := win.utf8_to_wstring(native, context.temp_allocator)
	if wpath == nil {
		return false
	}
	pidl := open_il_create_from_path(wpath)
	if pidl == nil {
		return false
	}
	defer open_il_free(pidl)
	return open_sh_open_folder_and_select(pidl, 0, nil, 0) >= 0
}
