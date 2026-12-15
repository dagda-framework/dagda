#+build linux
package sdlhost

import "base:runtime"
import "core:c"
import "core:dynlib"
import "core:os"
import "core:path/filepath"
import "core:strings"
import sdl "vendor:sdl3"

// Linux desktop notifications (org.freedesktop.Notifications) and launcher
// unread badge (com.canonical.Unity.LauncherEntry) over runtime-loaded
// libdbus-1.so.3 (#348). Zero extra compile-time -dev dependencies.

@(private = "file")
Notif_DBus_Bool :: u32

@(private = "file")
Notif_DBus_Bus_Type :: enum c.int {
	SESSION = 0,
	SYSTEM  = 1,
	STARTER = 2,
}

@(private = "file")
Notif_DBus_Handler_Result :: enum c.int {
	HANDLED         = 0,
	NOT_YET_HANDLED = 1,
	NEED_MEMORY     = 2,
}

@(private = "file")
Notif_DBus_Dispatch_Status :: enum c.int {
	DATA_REMAINS = 0,
	COMPLETE     = 1,
	NEED_MEMORY  = 2,
}

@(private = "file")
NOTIF_DBUS_MESSAGE_TYPE_SIGNAL :: c.int(4)
@(private = "file")
NOTIF_DBUS_TYPE_BOOLEAN    :: c.int('b')
@(private = "file")
NOTIF_DBUS_TYPE_INT32      :: c.int('i')
@(private = "file")
NOTIF_DBUS_TYPE_UINT32     :: c.int('u')
@(private = "file")
NOTIF_DBUS_TYPE_INT64      :: c.int('x')
@(private = "file")
NOTIF_DBUS_TYPE_STRING     :: c.int('s')
@(private = "file")
NOTIF_DBUS_TYPE_ARRAY      :: c.int('a')
@(private = "file")
NOTIF_DBUS_TYPE_VARIANT    :: c.int('v')
@(private = "file")
NOTIF_DBUS_TYPE_DICT_ENTRY :: c.int('e')

@(private = "file")
Notif_DBus_Error :: struct {
	name:     cstring,
	message:  cstring,
	dummy:    u32,
	padding1: rawptr,
}

