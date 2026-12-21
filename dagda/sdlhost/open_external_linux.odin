#+build linux
package sdlhost

import "core:c"
import "core:dynlib"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:sys/linux"

// Linux backend for open_url, open_path and reveal_in_file_manager (#433).
//
// Outside a sandbox, xdg-open goes first: it follows the desktop's own
// defaults without the portal's app chooser. Inside Flatpak or Snap, or when
// xdg-open is not installed, the XDG portal goes first (OpenURI for links,
// OpenFile with an O_PATH descriptor for files and folders). Reveal asks the
// file manager over org.freedesktop.FileManager1.ShowItems (Nautilus, Thunar,
// Dolphin, Nemo and others) and falls back to opening the folder.
//
// libdbus-1.so.3 is loaded at run time, as for notifications, so there is no
// build-time D-Bus dependency.

@(private = "file")
OPEN_DBUS_TIMEOUT_MS :: c.int(10_000)

@(private = "file")
Open_DBus_Error :: struct {
	name:     cstring,
	message:  cstring,
	dummy:    u32,
	padding1: rawptr,
}

@(private = "file")
Open_DBus_Iter :: struct {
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
Open_DBus_API :: struct {
	lib:                                  dynlib.Library,
	error_init:                           proc "c" (err: ^Open_DBus_Error),
	error_free:                           proc "c" (err: ^Open_DBus_Error),
	error_is_set:                         proc "c" (err: ^Open_DBus_Error) -> u32,
	bus_get_private:                      proc "c" (bus_type: c.int, err: ^Open_DBus_Error) -> rawptr,
	connection_set_exit_on_disconnect:    proc "c" (conn: rawptr, exit_on_disconnect: u32),
	connection_close:                     proc "c" (conn: rawptr),
	connection_unref:                     proc "c" (conn: rawptr),
	connection_send_with_reply_and_block: proc "c" (conn: rawptr, msg: rawptr, timeout_ms: c.int, err: ^Open_DBus_Error) -> rawptr,
	message_new_method_call:              proc "c" (dest: cstring, path: cstring, iface: cstring, method: cstring) -> rawptr,
	message_unref:                        proc "c" (msg: rawptr),
	message_iter_init_append:             proc "c" (msg: rawptr, iter: ^Open_DBus_Iter),
	message_iter_append_basic:            proc "c" (iter: ^Open_DBus_Iter, type_code: c.int, value: rawptr) -> u32,
	message_iter_open_container:          proc "c" (iter: ^Open_DBus_Iter, type_code: c.int, sig: cstring, sub: ^Open_DBus_Iter) -> u32,
	message_iter_close_container:         proc "c" (iter: ^Open_DBus_Iter, sub: ^Open_DBus_Iter) -> u32,
}

@(private = "file")
g_open_dbus: Open_DBus_API
@(private = "file")
g_open_dbus_ok: bool
@(private = "file")
g_open_dbus_once: sync.Once

@(private = "file")
open_dbus_load :: proc() {
	_, ok := dynlib.initialize_symbols(&g_open_dbus, "libdbus-1.so.3", "dbus_", "lib")
	if !ok {
		if g_open_dbus.lib != nil {
			dynlib.unload_library(g_open_dbus.lib)
		}
		g_open_dbus = {}
		return
	}
	g_open_dbus_ok = true
}

@(private = "file")
open_dbus :: proc() -> ^Open_DBus_API {
	sync.once_do(&g_open_dbus_once, open_dbus_load)
	return &g_open_dbus if g_open_dbus_ok else nil
}

// Arguments appended after the method call is built. Each proc appends its
// own arguments and reports whether libdbus accepted them.
@(private = "file")
Open_DBus_Args :: #type proc(api: ^Open_DBus_API, it: ^Open_DBus_Iter, data: rawptr) -> bool

// open_dbus_call makes one blocking method call on a private session-bus
// connection and reports whether it returned without an error.
@(private = "file")
open_dbus_call :: proc(dest, path, iface, method: cstring, args: Open_DBus_Args, data: rawptr) -> bool {
	api := open_dbus()
	if api == nil {
		return false
	}
	err: Open_DBus_Error
	api.error_init(&err)
	defer api.error_free(&err)
	conn := api.bus_get_private(0 /* SESSION */, &err)
	if conn == nil {
		return false
	}
	api.connection_set_exit_on_disconnect(conn, 0)
	defer {
		api.connection_close(conn)
		api.connection_unref(conn)
	}
	msg := api.message_new_method_call(dest, path, iface, method)
	if msg == nil {
		return false
	}
	defer api.message_unref(msg)
	it: Open_DBus_Iter
	api.message_iter_init_append(msg, &it)
	if !args(api, &it, data) {
		return false
	}
	reply := api.connection_send_with_reply_and_block(conn, msg, OPEN_DBUS_TIMEOUT_MS, &err)
	if reply == nil || api.error_is_set(&err) != 0 {
		if reply != nil {
			api.message_unref(reply)
		}
		return false
	}
	api.message_unref(reply)
	return true
}

@(private = "file")
open_dbus_append_string :: proc(api: ^Open_DBus_API, it: ^Open_DBus_Iter, s: cstring) -> bool {
	v := s
	return api.message_iter_append_basic(it, 's', &v) != 0
}

@(private = "file")
open_dbus_append_empty_options :: proc(api: ^Open_DBus_API, it: ^Open_DBus_Iter) -> bool {
	sub: Open_DBus_Iter
	if api.message_iter_open_container(it, 'a', "{sv}", &sub) == 0 {
		return false
	}
	return api.message_iter_close_container(it, &sub) != 0
}

// OpenURI(s parent_window, s uri, a{sv} options)
@(private = "file")
open_portal_uri :: proc(uri: string) -> bool {
	curi := strings.clone_to_cstring(uri, context.temp_allocator)
	args :: proc(api: ^Open_DBus_API, it: ^Open_DBus_Iter, data: rawptr) -> bool {
		return open_dbus_append_string(api, it, "") &&
			open_dbus_append_string(api, it, cstring(data)) &&
			open_dbus_append_empty_options(api, it)
	}
	return open_dbus_call("org.freedesktop.portal.Desktop", "/org/freedesktop/portal/desktop",
		"org.freedesktop.portal.OpenURI", "OpenURI", args, rawptr(curi))
}

// OpenFile(s parent_window, h fd, a{sv} options). The portal takes an O_PATH
// descriptor for a file or a folder and opens it with its default handler.
@(private = "file")
open_portal_file :: proc(path: string) -> bool {
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	fd, errno := linux.open(cpath, {.PATH, .CLOEXEC})
	if errno != .NONE {
		return false
	}
	defer linux.close(fd)
	fd_val := c.int(fd)
	args :: proc(api: ^Open_DBus_API, it: ^Open_DBus_Iter, data: rawptr) -> bool {
		return open_dbus_append_string(api, it, "") &&
			api.message_iter_append_basic(it, 'h', data) != 0 &&
			open_dbus_append_empty_options(api, it)
	}
	return open_dbus_call("org.freedesktop.portal.Desktop", "/org/freedesktop/portal/desktop",
		"org.freedesktop.portal.OpenURI", "OpenFile", args, &fd_val)
}

// ShowItems(as uris, s startup_id)
@(private = "file")
open_show_items :: proc(path: string) -> bool {
	curi := strings.clone_to_cstring(file_uri_from_path(path, context.temp_allocator), context.temp_allocator)
	args :: proc(api: ^Open_DBus_API, it: ^Open_DBus_Iter, data: rawptr) -> bool {
		sub: Open_DBus_Iter
		if api.message_iter_open_container(it, 'a', "s", &sub) == 0 {
			return false
		}
		if !open_dbus_append_string(api, &sub, cstring(data)) {
			api.message_iter_close_container(it, &sub)
			return false
		}
		return api.message_iter_close_container(it, &sub) != 0 && open_dbus_append_string(api, it, "")
	}
	return open_dbus_call("org.freedesktop.FileManager1", "/org/freedesktop/FileManager1",
		"org.freedesktop.FileManager1", "ShowItems", args, rawptr(curi))
}

@(private = "file")
open_in_sandbox :: proc() -> bool {
	return os.exists("/.flatpak-info") || len(os.get_env("SNAP", context.temp_allocator)) > 0
}

// open_find_on_path returns the absolute path of an executable named name in
// a PATH directory, or "". Unlike os.process_start it never looks in the
// current directory, so a file planted there is never run.
@(private = "file")
open_find_on_path :: proc(name: string) -> string {
	path_env := os.get_env("PATH", context.temp_allocator)
	for dir in strings.split_iterator(&path_env, ":") {
		if len(dir) == 0 || dir[0] != '/' {
			continue
		}
		candidate, _ := filepath.join({dir, name}, context.temp_allocator)
		cpath := strings.clone_to_cstring(candidate, context.temp_allocator)
		if linux.access(cpath, linux.X_OK) == .NONE && !os.is_dir(candidate) {
			return candidate
		}
	}
	return ""
}

// open_xdg runs xdg-open with target as its one argument. ran is false when
// xdg-open is not installed.
@(private = "file")
open_xdg :: proc(target: string) -> (ran: bool, ok: bool) {
	exe := open_find_on_path("xdg-open")
	if exe == "" {
		return false, false
	}
	return true, open_run_command({exe, target})
}

@(private = "file")
open_linux :: proc(target: string, portal: proc(target: string) -> bool) -> bool {
	if !open_in_sandbox() {
		if ran, ok := open_xdg(target); ran {
			return ok
		}
	}
	if portal(target) {
		return true
	}
	_, ok := open_xdg(target)
	return ok
}

@(private = "package")
platform_open_url :: proc(url: string) -> bool {
	return open_linux(url, open_portal_uri)
}

@(private = "package")
platform_open_path :: proc(path: string) -> bool {
	return open_linux(path, open_portal_file)
}

@(private = "package")
platform_reveal :: proc(path: string) -> bool {
	if open_show_items(path) {
		return true
	}
	dir := filepath.dir(path)
	return platform_open_path(dir)
}
