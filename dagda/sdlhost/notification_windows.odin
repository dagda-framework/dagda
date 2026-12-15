#+build windows
package sdlhost

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:strings"
import "core:sync"
import win32 "core:sys/windows"
import sdl "vendor:sdl3"

// Windows native Toast Notifications (WinRT via runtime-loaded combase.dll)
// and Taskbar Overlay Badge (ITaskbarList3::SetOverlayIcon) (#348).
//
// Zero extra compile-time SDK dependencies: WinRT activation functions are
// loaded dynamically from combase.dll and shell AUMID helpers from shell32.dll.

@(private = "file")
HSTRING :: distinct rawptr

@(private = "file")
RO_INIT_SINGLETHREADED :: u32(0)
@(private = "file")
RO_INIT_MULTITHREADED :: u32(1)
@(private = "file")
S_OK :: win32.HRESULT(0)
@(private = "file")
E_NOINTERFACE :: win32.HRESULT(-2147467262) // 0x80004002
@(private = "file")
E_POINTER :: win32.HRESULT(-2147467261) // 0x80004003
@(private = "file")
RPC_E_CHANGED_MODE :: win32.HRESULT(-2147417850) // 0x80010106
@(private = "file")
CLSCTX_INPROC_SERVER :: u32(0x1)
@(private = "file")
BI_RGB :: u32(0)
@(private = "file")
DIB_RGB_COLORS :: u32(0)
@(private = "file")
REG_SZ :: u32(1)

@(private = "file")
IID_IUnknown := win32.GUID{0x00000000, 0x0000, 0x0000, {0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}}
@(private = "file")
IID_IAgileObject := win32.GUID{0x94EA2B94, 0xE9CC, 0x49E0, {0xC0, 0xFF, 0xEE, 0x64, 0xCA, 0x8F, 0x5B, 0x90}}
@(private = "file")
IID_IXmlDocumentIO := win32.GUID{0x6CD0E74E, 0xEE65, 0x4489, {0x9E, 0xBF, 0xCA, 0x43, 0xE8, 0x7B, 0xA6, 0x37}}
@(private = "file")
IID_IToastNotificationFactory := win32.GUID{0x04124B20, 0x82C6, 0x4229, {0xB1, 0x09, 0xFD, 0x9E, 0xD4, 0x66, 0x2B, 0x53}}
@(private = "file")
IID_IToastNotification := win32.GUID{0x997E2675, 0x059E, 0x4E60, {0x8B, 0x06, 0x17, 0x60, 0x91, 0x7C, 0x8B, 0x80}}
@(private = "file")
IID_IToastNotification2 := win32.GUID{0x9DFB9FD1, 0x143A, 0x490E, {0x90, 0xBF, 0xB9, 0xFB, 0xA7, 0x13, 0x2D, 0xE7}}
@(private = "file")
IID_IToastNotificationManagerStatics := win32.GUID{0x50AC103F, 0xD235, 0x4598, {0xBB, 0xEF, 0x98, 0xFE, 0x4D, 0x1A, 0x3A, 0xD4}}
@(private = "file")
IID_IToastNotificationManagerStatics2 := win32.GUID{0x7AB93C52, 0x0E48, 0x4750, {0xBA, 0x9D, 0x1A, 0x41, 0x13, 0x98, 0x18, 0x47}}
@(private = "file")
IID_IToastActivatedHandler := win32.GUID{0xAB54DE2D, 0x97D9, 0x5528, {0xB6, 0xAD, 0x10, 0x5A, 0xFE, 0x15, 0x65, 0x30}}
@(private = "file")
CLSID_TaskbarList := win32.GUID{0x56FDF344, 0xFD6D, 0x11D0, {0x95, 0x8A, 0x00, 0x60, 0x97, 0xC9, 0xA0, 0x90}}
@(private = "file")
IID_ITaskbarList3 := win32.GUID{0xEA1AFB91, 0x9E28, 0x4B86, {0x90, 0xE9, 0x9E, 0x9F, 0x8A, 0x5E, 0xEF, 0xAF}}

// COM / WinRT vtable layouts

@(private = "file")
Win_IUnknown_Vtbl :: struct {
	QueryInterface: proc "system" (this: rawptr, riid: ^win32.GUID, ppv: ^rawptr) -> win32.HRESULT,
	AddRef:         proc "system" (this: rawptr) -> u32,
	Release:        proc "system" (this: rawptr) -> u32,
}

@(private = "file")
Win_IInspectable_Vtbl :: struct {
	using unk:          Win_IUnknown_Vtbl,
	GetIids:            rawptr,
	GetRuntimeClassName: rawptr,
	GetTrustLevel:      rawptr,
}

