#+build windows
package sdlhost

import "core:fmt"
import "core:os"
import "core:strings"
import win32 "core:sys/windows"

// Windows HKCU\...\Run + StartupApproved\Run backend for launch_at_login (#432).
//
// Test builds may set DAGDA_LAUNCH_AT_LOGIN_REG_ROOT (for example
// "Software\DagdaTest\run-1234") to redirect both Run and StartupApproved\Run
// under HKCU\<root> without touching the user's real startup entries. Only
// `odin test` builds and builds made with
// -define:DAGDA_LAUNCH_AT_LOGIN_TEST_ROOT=true read it; shipped apps ignore it.

@(private = "file")
LAUNCH_AT_LOGIN_TEST_ROOT :: #config(DAGDA_LAUNCH_AT_LOGIN_TEST_ROOT, false) || ODIN_TEST

foreign import launch_advapi32 "system:Advapi32.lib"

@(private = "file", default_calling_convention = "system")
foreign launch_advapi32 {
	@(link_name = "RegDeleteValueW")
	win_reg_delete_value_w :: proc(hKey: win32.HKEY, lpValueName: win32.LPCWSTR) -> win32.LSTATUS ---
}

@(private = "file")
WIN_REG_SZ :: u32(1)
@(private = "file")
WIN_RRF_RT_REG_SZ :: u32(0x00000002)
@(private = "file")
WIN_RRF_RT_REG_EXPAND_SZ :: u32(0x00000004)
@(private = "file")
WIN_RRF_RT_REG_BINARY :: u32(0x00000008)
@(private = "file")
WIN_ERROR_SUCCESS :: win32.LSTATUS(0)
@(private = "file")
WIN_ERROR_FILE_NOT_FOUND :: win32.LSTATUS(2)
@(private = "file")
WIN_ERROR_PATH_NOT_FOUND :: win32.LSTATUS(3)

@(private = "file")
WIN_DEFAULT_RUN_SUBKEY :: `Software\Microsoft\Windows\CurrentVersion\Run`
@(private = "file")
WIN_DEFAULT_STARTUP_APPROVED_SUBKEY :: `Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run`

@(private = "file")
win_launch_subkeys :: proc(allocator := context.temp_allocator) -> (run_subkey, approved_subkey: string) {
	when LAUNCH_AT_LOGIN_TEST_ROOT {
		root := os.get_env("DAGDA_LAUNCH_AT_LOGIN_REG_ROOT", context.temp_allocator)
		clean := strings.trim_right(root, `\/`)
		if len(clean) > 0 {
			return fmt.aprintf(`%s\Run`, clean, allocator = allocator),
				fmt.aprintf(`%s\StartupApproved\Run`, clean, allocator = allocator)
		}
	}
	return WIN_DEFAULT_RUN_SUBKEY, WIN_DEFAULT_STARTUP_APPROVED_SUBKEY
}

@(private = "file")
win_reg_has_string_value :: proc(subkey, value_name: string) -> bool {
	subkey_w := win32.utf8_to_wstring(subkey, context.temp_allocator)
	name_w := win32.utf8_to_wstring(value_name, context.temp_allocator)
	flags := win32.DWORD(WIN_RRF_RT_REG_SZ | WIN_RRF_RT_REG_EXPAND_SZ)
	cb: win32.DWORD = 0
	st := win32.RegGetValueW(win32.HKEY_CURRENT_USER, subkey_w, name_w, flags, nil, nil, &cb)
	return st == WIN_ERROR_SUCCESS && cb > 0
}

