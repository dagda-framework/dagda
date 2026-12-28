#+build linux
package sdlhost

import "base:runtime"
import "core:c"
import "core:dynlib"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Linux AT-SPI2 D-Bus accessibility adapter projecting from the platform-neutral
// Resolved_A11y_Node model in a11y.odin.
//
// Reuses system libdbus-1.so.3 via core:dynlib (zero extra compile-time -dev
// packages). Respects NO_AT_BRIDGE=1, uses bounded 250ms D-Bus timeouts, and
// initializes after driver.server_start so an unavailable accessibility bus
// never stalls startup or driver readiness.

@(private = "file")
DBus_Bool :: u32

@(private = "file")
DBus_Bus_Type :: enum c.int {
	SESSION = 0,
	SYSTEM  = 1,
	STARTER = 2,
}

@(private = "file")
DBus_Handler_Result :: enum c.int {
	HANDLED         = 0,
	NOT_YET_HANDLED = 1,
	NEED_MEMORY     = 2,
}

@(private = "file")
DBus_Dispatch_Status :: enum c.int {
	DATA_REMAINS = 0,
	COMPLETE     = 1,
	NEED_MEMORY  = 2,
}

@(private = "file")
DBUS_MESSAGE_TYPE_METHOD_CALL :: c.int(1)
@(private = "file")
DBUS_TYPE_BOOLEAN     :: c.int('b')
@(private = "file")
DBUS_TYPE_INT16       :: c.int('n')
@(private = "file")
DBUS_TYPE_INT32       :: c.int('i')
@(private = "file")
DBUS_TYPE_UINT32      :: c.int('u')
@(private = "file")
DBUS_TYPE_DOUBLE      :: c.int('d')
@(private = "file")
DBUS_TYPE_STRING      :: c.int('s')
@(private = "file")
DBUS_TYPE_OBJECT_PATH :: c.int('o')
@(private = "file")
DBUS_TYPE_ARRAY       :: c.int('a')
@(private = "file")
DBUS_TYPE_VARIANT     :: c.int('v')
@(private = "file")
DBUS_TYPE_STRUCT      :: c.int('r')
@(private = "file")
DBUS_TYPE_DICT_ENTRY  :: c.int('e')

@(private = "file")
DBus_Error :: struct {
	name:     cstring,
	message:  cstring,
	dummy:    u32,
	padding1: rawptr,
}

@(private = "file")
DBus_Message_Iter :: struct {
	dummy1:  rawptr,
	dummy2:  rawptr,
	dummy3:  u32,
	dummy4:  c.int,
	dummy5:  c.int,
	dummy6:  c.int,
	dummy7:  c.int,
	dummy8:  c.int,
	dummy9:  c.int,
	dummy10: c.int,
	dummy11: c.int,
	pad1:    c.int,
	pad2:    rawptr,
	pad3:    rawptr,
}

@(private = "file")
DBus_Handle_Message_Proc :: #type proc "c" (conn: rawptr, msg: rawptr, user_data: rawptr) -> DBus_Handler_Result

@(private = "file")
DBus_API :: struct {
	lib:                                  dynlib.Library,
	error_init:                           proc "c" (err: ^DBus_Error),
	error_free:                           proc "c" (err: ^DBus_Error),
	error_is_set:                         proc "c" (err: ^DBus_Error) -> DBus_Bool,
	bus_get_private:                      proc "c" (bus_type: DBus_Bus_Type, err: ^DBus_Error) -> rawptr,
	connection_open_private:              proc "c" (address: cstring, err: ^DBus_Error) -> rawptr,
	bus_register:                         proc "c" (conn: rawptr, err: ^DBus_Error) -> DBus_Bool,
	bus_get_unique_name:                  proc "c" (conn: rawptr) -> cstring,
	connection_set_exit_on_disconnect:    proc "c" (conn: rawptr, exit_on_disconnect: DBus_Bool),
	connection_close:                     proc "c" (conn: rawptr),
	connection_unref:                     proc "c" (conn: rawptr),
	connection_flush:                     proc "c" (conn: rawptr),
	connection_read_write:                proc "c" (conn: rawptr, timeout_ms: c.int) -> DBus_Bool,
	connection_get_unix_fd:               proc "c" (conn: rawptr, fd: ^c.int) -> DBus_Bool, // optional
	connection_dispatch:                  proc "c" (conn: rawptr) -> DBus_Dispatch_Status,
	connection_send:                      proc "c" (conn: rawptr, msg: rawptr, serial: ^u32) -> DBus_Bool,
	connection_send_with_reply_and_block: proc "c" (conn: rawptr, msg: rawptr, timeout_ms: c.int, err: ^DBus_Error) -> rawptr,
	connection_add_filter:                proc "c" (conn: rawptr, fn: DBus_Handle_Message_Proc, user_data: rawptr, free_fn: rawptr) -> DBus_Bool,
	connection_remove_filter:             proc "c" (conn: rawptr, fn: DBus_Handle_Message_Proc, user_data: rawptr),
	message_new_method_call:              proc "c" (dest: cstring, path: cstring, iface: cstring, method: cstring) -> rawptr,
	message_new_method_return:            proc "c" (call: rawptr) -> rawptr,
	message_new_error:                    proc "c" (reply_to: rawptr, error_name: cstring, error_msg: cstring) -> rawptr,
	message_new_signal:                   proc "c" (path: cstring, iface: cstring, name: cstring) -> rawptr,
	message_unref:                        proc "c" (msg: rawptr),
	message_get_type:                     proc "c" (msg: rawptr) -> c.int,
	message_get_path:                     proc "c" (msg: rawptr) -> cstring,
	message_get_interface:                proc "c" (msg: rawptr) -> cstring,
	message_get_member:                   proc "c" (msg: rawptr) -> cstring,
	message_iter_init:                    proc "c" (msg: rawptr, iter: ^DBus_Message_Iter) -> DBus_Bool,
	message_iter_init_append:             proc "c" (msg: rawptr, iter: ^DBus_Message_Iter),
	message_iter_get_arg_type:            proc "c" (iter: ^DBus_Message_Iter) -> c.int,
	message_iter_get_basic:               proc "c" (iter: ^DBus_Message_Iter, value: rawptr),
	message_iter_next:                    proc "c" (iter: ^DBus_Message_Iter) -> DBus_Bool,
	message_iter_recurse:                 proc "c" (iter: ^DBus_Message_Iter, sub: ^DBus_Message_Iter),
	message_iter_append_basic:            proc "c" (iter: ^DBus_Message_Iter, type_code: c.int, value: rawptr) -> DBus_Bool,
	message_iter_open_container:          proc "c" (iter: ^DBus_Message_Iter, type_code: c.int, sig: cstring, sub: ^DBus_Message_Iter) -> DBus_Bool,
	message_iter_close_container:         proc "c" (iter: ^DBus_Message_Iter, sub: ^DBus_Message_Iter) -> DBus_Bool,
}

// Verified AT-SPI2 role & state constants.
@(private = "file") ATSPI_ROLE_ALERT           :: u32(2)
@(private = "file") ATSPI_ROLE_CHECK_MENU_ITEM :: u32(8)
@(private = "file") ATSPI_ROLE_COMBO_BOX       :: u32(11)
@(private = "file") ATSPI_ROLE_DIALOG          :: u32(16)
@(private = "file") ATSPI_ROLE_FRAME           :: u32(23)
@(private = "file") ATSPI_ROLE_IMAGE           :: u32(27)
@(private = "file") ATSPI_ROLE_LABEL           :: u32(29)
@(private = "file") ATSPI_ROLE_LIST            :: u32(31)
@(private = "file") ATSPI_ROLE_LIST_ITEM       :: u32(32)
@(private = "file") ATSPI_ROLE_MENU            :: u32(33)
@(private = "file") ATSPI_ROLE_MENU_ITEM       :: u32(35)
@(private = "file") ATSPI_ROLE_PASSWORD_TEXT   :: u32(40)
@(private = "file") ATSPI_ROLE_PUSH_BUTTON     :: u32(43)
@(private = "file") ATSPI_ROLE_SPLIT_PANE      :: u32(53)
@(private = "file") ATSPI_ROLE_TOGGLE_BUTTON   :: u32(62)
@(private = "file") ATSPI_ROLE_PARAGRAPH       :: u32(73)
@(private = "file") ATSPI_ROLE_APPLICATION     :: u32(75)
@(private = "file") ATSPI_ROLE_ENTRY           :: u32(79)
@(private = "file") ATSPI_ROLE_HEADING         :: u32(83)
@(private = "file") ATSPI_ROLE_LINK            :: u32(88)
@(private = "file") ATSPI_ROLE_NOTIFICATION    :: u32(101)
@(private = "file") ATSPI_ROLE_LANDMARK        :: u32(110)

@(private = "file") ATSPI_STATE_ACTIVE        :: u32(1)
@(private = "file") ATSPI_STATE_CHECKED       :: u32(4)
@(private = "file") ATSPI_STATE_EDITABLE      :: u32(7)
@(private = "file") ATSPI_STATE_ENABLED       :: u32(8)
@(private = "file") ATSPI_STATE_FOCUSABLE     :: u32(11)
@(private = "file") ATSPI_STATE_FOCUSED       :: u32(12)
@(private = "file") ATSPI_STATE_MULTI_LINE    :: u32(17)
@(private = "file") ATSPI_STATE_SENSITIVE     :: u32(24)
@(private = "file") ATSPI_STATE_SHOWING       :: u32(25)
@(private = "file") ATSPI_STATE_SINGLE_LINE   :: u32(26)
@(private = "file") ATSPI_STATE_VISIBLE       :: u32(30)
@(private = "file") ATSPI_STATE_INDETERMINATE   :: u32(32)
@(private = "file") ATSPI_STATE_SELECTABLE_TEXT :: u32(38) // 34 is TRUNCATED

@(private = "file") ATSPI_COORD_TYPE_SCREEN :: u32(0)
@(private = "file") ATSPI_LAYER_WIDGET      :: u32(3)
@(private = "file") ATSPI_LAYER_WINDOW      :: u32(7)

@(private = "file") ATSPI_PATH_ROOT     :: "/org/a11y/atspi/accessible/root"
@(private = "file") ATSPI_PATH_WINDOW   :: "/org/a11y/atspi/accessible/window"
@(private = "file") ATSPI_PATH_NULL     :: "/org/a11y/atspi/null"
@(private = "file") ATSPI_PATH_EL_PFX   :: "/org/a11y/atspi/accessible/el_"
@(private = "file") ATSPI_PATH_MENU_PFX :: "/org/a11y/atspi/accessible/menu_"
@(private = "file") ATSPI_PATH_MI_PFX   :: "/org/a11y/atspi/accessible/mi_"
@(private = "file") ATSPI_PATH_LINK_PFX :: "/org/a11y/atspi/accessible/link_"
@(private = "file") ATSPI_PATH_IMG_PFX  :: "/org/a11y/atspi/accessible/img_"

@(private = "file")
A11y_Node_Kind :: enum {
	Root,
	Window,
	Element,
	Menu,
	Menu_Item,
	Text_Link,
	Inline_Image,
}

@(private = "file")
A11y_Element_Snapshot :: struct {
	id:       dagda.Object_Id,
	name:     string,
	text:     string,
	disabled: bool, // a disabled button (#243), to signal enabled/sensitive changes
	parent: Maybe(dagda.Object_Id),
	sibling_index: int,
}

Atspi_Snapshot :: struct {
	tree: Atspi_Tree,
	elements: [dynamic]A11y_Element_Snapshot,
	element_index: map[dagda.Object_Id]int,
}

A11y_State :: struct {
	active:           bool,
	rebuild_failed:   bool,
	api:              DBus_API,
	conn:             rawptr,
	unique_name:      string,
	desktop_bus:      string,
	desktop_path:     string,
	app_id:           i32,
	window_active:    bool,
	synced_once:      bool,
	synced_frame_gen:  u64,
	sync_scans:        int,
	caret_conversions: int,
	has_focused:       bool,
	focused_id:        dagda.Object_Id,
	has_caret:         bool,
	caret_id:          dagda.Object_Id,
	caret_byte:        int,
	anchor_byte:       int,
	caret_char:        int,
	sel_start_char:    int,
	sel_end_char:      int,
	ls_active:         bool,
	ls_anchor_id:      dagda.Object_Id,
	ls_anchor_byte:    int,
	ls_focus_id:       dagda.Object_Id,
	ls_focus_byte:     int,
	synced_menu_kind: Menu_Popup_Kind,
	synced_menu_idx:  int,
	synced_menu_hl:   bool,
	synced_menu_hlid: dagda.Object_Id,
	using snapshot:   Atspi_Snapshot,
	ctx:              runtime.Context,
}

