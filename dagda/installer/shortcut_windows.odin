#+build windows
package installer

import "core:fmt"
import "core:os"
import "core:path/filepath"
import win32 "core:sys/windows"

// Minimal COM bindings for Start Menu shortcut creation:
//   IShellLinkW + IPersistFile + IPropertyStore (System.AppUserModel.ID).

@(private = "file")
CLSCTX_INPROC_SERVER :: u32(0x1)
@(private = "file")
VT_LPWSTR :: u16(31)
@(private = "file")
RPC_E_CHANGED_MODE :: win32.HRESULT(-2147417850) // 0x80010106

@(private = "file")
CLSID_ShellLink := win32.GUID{0x00021401, 0x0000, 0x0000, {0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}}
@(private = "file")
IID_IShellLinkW := win32.GUID{0x000214F9, 0x0000, 0x0000, {0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}}
@(private = "file")
IID_IPersistFile := win32.GUID{0x0000010B, 0x0000, 0x0000, {0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}}
@(private = "file")
IID_IPropertyStore := win32.GUID{0x886D8EEB, 0x8CF2, 0x4446, {0x8D, 0x02, 0xCD, 0xBA, 0x1D, 0xBD, 0xCF, 0x99}}

// System.AppUserModel.ID = {9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3}, pid 5
@(private = "file")
PROPERTYKEY :: struct {
	fmtid: win32.GUID,
	pid:   u32,
}

@(private = "file")
PKEY_AppUserModel_ID := PROPERTYKEY{
	fmtid = win32.GUID{0x9F4C2855, 0x9F79, 0x4B39, {0xA8, 0xD0, 0xE1, 0xD4, 0x2D, 0xE1, 0xD5, 0xF3}},
	pid   = 5,
}

// PROPVARIANT layout on x64 (24 bytes): vt (2), reserved (6), union (16).
@(private = "file")
PROPVARIANT :: struct {
	vt:        u16,
	reserved1: u16,
	reserved2: u16,
	reserved3: u16,
	pwszVal:   win32.LPCWSTR,
	pad:       u64,
}
#assert(size_of(PROPVARIANT) == 24)

@(private = "file")
COM_Obj :: struct {
	vtbl: rawptr,
}

@(private = "file")
IUnknown_Vtbl :: struct {
	QueryInterface: proc "system" (this: rawptr, riid: ^win32.GUID, ppv: ^rawptr) -> win32.HRESULT,
	AddRef:         proc "system" (this: rawptr) -> u32,
	Release:        proc "system" (this: rawptr) -> u32,
}

@(private = "file")
IShellLinkW_Vtbl :: struct {
	using unk:           IUnknown_Vtbl,
	GetPath:             rawptr,
	GetIDList:           rawptr,
	SetIDList:           rawptr,
	GetDescription:      rawptr,
	SetDescription:      proc "system" (this: rawptr, pszName: win32.LPCWSTR) -> win32.HRESULT,
	GetWorkingDirectory: rawptr,
	SetWorkingDirectory: proc "system" (this: rawptr, pszDir: win32.LPCWSTR) -> win32.HRESULT,
	GetArguments:        rawptr,
	SetArguments:        proc "system" (this: rawptr, pszArgs: win32.LPCWSTR) -> win32.HRESULT,
	GetHotkey:           rawptr,
	SetHotkey:           rawptr,
	GetShowCmd:          rawptr,
	SetShowCmd:          rawptr,
	GetIconLocation:     rawptr,
	SetIconLocation:     proc "system" (this: rawptr, pszIconPath: win32.LPCWSTR, iIcon: i32) -> win32.HRESULT,
	SetRelativePath:     rawptr,
	Resolve:             rawptr,
	SetPath:             proc "system" (this: rawptr, pszFile: win32.LPCWSTR) -> win32.HRESULT,
}

@(private = "file")
IPersistFile_Vtbl :: struct {
	using unk:     IUnknown_Vtbl,
	GetClassID:    rawptr,
	IsDirty:       rawptr,
	Load:          rawptr,
	Save:          proc "system" (this: rawptr, pszFileName: win32.LPCWSTR, fRemember: win32.BOOL) -> win32.HRESULT,
	SaveCompleted: rawptr,
	GetCurFile:    rawptr,
}