@(private = "file")
Win_IXmlDocumentIO_Vtbl :: struct {
	using insp: Win_IInspectable_Vtbl,
	LoadXml:    proc "system" (this: rawptr, xml: HSTRING) -> win32.HRESULT,
}

@(private = "file")
Win_IToastNotificationFactory_Vtbl :: struct {
	using insp:              Win_IInspectable_Vtbl,
	CreateToastNotification: proc "system" (this: rawptr, content: rawptr, value: ^rawptr) -> win32.HRESULT,
}

@(private = "file")
Win_IToastNotification_Vtbl :: struct {
	using insp:        Win_IInspectable_Vtbl,
	get_Content:       rawptr,
	put_ExpirationTime: rawptr,
	get_ExpirationTime: rawptr,
	add_Dismissed:     rawptr,
	remove_Dismissed:  rawptr,
	add_Activated:     proc "system" (this: rawptr, handler: rawptr, token: ^i64) -> win32.HRESULT,
}

@(private = "file")
Win_IToastNotification2_Vtbl :: struct {
	using insp: Win_IInspectable_Vtbl,
	put_Tag:    proc "system" (this: rawptr, value: HSTRING) -> win32.HRESULT,
	get_Tag:    rawptr,
	put_Group:  proc "system" (this: rawptr, value: HSTRING) -> win32.HRESULT,
}

@(private = "file")
Win_IToastNotificationManagerStatics_Vtbl :: struct {
	using insp:                Win_IInspectable_Vtbl,
	CreateToastNotifier:       proc "system" (this: rawptr, result: ^rawptr) -> win32.HRESULT,
	CreateToastNotifierWithId: proc "system" (this: rawptr, application_id: HSTRING, result: ^rawptr) -> win32.HRESULT,
}

@(private = "file")
Win_IToastNotificationManagerStatics2_Vtbl :: struct {
	using insp:  Win_IInspectable_Vtbl,
	get_History: proc "system" (this: rawptr, value: ^rawptr) -> win32.HRESULT,
}

@(private = "file")
Win_IToastNotifier_Vtbl :: struct {
	using insp: Win_IInspectable_Vtbl,
	Show:       proc "system" (this: rawptr, notification: rawptr) -> win32.HRESULT,
	Hide:       proc "system" (this: rawptr, notification: rawptr) -> win32.HRESULT,
}

@(private = "file")
Win_IToastNotificationHistory_Vtbl :: struct {
	using insp:              Win_IInspectable_Vtbl,
	RemoveGroup:             proc "system" (this: rawptr, group: HSTRING) -> win32.HRESULT,
	RemoveGroupWithId:       proc "system" (this: rawptr, group: HSTRING, app_id: HSTRING) -> win32.HRESULT,
	RemoveGroupedTagWithId:  proc "system" (this: rawptr, tag: HSTRING, group: HSTRING, app_id: HSTRING) -> win32.HRESULT,
}

@(private = "file")
Win_IToastActivatedHandler_Vtbl :: struct {
	using unk: Win_IUnknown_Vtbl,
	Invoke:    proc "system" (this: rawptr, sender: rawptr, args: rawptr) -> win32.HRESULT,
}

@(private = "file")
Win_ITaskbarList3_Vtbl :: struct {
	using unk:            Win_IUnknown_Vtbl,
	HrInit:               proc "system" (this: rawptr) -> win32.HRESULT,
	AddTab:               rawptr,
	DeleteTab:            rawptr,
	ActivateTab:          rawptr,
	SetActiveAlt:         rawptr,
	MarkFullscreenWindow: rawptr,
	SetProgressValue:     rawptr,
	SetProgressState:     rawptr,
	RegisterTab:          rawptr,
	UnregisterTab:        rawptr,
	SetTabOrder:          rawptr,
	SetTabActive:         rawptr,
	ThumbBarAddButtons:   rawptr,
	ThumbBarUpdateButtons: rawptr,
	ThumbBarSetImageList: rawptr,
	SetOverlayIcon:       proc "system" (this: rawptr, hwnd: win32.HWND, hicon: win32.HICON, desc: win32.LPCWSTR) -> win32.HRESULT,
}

@(private = "file")
Win_COM_Obj :: struct {
	vtbl: rawptr,
}