@(private = "file")
dbus_load_api :: proc(api: ^DBus_API) -> bool {
	lib, ok := dynlib.load_library("libdbus-1.so.3")
	if !ok {
		lib, ok = dynlib.load_library("libdbus-1.so")
		if !ok {
			return false
		}
	}
	api.lib = lib
	load_sym :: proc(lib: dynlib.Library, name: string, dst: ^$T) -> bool {
		ptr, found := dynlib.symbol_address(lib, name)
		if !found || ptr == nil { return false }
		dst^ = T(ptr)
		return true
	}
	ok = true
	ok = ok && load_sym(lib, "dbus_error_init", &api.error_init)
	ok = ok && load_sym(lib, "dbus_error_free", &api.error_free)
	ok = ok && load_sym(lib, "dbus_error_is_set", &api.error_is_set)
	ok = ok && load_sym(lib, "dbus_bus_get_private", &api.bus_get_private)
	ok = ok && load_sym(lib, "dbus_connection_open_private", &api.connection_open_private)
	ok = ok && load_sym(lib, "dbus_bus_register", &api.bus_register)
	ok = ok && load_sym(lib, "dbus_bus_get_unique_name", &api.bus_get_unique_name)
	ok = ok && load_sym(lib, "dbus_connection_set_exit_on_disconnect", &api.connection_set_exit_on_disconnect)
	ok = ok && load_sym(lib, "dbus_connection_close", &api.connection_close)
	ok = ok && load_sym(lib, "dbus_connection_unref", &api.connection_unref)
	ok = ok && load_sym(lib, "dbus_connection_flush", &api.connection_flush)
	ok = ok && load_sym(lib, "dbus_connection_read_write", &api.connection_read_write)
	// Optional: without it the loop polls the bus every 16 ms.
	_ = load_sym(lib, "dbus_connection_get_unix_fd", &api.connection_get_unix_fd)
	ok = ok && load_sym(lib, "dbus_connection_dispatch", &api.connection_dispatch)
	ok = ok && load_sym(lib, "dbus_connection_send", &api.connection_send)
	ok = ok && load_sym(lib, "dbus_connection_send_with_reply_and_block", &api.connection_send_with_reply_and_block)
	ok = ok && load_sym(lib, "dbus_connection_add_filter", &api.connection_add_filter)
	ok = ok && load_sym(lib, "dbus_connection_remove_filter", &api.connection_remove_filter)
	ok = ok && load_sym(lib, "dbus_message_new_method_call", &api.message_new_method_call)
	ok = ok && load_sym(lib, "dbus_message_new_method_return", &api.message_new_method_return)
	ok = ok && load_sym(lib, "dbus_message_new_error", &api.message_new_error)
	ok = ok && load_sym(lib, "dbus_message_new_signal", &api.message_new_signal)
	ok = ok && load_sym(lib, "dbus_message_unref", &api.message_unref)
	ok = ok && load_sym(lib, "dbus_message_get_type", &api.message_get_type)
	ok = ok && load_sym(lib, "dbus_message_get_path", &api.message_get_path)
	ok = ok && load_sym(lib, "dbus_message_get_interface", &api.message_get_interface)
	ok = ok && load_sym(lib, "dbus_message_get_member", &api.message_get_member)
	ok = ok && load_sym(lib, "dbus_message_iter_init", &api.message_iter_init)
	ok = ok && load_sym(lib, "dbus_message_iter_init_append", &api.message_iter_init_append)
	ok = ok && load_sym(lib, "dbus_message_iter_get_arg_type", &api.message_iter_get_arg_type)
	ok = ok && load_sym(lib, "dbus_message_iter_get_basic", &api.message_iter_get_basic)
	ok = ok && load_sym(lib, "dbus_message_iter_next", &api.message_iter_next)
	ok = ok && load_sym(lib, "dbus_message_iter_recurse", &api.message_iter_recurse)
	ok = ok && load_sym(lib, "dbus_message_iter_append_basic", &api.message_iter_append_basic)
	ok = ok && load_sym(lib, "dbus_message_iter_open_container", &api.message_iter_open_container)
	ok = ok && load_sym(lib, "dbus_message_iter_close_container", &api.message_iter_close_container)
	if !ok {
		_ = dynlib.unload_library(lib)
		api^ = {}
		return false
	}
	return true
}

@(private = "file")
dbus_discover_a11y_address :: proc(api: ^DBus_API) -> (addr: string, ok: bool) {
	if env_addr, found := os.lookup_env("AT_SPI_BUS_ADDRESS", context.allocator); found {
		if len(env_addr) > 0 { return env_addr, true }
		delete(env_addr)
	}
	err: DBus_Error
	api.error_init(&err)
	defer api.error_free(&err)
	session := api.bus_get_private(.SESSION, &err)
	if session == nil || api.error_is_set(&err) != 0 {
		if session != nil { api.connection_close(session); api.connection_unref(session) }
		return "", false
	}
	api.connection_set_exit_on_disconnect(session, 0)
	defer { api.connection_close(session); api.connection_unref(session) }
	call := api.message_new_method_call("org.a11y.Bus", "/org/a11y/bus", "org.a11y.Bus", "GetAddress")
	if call == nil { return "", false }
	defer api.message_unref(call)
	reply := api.connection_send_with_reply_and_block(session, call, 250, &err)
	if reply == nil || api.error_is_set(&err) != 0 {
		if reply != nil { api.message_unref(reply) }
		return "", false
	}
	defer api.message_unref(reply)
	iter: DBus_Message_Iter
	if api.message_iter_init(reply, &iter) == 0 || api.message_iter_get_arg_type(&iter) != DBUS_TYPE_STRING {
		return "", false
	}
	caddr: cstring
	api.message_iter_get_basic(&iter, &caddr)
	if caddr == nil || len(string(caddr)) == 0 { return "", false }
	cloned, cerr := strings.clone(string(caddr))
	if cerr != nil { return "", false }
	return cloned, true
}

@(private = "file")
a11y_append_cstr_basic :: proc(api: ^DBus_API, iter: ^DBus_Message_Iter, dbus_type: c.int, s: string) {
	if len(s) < 256 {
		buf: [256]u8
		copy(buf[:len(s)], s)
		buf[len(s)] = 0
		cs := cstring(&buf[0])
		_ = api.message_iter_append_basic(iter, dbus_type, &cs)
		return
	}
	cs, err := strings.clone_to_cstring(s)
	if err != nil || cs == nil {
		empty: cstring = ""
		_ = api.message_iter_append_basic(iter, dbus_type, &empty)
		return
	}
	defer delete(cs)
	_ = api.message_iter_append_basic(iter, dbus_type, &cs)
}

@(private = "file")
a11y_append_string :: proc(api: ^DBus_API, iter: ^DBus_Message_Iter, s: string) {
	a11y_append_cstr_basic(api, iter, DBUS_TYPE_STRING, s)
}

@(private = "file")
a11y_append_path :: proc(api: ^DBus_API, iter: ^DBus_Message_Iter, s: string) {
	a11y_append_cstr_basic(api, iter, DBUS_TYPE_OBJECT_PATH, s)
}

@(private = "file")
a11y_append_ref :: proc(api: ^DBus_API, iter: ^DBus_Message_Iter, bus: string, path: string) {
	sub: DBus_Message_Iter
	if api.message_iter_open_container(iter, DBUS_TYPE_STRUCT, nil, &sub) != 0 {
		a11y_append_string(api, &sub, bus)
		a11y_append_path(api, &sub, path)
		_ = api.message_iter_close_container(iter, &sub)
	}
}

@(private = "file")
a11y_append_kv :: proc(api: ^DBus_API, arr: ^DBus_Message_Iter, key: string, val: string) {
	entry: DBus_Message_Iter
	if api.message_iter_open_container(arr, DBUS_TYPE_DICT_ENTRY, nil, &entry) != 0 {
		a11y_append_string(api, &entry, key)
		a11y_append_string(api, &entry, val)
		_ = api.message_iter_close_container(arr, &entry)
	}
}

@(private = "file")
a11y_element_path :: proc(id: dagda.Object_Id, buf: []u8) -> string {
	return fmt.bprintf(buf, "%s%d", ATSPI_PATH_EL_PFX, u64(id))
}

@(private = "file")
a11y_menu_path :: proc(idx: int, buf: []u8) -> string {
	return fmt.bprintf(buf, "%s%d", ATSPI_PATH_MENU_PFX, idx)
}

@(private = "file")
a11y_mi_path :: proc(menu_idx: int, item_idx: int, buf: []u8) -> string {
	return fmt.bprintf(buf, "%s%d_%d", ATSPI_PATH_MI_PFX, menu_idx, item_idx)
}

@(private = "file")
a11y_link_path :: proc(action_id: dagda.Object_Id, buf: []u8) -> string {
	return fmt.bprintf(buf, "%s%d", ATSPI_PATH_LINK_PFX, u64(action_id))
}

@(private = "file")
a11y_image_path :: proc(id: dagda.Object_Id, buf: []u8) -> string {
	return fmt.bprintf(buf, "%s%d", ATSPI_PATH_IMG_PFX, u64(id))
}

@(private = "file")
a11y_is_exposed_element :: proc(el: dagda.Resolved_Element) -> bool {
	return !dagda.is_decoration(el.kind) && !el.window_overlay
}

@(private = "file")
a11y_child_path :: proc(child: Atspi_Ref, buf: []u8) -> string {
	switch child.kind {
	case .Link:  return a11y_link_path(child.id, buf)
	case .Image: return a11y_image_path(child.id, buf)
	case .Element:
	}
	return a11y_element_path(child.id, buf)
}

@(private = "package")
a11y_atspi_role :: proc(node: Resolved_A11y_Node) -> (u32, string) {
	if .Secure in node.states {
		return ATSPI_ROLE_PASSWORD_TEXT, "password text"
	}
	switch node.role {
	case .Table_Header: return 39, "panel"
	case .Table: return 55, "table"
	case .Column_Header: return 57, "table column header"
	case .Row: return 90, "table row"
	case .Cell: return 56, "table cell"
	case .Heading:
		return ATSPI_ROLE_HEADING, "heading"
	case .Paragraph:
		return ATSPI_ROLE_PARAGRAPH, "paragraph"
	case .Text_Field:
		return ATSPI_ROLE_ENTRY, "text"
	case .Button:
		if node.is_toggle { return ATSPI_ROLE_TOGGLE_BUTTON, "toggle button" }
		return ATSPI_ROLE_PUSH_BUTTON, "push button"
	case .Menu:
		return ATSPI_ROLE_MENU, "menu"
	case .Menu_Item:
		if node.is_toggle || .Checked in node.states { return ATSPI_ROLE_CHECK_MENU_ITEM, "check menu item" }
		return ATSPI_ROLE_MENU_ITEM, "menu item"
	case .Link:
		return ATSPI_ROLE_LINK, "link"
	case .Image:
		return ATSPI_ROLE_IMAGE, "image"
	case .Dialog:
		return ATSPI_ROLE_DIALOG, "dialog"
	case .Combo_Box:
		return ATSPI_ROLE_COMBO_BOX, "combo box"
	case .List:
		return ATSPI_ROLE_LIST, "list"
	case .List_Item:
		return ATSPI_ROLE_LIST_ITEM, "list item"
	case .Status:
		return ATSPI_ROLE_NOTIFICATION, "notification"
	case .Alert:
		return ATSPI_ROLE_ALERT, "alert"
	case .Splitter:
		return ATSPI_ROLE_SPLIT_PANE, "split pane"
	case .Navigation:
		return ATSPI_ROLE_LANDMARK, "landmark"
	case .Label, .Auto:
		return ATSPI_ROLE_LABEL, "label"
	}
	return ATSPI_ROLE_LABEL, "label"
}

@(private = "file")
a11y_state_bits_from_set :: proc(s: Accessibility_State_Set, window_active := false) -> [2]u32 {
	bits: [2]u32
	set_bit :: proc(b: ^[2]u32, st: u32) { b[st / 32] |= u32(1) << (st % 32) }
	if window_active            { set_bit(&bits, ATSPI_STATE_ACTIVE) }
	if .Enabled in s            { set_bit(&bits, ATSPI_STATE_ENABLED) }
	if .Sensitive in s          { set_bit(&bits, ATSPI_STATE_SENSITIVE) }
	if .Visible in s            { set_bit(&bits, ATSPI_STATE_VISIBLE) }
	if .Showing in s            { set_bit(&bits, ATSPI_STATE_SHOWING) }
	if .Focusable in s          { set_bit(&bits, ATSPI_STATE_FOCUSABLE) }
	if .Focused in s            { set_bit(&bits, ATSPI_STATE_FOCUSED) }
	if .Editable in s           { set_bit(&bits, ATSPI_STATE_EDITABLE) }
	if .Single_Line in s        { set_bit(&bits, ATSPI_STATE_SINGLE_LINE) }
	if .Multi_Line in s         { set_bit(&bits, ATSPI_STATE_MULTI_LINE) }
	if .Checked in s            { set_bit(&bits, ATSPI_STATE_CHECKED) }
	if .Indeterminate in s      { set_bit(&bits, ATSPI_STATE_INDETERMINATE) }
	if .Selectable_Text in s    { set_bit(&bits, ATSPI_STATE_SELECTABLE_TEXT) }
	return bits
}

