#+build windows
package installer

import "core:fmt"
import "core:os"
import "core:strings"
import win32 "core:sys/windows"

foreign import advapi32 "system:Advapi32.lib"

@(default_calling_convention = "system")
foreign advapi32 {
	RegDeleteTreeW  :: proc(hKey: win32.HKEY, lpSubKey: win32.LPCWSTR) -> win32.LSTATUS ---
	RegDeleteValueW :: proc(hKey: win32.HKEY, lpValueName: win32.LPCWSTR) -> win32.LSTATUS ---
}

@(private = "file")
REG_SZ :: u32(1)
@(private = "file")
REG_DWORD :: u32(4)
@(private = "file")
RRF_RT_REG_SZ :: u32(0x00000002)
@(private = "file")
RRF_RT_REG_EXPAND_SZ :: u32(0x00000004)
@(private = "file")
ERROR_SUCCESS :: win32.LSTATUS(0)
@(private = "file")
ERROR_FILE_NOT_FOUND :: win32.LSTATUS(2)
@(private = "file")
ERROR_PATH_NOT_FOUND :: win32.LSTATUS(3)
@(private = "file")
SHCNE_ASSOCCHANGED :: win32.LONG(0x08000000)
@(private = "file")
SHCNF_IDLIST :: win32.UINT(0x0000)

@(private)
reg_read_string :: proc(subkey, value_name: string, allocator := context.allocator, root := win32.HKEY_CURRENT_USER) -> (val: string, ok: bool) {
	subkey_w := win32.utf8_to_wstring(subkey, context.temp_allocator)
	name_w: win32.LPCWSTR = nil
	if len(value_name) > 0 {
		name_w = win32.utf8_to_wstring(value_name, context.temp_allocator)
	}
	flags := win32.DWORD(RRF_RT_REG_SZ | RRF_RT_REG_EXPAND_SZ)
	cb: win32.DWORD = 0
	st := win32.RegGetValueW(root, subkey_w, name_w, flags, nil, nil, &cb)
	if st != ERROR_SUCCESS || cb == 0 {
		return "", false
	}
	buf := make([]u16, (cb / 2) + 1, context.temp_allocator)
	st = win32.RegGetValueW(root, subkey_w, name_w, flags, nil, raw_data(buf), &cb)
	if st != ERROR_SUCCESS {
		return "", false
	}
	// Trim trailing NULs.
	n := int(cb / 2)
	for n > 0 && buf[n - 1] == 0 {
		n -= 1
	}
	s, err := win32.utf16_to_utf8(buf[:n], allocator)
	if err != nil {
		return "", false
	}
	return s, true
}

// read_installed_state inspects HKCU\...\Uninstall\<app_id> and, if an install
// location is found, reads its .dagda-installed-files list.
read_installed_state :: proc(app_id: string, allocator := context.allocator) -> Installed_State {
	state: Installed_State
	// Read first: with no Dagda entry, an Inno Setup install may be the one
	// to take over (#428).
	state.inno = read_inno_state(app_id, allocator)
	key := fmt.tprintf("Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\%s", app_id)
	loc, has_loc := reg_read_string(key, "InstallLocation", allocator)
	ver, has_ver := reg_read_string(key, "DisplayVersion", allocator)
	if !has_loc && !has_ver {
		return state
	}
	state.present = true
	state.install_dir = loc
	state.version = ver
	if len(loc) > 0 {
		owned_path := win_join(loc, OWNED_FILES_LIST, context.temp_allocator)
		if data, err := os.read_entire_file(owned_path, context.temp_allocator); err == nil {
			state.previous_owned_files = parse_owned_files_text(string(data), allocator)
		}
	}
	return state
}

// reg_key_exists reports whether root\subkey can be opened for reading.
@(private = "file")
reg_key_exists :: proc(root: win32.HKEY, subkey: string) -> bool {
	hkey: win32.HKEY
	st := win32.RegOpenKeyExW(root, win32.utf8_to_wstring(subkey, context.temp_allocator), 0, win32.KEY_READ, &hkey)
	if st != ERROR_SUCCESS {
		return false
	}
	win32.RegCloseKey(hkey)
	return true
}

// read_inno_state looks for an Inno Setup install of app_id (#428): the
// per-user Uninstall\<app_id>_is1 key under HKCU, with its folder and that
// folder's .dagda-installed-files, and the machine-wide one under HKLM.
read_inno_state :: proc(app_id: string, allocator := context.allocator) -> Inno_State {
	s: Inno_State
	key := inno_uninstall_key(app_id, context.temp_allocator)
	if reg_key_exists(win32.HKEY_CURRENT_USER, key) {
		s.present = true
		s.install_dir, _ = reg_read_string(key, "InstallLocation", allocator)
		s.version, _ = reg_read_string(key, "DisplayVersion", allocator)
		if len(s.install_dir) > 0 {
			owned_path := win_join(s.install_dir, OWNED_FILES_LIST, context.temp_allocator)
			if data, err := os.read_entire_file(owned_path, context.temp_allocator); err == nil {
				s.previous_owned_files = parse_owned_files_text(string(data), allocator)
			}
		}
	}
	if reg_key_exists(win32.HKEY_LOCAL_MACHINE, key) {
		s.machine_wide = true
		s.machine_dir, _ = reg_read_string(key, "InstallLocation", allocator, win32.HKEY_LOCAL_MACHINE)
	}
	return s
}