@(private = "file")
Win_Combase_API :: struct {
	lib:                     win32.HMODULE,
	ro_init:                 proc "system" (init_type: u32) -> win32.HRESULT,
	win_create_string:       proc "system" (src: [^]u16, length: u32, out: ^HSTRING) -> win32.HRESULT,
	win_delete_string:       proc "system" (str: HSTRING) -> win32.HRESULT,
	ro_get_activation_factory: proc "system" (class_id: HSTRING, iid: ^win32.GUID, factory: ^rawptr) -> win32.HRESULT,
	ro_activate_instance:    proc "system" (class_id: HSTRING, instance: ^rawptr) -> win32.HRESULT,
}

@(private = "file")
Win_Toast_Activated_Handler :: struct {
	vtbl:      ^Win_IToastActivatedHandler_Vtbl,
	ref_count: i32,
	inbox:     ^Notification_Inbox,
	notif_id:  string,
	allocator: runtime.Allocator,
}

@(private = "package")
Notification_Platform_State :: struct {
	winrt_tried:   bool,
	winrt_ready:   bool,
	combase:       Win_Combase_API,
	aumid:         string,
	taskbar_tried: bool,
	taskbar:       rawptr,
	badge_set:     bool,
}

@(private = "file")
win_com_release :: proc(obj: rawptr) {
	if obj == nil {
		return
	}
	vtbl := (^Win_IUnknown_Vtbl)((^Win_COM_Obj)(obj).vtbl)
	if vtbl != nil && vtbl.Release != nil {
		_ = vtbl.Release(obj)
	}
}

@(private = "file")
win_guid_equal :: proc "contextless" (a: win32.GUID, b: win32.GUID) -> bool {
	return a.Data1 == b.Data1 && a.Data2 == b.Data2 && a.Data3 == b.Data3 && a.Data4 == b.Data4
}

@(private = "file")
win_toast_handler_qi :: proc "system" (this: rawptr, riid: ^win32.GUID, ppv: ^rawptr) -> win32.HRESULT {
	if ppv == nil {
		return E_POINTER
	}
	ppv^ = nil
	if riid == nil || this == nil {
		return E_NOINTERFACE
	}
	if win_guid_equal(riid^, IID_IUnknown) || win_guid_equal(riid^, IID_IAgileObject) || win_guid_equal(riid^, IID_IToastActivatedHandler) {
		ppv^ = this
		_ = win_toast_handler_addref(this)
		return S_OK
	}
	return E_NOINTERFACE
}

@(private = "file")
win_toast_handler_addref :: proc "system" (this: rawptr) -> u32 {
	h := (^Win_Toast_Activated_Handler)(this)
	return u32(sync.atomic_add(&h.ref_count, 1) + 1)
}

@(private = "file")
win_toast_handler_release :: proc "system" (this: rawptr) -> u32 {
	h := (^Win_Toast_Activated_Handler)(this)
	rem := sync.atomic_sub(&h.ref_count, 1) - 1
	if rem <= 0 {
		context = runtime.default_context()
		alloc := h.allocator
		if alloc.procedure == nil {
			alloc = runtime.heap_allocator()
		}
		if h.inbox != nil {
			notification_inbox_release(h.inbox)
		}
		delete(h.notif_id, alloc)
		free(h, alloc)
		return 0
	}
	return u32(rem)
}

@(private = "file")
win_toast_handler_invoke :: proc "system" (this: rawptr, sender: rawptr, args: rawptr) -> win32.HRESULT {
	_, _ = sender, args
	h := (^Win_Toast_Activated_Handler)(this)
	if h != nil && h.inbox != nil && len(h.notif_id) > 0 {
		context = runtime.default_context()
		notification_inbox_push_activation(h.inbox, h.notif_id)
	}
	return S_OK
}

@(private = "file")
g_win_toast_handler_vtbl := Win_IToastActivatedHandler_Vtbl{
	unk = {
		QueryInterface = win_toast_handler_qi,
		AddRef         = win_toast_handler_addref,
		Release        = win_toast_handler_release,
	},
	Invoke = win_toast_handler_invoke,
}

@(private = "file")
win_create_hstring :: proc(api: ^Win_Combase_API, s: string) -> (HSTRING, bool) {
	w := win32.utf8_to_utf16(s, context.temp_allocator)
	hs: HSTRING
	hr := api.win_create_string(len(w) > 0 ? raw_data(w) : nil, u32(len(w)), &hs)
	return hs, hr >= 0
}