@(private = "file")
a11y_window_origin :: proc(h: ^Host) -> (x: i32, y: i32) {
	if h.window == nil { return 0, 0 }
	px, py: c.int
	if sdl.GetWindowPosition(h.window, &px, &py) { return i32(px), i32(py) }
	return 0, 0
}

@(private = "file")
a11y_extents :: proc(h: ^Host, rect: dagda.Rect, coord_type: u32) -> (x, y, w, ht: i32) {
	ox, oy: i32
	if coord_type == ATSPI_COORD_TYPE_SCREEN { ox, oy = a11y_window_origin(h) }
	return ox + i32(rect.x), oy + i32(rect.y), i32(rect.width), i32(rect.height)
}

@(private = "file")
a11y_window_is_focused :: proc(h: ^Host) -> bool {
	if h == nil || h.window == nil {
		return false
	}
	flags := sdl.GetWindowFlags(h.window)
	return .INPUT_FOCUS in flags
}

@(private = "file")
a11y_emit_signal :: proc(
	h: ^Host,
	path, iface, member, detail: string,
	detail1, detail2: i32,
	variant_kind: enum { Int32, String, Ref },
	v_int: i32 = 0,
	v_str: string = "",
	v_ref_bus: string = "",
	v_ref_path: string = "",
) {
	if !h.a11y.active || h.a11y.conn == nil { return }
	api := &h.a11y.api
	pbuf, ibuf, mbuf: [128]u8
	if len(path) >= len(pbuf) || len(iface) >= len(ibuf) || len(member) >= len(mbuf) { return }
	copy(pbuf[:len(path)], path); pbuf[len(path)] = 0
	copy(ibuf[:len(iface)], iface); ibuf[len(iface)] = 0
	copy(mbuf[:len(member)], member); mbuf[len(member)] = 0
	sig := api.message_new_signal(cstring(&pbuf[0]), cstring(&ibuf[0]), cstring(&mbuf[0]))
	if sig == nil { return }
	defer api.message_unref(sig)

	iter: DBus_Message_Iter
	api.message_iter_init_append(sig, &iter)
	a11y_append_string(api, &iter, detail)
	d1, d2 := detail1, detail2
	_ = api.message_iter_append_basic(&iter, DBUS_TYPE_INT32, &d1)
	_ = api.message_iter_append_basic(&iter, DBUS_TYPE_INT32, &d2)

	v_sub: DBus_Message_Iter
	switch variant_kind {
	case .Int32:
		if api.message_iter_open_container(&iter, DBUS_TYPE_VARIANT, "i", &v_sub) != 0 {
			vi := v_int
			_ = api.message_iter_append_basic(&v_sub, DBUS_TYPE_INT32, &vi)
			_ = api.message_iter_close_container(&iter, &v_sub)
		}
	case .String:
		if api.message_iter_open_container(&iter, DBUS_TYPE_VARIANT, "s", &v_sub) != 0 {
			a11y_append_string(api, &v_sub, v_str)
			_ = api.message_iter_close_container(&iter, &v_sub)
		}
	case .Ref:
		if api.message_iter_open_container(&iter, DBUS_TYPE_VARIANT, "(so)", &v_sub) != 0 {
			a11y_append_ref(api, &v_sub, v_ref_bus, v_ref_path)
			_ = api.message_iter_close_container(&iter, &v_sub)
		}
	}
	props: DBus_Message_Iter
	if api.message_iter_open_container(&iter, DBUS_TYPE_ARRAY, "{sv}", &props) != 0 {
		_ = api.message_iter_close_container(&iter, &props)
	}
	_ = api.connection_send(h.a11y.conn, sig, nil)
	api.connection_flush(h.a11y.conn)
}

@(private = "file")
a11y_focus_element :: proc(h: ^Host, id: dagda.Object_Id) -> bool {
	el, found := dagda.find(h.frame, id)
	if !found || !a11y_is_exposed_element(el) { return false }
	if text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, id) {
		_ = focus_clear(&h.focus)
		if !h.text_edit.focused || h.text_edit.active_id != id {
			_ = text_edit_focus_id(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, id, h.app.editable_text_targets, h.app.multiline_text_targets)
		}
		h.needs_redraw = true
		a11y_sync(h)
		return true
	}
	if is_focusable(el) {
		_ = text_edit_blur(&h.text_edit, h.ime_window)
		_ = focus_cancel_pending_space(&h.focus)
		h.focus.has_focus = true
		h.focus.focused_id = id
		h.needs_redraw = true
		a11y_sync(h)
		return true
	}
	return false
}

@(private = "file")
a11y_activate_element :: proc(h: ^Host, id: dagda.Object_Id) -> bool {
	el, found := dagda.find(h.frame, id)
	trace_assistive(h, "a11y_activate", id)
	defer trace_assistive_done(h)
	if !found || !a11y_is_exposed_element(el) || .Activate not_in el.actions {
		trace_assistive_refused(h, "not_activatable")
		return false
	}
	prev_host := dispatch_host
	dispatch_host = h
	defer dispatch_host = prev_host
	local_action := Action_Dispatch{handler = h.app.handle, user_data = h.app.user_data, origin = .Local, host = h}
	local_handler: dagda.Action_Handler = h.app.handle != nil || h.app.on_action != nil ? action_dispatch_trampoline : nil
	if dagda.invoke(h.frame, id, .Activate, local_handler, &local_action) == .Applied {
		if !host_rebuild_frame(h) {
			h.a11y.rebuild_failed = true
			return false
		}
		h.needs_redraw = true
		return true
	}
	return false
}

@(private = "file")
dbus_read_string :: proc(api: ^DBus_API, iter: ^DBus_Message_Iter, has_arg: bool) -> (string, bool) {
	if !has_arg || api.message_iter_get_arg_type(iter) != DBUS_TYPE_STRING {
		return "", false
	}
	cs: cstring
	api.message_iter_get_basic(iter, &cs)
	if cs == nil { return "", false }
	return string(cs), true
}

@(private = "file")
dbus_read_i32 :: proc(api: ^DBus_API, iter: ^DBus_Message_Iter, has_arg: bool) -> (i32, bool) {
	if !has_arg || api.message_iter_get_arg_type(iter) != DBUS_TYPE_INT32 {
		return 0, false
	}
	v: i32
	api.message_iter_get_basic(iter, &v)
	return v, true
}

@(private = "file")
a11y_invalid_args :: proc(api: ^DBus_API, msg: rawptr, detail: cstring) -> rawptr {
	return api.message_new_error(msg, "org.freedesktop.DBus.Error.InvalidArgs", detail)
}

@(private = "file")
a11y_linux_element_text :: proc(h: ^Host, el: dagda.Resolved_Element, buf: []u8) -> (text: string, owned: bool, masked: bool) {
	if dagda.is_masked_field(h.frame, el.info.id) {
		s, own := masked_display_buf(el.text, buf)
		return s, own, true
	}
	return el.text, false, false
}

@(private = "file")
a11y_linux_char_count :: proc(h: ^Host, el: dagda.Resolved_Element) -> int {
	if dagda.is_masked_field(h.frame, el.info.id) {
		return dagda.grapheme_count(el.text)
	}
	return a11y_utf8_char_count(el.text)
}

@(private = "file")
a11y_linux_byte_to_char :: proc(h: ^Host, el: dagda.Resolved_Element, byte_off: int) -> int {
	if dagda.is_masked_field(h.frame, el.info.id) {
		return dagda.grapheme_index_at_byte(el.text, byte_off)
	}
	return a11y_byte_to_char_offset(el.text, byte_off)
}

@(private = "file")
a11y_linux_char_to_byte :: proc(h: ^Host, el: dagda.Resolved_Element, char_off: int) -> int {
	if dagda.is_masked_field(h.frame, el.info.id) {
		return dagda.byte_offset_at_grapheme(el.text, char_off)
	}
	return a11y_char_to_grapheme_byte_offset(el.text, char_off)
}

@(private = "package")
a11y_apply_text_replace :: proc(h: ^Host, id: dagda.Object_Id, start_char, end_char: int, inserted: string) -> bool {
	trace_assistive(h, "a11y_text_replace", id)
	defer trace_assistive_done(h)
	if !text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, id) || h.app.text_edit.on_commit == nil {
		trace_assistive_refused(h, "not_editable")
		return false
	}
	// Respect live IME composition policy: never mutate committed text under an active composition.
	if h.text_edit.focused && h.text_edit.active_id == id && dagda.is_composing(&h.text_edit.session) {
		trace_assistive_refused(h, "composing")
		return false
	}
	if !a11y_focus_element(h, id) { return false }
	el, found := dagda.find(h.frame, id)
	if !found { return false }
	char_len := a11y_linux_char_count(h, el)
	if start_char < 0 || end_char < start_char || end_char > char_len {
		return false
	}
	sb := a11y_linux_char_to_byte(h, el, start_char)
	eb := a11y_linux_char_to_byte(h, el, end_char)
	if eb < sb { sb, eb = eb, sb }
	edit := dagda.replace_range(&h.text_edit.session, el.text, sb, eb, inserted)
	if edit.err != .None {
		trace_assistive_refused(h, "invalid_edit")
		return false
	}
	if !edit.changed {
		dagda.set_caret(&h.text_edit.session, el.text, edit.caret, false)
		h.needs_redraw = true
		a11y_sync(h)
		return true
	}
	if !h.app.text_edit.on_commit(h.app.user_data, id, edit.text) {
		trace_assistive_refused(h, "rejected_by_app")
		dagda.edit_destroy(&h.text_edit.session, &edit)
		return false
	}
	if !host_rebuild_frame(h) {
		dagda.edit_destroy(&h.text_edit.session, &edit)
		h.a11y.rebuild_failed = true
		return false
	}
	text_edit_apply_committed(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, &edit, h.app.editable_text_targets, h.app.multiline_text_targets)
	h.needs_redraw = true
	a11y_sync(h)
	return true
}

@(private = "file")
a11y_text_granularity_span :: proc(s: string, offset_char: int, gran: u32) -> (string, int, int) {
	total := a11y_utf8_char_count(s)
	if total == 0 { return "", 0, 0 }
	off := clamp(offset_char, 0, total - 1)
	switch gran {
	case 0: // CHAR
		return a11y_text_slice(s, off, off + 1), off, off + 1
	case 1: // WORD
		off_b := a11y_char_to_byte_offset(s, off)
		r_at, _ := utf8.decode_rune_in_string(s[off_b:])
		want_space := unicode.is_space(r_at)
		sc := off
		for sc > 0 {
			pr := rune(a11y_char_at_offset(s, sc - 1))
			if unicode.is_space(pr) != want_space || pr == '\n' { break }
			sc -= 1
		}
		ec := off + 1
		for ec < total {
			nr := rune(a11y_char_at_offset(s, ec))
			if unicode.is_space(nr) != want_space || nr == '\n' { break }
			ec += 1
		}
		return a11y_text_slice(s, sc, ec), sc, ec
	case 3: // LINE
		off_b := a11y_char_to_byte_offset(s, off)
		lb := dagda.line_start_offset(s, off_b)
		rb := dagda.line_end_offset(s, off_b)
		return s[lb:rb], a11y_byte_to_char_offset(s, lb), a11y_byte_to_char_offset(s, rb)
	case:
		return s, 0, total
	}
}