@(private = "file")
win_reg_read_binary :: proc(subkey, value_name: string, allocator := context.temp_allocator) -> (data: []u8, ok: bool) {
	subkey_w := win32.utf8_to_wstring(subkey, context.temp_allocator)
	name_w := win32.utf8_to_wstring(value_name, context.temp_allocator)
	flags := win32.DWORD(WIN_RRF_RT_REG_BINARY)
	cb: win32.DWORD = 0
	st := win32.RegGetValueW(win32.HKEY_CURRENT_USER, subkey_w, name_w, flags, nil, nil, &cb)
	if st != WIN_ERROR_SUCCESS || cb == 0 {
		return nil, false
	}
	buf, err := make([]u8, int(cb), allocator)
	if err != nil {
		return nil, false
	}
	st = win32.RegGetValueW(win32.HKEY_CURRENT_USER, subkey_w, name_w, flags, nil, raw_data(buf), &cb)
	if st != WIN_ERROR_SUCCESS {
		return nil, false
	}
	return buf[:int(cb)], true
}

@(private = "file")
win_reg_delete_value_if_present :: proc(subkey, value_name: string) -> bool {
	subkey_w := win32.utf8_to_wstring(subkey, context.temp_allocator)
	hkey: win32.HKEY
	st := win32.RegOpenKeyExW(win32.HKEY_CURRENT_USER, subkey_w, 0, win32.KEY_SET_VALUE, &hkey)
	if st == WIN_ERROR_FILE_NOT_FOUND || st == WIN_ERROR_PATH_NOT_FOUND {
		return true
	}
	if st != WIN_ERROR_SUCCESS {
		return false
	}
	defer win32.RegCloseKey(hkey)
	name_w := win32.utf8_to_wstring(value_name, context.temp_allocator)
	st = win_reg_delete_value_w(hkey, name_w)
	return st == WIN_ERROR_SUCCESS || st == WIN_ERROR_FILE_NOT_FOUND || st == WIN_ERROR_PATH_NOT_FOUND
}

@(private = "package")
launch_at_login_platform :: proc(cfg: Launch_At_Login_Config) -> Launch_At_Login {
	run_key, approved_key := win_launch_subkeys(context.temp_allocator)
	if !win_reg_has_string_value(run_key, cfg.app_id) {
		return .Off
	}
	if data, ok := win_reg_read_binary(approved_key, cfg.app_id, context.temp_allocator); ok {
		if win_startup_approved_is_disabled(data) {
			return .Off
		}
	}
	return .On
}

@(private = "package")
set_launch_at_login_platform :: proc(cfg: Launch_At_Login_Config, enabled: bool, args: []string) -> bool {
	run_key, approved_key := win_launch_subkeys(context.temp_allocator)
	if !enabled {
		ok_run := win_reg_delete_value_if_present(run_key, cfg.app_id)
		_ = win_reg_delete_value_if_present(approved_key, cfg.app_id)
		return ok_run
	}

	exe, eerr := os.get_executable_path(context.temp_allocator)
	if eerr != nil || len(exe) == 0 {
		return false
	}
	cmd := win_format_run_command(exe, args, context.temp_allocator)

	subkey_w := win32.utf8_to_wstring(run_key, context.temp_allocator)
	hkey: win32.HKEY
	disp: win32.DWORD
	st := win32.RegCreateKeyExW(win32.HKEY_CURRENT_USER, subkey_w, 0, nil, 0, win32.KEY_SET_VALUE, nil, &hkey, &disp)
	if st != WIN_ERROR_SUCCESS {
		return false
	}
	defer win32.RegCloseKey(hkey)

	name_w := win32.utf8_to_wstring(cfg.app_id, context.temp_allocator)
	val_w := win32.utf8_to_utf16(cmd, context.temp_allocator)
	nul := make([]u16, len(val_w) + 1, context.temp_allocator)
	copy(nul, val_w)
	st = win32.RegSetValueExW(hkey, name_w, 0, WIN_REG_SZ, (^win32.BYTE)(raw_data(nul)), u32(len(nul) * size_of(u16)))
	if st != WIN_ERROR_SUCCESS {
		return false
	}

	// Clear any prior Task Manager / Settings disable in StartupApproved\Run so
	// re-enabling inside the app actually takes effect and reads back as .On.
	_ = win_reg_delete_value_if_present(approved_key, cfg.app_id)
	return true
}