@(private = "file")
win_ensure_aumid :: proc(h: ^Host) -> string {
	p := &h.notifications.platform
	if len(p.aumid) > 0 {
		return p.aumid
	}
	// Prefer explicit SDL app metadata identifier if set.
	base_id := ""
	if prop := sdl.GetAppMetadataProperty(sdl.PROP_APP_METADATA_IDENTIFIER_STRING); prop != nil {
		base_id = string(prop)
	}
	if len(base_id) == 0 {
		title := len(h.app.title) > 0 ? h.app.title : "App"
		b: strings.Builder
		strings.builder_init(&b, context.temp_allocator)
		strings.write_string(&b, "Dagda.")
		for r in title {
			if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '.' || r == '-' || r == '_' {
				strings.write_rune(&b, r)
			}
		}
		base_id = strings.to_string(b)
		if base_id == "Dagda." {
			base_id = "Dagda.App"
		}
	}
	if cloned, err := strings.clone(base_id); err == nil {
		p.aumid = cloned
	}

	// Register DisplayName under HKCU\Software\Classes\AppUserModelId\<aumid>
	// so unpackaged Win32 executables can post native Windows 10/11 toasts.
	if len(p.aumid) > 0 {
		key_path := fmt.tprintf("Software\\Classes\\AppUserModelId\\%s", p.aumid)
		key_w := win32.utf8_to_wstring(key_path, context.temp_allocator)
		hkey: win32.HKEY
		disp: win32.DWORD
		if win32.RegCreateKeyExW(win32.HKEY_CURRENT_USER, key_w, 0, nil, 0, win32.KEY_SET_VALUE, nil, &hkey, &disp) == 0 {
			defer win32.RegCloseKey(hkey)
			disp_name := len(h.app.title) > 0 ? h.app.title : p.aumid
			name_w := win32.utf8_to_utf16(disp_name, context.temp_allocator)
			nul_terminated := make([]u16, len(name_w) + 1, context.temp_allocator)
			copy(nul_terminated, name_w)
			val_name := win32.utf8_to_wstring("DisplayName", context.temp_allocator)
			_ = win32.RegSetValueExW(hkey, val_name, 0, REG_SZ, (^win32.BYTE)(raw_data(nul_terminated)), u32(len(nul_terminated) * size_of(u16)))
		}
		if shell32 := win32.LoadLibraryW(win32.utf8_to_wstring("shell32.dll", context.temp_allocator)); shell32 != nil {
			defer win32.FreeLibrary(shell32)
			if fn_ptr := win32.GetProcAddress(shell32, "SetCurrentProcessExplicitAppUserModelID"); fn_ptr != nil {
				set_aumid := (proc "system" (app_id: win32.LPCWSTR) -> win32.HRESULT)(fn_ptr)
				_ = set_aumid(win32.utf8_to_wstring(p.aumid, context.temp_allocator))
			}
		}
	}
	return p.aumid
}

@(private = "file")
win_ensure_combase :: proc(h: ^Host) -> bool {
	p := &h.notifications.platform
	if p.winrt_tried {
		return p.winrt_ready
	}
	p.winrt_tried = true
	lib := win32.LoadLibraryW(win32.utf8_to_wstring("combase.dll", context.temp_allocator))
	if lib == nil {
		return false
	}
	p.combase.lib = lib
	p.combase.ro_init = cast(proc "system" (u32) -> win32.HRESULT)win32.GetProcAddress(lib, "RoInitialize")
	p.combase.win_create_string = cast(proc "system" ([^]u16, u32, ^HSTRING) -> win32.HRESULT)win32.GetProcAddress(lib, "WindowsCreateString")
	p.combase.win_delete_string = cast(proc "system" (HSTRING) -> win32.HRESULT)win32.GetProcAddress(lib, "WindowsDeleteString")
	p.combase.ro_get_activation_factory = cast(proc "system" (HSTRING, ^win32.GUID, ^rawptr) -> win32.HRESULT)win32.GetProcAddress(lib, "RoGetActivationFactory")
	p.combase.ro_activate_instance = cast(proc "system" (HSTRING, ^rawptr) -> win32.HRESULT)win32.GetProcAddress(lib, "RoActivateInstance")
	if p.combase.ro_init == nil || p.combase.win_create_string == nil || p.combase.win_delete_string == nil ||
	   p.combase.ro_get_activation_factory == nil || p.combase.ro_activate_instance == nil {
		win32.FreeLibrary(lib)
		p.combase = {}
		return false
	}
	hr := p.combase.ro_init(RO_INIT_MULTITHREADED)
	if hr < 0 && hr != RPC_E_CHANGED_MODE {
		hr = p.combase.ro_init(RO_INIT_SINGLETHREADED)
		if hr < 0 && hr != RPC_E_CHANGED_MODE {
			win32.FreeLibrary(lib)
			p.combase = {}
			return false
		}
	}
	p.winrt_ready = true
	return true
}