@(private = "file")
a11y_handle_dbus_message :: proc "c" (conn: rawptr, msg: rawptr, user_data: rawptr) -> DBus_Handler_Result {
	h := (^Host)(user_data)
	if h == nil || !h.a11y.active { return .NOT_YET_HANDLED }
	context = h.a11y.ctx

	api := &h.a11y.api
	if api.message_get_type(msg) != DBUS_MESSAGE_TYPE_METHOD_CALL { return .NOT_YET_HANDLED }
	cpath := api.message_get_path(msg)
	ciface := api.message_get_interface(msg)
	cmember := api.message_get_member(msg)
	if cpath == nil || cmember == nil { return .NOT_YET_HANDLED }
	path := string(cpath)
	iface := ciface != nil ? string(ciface) : ""
	member := string(cmember)

	// Identify node
	node_kind: A11y_Node_Kind
	el: dagda.Resolved_Element
	resolved: Resolved_A11y_Node
	declared: Accessibility_Node
	menu_idx := -1
	mi_idx := -1
	if path == ATSPI_PATH_ROOT {
		node_kind = .Root
	} else if path == ATSPI_PATH_WINDOW {
		node_kind = .Window
	} else if strings.has_prefix(path, ATSPI_PATH_EL_PFX) {
		v, ok := strconv.parse_u64(path[len(ATSPI_PATH_EL_PFX):])
		if !ok { return .NOT_YET_HANDLED }
		pos, found := h.a11y.tree.positions[Atspi_Ref{dagda.Object_Id(v), .Element}]
		if !found {
			err_reply := api.message_new_error(msg, "org.freedesktop.DBus.Error.UnknownObject", "Element not present")
			if err_reply != nil { _ = api.connection_send(conn, err_reply, nil); api.message_unref(err_reply) }
			return .HANDLED
		}
		node_kind = .Element
		el = h.frame.elements[pos.frame_index]
		if i, ok := h.a11y.tree.declarations[el.info.id]; ok { declared = h.app.accessibility_nodes[i] }
		// Navigation needs only the snapshot. Resolve live state for semantic queries.
		navigation := member == "GetChildren" || member == "GetChildAtIndex" || member == "GetIndexInParent"
		if navigation || (iface == "org.freedesktop.DBus.Properties" && member == "Get") { resolved.parent_id = pos.parent }
		else { resolved = a11y_resolve_declared_element(h, el, declared) }
	} else if strings.has_prefix(path, ATSPI_PATH_MENU_PFX) {
		idx, ok := strconv.parse_int(path[len(ATSPI_PATH_MENU_PFX):])
		if !ok || idx < 0 || idx >= len(h.app.menus) {
			err_reply := api.message_new_error(msg, "org.freedesktop.DBus.Error.UnknownObject", "Menu not present")
			if err_reply != nil { _ = api.connection_send(conn, err_reply, nil); api.message_unref(err_reply) }
			return .HANDLED
		}
		node_kind = .Menu
		menu_idx = idx
		resolved = a11y_resolve_menu_bar_menu(h, idx)
	} else if strings.has_prefix(path, ATSPI_PATH_MI_PFX) {
		rest := path[len(ATSPI_PATH_MI_PFX):]
		us := strings.index_byte(rest, '_')
		if us <= 0 { return .NOT_YET_HANDLED }
		m_i, ok1 := strconv.parse_int(rest[:us])
		i_i, ok2 := strconv.parse_int(rest[us + 1:])
		if !ok1 || !ok2 || m_i < 0 || m_i >= len(h.app.menus) || i_i < 0 || i_i >= len(h.app.menus[m_i].items) {
			err_reply := api.message_new_error(msg, "org.freedesktop.DBus.Error.UnknownObject", "Menu item not present")
			if err_reply != nil { _ = api.connection_send(conn, err_reply, nil); api.message_unref(err_reply) }
			return .HANDLED
		}
		node_kind = .Menu_Item
		menu_idx = m_i
		mi_idx = i_i
		resolved = a11y_resolve_menu_item(h, h.app.menus[m_i].items[i_i], m_i, i_i)
	} else if strings.has_prefix(path, ATSPI_PATH_LINK_PFX) {
		v, ok := strconv.parse_u64(path[len(ATSPI_PATH_LINK_PFX):])
		if !ok { return .NOT_YET_HANDLED }
		pos, found_link := h.a11y.tree.positions[Atspi_Ref{dagda.Object_Id(v), .Link}]
		if !found_link {
			err_reply := api.message_new_error(msg, "org.freedesktop.DBus.Error.UnknownObject", "Link not present")
			if err_reply != nil { _ = api.connection_send(conn, err_reply, nil); api.message_unref(err_reply) }
			return .HANDLED
		}
		link := h.frame.text_links[pos.frame_index]
		owner, found := h.a11y.tree.positions[Atspi_Ref{link.id, .Element}]
		if !found {
			err_reply := api.message_new_error(msg, "org.freedesktop.DBus.Error.UnknownObject", "Link owner not present")
			if err_reply != nil { _ = api.connection_send(conn, err_reply, nil); api.message_unref(err_reply) }
			return .HANDLED
		}
		node_kind = .Text_Link
		el = h.frame.elements[owner.frame_index]
		resolved = a11y_resolve_text_link(h, el, link)
	} else if strings.has_prefix(path, ATSPI_PATH_IMG_PFX) {
		v, ok := strconv.parse_u64(path[len(ATSPI_PATH_IMG_PFX):])
		if !ok { return .NOT_YET_HANDLED }
		pos, found_img := h.a11y.tree.positions[Atspi_Ref{dagda.Object_Id(v), .Image}]
		if !found_img || pos.frame_index < 0 || pos.frame_index >= len(h.frame.inline_images) {
			err_reply := api.message_new_error(msg, "org.freedesktop.DBus.Error.UnknownObject", "Image not present")
			if err_reply != nil { _ = api.connection_send(conn, err_reply, nil); api.message_unref(err_reply) }
			return .HANDLED
		}
		img := h.frame.inline_images[pos.frame_index]
		owner, found := h.a11y.tree.positions[Atspi_Ref{img.id, .Element}]
		if !found {
			err_reply := api.message_new_error(msg, "org.freedesktop.DBus.Error.UnknownObject", "Image owner not present")
			if err_reply != nil { _ = api.connection_send(conn, err_reply, nil); api.message_unref(err_reply) }
			return .HANDLED
		}
		node_kind = .Inline_Image
		el = h.frame.elements[owner.frame_index]
		resolved = a11y_resolve_inline_image(h, el, img)
	} else {
		return .NOT_YET_HANDLED
	}

	reply: rawptr
	defer if reply != nil {
		_ = api.connection_send(conn, reply, nil)
		api.connection_flush(conn)
		api.message_unref(reply)
	}

	// org.freedesktop.DBus.Properties
	if iface == "org.freedesktop.DBus.Properties" {
		if member == "Get" {
			args: DBus_Message_Iter
			if api.message_iter_init(msg, &args) != 0 && api.message_iter_get_arg_type(&args) == DBUS_TYPE_STRING {
				cpi, cpn: cstring
				api.message_iter_get_basic(&args, &cpi)
				if api.message_iter_next(&args) != 0 && api.message_iter_get_arg_type(&args) == DBUS_TYPE_STRING {
					api.message_iter_get_basic(&args, &cpn)
					pi, pn := string(cpi), string(cpn)
					if node_kind == .Element && pn != "ChildCount" && pn != "Parent" {
						resolved = a11y_resolve_declared_element(h, el, declared)
					}
					reply = api.message_new_method_return(msg)
					if reply != nil {
						it, v: DBus_Message_Iter
						api.message_iter_init_append(reply, &it)
						handled_prop := false
						if pi == "org.a11y.atspi.Accessible" {
							switch pn {
							case "Name":
								nm := len(h.app.title) > 0 ? h.app.title : "Dagda"
								if node_kind != .Root && node_kind != .Window { nm = resolved.name }
								if api.message_iter_open_container(&it, DBUS_TYPE_VARIANT, "s", &v) != 0 {
									a11y_append_string(api, &v, nm); _ = api.message_iter_close_container(&it, &v)
								}
								handled_prop = true
							case "Description":
								if api.message_iter_open_container(&it, DBUS_TYPE_VARIANT, "s", &v) != 0 {
									a11y_append_string(api, &v, ""); _ = api.message_iter_close_container(&it, &v)
								}
								handled_prop = true
							case "Locale":
								if api.message_iter_open_container(&it, DBUS_TYPE_VARIANT, "s", &v) != 0 {
									a11y_append_string(api, &v, "en_US.UTF-8"); _ = api.message_iter_close_container(&it, &v)
								}
								handled_prop = true
							case "AccessibleId":
								id_buf: [32]u8
								ids := "root"
								switch node_kind {
								case .Root:      ids = "root"
								case .Window:    ids = "window"
								case .Element:   ids = fmt.bprintf(id_buf[:], "%d", u64(resolved.id))
								case .Menu:      ids = fmt.bprintf(id_buf[:], "menu_%d", menu_idx)
								case .Menu_Item: ids = fmt.bprintf(id_buf[:], "%d", u64(resolved.id))
								case .Text_Link: ids = fmt.bprintf(id_buf[:], "%d", u64(resolved.id))
								case .Inline_Image: ids = fmt.bprintf(id_buf[:], "img_%d", u64(resolved.id))
								}
								if api.message_iter_open_container(&it, DBUS_TYPE_VARIANT, "s", &v) != 0 {
									a11y_append_string(api, &v, ids); _ = api.message_iter_close_container(&it, &v)
								}
								handled_prop = true
							case "ChildCount":
								cnt: i32
								switch node_kind {
								case .Root:      cnt = 1
								case .Window:    cnt = i32(len(h.a11y.tree.children[nil]) + len(h.app.menus))
								case .Menu:      cnt = i32(len(h.app.menus[menu_idx].items))
								case .Element:   cnt = i32(len(h.a11y.tree.children[el.info.id]))
								case .Menu_Item, .Text_Link, .Inline_Image: cnt = 0
								}
								if api.message_iter_open_container(&it, DBUS_TYPE_VARIANT, "i", &v) != 0 {
									_ = api.message_iter_append_basic(&v, DBUS_TYPE_INT32, &cnt); _ = api.message_iter_close_container(&it, &v)
								}
								handled_prop = true
							case "Parent":
								if api.message_iter_open_container(&it, DBUS_TYPE_VARIANT, "(so)", &v) != 0 {
									switch node_kind {
									case .Root:
										if len(h.a11y.desktop_bus) > 0 && len(h.a11y.desktop_path) > 0 {
											a11y_append_ref(api, &v, h.a11y.desktop_bus, h.a11y.desktop_path)
										} else {
											a11y_append_ref(api, &v, "", ATSPI_PATH_NULL)
										}
									case .Window:
										a11y_append_ref(api, &v, h.a11y.unique_name, ATSPI_PATH_ROOT)
									case .Element:
										pbuf: [64]u8
										path := ATSPI_PATH_WINDOW
										if id, ok := resolved.parent_id.?; ok { path = a11y_element_path(id, pbuf[:]) }
										a11y_append_ref(api, &v, h.a11y.unique_name, path)
									case .Menu:
										a11y_append_ref(api, &v, h.a11y.unique_name, ATSPI_PATH_WINDOW)
									case .Menu_Item:
										pbuf: [64]u8
										a11y_append_ref(api, &v, h.a11y.unique_name, a11y_menu_path(menu_idx, pbuf[:]))
									case .Text_Link, .Inline_Image:
										pbuf: [64]u8
										a11y_append_ref(api, &v, h.a11y.unique_name, a11y_element_path(el.info.id, pbuf[:]))
									}
									_ = api.message_iter_close_container(&it, &v)
								}
								handled_prop = true
							}
						} else if pi == "org.a11y.atspi.Application" && node_kind == .Root {
							switch pn {
							case "ToolkitName":
								if api.message_iter_open_container(&it, DBUS_TYPE_VARIANT, "s", &v) != 0 {
									a11y_append_string(api, &v, "Dagda"); _ = api.message_iter_close_container(&it, &v)
								}
								handled_prop = true
							case "Version":
								if api.message_iter_open_container(&it, DBUS_TYPE_VARIANT, "s", &v) != 0 {
									a11y_append_string(api, &v, "0.5.0"); _ = api.message_iter_close_container(&it, &v)
								}
								handled_prop = true
							case "AtspiVersion":
								if api.message_iter_open_container(&it, DBUS_TYPE_VARIANT, "s", &v) != 0 {
									a11y_append_string(api, &v, "2.1"); _ = api.message_iter_close_container(&it, &v)
								}
								handled_prop = true
							case "Id":
								if api.message_iter_open_container(&it, DBUS_TYPE_VARIANT, "i", &v) != 0 {
									aid := h.a11y.app_id
									_ = api.message_iter_append_basic(&v, DBUS_TYPE_INT32, &aid); _ = api.message_iter_close_container(&it, &v)
								}
								handled_prop = true
							}
						} else if pi == "org.a11y.atspi.Text" && node_kind == .Element {
							switch pn {
							case "CharacterCount":
								cnt := i32(a11y_linux_char_count(h, el))
								if api.message_iter_open_container(&it, DBUS_TYPE_VARIANT, "i", &v) != 0 {
									_ = api.message_iter_append_basic(&v, DBUS_TYPE_INT32, &cnt); _ = api.message_iter_close_container(&it, &v)
								}
								handled_prop = true
							case "CaretOffset":
								off: i32 = 0
								if h.text_edit.focused && h.text_edit.active_id == el.info.id {
									off = i32(a11y_linux_byte_to_char(h, el, h.text_edit.session.caret))
								} else if h.label_sel.active && h.label_sel.focus.id == el.info.id {
									off = i32(a11y_linux_byte_to_char(h, el, h.label_sel.focus.offset))
								}
								if api.message_iter_open_container(&it, DBUS_TYPE_VARIANT, "i", &v) != 0 {
									_ = api.message_iter_append_basic(&v, DBUS_TYPE_INT32, &off); _ = api.message_iter_close_container(&it, &v)
								}
								handled_prop = true
							}
						} else if pi == "org.a11y.atspi.Image" && node_kind == .Inline_Image {
							switch pn {
							case "ImageDescription":
								if api.message_iter_open_container(&it, DBUS_TYPE_VARIANT, "s", &v) != 0 {
									a11y_append_string(api, &v, resolved.name); _ = api.message_iter_close_container(&it, &v)
								}
								handled_prop = true
							case "ImageLocale":
								if api.message_iter_open_container(&it, DBUS_TYPE_VARIANT, "s", &v) != 0 {
									a11y_append_string(api, &v, "en_US.UTF-8"); _ = api.message_iter_close_container(&it, &v)
								}
								handled_prop = true
							}
						} else if pi == "org.a11y.atspi.Action" && (node_kind == .Element || node_kind == .Menu_Item || node_kind == .Text_Link) {
							if pn == "NActions" {
								n: i32 = resolved.can_activate ? 1 : 0
								if api.message_iter_open_container(&it, DBUS_TYPE_VARIANT, "i", &v) != 0 {
									_ = api.message_iter_append_basic(&v, DBUS_TYPE_INT32, &n); _ = api.message_iter_close_container(&it, &v)
								}
								handled_prop = true
							}
						}
						if !handled_prop {
							api.message_unref(reply)
							reply = api.message_new_error(msg, "org.freedesktop.DBus.Error.InvalidArgs", "Unknown property")
						}
					}
					return .HANDLED
				}
			}
		} else if member == "Set" {
			reply = api.message_new_method_return(msg)
			return .HANDLED
		} else if member == "GetAll" {
			reply = api.message_new_method_return(msg)
			if reply != nil {
				it, arr: DBus_Message_Iter
				api.message_iter_init_append(reply, &it)
				if api.message_iter_open_container(&it, DBUS_TYPE_ARRAY, "{sv}", &arr) != 0 {
					_ = api.message_iter_close_container(&it, &arr)
				}
			}
			return .HANDLED
		}
	}

	// An open command palette (#246) is modal. This adapter does not expose
	// its nodes yet, so every request that would focus, activate, select or
	// edit something under it is refused, as the shared model refuses one.
	if palette_is_open(h) {
		trace_kind := ""
		switch member {
		case "GrabFocus":
			trace_kind = iface == "org.a11y.atspi.Component" ? "a11y_focus" : ""
		case "DoAction":
			trace_kind = iface == "org.a11y.atspi.Action" ? (node_kind == .Menu_Item ? "a11y_menu_activate" : "a11y_activate") : ""
		case "SetCaretOffset", "AddSelection", "SetSelection", "RemoveSelection":
			trace_kind = iface == "org.a11y.atspi.Text" ? "a11y_select" : ""
		case "SetTextContents", "InsertText", "DeleteText", "CutText", "PasteText":
			trace_kind = iface == "org.a11y.atspi.EditableText" ? "a11y_text_replace" : ""
		}
		if len(trace_kind) > 0 {
			trace_assistive(h, trace_kind, (node_kind == .Menu_Item || node_kind == .Text_Link) ? resolved.id : el.info.id)
			trace_assistive_refused(h, "modal")
			trace_assistive_done(h)
			reply = api.message_new_method_return(msg)
			if reply != nil {
				it: DBus_Message_Iter
				api.message_iter_init_append(reply, &it)
				no: DBus_Bool = 0
				_ = api.message_iter_append_basic(&it, DBUS_TYPE_BOOLEAN, &no)
			}
			return .HANDLED
		}
	}

	// org.a11y.atspi.Accessible
	if iface == "org.a11y.atspi.Accessible" {
		reply = api.message_new_method_return(msg)
		if reply == nil { return .HANDLED }
		it: DBus_Message_Iter
		api.message_iter_init_append(reply, &it)
		switch member {
		case "GetRole":
			role: u32
			switch node_kind {
			case .Root:   role = ATSPI_ROLE_APPLICATION
			case .Window: role = ATSPI_ROLE_FRAME
			case .Element, .Menu, .Menu_Item, .Text_Link, .Inline_Image: role, _ = a11y_atspi_role(resolved)
			}
			_ = api.message_iter_append_basic(&it, DBUS_TYPE_UINT32, &role)
		case "GetRoleName", "GetLocalizedRoleName":
			rname := "application"
			switch node_kind {
			case .Root:   rname = "application"
			case .Window: rname = "frame"
			case .Element, .Menu, .Menu_Item, .Text_Link, .Inline_Image: _, rname = a11y_atspi_role(resolved)
			}
			a11y_append_string(api, &it, rname)
		case "GetState":
			bits: [2]u32
			switch node_kind {
			case .Root:
			case .Window:
				bits = a11y_state_bits_from_set({.Enabled, .Sensitive, .Showing, .Visible}, h.a11y.window_active)
			case .Element, .Menu, .Menu_Item, .Text_Link, .Inline_Image:
				bits = a11y_state_bits_from_set(resolved.states)
				if resolved.role == .Row {
					bits[0] |= 1 << 22 // ATSPI_STATE_SELECTABLE
					if resolved.table.selected { bits[0] |= 1 << 23 } // ATSPI_STATE_SELECTED
				}
			}
			arr: DBus_Message_Iter
			if api.message_iter_open_container(&it, DBUS_TYPE_ARRAY, "u", &arr) != 0 {
				_ = api.message_iter_append_basic(&arr, DBUS_TYPE_UINT32, &bits[0])
				_ = api.message_iter_append_basic(&arr, DBUS_TYPE_UINT32, &bits[1])
				_ = api.message_iter_close_container(&it, &arr)
			}
		case "GetAttributes":
			arr: DBus_Message_Iter
			if api.message_iter_open_container(&it, DBUS_TYPE_ARRAY, "{ss}", &arr) != 0 {
				if node_kind == .Element || node_kind == .Menu_Item || node_kind == .Text_Link || node_kind == .Inline_Image {
					id_buf: [32]u8
					a11y_append_kv(api, &arr, "dagda-id", fmt.bprintf(id_buf[:], "%d", u64(resolved.id)))
					if len(resolved.driver_role) > 0 {
						a11y_append_kv(api, &arr, "dagda-role", resolved.driver_role)
					}
					if resolved.role == .Heading && resolved.level > 0 {
						lvl_buf: [16]u8
						a11y_append_kv(api, &arr, "level", fmt.bprintf(lvl_buf[:], "%d", resolved.level))
					}
				}
				_ = api.message_iter_close_container(&it, &arr)
			}
		case "GetApplication":
			a11y_append_ref(api, &it, h.a11y.unique_name, ATSPI_PATH_ROOT)
		case "GetChildAtIndex":
			args: DBus_Message_Iter
			idx: i32 = -1
			if api.message_iter_init(msg, &args) != 0 && api.message_iter_get_arg_type(&args) == DBUS_TYPE_INT32 {
				api.message_iter_get_basic(&args, &idx)
			}
			pbuf: [64]u8
			switch node_kind {
			case .Root:
				if idx == 0 { a11y_append_ref(api, &it, h.a11y.unique_name, ATSPI_PATH_WINDOW) } else { a11y_append_ref(api, &it, "", ATSPI_PATH_NULL) }
			case .Window:
				ec := len(h.a11y.tree.children[nil])
				if int(idx) >= 0 && int(idx) < ec {
					child := h.a11y.tree.children[nil][idx]
					a11y_append_ref(api, &it, h.a11y.unique_name, a11y_child_path(child, pbuf[:]))
				} else if int(idx) >= ec && int(idx) < ec + len(h.app.menus) {
					a11y_append_ref(api, &it, h.a11y.unique_name, a11y_menu_path(int(idx) - ec, pbuf[:]))
				} else {
					a11y_append_ref(api, &it, "", ATSPI_PATH_NULL)
				}
			case .Menu:
				if int(idx) >= 0 && int(idx) < len(h.app.menus[menu_idx].items) {
					a11y_append_ref(api, &it, h.a11y.unique_name, a11y_mi_path(menu_idx, int(idx), pbuf[:]))
				} else {
					a11y_append_ref(api, &it, "", ATSPI_PATH_NULL)
				}
			case .Element:
				children := h.a11y.tree.children[el.info.id]
				if idx >= 0 && int(idx) < len(children) {
					a11y_append_ref(api, &it, h.a11y.unique_name, a11y_child_path(children[idx], pbuf[:]))
				} else {
					a11y_append_ref(api, &it, "", ATSPI_PATH_NULL)
				}
			case .Menu_Item, .Text_Link, .Inline_Image:
				a11y_append_ref(api, &it, "", ATSPI_PATH_NULL)
			}
		case "GetChildren":
			arr: DBus_Message_Iter
			if api.message_iter_open_container(&it, DBUS_TYPE_ARRAY, "(so)", &arr) != 0 {
				pbuf: [64]u8
				switch node_kind {
				case .Root:
					a11y_append_ref(api, &arr, h.a11y.unique_name, ATSPI_PATH_WINDOW)
				case .Window:
					for child in h.a11y.tree.children[nil] {
						a11y_append_ref(api, &arr, h.a11y.unique_name, a11y_child_path(child, pbuf[:]))
					}
					for _, mi in h.app.menus {
						a11y_append_ref(api, &arr, h.a11y.unique_name, a11y_menu_path(mi, pbuf[:]))
					}
				case .Menu:
					for _, ii in h.app.menus[menu_idx].items {
						a11y_append_ref(api, &arr, h.a11y.unique_name, a11y_mi_path(menu_idx, ii, pbuf[:]))
					}
				case .Element:
					for child in h.a11y.tree.children[el.info.id] {
						a11y_append_ref(api, &arr, h.a11y.unique_name, a11y_child_path(child, pbuf[:]))
					}
				case .Menu_Item, .Text_Link, .Inline_Image:
				}
				_ = api.message_iter_close_container(&it, &arr)
			}
		case "GetIndexInParent":
			idx: i32 = -1
			switch node_kind {
			case .Root:      idx = -1
			case .Window:    idx = 0
			case .Element:
				idx = i32(h.a11y.tree.positions[Atspi_Ref{el.info.id, .Element}].sibling)
			case .Menu:      idx = i32(len(h.a11y.tree.children[nil]) + menu_idx)
			case .Menu_Item: idx = i32(mi_idx)
			case .Text_Link: idx = i32(h.a11y.tree.positions[Atspi_Ref{resolved.id, .Link}].sibling)
			case .Inline_Image: idx = i32(h.a11y.tree.positions[Atspi_Ref{resolved.id, .Image}].sibling)
			}
			_ = api.message_iter_append_basic(&it, DBUS_TYPE_INT32, &idx)
		case "GetInterfaces":
			arr: DBus_Message_Iter
			if api.message_iter_open_container(&it, DBUS_TYPE_ARRAY, "s", &arr) != 0 {
				a11y_append_string(api, &arr, "org.a11y.atspi.Accessible")
				switch node_kind {
				case .Root:
					a11y_append_string(api, &arr, "org.a11y.atspi.Application")
				case .Window, .Menu:
					a11y_append_string(api, &arr, "org.a11y.atspi.Component")
				case .Menu_Item, .Text_Link:
					a11y_append_string(api, &arr, "org.a11y.atspi.Component")
					if resolved.can_activate { a11y_append_string(api, &arr, "org.a11y.atspi.Action") }
				case .Inline_Image:
					a11y_append_string(api, &arr, "org.a11y.atspi.Component")
					a11y_append_string(api, &arr, "org.a11y.atspi.Image")
				case .Element:
					a11y_append_string(api, &arr, "org.a11y.atspi.Component")
					if resolved.can_activate { a11y_append_string(api, &arr, "org.a11y.atspi.Action") }
					if el.kind == .Label {
						a11y_append_string(api, &arr, "org.a11y.atspi.Text")
						if .Editable in resolved.states { a11y_append_string(api, &arr, "org.a11y.atspi.EditableText") }
					}
				}
				_ = api.message_iter_close_container(&it, &arr)
			}
		case "GetRelationSet":
			arr: DBus_Message_Iter
			if api.message_iter_open_container(&it, DBUS_TYPE_ARRAY, "(ua(so))", &arr) != 0 {
				_ = api.message_iter_close_container(&it, &arr)
			}
		case:
			api.message_unref(reply)
			reply = api.message_new_error(msg, "org.freedesktop.DBus.Error.UnknownMethod", "Unknown Accessible method")
		}
		return .HANDLED
	}

	// org.a11y.atspi.Component
	if iface == "org.a11y.atspi.Component" && node_kind != .Root {
		reply = api.message_new_method_return(msg)
		if reply == nil { return .HANDLED }
		it: DBus_Message_Iter
		api.message_iter_init_append(reply, &it)
		rect := node_kind == .Window ? dagda.Rect{0, 0, h.viewport.width, h.viewport.height} : resolved.bounds
		switch member {
		case "GetExtents":
			args: DBus_Message_Iter
			ct: u32 = 0
			if api.message_iter_init(msg, &args) != 0 { api.message_iter_get_basic(&args, &ct) }
			x, y, w, ht := a11y_extents(h, rect, ct)
			st: DBus_Message_Iter
			if api.message_iter_open_container(&it, DBUS_TYPE_STRUCT, nil, &st) != 0 {
				_ = api.message_iter_append_basic(&st, DBUS_TYPE_INT32, &x)
				_ = api.message_iter_append_basic(&st, DBUS_TYPE_INT32, &y)
				_ = api.message_iter_append_basic(&st, DBUS_TYPE_INT32, &w)
				_ = api.message_iter_append_basic(&st, DBUS_TYPE_INT32, &ht)
				_ = api.message_iter_close_container(&it, &st)
			}
		case "GrabFocus":
			ok_f: DBus_Bool = 0
			if node_kind == .Element {
				trace_assistive(h, "a11y_focus", el.info.id)
				ok_f = a11y_focus_element(h, el.info.id) ? 1 : 0
				if ok_f == 0 { trace_assistive_refused(h, "not_focusable") }
				trace_assistive_done(h)
			} else if node_kind == .Text_Link {
				ok_f = a11y_action_focus_link(h, resolved.id) ? 1 : 0
				if ok_f != 0 { a11y_sync(h) }
			}
			_ = api.message_iter_append_basic(&it, DBUS_TYPE_BOOLEAN, &ok_f)
		case "GetLayer":
			layer := node_kind == .Window ? ATSPI_LAYER_WINDOW : ATSPI_LAYER_WIDGET
			_ = api.message_iter_append_basic(&it, DBUS_TYPE_UINT32, &layer)
		case "GetMDIZOrder":
			z: i16 = 0
			_ = api.message_iter_append_basic(&it, DBUS_TYPE_INT16, &z)
		case "GetAlpha":
			alpha: f64 = 1.0
			_ = api.message_iter_append_basic(&it, DBUS_TYPE_DOUBLE, &alpha)
		case:
			api.message_unref(reply)
			reply = api.message_new_error(msg, "org.freedesktop.DBus.Error.UnknownMethod", "Unknown Component method")
		}
		return .HANDLED
	}

	// org.a11y.atspi.Image: an inline image's alt text and extents.
	if iface == "org.a11y.atspi.Image" && node_kind == .Inline_Image {
		reply = api.message_new_method_return(msg)
		if reply == nil { return .HANDLED }
		it: DBus_Message_Iter
		api.message_iter_init_append(reply, &it)
		args: DBus_Message_Iter
		ct: u32 = 0
		if (member == "GetImageExtents" || member == "GetImagePosition") && api.message_iter_init(msg, &args) != 0 {
			api.message_iter_get_basic(&args, &ct)
		}
		x, y, w, ht := a11y_extents(h, resolved.bounds, ct)
		switch member {
		case "GetImageExtents":
			st: DBus_Message_Iter
			if api.message_iter_open_container(&it, DBUS_TYPE_STRUCT, nil, &st) != 0 {
				_ = api.message_iter_append_basic(&st, DBUS_TYPE_INT32, &x)
				_ = api.message_iter_append_basic(&st, DBUS_TYPE_INT32, &y)
				_ = api.message_iter_append_basic(&st, DBUS_TYPE_INT32, &w)
				_ = api.message_iter_append_basic(&st, DBUS_TYPE_INT32, &ht)
				_ = api.message_iter_close_container(&it, &st)
			}
		case "GetImagePosition":
			_ = api.message_iter_append_basic(&it, DBUS_TYPE_INT32, &x)
			_ = api.message_iter_append_basic(&it, DBUS_TYPE_INT32, &y)
		case "GetImageSize":
			_ = api.message_iter_append_basic(&it, DBUS_TYPE_INT32, &w)
			_ = api.message_iter_append_basic(&it, DBUS_TYPE_INT32, &ht)
		case:
			api.message_unref(reply)
			reply = api.message_new_error(msg, "org.freedesktop.DBus.Error.UnknownMethod", "Unknown Image method")
		}
		return .HANDLED
	}

	// org.a11y.atspi.Action
	if iface == "org.a11y.atspi.Action" && (node_kind == .Element || node_kind == .Menu_Item || node_kind == .Text_Link) && resolved.can_activate {
		reply = api.message_new_method_return(msg)
		if reply == nil { return .HANDLED }
		it: DBus_Message_Iter
		api.message_iter_init_append(reply, &it)
		switch member {
		case "GetName", "GetLocalizedName":
			args: DBus_Message_Iter
			idx: i32 = -1
			if api.message_iter_init(msg, &args) != 0 { api.message_iter_get_basic(&args, &idx) }
			a11y_append_string(api, &it, idx == 0 ? (node_kind == .Text_Link ? "activate" : "click") : "")
		case "GetDescription":
			args: DBus_Message_Iter
			idx: i32 = -1
			if api.message_iter_init(msg, &args) != 0 { api.message_iter_get_basic(&args, &idx) }
			a11y_append_string(api, &it, idx == 0 ? "Activate" : "")
		case "GetKeyBinding":
			a11y_append_string(api, &it, "")
		case "DoAction":
			args: DBus_Message_Iter
			idx: i32 = -1
			if api.message_iter_init(msg, &args) != 0 { api.message_iter_get_basic(&args, &idx) }
			ok_act: DBus_Bool = 0
			if idx == 0 {
				if node_kind == .Element {
					ok_act = a11y_activate_element(h, el.info.id) ? 1 : 0
				} else if node_kind == .Text_Link {
					ok_act = a11y_action_activate_link(h, resolved.id) ? 1 : 0
				} else if node_kind == .Menu_Item {
					trace_assistive(h, "a11y_menu_activate", resolved.id)
					defer trace_assistive_done(h)
					prev_host := dispatch_host
					dispatch_host = h
					defer dispatch_host = prev_host
					chose := false
					if field_menu_spell_row(h, resolved.id) >= 0 {
						chose = menu_choose_item(h, resolved.id, .Local)
					} else {
						chose = menu_activate_local(h, resolved.id)
					}
					if chose {
						if !host_rebuild_frame(h) {
							h.a11y.rebuild_failed = true
						} else {
							h.needs_redraw = true
							ok_act = 1
						}
					}
				}
			}
			_ = api.message_iter_append_basic(&it, DBUS_TYPE_BOOLEAN, &ok_act)
		case:
			api.message_unref(reply)
			reply = api.message_new_error(msg, "org.freedesktop.DBus.Error.UnknownMethod", "Unknown Action method")
		}
		return .HANDLED
	}

	// org.a11y.atspi.Text
	if iface == "org.a11y.atspi.Text" && node_kind == .Element && el.kind == .Label {
		reply = api.message_new_method_return(msg)
		if reply == nil { return .HANDLED }
		it: DBus_Message_Iter
		api.message_iter_init_append(reply, &it)
		m_buf: [192]u8
		vis_text, vis_owned, _ := a11y_linux_element_text(h, el, m_buf[:])
		defer if vis_owned { delete(vis_text) }
		switch member {
		case "GetText":
			args: DBus_Message_Iter
			sc, ec: i32
			if api.message_iter_init(msg, &args) != 0 {
				api.message_iter_get_basic(&args, &sc)
				if api.message_iter_next(&args) != 0 { api.message_iter_get_basic(&args, &ec) }
			}
			a11y_append_string(api, &it, a11y_text_slice(vis_text, int(sc), int(ec)))
		case "GetCharacterAtOffset":
			args: DBus_Message_Iter
			off: i32
			if api.message_iter_init(msg, &args) != 0 { api.message_iter_get_basic(&args, &off) }
			ch := a11y_char_at_offset(vis_text, int(off))
			_ = api.message_iter_append_basic(&it, DBUS_TYPE_INT32, &ch)
		case "GetStringAtOffset", "GetTextAtOffset":
			args: DBus_Message_Iter
			off: i32
			gran: u32
			if api.message_iter_init(msg, &args) != 0 {
				api.message_iter_get_basic(&args, &off)
				if api.message_iter_next(&args) != 0 { api.message_iter_get_basic(&args, &gran) }
			}
			eff_gran := gran
			if member == "GetTextAtOffset" {
				switch gran {
				case 0: eff_gran = 0
				case 1, 2: eff_gran = 1
				case 3, 4: eff_gran = 2
				case 5, 6: eff_gran = 3
				}
			}
			sl, sc, ec := a11y_text_granularity_span(vis_text, int(off), eff_gran)
			sc32, ec32 := i32(sc), i32(ec)
			a11y_append_string(api, &it, sl)
			_ = api.message_iter_append_basic(&it, DBUS_TYPE_INT32, &sc32)
			_ = api.message_iter_append_basic(&it, DBUS_TYPE_INT32, &ec32)
		case "GetNSelections":
			has_ed := h.text_edit.focused && h.text_edit.active_id == el.info.id && dagda.has_selection(&h.text_edit.session)
			_, _, has_ls := label_sel_range_for(h, el.info.id)
			n: i32 = (has_ed || has_ls) ? 1 : 0
			_ = api.message_iter_append_basic(&it, DBUS_TYPE_INT32, &n)
		case "GetSelection":
			args: DBus_Message_Iter
			sn: i32
			if api.message_iter_init(msg, &args) != 0 { api.message_iter_get_basic(&args, &sn) }
			sc, ec: i32
			if sn == 0 && h.text_edit.focused && h.text_edit.active_id == el.info.id && dagda.has_selection(&h.text_edit.session) {
				sb, eb := dagda.selection_bounds(&h.text_edit.session)
				sc, ec = i32(a11y_linux_byte_to_char(h, el, sb)), i32(a11y_linux_byte_to_char(h, el, eb))
			} else if sn == 0 {
				if sb, eb, has_ls := label_sel_range_for(h, el.info.id); has_ls {
					sc, ec = i32(a11y_linux_byte_to_char(h, el, sb)), i32(a11y_linux_byte_to_char(h, el, eb))
				}
			}
			_ = api.message_iter_append_basic(&it, DBUS_TYPE_INT32, &sc)
			_ = api.message_iter_append_basic(&it, DBUS_TYPE_INT32, &ec)
		case "SetCaretOffset":
			args: DBus_Message_Iter
			off, ok_off := dbus_read_i32(api, &args, api.message_iter_init(msg, &args) != 0)
			char_len := a11y_linux_char_count(h, el)
			if !ok_off || api.message_iter_next(&args) != 0 || int(off) < 0 || int(off) > char_len {
				api.message_unref(reply)
				reply = a11y_invalid_args(api, msg, "SetCaretOffset requires (i) within [0, characterCount]")
				return .HANDLED
			}
			ok_s: DBus_Bool = 0
			if .Editable in resolved.states && a11y_focus_element(h, el.info.id) {
				dagda.set_caret(&h.text_edit.session, el.text, a11y_linux_char_to_byte(h, el, int(off)), false)
				h.needs_redraw = true
				a11y_sync(h)
				ok_s = 1
			}
			_ = api.message_iter_append_basic(&it, DBUS_TYPE_BOOLEAN, &ok_s)
		case "AddSelection":
			args: DBus_Message_Iter
			sc, ok1 := dbus_read_i32(api, &args, api.message_iter_init(msg, &args) != 0)
			ec, ok2 := dbus_read_i32(api, &args, ok1 && api.message_iter_next(&args) != 0)
			char_len := a11y_linux_char_count(h, el)
			if !ok1 || !ok2 || api.message_iter_next(&args) != 0 || int(sc) < 0 || int(ec) < int(sc) || int(ec) > char_len {
				api.message_unref(reply)
				reply = a11y_invalid_args(api, msg, "AddSelection requires (ii) within [0, characterCount]")
				return .HANDLED
			}
			ok_s: DBus_Bool = 0
			if .Editable in resolved.states && a11y_focus_element(h, el.info.id) {
				h.text_edit.session.anchor = a11y_linux_char_to_byte(h, el, int(sc))
				h.text_edit.session.caret = a11y_linux_char_to_byte(h, el, int(ec))
				h.needs_redraw = true
				a11y_sync(h)
				ok_s = 1
			} else if .Selectable_Text in resolved.states {
				ab := a11y_char_to_grapheme_byte_offset(el.text, int(sc))
				cb := a11y_char_to_grapheme_byte_offset(el.text, int(ec))
				if host_apply_label_selection(h, el.info.id, ab, el.info.id, cb) == .Ok {
					ok_s = 1
				}
			}
			_ = api.message_iter_append_basic(&it, DBUS_TYPE_BOOLEAN, &ok_s)
		case "SetSelection":
			args: DBus_Message_Iter
			sn, ok1 := dbus_read_i32(api, &args, api.message_iter_init(msg, &args) != 0)
			sc, ok2 := dbus_read_i32(api, &args, ok1 && api.message_iter_next(&args) != 0)
			ec, ok3 := dbus_read_i32(api, &args, ok2 && api.message_iter_next(&args) != 0)
			char_len := a11y_linux_char_count(h, el)
			if !ok1 || !ok2 || !ok3 || api.message_iter_next(&args) != 0 || int(sc) < 0 || int(ec) < int(sc) || int(ec) > char_len {
				api.message_unref(reply)
				reply = a11y_invalid_args(api, msg, "SetSelection requires (iii) with valid offsets")
				return .HANDLED
			}
			ok_s: DBus_Bool = 0
			if sn == 0 && .Editable in resolved.states && a11y_focus_element(h, el.info.id) {
				h.text_edit.session.anchor = a11y_linux_char_to_byte(h, el, int(sc))
				h.text_edit.session.caret = a11y_linux_char_to_byte(h, el, int(ec))
				h.needs_redraw = true
				a11y_sync(h)
				ok_s = 1
			} else if sn == 0 && .Selectable_Text in resolved.states {
				ab := a11y_char_to_grapheme_byte_offset(el.text, int(sc))
				cb := a11y_char_to_grapheme_byte_offset(el.text, int(ec))
				if host_apply_label_selection(h, el.info.id, ab, el.info.id, cb) == .Ok {
					ok_s = 1
				}
			}
			_ = api.message_iter_append_basic(&it, DBUS_TYPE_BOOLEAN, &ok_s)
		case "RemoveSelection":
			args: DBus_Message_Iter
			sn, ok1 := dbus_read_i32(api, &args, api.message_iter_init(msg, &args) != 0)
			if !ok1 || api.message_iter_next(&args) != 0 {
				api.message_unref(reply)
				reply = a11y_invalid_args(api, msg, "RemoveSelection requires (i)")
				return .HANDLED
			}
			ok_r: DBus_Bool = 0
			if sn == 0 && h.text_edit.focused && h.text_edit.active_id == el.info.id {
				h.text_edit.session.anchor = h.text_edit.session.caret
				h.needs_redraw = true
				a11y_sync(h)
				ok_r = 1
			} else if sn == 0 && h.label_sel.active {
				if _, _, has_ls := label_sel_range_for(h, el.info.id); has_ls {
					_ = label_sel_clear(&h.label_sel)
					h.needs_redraw = true
					a11y_sync(h)
					ok_r = 1
				}
			}
			_ = api.message_iter_append_basic(&it, DBUS_TYPE_BOOLEAN, &ok_r)
		case:
			api.message_unref(reply)
			reply = api.message_new_error(msg, "org.freedesktop.DBus.Error.UnknownMethod", "Unknown Text method")
		}
		return .HANDLED
	}

	// org.a11y.atspi.EditableText
	if iface == "org.a11y.atspi.EditableText" && node_kind == .Element && .Editable in resolved.states {
		reply = api.message_new_method_return(msg)
		if reply == nil { return .HANDLED }
		it: DBus_Message_Iter
		api.message_iter_init_append(reply, &it)
		char_len := a11y_linux_char_count(h, el)
		switch member {
		case "SetTextContents":
			args: DBus_Message_Iter
			new_text, ok1 := dbus_read_string(api, &args, api.message_iter_init(msg, &args) != 0)
			if !ok1 || api.message_iter_next(&args) != 0 {
				api.message_unref(reply)
				reply = a11y_invalid_args(api, msg, "SetTextContents requires (s)")
				return .HANDLED
			}
			ok_e: DBus_Bool = a11y_apply_text_replace(h, el.info.id, 0, char_len, new_text) ? 1 : 0
			_ = api.message_iter_append_basic(&it, DBUS_TYPE_BOOLEAN, &ok_e)
		case "InsertText":
			args: DBus_Message_Iter
			pos_c, ok1 := dbus_read_i32(api, &args, api.message_iter_init(msg, &args) != 0)
			ins_text, ok2 := dbus_read_string(api, &args, ok1 && api.message_iter_next(&args) != 0)
			_, ok3 := dbus_read_i32(api, &args, ok2 && api.message_iter_next(&args) != 0)
			if !ok1 || !ok2 || !ok3 || api.message_iter_next(&args) != 0 || int(pos_c) < 0 || int(pos_c) > char_len {
				api.message_unref(reply)
				reply = a11y_invalid_args(api, msg, "InsertText requires (isi) with position in [0, characterCount]")
				return .HANDLED
			}
			ok_e: DBus_Bool = a11y_apply_text_replace(h, el.info.id, int(pos_c), int(pos_c), ins_text) ? 1 : 0
			_ = api.message_iter_append_basic(&it, DBUS_TYPE_BOOLEAN, &ok_e)
		case "DeleteText":
			args: DBus_Message_Iter
			sc, ok1 := dbus_read_i32(api, &args, api.message_iter_init(msg, &args) != 0)
			ec, ok2 := dbus_read_i32(api, &args, ok1 && api.message_iter_next(&args) != 0)
			if !ok1 || !ok2 || api.message_iter_next(&args) != 0 || int(sc) < 0 || int(ec) < int(sc) || int(ec) > char_len {
				api.message_unref(reply)
				reply = a11y_invalid_args(api, msg, "DeleteText requires (ii) within [0, characterCount]")
				return .HANDLED
			}
			ok_e: DBus_Bool = a11y_apply_text_replace(h, el.info.id, int(sc), int(ec), "") ? 1 : 0
			_ = api.message_iter_append_basic(&it, DBUS_TYPE_BOOLEAN, &ok_e)
		case:
			api.message_unref(reply)
			reply = api.message_new_error(msg, "org.freedesktop.DBus.Error.UnknownMethod", "Unknown EditableText method")
		}
		return .HANDLED
	}

	reply = api.message_new_error(msg, "org.freedesktop.DBus.Error.UnknownMethod", "Unsupported interface or method")
	return .HANDLED
}