@(private = "file")
IPropertyStore_Vtbl :: struct {
	using unk: IUnknown_Vtbl,
	GetCount:  rawptr,
	GetAt:     rawptr,
	GetValue:  rawptr,
	SetValue:  proc "system" (this: rawptr, key: ^PROPERTYKEY, propvar: ^PROPVARIANT) -> win32.HRESULT,
	Commit:    proc "system" (this: rawptr) -> win32.HRESULT,
}

@(private = "file")
com_release :: proc(obj: rawptr) {
	if obj == nil {
		return
	}
	vtbl := (^IUnknown_Vtbl)((^COM_Obj)(obj).vtbl)
	if vtbl != nil && vtbl.Release != nil {
		_ = vtbl.Release(obj)
	}
}

apply_shortcut :: proc(spec: Shortcut_Spec) -> (err_msg: string, ok: bool) {
	if spec.remove {
		if len(spec.lnk_path) > 0 && os.is_file(spec.lnk_path) {
			_ = os.remove(spec.lnk_path)
		}
		return "", true
	}
	if !spec.create {
		return "", true
	}

	parent := filepath.dir(spec.lnk_path)
	if len(parent) > 0 {
		_ = os.make_directory_all(parent)
	}

	co_hr := win32.CoInitializeEx(nil, .APARTMENTTHREADED)
	need_uninit := co_hr >= 0
	if co_hr < 0 && co_hr != RPC_E_CHANGED_MODE {
		return fmt.tprintf("CoInitializeEx failed: 0x%08x", u32(co_hr)), false
	}
	defer if need_uninit {
		win32.CoUninitialize()
	}

	sl: rawptr
	hr := win32.CoCreateInstance(&CLSID_ShellLink, nil, CLSCTX_INPROC_SERVER, &IID_IShellLinkW, &sl)
	if hr < 0 || sl == nil {
		return fmt.tprintf("CoCreateInstance(ShellLink) failed: 0x%08x", u32(hr)), false
	}
	defer com_release(sl)

	sl_vtbl := (^IShellLinkW_Vtbl)((^COM_Obj)(sl).vtbl)
	if hr = sl_vtbl.SetPath(sl, win32.utf8_to_wstring(spec.target_path, context.temp_allocator)); hr < 0 {
		return fmt.tprintf("IShellLinkW.SetPath failed: 0x%08x", u32(hr)), false
	}
	if len(spec.working_dir) > 0 {
		_ = sl_vtbl.SetWorkingDirectory(sl, win32.utf8_to_wstring(spec.working_dir, context.temp_allocator))
	}
	if len(spec.description) > 0 {
		_ = sl_vtbl.SetDescription(sl, win32.utf8_to_wstring(spec.description, context.temp_allocator))
	}
	if len(spec.icon_path) > 0 {
		_ = sl_vtbl.SetIconLocation(sl, win32.utf8_to_wstring(spec.icon_path, context.temp_allocator), 0)
	}

	if len(spec.app_user_model_id) > 0 {
		ps: rawptr
		if sl_vtbl.QueryInterface(sl, &IID_IPropertyStore, &ps) >= 0 && ps != nil {
			defer com_release(ps)
			ps_vtbl := (^IPropertyStore_Vtbl)((^COM_Obj)(ps).vtbl)
			aumid_w := win32.utf8_to_wstring(spec.app_user_model_id, context.temp_allocator)
			pv := PROPVARIANT{
				vt      = VT_LPWSTR,
				pwszVal = aumid_w,
			}
			if ps_vtbl.SetValue(ps, &PKEY_AppUserModel_ID, &pv) >= 0 {
				_ = ps_vtbl.Commit(ps)
			}
		}
	}

	pf: rawptr
	if hr = sl_vtbl.QueryInterface(sl, &IID_IPersistFile, &pf); hr < 0 || pf == nil {
		return fmt.tprintf("QueryInterface(IPersistFile) failed: 0x%08x", u32(hr)), false
	}
	defer com_release(pf)

	pf_vtbl := (^IPersistFile_Vtbl)((^COM_Obj)(pf).vtbl)
	if hr = pf_vtbl.Save(pf, win32.utf8_to_wstring(spec.lnk_path, context.temp_allocator), true); hr < 0 {
		return fmt.tprintf("IPersistFile.Save(%s) failed: 0x%08x", spec.lnk_path, u32(hr)), false
	}
	return "", true
}