@(private = "file")
win_xml_escape :: proc(b: ^strings.Builder, s: string) {
	for i in 0 ..< len(s) {
		switch s[i] {
		case '&':  strings.write_string(b, "&amp;")
		case '<':  strings.write_string(b, "&lt;")
		case '>':  strings.write_string(b, "&gt;")
		case '"':  strings.write_string(b, "&quot;")
		case '\'': strings.write_string(b, "&apos;")
		case:      strings.write_byte(b, s[i])
		}
	}
}

@(private = "file")
win_toast_tag :: proc(id: string, buf: []u8) -> string {
	// Windows toast Tag is limited to 16 chars (64 on newer builds); 16-char
	// FNV-1a hex digest is deterministic and always within the 16-char limit.
	h: u64 = 14695981039346656037
	for i in 0 ..< len(id) {
		h ~= u64(id[i])
		h *= 1099511628211
	}
	return fmt.bprintf(buf, "%016x", h)
}

@(private = "file")
win_build_toast_xml :: proc(n: Notification, allocator := context.temp_allocator) -> string {
	b: strings.Builder
	strings.builder_init(&b, allocator)
	strings.write_string(&b, `<toast launch="`)
	win_xml_escape(&b, n.id)
	strings.write_string(&b, `"><visual><binding template="ToastGeneric"><text>`)
	win_xml_escape(&b, n.title)
	strings.write_string(&b, `</text>`)
	if len(n.body) > 0 {
		strings.write_string(&b, `<text>`)
		win_xml_escape(&b, n.body)
		strings.write_string(&b, `</text>`)
	}
	if len(n.image_path) > 0 {
		strings.write_string(&b, `<image placement="appLogoOverride" src="file:///`)
		for i in 0 ..< len(n.image_path) {
			ch := n.image_path[i]
			if ch == '\\' {
				strings.write_byte(&b, '/')
			} else {
				switch ch {
				case '&':  strings.write_string(&b, "&amp;")
				case '<':  strings.write_string(&b, "&lt;")
				case '>':  strings.write_string(&b, "&gt;")
				case '"':  strings.write_string(&b, "&quot;")
				case '\'': strings.write_string(&b, "&apos;")
				case:      strings.write_byte(&b, ch)
				}
			}
		}
		strings.write_string(&b, `"/>`)
	}
	strings.write_string(&b, `</binding></visual></toast>`)
	return strings.to_string(b)
}

@(private = "package")
notification_platform_request_permission :: proc(h: ^Host) -> Notification_Error {
	if !win_ensure_combase(h) {
		return .Unavailable
	}
	h.notifications.permission = .Granted
	if h.notifications.perm_pending {
		if box := notification_ensure_inbox(h); box != nil {
			notification_inbox_push_permission(box, .Granted, .None)
		}
	}
	return .None
}