@(private = "file")
atspi_snapshot_destroy :: proc(snapshot: ^Atspi_Snapshot) {
	for el in snapshot.elements { delete(el.name); delete(el.text) }
	delete(snapshot.elements)
	delete(snapshot.element_index)
	atspi_tree_destroy(&snapshot.tree)
	snapshot^ = {}
}

@(private = "package")
a11y_snapshot_capture :: proc(h: ^Host, previous: ^Atspi_Snapshot = nil) -> bool {
	next: Atspi_Snapshot
	defer atspi_snapshot_destroy(&next)
	if !atspi_tree_build(&next.tree, h.frame, h.app.accessibility_nodes) { return false }
	for el in h.frame.elements {
		if !a11y_is_exposed_element(el) { continue }
		pos := next.tree.positions[Atspi_Ref{el.info.id, .Element}]
		node: Accessibility_Node
		if i, ok := next.tree.declarations[el.info.id]; ok { node = h.app.accessibility_nodes[i] }
		editable := text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, el.info.id)
		name := a11y_effective_name(el, node, editable, dagda.is_masked_field(h.frame, el.info.id))
		name_s, nerr := strings.clone(name)
		if nerr != nil || len(name_s) != len(name) {
			delete(name_s)
			return false
		}
		m_buf: [192]u8
		vis_t, vis_own, _ := a11y_linux_element_text(h, el, m_buf[:])
		vis_len := len(vis_t)
		text_s, terr := strings.clone(vis_t)
		if vis_own { delete(vis_t) }
		if terr != nil || len(text_s) != vis_len {
			delete(name_s)
			delete(text_s)
			return false
		}
		prev_len := len(next.elements)
		_, aerr := append(&next.elements, A11y_Element_Snapshot{id = el.info.id, parent = pos.parent, sibling_index = pos.sibling, name = name_s, text = text_s, disabled = el.disabled})
		if aerr != nil || len(next.elements) != prev_len + 1 {
			delete(name_s)
			delete(text_s)
			return false
		}
		if _, err := map_insert(&next.element_index, el.info.id, prev_len); err != nil {
			return false
		}
	}

	h.a11y.snapshot, next = next, h.a11y.snapshot
	if previous != nil { previous^, next = next, {} }
	h.a11y.synced_frame_gen = h.frame_gen
	h.a11y.synced_once = true
	return true
}