installed_state_destroy :: proc(s: ^Installed_State, allocator := context.allocator) {
	delete(s.version, allocator)
	delete(s.install_dir, allocator)
	for f in s.previous_owned_files {
		delete(f, allocator)
	}
	delete(s.previous_owned_files, allocator)
	delete(s.inno.version, allocator)
	delete(s.inno.install_dir, allocator)
	for f in s.inno.previous_owned_files {
		delete(f, allocator)
	}
	delete(s.inno.previous_owned_files, allocator)
	delete(s.inno.machine_dir, allocator)
	s^ = {}
}

// reg_delete_value deletes op.value_name under HKCU\op.subkey; a missing key
// or value is not an error.
@(private = "file")
reg_delete_value :: proc(op: Reg_Op) -> (err_msg: string, ok: bool) {
	subkey_w := win32.utf8_to_wstring(op.subkey, context.temp_allocator)
	hkey: win32.HKEY
	st := win32.RegOpenKeyExW(win32.HKEY_CURRENT_USER, subkey_w, 0, win32.KEY_SET_VALUE, &hkey)
	if st == ERROR_FILE_NOT_FOUND || st == ERROR_PATH_NOT_FOUND {
		return "", true
	}
	if st != ERROR_SUCCESS {
		return fmt.tprintf("RegOpenKeyExW(%s) failed: %d", op.subkey, st), false
	}
	defer win32.RegCloseKey(hkey)
	name_w: win32.LPCWSTR = nil
	if len(op.value_name) > 0 {
		name_w = win32.utf8_to_wstring(op.value_name, context.temp_allocator)
	}
	st = RegDeleteValueW(hkey, name_w)
	if st != ERROR_SUCCESS && st != ERROR_FILE_NOT_FOUND && st != ERROR_PATH_NOT_FOUND {
		return fmt.tprintf("RegDeleteValueW(%s\\%s) failed: %d", op.subkey, op.value_name, st), false
	}
	return "", true
}

// apply_reg_ops executes every HKCU registry operation in order.
apply_reg_ops :: proc(ops: []Reg_Op) -> (err_msg: string, ok: bool) {
	for op in ops {
		subkey_w := win32.utf8_to_wstring(op.subkey, context.temp_allocator)
		switch op.kind {
		case .Set_String:
			hkey: win32.HKEY
			disp: win32.DWORD
			st := win32.RegCreateKeyExW(win32.HKEY_CURRENT_USER, subkey_w, 0, nil, 0, win32.KEY_SET_VALUE, nil, &hkey, &disp)
			if st != ERROR_SUCCESS {
				return fmt.tprintf("RegCreateKeyExW(%s) failed: %d", op.subkey, st), false
			}
			defer win32.RegCloseKey(hkey)
			name_w: win32.LPCWSTR = nil
			if len(op.value_name) > 0 {
				name_w = win32.utf8_to_wstring(op.value_name, context.temp_allocator)
			}
			val_w := win32.utf8_to_utf16(op.str_value, context.temp_allocator)
			nul := make([]u16, len(val_w) + 1, context.temp_allocator)
			copy(nul, val_w)
			st = win32.RegSetValueExW(hkey, name_w, 0, REG_SZ, (^win32.BYTE)(raw_data(nul)), u32(len(nul) * size_of(u16)))
			if st != ERROR_SUCCESS {
				return fmt.tprintf("RegSetValueExW(%s\\%s) failed: %d", op.subkey, op.value_name, st), false
			}
		case .Set_Dword:
			hkey: win32.HKEY
			disp: win32.DWORD
			st := win32.RegCreateKeyExW(win32.HKEY_CURRENT_USER, subkey_w, 0, nil, 0, win32.KEY_SET_VALUE, nil, &hkey, &disp)
			if st != ERROR_SUCCESS {
				return fmt.tprintf("RegCreateKeyExW(%s) failed: %d", op.subkey, st), false
			}
			defer win32.RegCloseKey(hkey)
			name_w := win32.utf8_to_wstring(op.value_name, context.temp_allocator)
			v := op.dword_value
			st = win32.RegSetValueExW(hkey, name_w, 0, REG_DWORD, (^win32.BYTE)(&v), size_of(u32))
			if st != ERROR_SUCCESS {
				return fmt.tprintf("RegSetValueExW(%s\\%s) failed: %d", op.subkey, op.value_name, st), false
			}
		case .Delete_Value:
			if msg, dok := reg_delete_value(op); !dok {
				return msg, false
			}
		case .Delete_Value_If_Owned:
			cur_default, has_default := reg_read_string(op.subkey, "", context.temp_allocator)
			cur_value, has_value := cur_default, has_default
			if len(op.value_name) > 0 {
				cur_value, has_value = reg_read_string(op.subkey, op.value_name, context.temp_allocator)
			}
			if !reg_delete_if_owned_applies(op, cur_default, has_default, cur_value, has_value) {
				continue
			}
			if msg, dok := reg_delete_value(op); !dok {
				return msg, false
			}
		case .Delete_Key_Tree:
			st := RegDeleteTreeW(win32.HKEY_CURRENT_USER, subkey_w)
			if st != ERROR_SUCCESS && st != ERROR_FILE_NOT_FOUND && st != ERROR_PATH_NOT_FOUND {
				return fmt.tprintf("RegDeleteTreeW(%s) failed: %d", op.subkey, st), false
			}
		}
	}
	return "", true
}

notify_shell_associations :: proc() {
	win32.SHChangeNotify(SHCNE_ASSOCCHANGED, SHCNF_IDLIST, nil, nil)
}