@(private = "package")
notification_platform_post :: proc(h: ^Host, n: Notification) -> Notification_Error {
	if !win_ensure_combase(h) {
		return .Unavailable
	}
	api := &h.notifications.platform.combase
	aumid := win_ensure_aumid(h)
	if len(aumid) == 0 {
		return .Failed
	}

	// 1. Create and populate Windows.Data.Xml.Dom.XmlDocument
	hs_xml_cls, ok_cls := win_create_hstring(api, "Windows.Data.Xml.Dom.XmlDocument")
	if !ok_cls {
		return .Failed
	}
	defer api.win_delete_string(hs_xml_cls)

	xml_doc: rawptr
	if api.ro_activate_instance(hs_xml_cls, &xml_doc) < 0 || xml_doc == nil {
		return .Unavailable
	}
	defer win_com_release(xml_doc)

	xml_io: rawptr
	doc_unk := (^Win_IUnknown_Vtbl)((^Win_COM_Obj)(xml_doc).vtbl)
	if doc_unk.QueryInterface(xml_doc, &IID_IXmlDocumentIO, &xml_io) < 0 || xml_io == nil {
		return .Failed
	}
	defer win_com_release(xml_io)

	xml_str := win_build_toast_xml(n, context.temp_allocator)
	hs_xml, ok_xml := win_create_hstring(api, xml_str)
	if !ok_xml {
		return .Failed
	}
	defer api.win_delete_string(hs_xml)

	io_vtbl := (^Win_IXmlDocumentIO_Vtbl)((^Win_COM_Obj)(xml_io).vtbl)
	if io_vtbl.LoadXml(xml_io, hs_xml) < 0 {
		return .Failed
	}

	// 2. Create ToastNotification from XML
	hs_toast_cls, ok_tcls := win_create_hstring(api, "Windows.UI.Notifications.ToastNotification")
	if !ok_tcls {
		return .Failed
	}
	defer api.win_delete_string(hs_toast_cls)

	toast_factory: rawptr
	if api.ro_get_activation_factory(hs_toast_cls, &IID_IToastNotificationFactory, &toast_factory) < 0 || toast_factory == nil {
		return .Unavailable
	}
	defer win_com_release(toast_factory)

	toast: rawptr
	tf_vtbl := (^Win_IToastNotificationFactory_Vtbl)((^Win_COM_Obj)(toast_factory).vtbl)
	if tf_vtbl.CreateToastNotification(toast_factory, xml_doc, &toast) < 0 || toast == nil {
		return .Failed
	}
	defer win_com_release(toast)

	// 3. Set Tag and Group via IToastNotification2 for replacement and withdrawal
	toast2: rawptr
	toast_unk := (^Win_IUnknown_Vtbl)((^Win_COM_Obj)(toast).vtbl)
	if toast_unk.QueryInterface(toast, &IID_IToastNotification2, &toast2) >= 0 && toast2 != nil {
		defer win_com_release(toast2)
		t2_vtbl := (^Win_IToastNotification2_Vtbl)((^Win_COM_Obj)(toast2).vtbl)
		tag_buf: [24]u8
		tag_str := win_toast_tag(n.id, tag_buf[:])
		if hs_tag, ok_tag := win_create_hstring(api, tag_str); ok_tag {
			_ = t2_vtbl.put_Tag(toast2, hs_tag)
			api.win_delete_string(hs_tag)
		}
		if hs_grp, ok_grp := win_create_hstring(api, "dagda"); ok_grp {
			_ = t2_vtbl.put_Group(toast2, hs_grp)
			api.win_delete_string(hs_grp)
		}
	}

	// 4. Attach activation handler delivering into Notification_Inbox
	if box := notification_ensure_inbox(h); box != nil {
		alloc := runtime.heap_allocator()
		handler, herr := new(Win_Toast_Activated_Handler, alloc)
		if herr == nil && handler != nil {
			if id_c, cerr := strings.clone(n.id, alloc); cerr == nil {
				notification_inbox_retain(box)
				handler^ = {
					vtbl      = &g_win_toast_handler_vtbl,
					ref_count = 1,
					inbox     = box,
					notif_id  = id_c,
					allocator = alloc,
				}
				token: i64
				t_vtbl := (^Win_IToastNotification_Vtbl)((^Win_COM_Obj)(toast).vtbl)
				_ = t_vtbl.add_Activated(toast, handler, &token)
				_ = win_toast_handler_release(handler)
			} else {
				free(handler, alloc)
			}
		}
	}

	// 5. Show toast via ToastNotificationManager.CreateToastNotifierWithId(aumid)
	hs_mgr_cls, ok_mcls := win_create_hstring(api, "Windows.UI.Notifications.ToastNotificationManager")
	if !ok_mcls {
		return .Failed
	}
	defer api.win_delete_string(hs_mgr_cls)

	mgr_statics: rawptr
	if api.ro_get_activation_factory(hs_mgr_cls, &IID_IToastNotificationManagerStatics, &mgr_statics) < 0 || mgr_statics == nil {
		return .Unavailable
	}
	defer win_com_release(mgr_statics)

	hs_aumid, ok_aumid := win_create_hstring(api, aumid)
	if !ok_aumid {
		return .Failed
	}
	defer api.win_delete_string(hs_aumid)

	notifier: rawptr
	mgr_vtbl := (^Win_IToastNotificationManagerStatics_Vtbl)((^Win_COM_Obj)(mgr_statics).vtbl)
	if mgr_vtbl.CreateToastNotifierWithId(mgr_statics, hs_aumid, &notifier) < 0 || notifier == nil {
		return .Failed
	}
	defer win_com_release(notifier)

	notif_vtbl := (^Win_IToastNotifier_Vtbl)((^Win_COM_Obj)(notifier).vtbl)
	if notif_vtbl.Show(notifier, toast) < 0 {
		return .Failed
	}
	h.notifications.permission = .Granted
	return .None
}