@(private = "file")
a11y_snapshot_record_focus :: proc(h: ^Host) {
	if h.text_edit.focused {
		h.a11y.has_focused = true
		h.a11y.focused_id = h.text_edit.active_id
		if el, found := dagda.find(h.frame, h.text_edit.active_id); found {
			h.a11y.has_caret = true
			h.a11y.caret_id = h.text_edit.active_id
			h.a11y.caret_byte = h.text_edit.session.caret
			h.a11y.anchor_byte = h.text_edit.session.anchor
			h.a11y.caret_char = a11y_linux_byte_to_char(h, el, h.text_edit.session.caret)
			sb, eb := dagda.selection_bounds(&h.text_edit.session)
			h.a11y.sel_start_char = a11y_linux_byte_to_char(h, el, sb)
			h.a11y.sel_end_char = a11y_linux_byte_to_char(h, el, eb)
		}
	} else if h.focus.has_focus {
		h.a11y.has_focused = true
		h.a11y.focused_id = h.focus.focused_id
		h.a11y.has_caret = false
	} else {
		h.a11y.has_focused = false
		h.a11y.has_caret = false
	}
	h.a11y.synced_menu_kind = h.menu.kind
	h.a11y.synced_menu_idx = h.menu.menu_index
	h.a11y.synced_menu_hl = h.menu.has_highlighted
	h.a11y.synced_menu_hlid = h.menu.highlighted_id
}