@(private = "file")
Notif_DBus_Iter :: struct {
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
Notif_DBus_Filter_Proc :: #type proc "c" (conn: rawptr, msg: rawptr, user_data: rawptr) -> Notif_DBus_Handler_Result

@(private = "file")
Notif_DBus_API :: struct {
	lib:                                  dynlib.Library,
	error_init:                           proc "c" (err: ^Notif_DBus_Error),
	error_free:                           proc "c" (err: ^Notif_DBus_Error),
	error_is_set:                         proc "c" (err: ^Notif_DBus_Error) -> Notif_DBus_Bool,
	bus_get_private:                      proc "c" (bus_type: Notif_DBus_Bus_Type, err: ^Notif_DBus_Error) -> rawptr,
	bus_add_match:                        proc "c" (conn: rawptr, rule: cstring, err: ^Notif_DBus_Error),
	connection_set_exit_on_disconnect:    proc "c" (conn: rawptr, exit_on_disconnect: Notif_DBus_Bool),
	connection_close:                     proc "c" (conn: rawptr),
	connection_unref:                     proc "c" (conn: rawptr),
	connection_flush:                     proc "c" (conn: rawptr),
	connection_read_write:                proc "c" (conn: rawptr, timeout_ms: c.int) -> Notif_DBus_Bool,
	connection_dispatch:                  proc "c" (conn: rawptr) -> Notif_DBus_Dispatch_Status,
	connection_send:                      proc "c" (conn: rawptr, msg: rawptr, serial: ^u32) -> Notif_DBus_Bool,
	connection_send_with_reply_and_block: proc "c" (conn: rawptr, msg: rawptr, timeout_ms: c.int, err: ^Notif_DBus_Error) -> rawptr,
	connection_add_filter:                proc "c" (conn: rawptr, fn: Notif_DBus_Filter_Proc, user_data: rawptr, free_fn: rawptr) -> Notif_DBus_Bool,
	connection_remove_filter:             proc "c" (conn: rawptr, fn: Notif_DBus_Filter_Proc, user_data: rawptr),
	message_new_method_call:              proc "c" (dest: cstring, path: cstring, iface: cstring, method: cstring) -> rawptr,
	message_new_signal:                   proc "c" (path: cstring, iface: cstring, name: cstring) -> rawptr,
	message_unref:                        proc "c" (msg: rawptr),
	message_get_type:                     proc "c" (msg: rawptr) -> c.int,
	message_get_interface:                proc "c" (msg: rawptr) -> cstring,
	message_get_member:                   proc "c" (msg: rawptr) -> cstring,
	message_iter_init:                    proc "c" (msg: rawptr, iter: ^Notif_DBus_Iter) -> Notif_DBus_Bool,
	message_iter_init_append:             proc "c" (msg: rawptr, iter: ^Notif_DBus_Iter),
	message_iter_get_arg_type:            proc "c" (iter: ^Notif_DBus_Iter) -> c.int,
	message_iter_get_basic:               proc "c" (iter: ^Notif_DBus_Iter, value: rawptr),
	message_iter_next:                    proc "c" (iter: ^Notif_DBus_Iter) -> Notif_DBus_Bool,
	message_iter_append_basic:            proc "c" (iter: ^Notif_DBus_Iter, type_code: c.int, value: rawptr) -> Notif_DBus_Bool,
	message_iter_open_container:          proc "c" (iter: ^Notif_DBus_Iter, type_code: c.int, sig: cstring, sub: ^Notif_DBus_Iter) -> Notif_DBus_Bool,
	message_iter_close_container:         proc "c" (iter: ^Notif_DBus_Iter, sub: ^Notif_DBus_Iter) -> Notif_DBus_Bool,
}

@(private = "file")
Linux_Notif_Mapping :: struct {
	app_id:    string,
	server_id: u32,
}

@(private = "package")
Notification_Platform_State :: struct {
	loaded:         bool,
	connect_failed: bool,
	api:            Notif_DBus_API,
	conn:           rawptr,
	filter_added:   bool,
	badge_set:      bool,
	mappings:       [dynamic]Linux_Notif_Mapping,
	ctx:            runtime.Context,
	host:           ^Host,
}

@(private = "file")
NOTIF_DBUS_TIMEOUT_MS :: c.int(500)

@(private = "file")
notif_dbus_load_api :: proc(api: ^Notif_DBus_API) -> bool {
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
		if !found || ptr == nil {
			return false
		}
		dst^ = T(ptr)
		return true
	}
	ok = true
	ok = ok && load_sym(lib, "dbus_error_init", &api.error_init)
	ok = ok && load_sym(lib, "dbus_error_free", &api.error_free)
	ok = ok && load_sym(lib, "dbus_error_is_set", &api.error_is_set)
	ok = ok && load_sym(lib, "dbus_bus_get_private", &api.bus_get_private)
	ok = ok && load_sym(lib, "dbus_bus_add_match", &api.bus_add_match)
	ok = ok && load_sym(lib, "dbus_connection_set_exit_on_disconnect", &api.connection_set_exit_on_disconnect)
	ok = ok && load_sym(lib, "dbus_connection_close", &api.connection_close)
	ok = ok && load_sym(lib, "dbus_connection_unref", &api.connection_unref)
	ok = ok && load_sym(lib, "dbus_connection_flush", &api.connection_flush)
	ok = ok && load_sym(lib, "dbus_connection_read_write", &api.connection_read_write)
	ok = ok && load_sym(lib, "dbus_connection_dispatch", &api.connection_dispatch)
	ok = ok && load_sym(lib, "dbus_connection_send", &api.connection_send)
	ok = ok && load_sym(lib, "dbus_connection_send_with_reply_and_block", &api.connection_send_with_reply_and_block)
	ok = ok && load_sym(lib, "dbus_connection_add_filter", &api.connection_add_filter)
	ok = ok && load_sym(lib, "dbus_connection_remove_filter", &api.connection_remove_filter)
	ok = ok && load_sym(lib, "dbus_message_new_method_call", &api.message_new_method_call)
	ok = ok && load_sym(lib, "dbus_message_new_signal", &api.message_new_signal)
	ok = ok && load_sym(lib, "dbus_message_unref", &api.message_unref)
	ok = ok && load_sym(lib, "dbus_message_get_type", &api.message_get_type)
	ok = ok && load_sym(lib, "dbus_message_get_interface", &api.message_get_interface)
	ok = ok && load_sym(lib, "dbus_message_get_member", &api.message_get_member)
	ok = ok && load_sym(lib, "dbus_message_iter_init", &api.message_iter_init)
	ok = ok && load_sym(lib, "dbus_message_iter_init_append", &api.message_iter_init_append)
	ok = ok && load_sym(lib, "dbus_message_iter_get_arg_type", &api.message_iter_get_arg_type)
	ok = ok && load_sym(lib, "dbus_message_iter_get_basic", &api.message_iter_get_basic)
	ok = ok && load_sym(lib, "dbus_message_iter_next", &api.message_iter_next)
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
linux_notif_filter :: proc "c" (conn: rawptr, msg: rawptr, user_data: rawptr) -> Notif_DBus_Handler_Result {
	_ = conn
	p := (^Notification_Platform_State)(user_data)
	if p == nil || msg == nil {
		return .NOT_YET_HANDLED
	}
	context = p.ctx
	api := &p.api
	if api.message_get_type(msg) != NOTIF_DBUS_MESSAGE_TYPE_SIGNAL {
		return .NOT_YET_HANDLED
	}
	iface_c := api.message_get_interface(msg)
	member_c := api.message_get_member(msg)
	if iface_c == nil || member_c == nil {
		return .NOT_YET_HANDLED
	}
	if string(iface_c) != "org.freedesktop.Notifications" {
		return .NOT_YET_HANDLED
	}
	member := string(member_c)
	if member == "ActionInvoked" {
		iter: Notif_DBus_Iter
		if api.message_iter_init(msg, &iter) != 0 && api.message_iter_get_arg_type(&iter) == NOTIF_DBUS_TYPE_UINT32 {
			sid: u32
			api.message_iter_get_basic(&iter, &sid)
			for &m, i in p.mappings {
				if m.server_id == sid {
					if p.host != nil && p.host.notifications.inbox != nil {
						notification_inbox_push_activation(p.host.notifications.inbox, m.app_id)
					}
					delete(m.app_id)
					ordered_remove(&p.mappings, i)
					break
				}
			}
		}
		return .NOT_YET_HANDLED
	}
	if member == "NotificationClosed" {
		iter: Notif_DBus_Iter
		if api.message_iter_init(msg, &iter) != 0 && api.message_iter_get_arg_type(&iter) == NOTIF_DBUS_TYPE_UINT32 {
			sid: u32
			api.message_iter_get_basic(&iter, &sid)
			for &m, i in p.mappings {
				if m.server_id == sid {
					delete(m.app_id)
					ordered_remove(&p.mappings, i)
					break
				}
			}
		}
		return .NOT_YET_HANDLED
	}
	return .NOT_YET_HANDLED
}

@(private = "file")
linux_notif_ensure_bus :: proc(h: ^Host) -> bool {
	p := &h.notifications.platform
	if p.conn != nil {
		return true
	}
	if p.connect_failed {
		return false
	}
	if !p.loaded {
		if !notif_dbus_load_api(&p.api) {
			p.connect_failed = true
			return false
		}
		p.loaded = true
	}
	err: Notif_DBus_Error
	p.api.error_init(&err)
	defer p.api.error_free(&err)

	conn := p.api.bus_get_private(.SESSION, &err)
	if conn == nil || p.api.error_is_set(&err) != 0 {
		if conn != nil {
			p.api.connection_close(conn)
			p.api.connection_unref(conn)
		}
		p.connect_failed = true
		return false
	}
	p.api.connection_set_exit_on_disconnect(conn, 0)
	p.conn = conn
	p.ctx = context
	p.host = h
	_ = notification_ensure_inbox(h)

	if p.api.connection_add_filter(conn, linux_notif_filter, p, nil) != 0 {
		p.filter_added = true
	}
	p.api.bus_add_match(conn, "type='signal',interface='org.freedesktop.Notifications',member='ActionInvoked'", &err)
	if p.api.error_is_set(&err) != 0 {
		p.api.error_free(&err)
		p.api.error_init(&err)
	}
	p.api.bus_add_match(conn, "type='signal',interface='org.freedesktop.Notifications',member='NotificationClosed'", &err)
	p.api.connection_flush(conn)
	return true
}

@(private = "file")
linux_append_dict_string_variant :: proc(api: ^Notif_DBus_API, dict_iter: ^Notif_DBus_Iter, key: cstring, val: cstring) -> bool {
	entry, variant: Notif_DBus_Iter
	if api.message_iter_open_container(dict_iter, NOTIF_DBUS_TYPE_DICT_ENTRY, nil, &entry) == 0 {
		return false
	}
	k := key
	if api.message_iter_append_basic(&entry, NOTIF_DBUS_TYPE_STRING, &k) == 0 {
		return false
	}
	if api.message_iter_open_container(&entry, NOTIF_DBUS_TYPE_VARIANT, "s", &variant) == 0 {
		return false
	}
	v := val
	if api.message_iter_append_basic(&variant, NOTIF_DBUS_TYPE_STRING, &v) == 0 {
		return false
	}
	if api.message_iter_close_container(&entry, &variant) == 0 {
		return false
	}
	return api.message_iter_close_container(dict_iter, &entry) != 0
}

@(private = "file")
linux_append_dict_i64_variant :: proc(api: ^Notif_DBus_API, dict_iter: ^Notif_DBus_Iter, key: cstring, val: i64) -> bool {
	entry, variant: Notif_DBus_Iter
	if api.message_iter_open_container(dict_iter, NOTIF_DBUS_TYPE_DICT_ENTRY, nil, &entry) == 0 {
		return false
	}
	k := key
	if api.message_iter_append_basic(&entry, NOTIF_DBUS_TYPE_STRING, &k) == 0 {
		return false
	}
	if api.message_iter_open_container(&entry, NOTIF_DBUS_TYPE_VARIANT, "x", &variant) == 0 {
		return false
	}
	v := val
	if api.message_iter_append_basic(&variant, NOTIF_DBUS_TYPE_INT64, &v) == 0 {
		return false
	}
	if api.message_iter_close_container(&entry, &variant) == 0 {
		return false
	}
	return api.message_iter_close_container(dict_iter, &entry) != 0
}

@(private = "file")
linux_append_dict_bool_variant :: proc(api: ^Notif_DBus_API, dict_iter: ^Notif_DBus_Iter, key: cstring, val: bool) -> bool {
	entry, variant: Notif_DBus_Iter
	if api.message_iter_open_container(dict_iter, NOTIF_DBUS_TYPE_DICT_ENTRY, nil, &entry) == 0 {
		return false
	}
	k := key
	if api.message_iter_append_basic(&entry, NOTIF_DBUS_TYPE_STRING, &k) == 0 {
		return false
	}
	if api.message_iter_open_container(&entry, NOTIF_DBUS_TYPE_VARIANT, "b", &variant) == 0 {
		return false
	}
	v: Notif_DBus_Bool = val ? 1 : 0
	if api.message_iter_append_basic(&variant, NOTIF_DBUS_TYPE_BOOLEAN, &v) == 0 {
		return false
	}
	if api.message_iter_close_container(&entry, &variant) == 0 {
		return false
	}
	return api.message_iter_close_container(dict_iter, &entry) != 0
}

@(private = "file")
linux_desktop_entry_id :: proc(allocator := context.temp_allocator) -> string {
	if prop := sdl.GetAppMetadataProperty(sdl.PROP_APP_METADATA_IDENTIFIER_STRING); prop != nil {
		s := string(prop)
		if len(s) > 0 {
			return strings.clone(s, allocator)
		}
	}
	if env_id, ok := os.lookup_env("SDL_APP_ID", allocator); ok {
		if len(env_id) > 0 {
			return env_id
		}
		delete(env_id, allocator)
	}
	if len(os.args) > 0 && len(os.args[0]) > 0 {
		base := filepath.base(os.args[0])
		if len(base) > 0 {
			return strings.clone(base, allocator)
		}
	}
	return ""
}

@(private = "package")
notification_platform_request_permission :: proc(h: ^Host) -> Notification_Error {
	if !linux_notif_ensure_bus(h) {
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
	if !linux_notif_ensure_bus(h) {
		return .Unavailable
	}
	p := &h.notifications.platform
	api := &p.api

	msg := api.message_new_method_call(
		"org.freedesktop.Notifications",
		"/org/freedesktop/Notifications",
		"org.freedesktop.Notifications",
		"Notify",
	)
	if msg == nil {
		return .Failed
	}
	defer api.message_unref(msg)

	replaces_id: u32 = 0
	for m in p.mappings {
		if m.app_id == n.id {
			replaces_id = m.server_id
			break
		}
	}

	app_name_c := strings.clone_to_cstring(len(h.app.title) > 0 ? h.app.title : "Dagda", context.temp_allocator)
	app_icon_c := cstring("")
	summary_c := strings.clone_to_cstring(n.title, context.temp_allocator)
	body_c := strings.clone_to_cstring(n.body, context.temp_allocator)

	iter: Notif_DBus_Iter
	api.message_iter_init_append(msg, &iter)
	if api.message_iter_append_basic(&iter, NOTIF_DBUS_TYPE_STRING, &app_name_c) == 0 ||
	   api.message_iter_append_basic(&iter, NOTIF_DBUS_TYPE_UINT32, &replaces_id) == 0 ||
	   api.message_iter_append_basic(&iter, NOTIF_DBUS_TYPE_STRING, &app_icon_c) == 0 ||
	   api.message_iter_append_basic(&iter, NOTIF_DBUS_TYPE_STRING, &summary_c) == 0 ||
	   api.message_iter_append_basic(&iter, NOTIF_DBUS_TYPE_STRING, &body_c) == 0 {
		return .Failed
	}

	// actions: ["default", "Open"] so clicking the notification emits ActionInvoked.
	actions_iter: Notif_DBus_Iter
	if api.message_iter_open_container(&iter, NOTIF_DBUS_TYPE_ARRAY, "s", &actions_iter) == 0 {
		return .Failed
	}
	act_key := cstring("default")
	act_lbl := cstring("Open")
	if api.message_iter_append_basic(&actions_iter, NOTIF_DBUS_TYPE_STRING, &act_key) == 0 ||
	   api.message_iter_append_basic(&actions_iter, NOTIF_DBUS_TYPE_STRING, &act_lbl) == 0 ||
	   api.message_iter_close_container(&iter, &actions_iter) == 0 {
		return .Failed
	}

	// hints: a{sv}
	hints_iter: Notif_DBus_Iter
	if api.message_iter_open_container(&iter, NOTIF_DBUS_TYPE_ARRAY, "{sv}", &hints_iter) == 0 {
		return .Failed
	}
	if len(n.image_path) > 0 {
		img_c := strings.clone_to_cstring(n.image_path, context.temp_allocator)
		_ = linux_append_dict_string_variant(api, &hints_iter, "image-path", img_c)
	}
	if desk := linux_desktop_entry_id(context.temp_allocator); len(desk) > 0 {
		desk_c := strings.clone_to_cstring(desk, context.temp_allocator)
		_ = linux_append_dict_string_variant(api, &hints_iter, "desktop-entry", desk_c)
	}
	if api.message_iter_close_container(&iter, &hints_iter) == 0 {
		return .Failed
	}

	expire_timeout := i32(-1)
	if api.message_iter_append_basic(&iter, NOTIF_DBUS_TYPE_INT32, &expire_timeout) == 0 {
		return .Failed
	}

	err: Notif_DBus_Error
	api.error_init(&err)
	defer api.error_free(&err)

	reply := api.connection_send_with_reply_and_block(p.conn, msg, NOTIF_DBUS_TIMEOUT_MS, &err)
	if reply == nil || api.error_is_set(&err) != 0 {
		if reply != nil {
			api.message_unref(reply)
		}
		return .Unavailable
	}
	defer api.message_unref(reply)

	server_id: u32 = 0
	r_iter: Notif_DBus_Iter
	if api.message_iter_init(reply, &r_iter) != 0 && api.message_iter_get_arg_type(&r_iter) == NOTIF_DBUS_TYPE_UINT32 {
		api.message_iter_get_basic(&r_iter, &server_id)
	}
	if server_id != 0 {
		updated := false
		for &m in p.mappings {
			if m.app_id == n.id {
				m.server_id = server_id
				updated = true
				break
			}
		}
		if !updated {
			if id_c, cerr := strings.clone(n.id); cerr == nil {
				append(&p.mappings, Linux_Notif_Mapping{app_id = id_c, server_id = server_id})
			}
		}
	}
	h.notifications.permission = .Granted
	return .None
}

@(private = "package")
notification_platform_withdraw :: proc(h: ^Host, id: string) {
	p := &h.notifications.platform
	if p.conn == nil {
		return
	}
	server_id: u32 = 0
	for &m, i in p.mappings {
		if m.app_id == id {
			server_id = m.server_id
			delete(m.app_id)
			ordered_remove(&p.mappings, i)
			break
		}
	}
	if server_id == 0 {
		return
	}
	api := &p.api
	msg := api.message_new_method_call(
		"org.freedesktop.Notifications",
		"/org/freedesktop/Notifications",
		"org.freedesktop.Notifications",
		"CloseNotification",
	)
	if msg == nil {
		return
	}
	defer api.message_unref(msg)
	iter: Notif_DBus_Iter
	api.message_iter_init_append(msg, &iter)
	if api.message_iter_append_basic(&iter, NOTIF_DBUS_TYPE_UINT32, &server_id) != 0 {
		_ = api.connection_send(p.conn, msg, nil)
		api.connection_flush(p.conn)
	}
}

@(private = "package")
notification_platform_set_badge :: proc(h: ^Host, badge: Unread_Badge) -> bool {
	if !linux_notif_ensure_bus(h) {
		return false
	}
	p := &h.notifications.platform
	api := &p.api

	desk := linux_desktop_entry_id(context.temp_allocator)
	if len(desk) == 0 {
		return false
	}
	uri: string
	if strings.has_suffix(desk, ".desktop") {
		uri = strings.concatenate({"application://", desk}, context.temp_allocator)
	} else {
		uri = strings.concatenate({"application://", desk, ".desktop"}, context.temp_allocator)
	}
	uri_c := strings.clone_to_cstring(uri, context.temp_allocator)

	sig := api.message_new_signal("/dev/dagda/launcher", "com.canonical.Unity.LauncherEntry", "Update")
	if sig == nil {
		return false
	}
	defer api.message_unref(sig)

	iter, dict_iter: Notif_DBus_Iter
	api.message_iter_init_append(sig, &iter)
	if api.message_iter_append_basic(&iter, NOTIF_DBUS_TYPE_STRING, &uri_c) == 0 {
		return false
	}
	if api.message_iter_open_container(&iter, NOTIF_DBUS_TYPE_ARRAY, "{sv}", &dict_iter) == 0 {
		return false
	}

	count_val: i64 = 0
	count_vis := false
	urgent := false
	switch badge.kind {
	case .None:
		p.badge_set = false
	case .Count:
		count_val = i64(badge.count)
		count_vis = badge.count > 0
		p.badge_set = count_vis
	case .Dot:
		urgent = true
		p.badge_set = true
	}

	ok := linux_append_dict_i64_variant(api, &dict_iter, "count", count_val)
	ok = ok && linux_append_dict_bool_variant(api, &dict_iter, "count-visible", count_vis)
	ok = ok && linux_append_dict_bool_variant(api, &dict_iter, "urgent", urgent)
	ok = ok && api.message_iter_close_container(&iter, &dict_iter) != 0
	if !ok {
		return false
	}
	sent := api.connection_send(p.conn, sig, nil) != 0
	if sent {
		api.connection_flush(p.conn)
	}
	return sent
}

@(private = "package")
notification_platform_poll :: proc(h: ^Host) {
	p := &h.notifications.platform
	if p.conn == nil {
		return
	}
	api := &p.api
	_ = api.connection_read_write(p.conn, 0)
	for api.connection_dispatch(p.conn) == .DATA_REMAINS {}
}

@(private = "package")
notification_platform_destroy :: proc(h: ^Host) {
	p := &h.notifications.platform
	if p.conn != nil {
		if p.badge_set {
			_ = notification_platform_set_badge(h, {kind = .None})
		}
		if p.filter_added {
			p.api.connection_remove_filter(p.conn, linux_notif_filter, p)
			p.filter_added = false
		}
		p.api.connection_close(p.conn)
		p.api.connection_unref(p.conn)
		p.conn = nil
	}
	for m in p.mappings {
		delete(m.app_id)
	}
	delete(p.mappings)
	p.mappings = nil
	if p.loaded && p.api.lib != nil {
		_ = dynlib.unload_library(p.api.lib)
	}
	p^ = {}
}