@(private = "package")
notification_platform_withdraw :: proc(h: ^Host, id: string) {
	if !win_ensure_combase(h) {
		return
	}
	api := &h.notifications.platform.combase
	aumid := win_ensure_aumid(h)
	if len(aumid) == 0 {
		return
	}
	hs_mgr_cls, ok_mcls := win_create_hstring(api, "Windows.UI.Notifications.ToastNotificationManager")
	if !ok_mcls {
		return
	}
	defer api.win_delete_string(hs_mgr_cls)

	mgr2: rawptr
	if api.ro_get_activation_factory(hs_mgr_cls, &IID_IToastNotificationManagerStatics2, &mgr2) < 0 || mgr2 == nil {
		return
	}
	defer win_com_release(mgr2)

	history: rawptr
	mgr2_vtbl := (^Win_IToastNotificationManagerStatics2_Vtbl)((^Win_COM_Obj)(mgr2).vtbl)
	if mgr2_vtbl.get_History(mgr2, &history) < 0 || history == nil {
		return
	}
	defer win_com_release(history)

	tag_buf: [24]u8
	tag_str := win_toast_tag(id, tag_buf[:])
	hs_tag, ok_tag := win_create_hstring(api, tag_str)
	hs_grp, ok_grp := win_create_hstring(api, "dagda")
	hs_aumid, ok_aumid := win_create_hstring(api, aumid)
	defer if ok_tag { api.win_delete_string(hs_tag) }
	defer if ok_grp { api.win_delete_string(hs_grp) }
	defer if ok_aumid { api.win_delete_string(hs_aumid) }
	if !ok_tag || !ok_grp || !ok_aumid {
		return
	}
	hist_vtbl := (^Win_IToastNotificationHistory_Vtbl)((^Win_COM_Obj)(history).vtbl)
	_ = hist_vtbl.RemoveGroupedTagWithId(history, hs_tag, hs_grp, hs_aumid)
}

// --- Windows Taskbar Overlay Badge (ITaskbarList3::SetOverlayIcon) --------

@(private = "file")
win_ensure_taskbar :: proc(h: ^Host) -> rawptr {
	p := &h.notifications.platform
	if p.taskbar_tried {
		return p.taskbar
	}
	p.taskbar_tried = true
	tb: rawptr
	hr := win32.CoCreateInstance(&CLSID_TaskbarList, nil, CLSCTX_INPROC_SERVER, &IID_ITaskbarList3, &tb)
	if hr < 0 || tb == nil {
		return nil
	}
	vtbl := (^Win_ITaskbarList3_Vtbl)((^Win_COM_Obj)(tb).vtbl)
	if vtbl.HrInit(tb) < 0 {
		win_com_release(tb)
		return nil
	}
	p.taskbar = tb
	return tb
}

// 3x5 bitmap glyphs for '0'..'9' and '+' used inside the 16x16 taskbar badge icon.
@(private = "file")
win_badge_digits := [11][5]u8{
	{0b111, 0b101, 0b101, 0b101, 0b111}, // 0
	{0b010, 0b110, 0b010, 0b010, 0b111}, // 1
	{0b111, 0b001, 0b111, 0b100, 0b111}, // 2
	{0b111, 0b001, 0b111, 0b001, 0b111}, // 3
	{0b101, 0b101, 0b111, 0b001, 0b001}, // 4
	{0b111, 0b100, 0b111, 0b001, 0b111}, // 5
	{0b111, 0b100, 0b111, 0b101, 0b111}, // 6
	{0b111, 0b001, 0b001, 0b010, 0b010}, // 7
	{0b111, 0b101, 0b111, 0b101, 0b111}, // 8
	{0b111, 0b101, 0b111, 0b001, 0b111}, // 9
	{0b000, 0b010, 0b111, 0b010, 0b000}, // +
}

@(private = "file")
win_draw_badge_glyph :: proc(pixels: [^]u32, glyph: [5]u8, x0: int, y0: int) {
	for gy in 0 ..< 5 {
		row := glyph[gy]
		for gx in 0 ..< 3 {
			if (row & (1 << u8(2 - gx))) != 0 {
				px := x0 + gx
				py := y0 + gy
				if px >= 0 && px < 16 && py >= 0 && py < 16 {
					pixels[py * 16 + px] = 0xFFFFFFFF // opaque white BGRA
				}
			}
		}
	}
}