@(private = "package")
a11y_init :: proc(h: ^Host) {
	h.a11y.ctx = context
	if disabled, found := os.lookup_env("NO_AT_BRIDGE", context.allocator); found {
		is_dis := disabled == "1"
		delete(disabled)
		if is_dis { return }
	}
	if !dbus_load_api(&h.a11y.api) { return }
	api := &h.a11y.api
	addr, ok := dbus_discover_a11y_address(api)
	if !ok { a11y_destroy(h); return }
	defer delete(addr)

	caddr, addr_err := strings.clone_to_cstring(addr)
	if addr_err != nil || caddr == nil { a11y_destroy(h); return }
	defer delete(caddr)

	err: DBus_Error
	api.error_init(&err)
	conn := api.connection_open_private(caddr, &err)
	if conn == nil || api.error_is_set(&err) != 0 {
		api.error_free(&err)
		if conn != nil { api.connection_close(conn); api.connection_unref(conn) }
		a11y_destroy(h)
		return
	}
	api.connection_set_exit_on_disconnect(conn, 0)
	if api.bus_register(conn, &err) == 0 || api.error_is_set(&err) != 0 {
		api.error_free(&err)
		api.connection_close(conn); api.connection_unref(conn)
		a11y_destroy(h)
		return
	}
	api.error_free(&err)

	cunique := api.bus_get_unique_name(conn)
	if cunique == nil {
		api.connection_close(conn); api.connection_unref(conn)
		a11y_destroy(h)
		return
	}
	h.a11y.conn = conn
	uname, uerr := strings.clone(string(cunique))
	if uerr != nil || len(uname) != len(string(cunique)) {
		delete(uname)
		a11y_destroy(h)
		return
	}
	h.a11y.unique_name = uname
	h.a11y.active = true
	h.a11y.window_active = a11y_window_is_focused(h)
	if api.connection_add_filter(conn, a11y_handle_dbus_message, h, nil) == 0 {
		a11y_destroy(h)
		return
	}

	call := api.message_new_method_call("org.a11y.atspi.Registry", ATSPI_PATH_ROOT, "org.a11y.atspi.Socket", "Embed")
	if call == nil { a11y_destroy(h); return }
	it: DBus_Message_Iter
	api.message_iter_init_append(call, &it)
	a11y_append_ref(api, &it, h.a11y.unique_name, ATSPI_PATH_ROOT)

	api.error_init(&err)
	reply := api.connection_send_with_reply_and_block(conn, call, 250, &err)
	api.message_unref(call)
	if reply == nil || api.error_is_set(&err) != 0 {
		api.error_free(&err)
		if reply != nil { api.message_unref(reply) }
		a11y_destroy(h)
		return
	}
	api.error_free(&err)
	defer api.message_unref(reply)

	rit: DBus_Message_Iter
	if api.message_iter_init(reply, &rit) != 0 && api.message_iter_get_arg_type(&rit) == DBUS_TYPE_STRUCT {
		sub: DBus_Message_Iter
		api.message_iter_recurse(&rit, &sub)
		cbus, cpath: cstring
		if api.message_iter_get_arg_type(&sub) == DBUS_TYPE_STRING {
			api.message_iter_get_basic(&sub, &cbus)
			if api.message_iter_next(&sub) != 0 && api.message_iter_get_arg_type(&sub) == DBUS_TYPE_OBJECT_PATH {
				api.message_iter_get_basic(&sub, &cpath)
				if cbus != nil {
					db, dberr := strings.clone(string(cbus))
					if dberr != nil || len(db) != len(string(cbus)) { delete(db); a11y_destroy(h); return }
					h.a11y.desktop_bus = db
				}
				if cpath != nil {
					dp, dperr := strings.clone(string(cpath))
					if dperr != nil || len(dp) != len(string(cpath)) { delete(dp); a11y_destroy(h); return }
					h.a11y.desktop_path = dp
				}
			}
		}
	}

	if !a11y_snapshot_capture(h) {
		a11y_destroy(h)
		return
	}
	a11y_snapshot_record_focus(h)
	if h.a11y.window_active {
		wt := len(h.app.title) > 0 ? h.app.title : "Dagda"
		a11y_emit_signal(h, ATSPI_PATH_WINDOW, "org.a11y.atspi.Event.Window", "Activate", "", 0, 0, .String, v_str = wt)
		a11y_emit_signal(h, ATSPI_PATH_WINDOW, "org.a11y.atspi.Event.Object", "StateChanged", "active", 1, 0, .Int32)
	}
}