@(private = "file")
win_create_badge_icon :: proc(badge: Unread_Badge) -> win32.HICON {
	bi: win32.BITMAPINFO
	bi.bmiHeader.biSize = size_of(win32.BITMAPINFOHEADER)
	bi.bmiHeader.biWidth = 16
	bi.bmiHeader.biHeight = -16 // top-down DIB
	bi.bmiHeader.biPlanes = 1
	bi.bmiHeader.biBitCount = 32
	bi.bmiHeader.biCompression = BI_RGB

	bits: rawptr
	color_bmp := win32.CreateDIBSection(nil, &bi, DIB_RGB_COLORS, &bits, nil, 0)
	if color_bmp == nil || bits == nil {
		if color_bmp != nil {
			win32.DeleteObject(win32.HGDIOBJ(color_bmp))
		}
		return nil
	}
	defer win32.DeleteObject(win32.HGDIOBJ(color_bmp))

	mask_bmp := win32.CreateBitmap(16, 16, 1, 1, nil)
	if mask_bmp == nil {
		return nil
	}
	defer win32.DeleteObject(win32.HGDIOBJ(mask_bmp))

	pixels := ([^]u32)(bits)
	cx: f32 = 7.5
	cy: f32 = 7.5
	radius: f32 = badge.kind == .Dot ? 5.5 : 7.2
	for y in 0 ..< 16 {
		for x in 0 ..< 16 {
			dx := f32(x) - cx
			dy := f32(y) - cy
			dist := math.sqrt(dx * dx + dy * dy)
			alpha := clamp(radius + 0.5 - dist, f32(0), f32(1))
			if alpha <= 0 {
				pixels[y * 16 + x] = 0
			} else {
				a := u32(alpha * 255.0 + 0.5)
				// Premultiplied BGRA for #E53935 badge red
				r := (u32(0xE5) * a) / 255
				g := (u32(0x39) * a) / 255
				b := (u32(0x35) * a) / 255
				pixels[y * 16 + x] = (a << 24) | (r << 16) | (g << 8) | b
			}
		}
	}

	if badge.kind == .Count && badge.count > 0 {
		if badge.count < 10 {
			win_draw_badge_glyph(pixels, win_badge_digits[badge.count], 6, 5)
		} else if badge.count < 100 {
			win_draw_badge_glyph(pixels, win_badge_digits[badge.count / 10], 4, 5)
			win_draw_badge_glyph(pixels, win_badge_digits[badge.count % 10], 9, 5)
		} else {
			win_draw_badge_glyph(pixels, win_badge_digits[9], 2, 5)
			win_draw_badge_glyph(pixels, win_badge_digits[9], 6, 5)
			win_draw_badge_glyph(pixels, win_badge_digits[10], 10, 5)
		}
	}

	info := win32.ICONINFO{
		fIcon    = true,
		hbmMask  = mask_bmp,
		hbmColor = color_bmp,
	}
	return win32.CreateIconIndirect(&info)
}

@(private = "package")
notification_platform_set_badge :: proc(h: ^Host, badge: Unread_Badge) -> bool {
	if h == nil || h.window == nil {
		return false
	}
	props := sdl.GetWindowProperties(h.window)
	hwnd := win32.HWND(sdl.GetPointerProperty(props, sdl.PROP_WINDOW_WIN32_HWND_POINTER, nil))
	if hwnd == nil {
		return false
	}
	tb := win_ensure_taskbar(h)
	if tb == nil {
		return false
	}
	vtbl := (^Win_ITaskbarList3_Vtbl)((^Win_COM_Obj)(tb).vtbl)
	if badge.kind == .None {
		h.notifications.platform.badge_set = false
		return vtbl.SetOverlayIcon(tb, hwnd, nil, nil) >= 0
	}
	hicon := win_create_badge_icon(badge)
	if hicon == nil {
		return false
	}
	defer win32.DestroyIcon(hicon)
	desc_str := badge.kind == .Dot ? "Unread notifications" : fmt.tprintf("%d unread", badge.count)
	desc := win32.utf8_to_wstring(desc_str, context.temp_allocator)
	ok := vtbl.SetOverlayIcon(tb, hwnd, hicon, desc) >= 0
	if ok {
		h.notifications.platform.badge_set = true
	}
	return ok
}

@(private = "package")
notification_platform_poll :: proc(h: ^Host) {
	_ = h // Windows delivers Toast activation via Notification_Inbox + SDL wake
}

@(private = "package")
notification_platform_destroy :: proc(h: ^Host) {
	if h == nil {
		return
	}
	p := &h.notifications.platform
	if p.badge_set && h.window != nil {
		_ = notification_platform_set_badge(h, {kind = .None})
	}
	if p.taskbar != nil {
		win_com_release(p.taskbar)
		p.taskbar = nil
	}
	if p.combase.lib != nil {
		win32.FreeLibrary(p.combase.lib)
		p.combase = {}
	}
	delete(p.aumid)
	p^ = {}
}