@(private = "package")
a11y_destroy :: proc(h: ^Host) {
	if h.a11y.conn != nil {
		api := &h.a11y.api
		if h.a11y.active && h.a11y.window_active {
			wt := len(h.app.title) > 0 ? h.app.title : "Dagda"
			a11y_emit_signal(h, ATSPI_PATH_WINDOW, "org.a11y.atspi.Event.Window", "Deactivate", "", 0, 0, .String, v_str = wt)
		}
		api.connection_remove_filter(h.a11y.conn, a11y_handle_dbus_message, h)
		api.connection_close(h.a11y.conn)
		api.connection_unref(h.a11y.conn)
		h.a11y.conn = nil
	}
	if h.a11y.api.lib != nil {
		_ = dynlib.unload_library(h.a11y.api.lib)
		h.a11y.api = {}
	}
	atspi_snapshot_destroy(&h.a11y.snapshot)
	delete(h.a11y.unique_name)
	delete(h.a11y.desktop_bus)
	delete(h.a11y.desktop_path)
	h.a11y = {}
}

// a11y_needs_fast_poll reports whether the host must wake every 16 ms for
// the adapter. This adapter receives requests off the host thread and polls for them on every pass.
@(private = "package")
a11y_needs_fast_poll :: proc(h: ^Host) -> bool {
	_, has_fd := a11y_wait_fd(h)
	return h.a11y.active && !has_fd
}

// a11y_wait_fd is the accessibility bus socket. The loop waits on it
// (through the driver waker) instead of polling the bus every 16 ms: a11y_poll
// reads and dispatches everything already received, so the next message
// makes the socket readable.
@(private = "package")
a11y_wait_fd :: proc(h: ^Host) -> (fd: i32, ok: bool) {
	if !h.a11y.active || h.a11y.conn == nil || h.a11y.api.connection_get_unix_fd == nil {
		return -1, false
	}
	if h.a11y.api.connection_get_unix_fd(h.a11y.conn, &fd) == 0 || fd < 0 {
		return -1, false
	}
	return fd, true
}

// a11y_is_wake_event: only the macOS adapter posts wake events.
@(private = "package")
a11y_is_wake_event :: proc(h: ^Host, ev: ^sdl.Event) -> bool {
	_, _ = h, ev
	return false
}

@(private = "package")
a11y_poll :: proc(h: ^Host) {
	if !h.a11y.active || h.a11y.conn == nil { return }
	api := &h.a11y.api
	_ = api.connection_read_write(h.a11y.conn, 0)
	for api.connection_dispatch(h.a11y.conn) == .DATA_REMAINS {}
}

@(private = "package")
a11y_sync :: proc(h: ^Host) {
	if !h.a11y.active { return }

	// Fast O(1) dirty check: check generation, window focus, focus ID, menu,
	// and raw byte caret/anchor BEFORE scanning h.frame or converting UTF-8
	// byte offsets to codepoints.
	cur_win_active := a11y_window_is_focused(h)
	cur_has_focus := h.text_edit.focused || h.focus.has_focus
	cur_focus_id := h.text_edit.focused ? h.text_edit.active_id : h.focus.focused_id

	frame_dirty := !h.a11y.synced_once || h.a11y.synced_frame_gen != h.frame_gen
	win_dirty := h.a11y.window_active != cur_win_active
	focus_dirty := h.a11y.has_focused != cur_has_focus || (cur_has_focus && h.a11y.focused_id != cur_focus_id)
	menu_dirty := h.a11y.synced_menu_kind != h.menu.kind || h.a11y.synced_menu_idx != h.menu.menu_index ||
	              h.a11y.synced_menu_hl != h.menu.has_highlighted || h.a11y.synced_menu_hlid != h.menu.highlighted_id
	text_pos_dirty := h.text_edit.focused && (!h.a11y.has_caret || h.a11y.caret_id != h.text_edit.active_id ||
	                  h.a11y.caret_byte != h.text_edit.session.caret || h.a11y.anchor_byte != h.text_edit.session.anchor)
	ls_dirty := h.a11y.ls_active != h.label_sel.active ||
	            (h.label_sel.active && (h.a11y.ls_anchor_id != h.label_sel.anchor.id ||
	                                    h.a11y.ls_anchor_byte != h.label_sel.anchor.offset ||
	                                    h.a11y.ls_focus_id != h.label_sel.focus.id ||
	                                    h.a11y.ls_focus_byte != h.label_sel.focus.offset))

	if !frame_dirty && !win_dirty && !focus_dirty && !menu_dirty && !text_pos_dirty && !ls_dirty {
		return
	}

	cur_has_caret := false
	cur_caret_id: dagda.Object_Id
	cur_cc, cur_ss, cur_se: int
	if h.text_edit.focused && (frame_dirty || focus_dirty || text_pos_dirty) {
		if el, found := dagda.find(h.frame, h.text_edit.active_id); found {
			h.a11y.caret_conversions += 1
			cur_has_caret = true
			cur_caret_id = el.info.id
			cur_cc = a11y_linux_byte_to_char(h, el, h.text_edit.session.caret)
			sb, eb := dagda.selection_bounds(&h.text_edit.session)
			cur_ss = a11y_linux_byte_to_char(h, el, sb)
			cur_se = a11y_linux_byte_to_char(h, el, eb)
		}
	}

	caret_dirty := cur_has_caret && (!h.a11y.has_caret || h.a11y.caret_id != cur_caret_id || h.a11y.caret_char != cur_cc)
	sel_dirty := cur_has_caret && ((h.a11y.has_caret && h.a11y.caret_id == cur_caret_id && (h.a11y.sel_start_char != h.a11y.sel_end_char)) || cur_ss != cur_se) &&
	             (!h.a11y.has_caret || h.a11y.caret_id != cur_caret_id || h.a11y.sel_start_char != cur_ss || h.a11y.sel_end_char != cur_se)

	if win_dirty {
		h.a11y.window_active = cur_win_active
		wt := len(h.app.title) > 0 ? h.app.title : "Dagda"
		if cur_win_active {
			a11y_emit_signal(h, ATSPI_PATH_WINDOW, "org.a11y.atspi.Event.Window", "Activate", "", 0, 0, .String, v_str = wt)
			a11y_emit_signal(h, ATSPI_PATH_WINDOW, "org.a11y.atspi.Event.Object", "StateChanged", "active", 1, 0, .Int32)
		} else {
			a11y_emit_signal(h, ATSPI_PATH_WINDOW, "org.a11y.atspi.Event.Window", "Deactivate", "", 0, 0, .String, v_str = wt)
			a11y_emit_signal(h, ATSPI_PATH_WINDOW, "org.a11y.atspi.Event.Object", "StateChanged", "active", 0, 0, .Int32)
		}
	}

	if frame_dirty {
		h.a11y.sync_scans += 1
		old: Atspi_Snapshot
		defer atspi_snapshot_destroy(&old)
		if !a11y_snapshot_capture(h, &old) {
			a11y_destroy(h)
			return
		}
		for old_el in old.elements {
			if old_el.id not_in h.a11y.element_index {
				pbuf: [64]u8
				parent_buf: [64]u8
				parent_path := ATSPI_PATH_WINDOW
				if p, has := old_el.parent.?; has { parent_path = a11y_element_path(p, parent_buf[:]) }
				a11y_emit_signal(h, parent_path, "org.a11y.atspi.Event.Object", "ChildrenChanged", "remove", i32(old_el.sibling_index), 0, .Ref,
					v_ref_bus = h.a11y.unique_name, v_ref_path = a11y_element_path(old_el.id, pbuf[:]))
			}
		}

		for next in h.a11y.elements {
			pbuf: [64]u8
			path := a11y_element_path(next.id, pbuf[:])
			prev_idx, existed := old.element_index[next.id]
			if !existed {
				parent_buf: [64]u8
				parent_path := ATSPI_PATH_WINDOW
				if p, has := next.parent.?; has {
					parent_path = a11y_element_path(p, parent_buf[:])
				}
				a11y_emit_signal(h, parent_path, "org.a11y.atspi.Event.Object", "ChildrenChanged", "add", i32(next.sibling_index), 0, .Ref,
					v_ref_bus = h.a11y.unique_name, v_ref_path = path)
			} else {
				prev := old.elements[prev_idx]
				if prev.name != next.name {
					a11y_emit_signal(h, path, "org.a11y.atspi.Event.Object", "PropertyChange", "accessible-name", 0, 0, .String, v_str = next.name)
				}
				if prev.disabled != next.disabled {
					on := next.disabled ? i32(0) : 1
					a11y_emit_signal(h, path, "org.a11y.atspi.Event.Object", "StateChanged", "enabled", on, 0, .Int32)
					a11y_emit_signal(h, path, "org.a11y.atspi.Event.Object", "StateChanged", "sensitive", on, 0, .Int32)
				}
				if prev.text != next.text && h.frame.elements[h.a11y.tree.positions[Atspi_Ref{next.id, .Element}].frame_index].kind == .Label {
					diff := a11y_text_diff(prev.text, next.text)
					if diff.has_delete {
						a11y_emit_signal(h, path, "org.a11y.atspi.Event.Object", "TextChanged", "delete", i32(diff.del_start_char), i32(diff.del_len_char), .String, v_str = diff.del_text)
					}
					if diff.has_insert {
						a11y_emit_signal(h, path, "org.a11y.atspi.Event.Object", "TextChanged", "insert", i32(diff.ins_start_char), i32(diff.ins_len_char), .String, v_str = diff.ins_text)
					}
				}
			}
		}
	}

	if focus_dirty {
		if h.a11y.has_focused {
			pbuf: [64]u8
			a11y_emit_signal(h, a11y_element_path(h.a11y.focused_id, pbuf[:]), "org.a11y.atspi.Event.Object", "StateChanged", "focused", 0, 0, .Int32)
		}
		if cur_has_focus {
			pbuf: [64]u8
			path := a11y_element_path(cur_focus_id, pbuf[:])
			a11y_emit_signal(h, path, "org.a11y.atspi.Event.Object", "StateChanged", "focused", 1, 0, .Int32)
			a11y_emit_signal(h, path, "org.a11y.atspi.Event.Focus", "Focus", "", 0, 0, .Int32)
		}
	}

	if cur_has_caret {
		pbuf: [64]u8
		path := a11y_element_path(cur_caret_id, pbuf[:])
		if caret_dirty {
			a11y_emit_signal(h, path, "org.a11y.atspi.Event.Object", "TextCaretMoved", "", i32(cur_cc), 0, .Int32)
		}
		if sel_dirty {
			a11y_emit_signal(h, path, "org.a11y.atspi.Event.Object", "TextSelectionChanged", "", 0, 0, .Int32)
		}
	}
	if ls_dirty {
		if h.label_sel.active {
			pbuf: [64]u8
			a11y_emit_signal(h, a11y_element_path(h.label_sel.focus.id, pbuf[:]), "org.a11y.atspi.Event.Object", "TextSelectionChanged", "", 0, 0, .Int32)
		} else if h.a11y.ls_active {
			pbuf: [64]u8
			a11y_emit_signal(h, a11y_element_path(h.a11y.ls_focus_id, pbuf[:]), "org.a11y.atspi.Event.Object", "TextSelectionChanged", "", 0, 0, .Int32)
		}
		h.a11y.ls_active = h.label_sel.active
		h.a11y.ls_anchor_id = h.label_sel.anchor.id
		h.a11y.ls_anchor_byte = h.label_sel.anchor.offset
		h.a11y.ls_focus_id = h.label_sel.focus.id
		h.a11y.ls_focus_byte = h.label_sel.focus.offset
	}

	a11y_snapshot_record_focus(h)
}
