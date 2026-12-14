#+build linux
package sdlhost

import "core:c"
import "core:dynlib"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import "core:unicode/utf8"

// Linux Secret Service over D-Bus credential store backend (#351).
//
// Speaks the Freedesktop Secret Service API (org.freedesktop.secrets) over the
// D-Bus session bus using system libdbus-1.so.3 loaded via core:dynlib (zero
// compile-time -dev packages required). Each call uses its own private D-Bus
// connection so concurrent worker-thread calls do not share connection state.
// Returns .Unavailable when libdbus, the session bus, org.freedesktop.secrets,
// or the default collection is not running or reachable. Never logs or traces
// secret material.

@(private = "file") CRED_DBUS_BUS_SESSION          :: c.int(0)
@(private = "file") CRED_DBUS_MESSAGE_TYPE_SIGNAL  :: c.int(4)
@(private = "file") CRED_DBUS_TYPE_BYTE            :: c.int('y')
@(private = "file") CRED_DBUS_TYPE_BOOLEAN         :: c.int('b')
@(private = "file") CRED_DBUS_TYPE_STRING          :: c.int('s')
@(private = "file") CRED_DBUS_TYPE_OBJECT_PATH     :: c.int('o')
@(private = "file") CRED_DBUS_TYPE_ARRAY           :: c.int('a')
@(private = "file") CRED_DBUS_TYPE_VARIANT         :: c.int('v')
@(private = "file") CRED_DBUS_TYPE_STRUCT          :: c.int('r')
@(private = "file") CRED_DBUS_TYPE_DICT_ENTRY      :: c.int('e')

@(private = "file") CRED_DBUS_TIMEOUT_MS           :: c.int(5000)
@(private = "file") CRED_PROMPT_TIMEOUT_MS         :: i64(60_000)

@(private = "file") SS_BUS_NAME                    :: cstring("org.freedesktop.secrets")
@(private = "file") SS_SERVICE_PATH                :: cstring("/org/freedesktop/secrets")
@(private = "file") SS_SERVICE_IFACE               :: cstring("org.freedesktop.Secret.Service")
@(private = "file") SS_COLLECTION_IFACE            :: cstring("org.freedesktop.Secret.Collection")
@(private = "file") SS_ITEM_IFACE                  :: cstring("org.freedesktop.Secret.Item")
@(private = "file") SS_SESSION_IFACE               :: cstring("org.freedesktop.Secret.Session")
@(private = "file") SS_PROMPT_IFACE                :: cstring("org.freedesktop.Secret.Prompt")

@(private = "file")
Cred_DBus_Bool :: u32

@(private = "file")
Cred_DBus_Error :: struct {
	name:     cstring,
	message:  cstring,
	dummy:    u32,
	padding1: rawptr,
}

@(private = "file")
Cred_DBus_Iter :: struct {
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
Cred_DBus_API :: struct {
	loaded:                               bool,
	ok:                                   bool,
	lib:                                  dynlib.Library,
	threads_init_default:                 proc "c" () -> Cred_DBus_Bool,
	error_init:                           proc "c" (err: ^Cred_DBus_Error),
	error_free:                           proc "c" (err: ^Cred_DBus_Error),
	error_is_set:                         proc "c" (err: ^Cred_DBus_Error) -> Cred_DBus_Bool,
	bus_get_private:                      proc "c" (bus_type: c.int, err: ^Cred_DBus_Error) -> rawptr,
	connection_open_private:              proc "c" (address: cstring, err: ^Cred_DBus_Error) -> rawptr,
	bus_register:                         proc "c" (conn: rawptr, err: ^Cred_DBus_Error) -> Cred_DBus_Bool,
	bus_add_match:                        proc "c" (conn: rawptr, rule: cstring, err: ^Cred_DBus_Error),
	bus_remove_match:                     proc "c" (conn: rawptr, rule: cstring, err: ^Cred_DBus_Error),
	connection_set_exit_on_disconnect:    proc "c" (conn: rawptr, exit_on_disconnect: Cred_DBus_Bool),
	connection_close:                     proc "c" (conn: rawptr),
	connection_unref:                     proc "c" (conn: rawptr),
	connection_send_with_reply_and_block: proc "c" (conn: rawptr, msg: rawptr, timeout_ms: c.int, err: ^Cred_DBus_Error) -> rawptr,
	connection_read_write:                proc "c" (conn: rawptr, timeout_ms: c.int) -> Cred_DBus_Bool,
	connection_pop_message:               proc "c" (conn: rawptr) -> rawptr,
	message_new_method_call:              proc "c" (dest: cstring, path: cstring, iface: cstring, method: cstring) -> rawptr,
	message_unref:                        proc "c" (msg: rawptr),
	message_get_type:                     proc "c" (msg: rawptr) -> c.int,
	message_get_path:                     proc "c" (msg: rawptr) -> cstring,
	message_get_interface:                proc "c" (msg: rawptr) -> cstring,
	message_get_member:                   proc "c" (msg: rawptr) -> cstring,
	message_iter_init:                    proc "c" (msg: rawptr, iter: ^Cred_DBus_Iter) -> Cred_DBus_Bool,
	message_iter_init_append:             proc "c" (msg: rawptr, iter: ^Cred_DBus_Iter),
	message_iter_get_arg_type:            proc "c" (iter: ^Cred_DBus_Iter) -> c.int,
	message_iter_get_element_type:        proc "c" (iter: ^Cred_DBus_Iter) -> c.int,
	message_iter_get_basic:               proc "c" (iter: ^Cred_DBus_Iter, value: rawptr),
	message_iter_get_fixed_array:         proc "c" (iter: ^Cred_DBus_Iter, value: rawptr, n_elements: ^c.int),
	message_iter_next:                    proc "c" (iter: ^Cred_DBus_Iter) -> Cred_DBus_Bool,
	message_iter_recurse:                 proc "c" (iter: ^Cred_DBus_Iter, sub: ^Cred_DBus_Iter),
	message_iter_append_basic:            proc "c" (iter: ^Cred_DBus_Iter, type_code: c.int, value: rawptr) -> Cred_DBus_Bool,
	message_iter_append_fixed_array:      proc "c" (iter: ^Cred_DBus_Iter, element_type: c.int, value: rawptr, n_elements: c.int) -> Cred_DBus_Bool,
	message_iter_open_container:          proc "c" (iter: ^Cred_DBus_Iter, type_code: c.int, sig: cstring, sub: ^Cred_DBus_Iter) -> Cred_DBus_Bool,
	message_iter_close_container:         proc "c" (iter: ^Cred_DBus_Iter, sub: ^Cred_DBus_Iter) -> Cred_DBus_Bool,
}

@(private = "file")
cred_dbus_mu: sync.Mutex

@(private = "file")
cred_dbus_api: Cred_DBus_API

@(private = "file")
cred_dbus_get_api :: proc() -> (^Cred_DBus_API, bool) {
	sync.mutex_lock(&cred_dbus_mu)
	defer sync.mutex_unlock(&cred_dbus_mu)
	if cred_dbus_api.loaded {
		return &cred_dbus_api, cred_dbus_api.ok
	}
	cred_dbus_api.loaded = true

	lib, found_lib := dynlib.load_library("libdbus-1.so.3")
	if !found_lib {
		lib, found_lib = dynlib.load_library("libdbus-1.so")
		if !found_lib {
			return nil, false
		}
	}

	load_sym :: proc(lib: dynlib.Library, name: string, dst: ^$T) -> bool {
		ptr, found := dynlib.symbol_address(lib, name)
		if !found || ptr == nil {
			return false
		}
		dst^ = T(ptr)
		return true
	}

	api := &cred_dbus_api
	api.lib = lib
	_ = load_sym(lib, "dbus_threads_init_default", &api.threads_init_default)

	ok := true
	ok = ok && load_sym(lib, "dbus_error_init", &api.error_init)
	ok = ok && load_sym(lib, "dbus_error_free", &api.error_free)
	ok = ok && load_sym(lib, "dbus_error_is_set", &api.error_is_set)
	ok = ok && load_sym(lib, "dbus_bus_get_private", &api.bus_get_private)
	ok = ok && load_sym(lib, "dbus_connection_open_private", &api.connection_open_private)
	ok = ok && load_sym(lib, "dbus_bus_register", &api.bus_register)
	ok = ok && load_sym(lib, "dbus_bus_add_match", &api.bus_add_match)
	ok = ok && load_sym(lib, "dbus_bus_remove_match", &api.bus_remove_match)
	ok = ok && load_sym(lib, "dbus_connection_set_exit_on_disconnect", &api.connection_set_exit_on_disconnect)
	ok = ok && load_sym(lib, "dbus_connection_close", &api.connection_close)
	ok = ok && load_sym(lib, "dbus_connection_unref", &api.connection_unref)
	ok = ok && load_sym(lib, "dbus_connection_send_with_reply_and_block", &api.connection_send_with_reply_and_block)
	ok = ok && load_sym(lib, "dbus_connection_read_write", &api.connection_read_write)
	ok = ok && load_sym(lib, "dbus_connection_pop_message", &api.connection_pop_message)
	ok = ok && load_sym(lib, "dbus_message_new_method_call", &api.message_new_method_call)
	ok = ok && load_sym(lib, "dbus_message_unref", &api.message_unref)
	ok = ok && load_sym(lib, "dbus_message_get_type", &api.message_get_type)
	ok = ok && load_sym(lib, "dbus_message_get_path", &api.message_get_path)
	ok = ok && load_sym(lib, "dbus_message_get_interface", &api.message_get_interface)
	ok = ok && load_sym(lib, "dbus_message_get_member", &api.message_get_member)
	ok = ok && load_sym(lib, "dbus_message_iter_init", &api.message_iter_init)
	ok = ok && load_sym(lib, "dbus_message_iter_init_append", &api.message_iter_init_append)
	ok = ok && load_sym(lib, "dbus_message_iter_get_arg_type", &api.message_iter_get_arg_type)
	ok = ok && load_sym(lib, "dbus_message_iter_get_element_type", &api.message_iter_get_element_type)
	ok = ok && load_sym(lib, "dbus_message_iter_get_basic", &api.message_iter_get_basic)
	ok = ok && load_sym(lib, "dbus_message_iter_get_fixed_array", &api.message_iter_get_fixed_array)
	ok = ok && load_sym(lib, "dbus_message_iter_next", &api.message_iter_next)
	ok = ok && load_sym(lib, "dbus_message_iter_recurse", &api.message_iter_recurse)
	ok = ok && load_sym(lib, "dbus_message_iter_append_basic", &api.message_iter_append_basic)
	ok = ok && load_sym(lib, "dbus_message_iter_append_fixed_array", &api.message_iter_append_fixed_array)
	ok = ok && load_sym(lib, "dbus_message_iter_open_container", &api.message_iter_open_container)
	ok = ok && load_sym(lib, "dbus_message_iter_close_container", &api.message_iter_close_container)
	if !ok {
		_ = dynlib.unload_library(lib)
		api^ = {loaded = true, ok = false}
		return nil, false
	}
	if api.threads_init_default != nil {
		_ = api.threads_init_default()
	}
	api.ok = true
	return api, true
}

@(private = "package")
linux_credential_map_dbus_error :: proc(name: string) -> Credential_Error {
	if len(name) == 0 {
		return .Failed
	}
	if strings.has_prefix(name, "org.freedesktop.DBus.Error.Spawn.") {
		return .Unavailable
	}
	switch name {
	case "org.freedesktop.DBus.Error.ServiceUnknown",
	     "org.freedesktop.DBus.Error.NameHasNoOwner",
	     "org.freedesktop.DBus.Error.NoServer",
	     "org.freedesktop.DBus.Error.FileNotFound",
	     "org.freedesktop.DBus.Error.Disconnected",
	     "org.freedesktop.DBus.Error.NotSupported",
	     "org.freedesktop.DBus.Error.BadAddress":
		return .Unavailable
	case "org.freedesktop.Secret.Error.IsLocked":
		return .Locked
	case "org.freedesktop.Secret.Error.NoSuchObject",
	     "org.freedesktop.DBus.Error.UnknownObject":
		return .Not_Found
	case "org.freedesktop.DBus.Error.AccessDenied",
	     "org.freedesktop.DBus.Error.AuthFailed":
		return .Access_Denied
	case "org.freedesktop.DBus.Error.NoMemory":
		return .Out_Of_Memory
	case "org.freedesktop.DBus.Error.InvalidArgs":
		return .Invalid_Argument
	}
	return .Failed
}

@(private = "file")
ss_error_from_dbus :: proc(api: ^Cred_DBus_API, err: ^Cred_DBus_Error) -> Credential_Error {
	if api.error_is_set(err) == 0 || err.name == nil {
		return .Failed
	}
	return linux_credential_map_dbus_error(string(err.name))
}

@(private = "file")
ss_append_cstr_basic :: proc(api: ^Cred_DBus_API, iter: ^Cred_DBus_Iter, dbus_type: c.int, s: string) -> bool {
	cs, err := strings.clone_to_cstring(s)
	if err != nil || cs == nil {
		delete(cs)
		return false
	}
	defer delete(cs)
	return api.message_iter_append_basic(iter, dbus_type, &cs) != 0
}

@(private = "file")
ss_append_kv_ss :: proc(api: ^Cred_DBus_API, dict: ^Cred_DBus_Iter, key: string, val: string) -> bool {
	entry: Cred_DBus_Iter
	if api.message_iter_open_container(dict, CRED_DBUS_TYPE_DICT_ENTRY, nil, &entry) == 0 {
		return false
	}
	ok := ss_append_cstr_basic(api, &entry, CRED_DBUS_TYPE_STRING, key) &&
	      ss_append_cstr_basic(api, &entry, CRED_DBUS_TYPE_STRING, val)
	if api.message_iter_close_container(dict, &entry) == 0 {
		return false
	}
	return ok
}

@(private = "file")
ss_append_attributes :: proc(api: ^Cred_DBus_API, iter: ^Cred_DBus_Iter, service: string, account: string) -> bool {
	dict: Cred_DBus_Iter
	if api.message_iter_open_container(iter, CRED_DBUS_TYPE_ARRAY, "{ss}", &dict) == 0 {
		return false
	}
	ok := ss_append_kv_ss(api, &dict, "service", service) &&
	      ss_append_kv_ss(api, &dict, "username", account)
	if api.message_iter_close_container(iter, &dict) == 0 {
		return false
	}
	return ok
}

@(private = "file")
ss_open_session_bus :: proc(api: ^Cred_DBus_API) -> (conn: rawptr, err: Credential_Error) {
	derr: Cred_DBus_Error
	api.error_init(&derr)
	defer api.error_free(&derr)

	// Read DBUS_SESSION_BUS_ADDRESS explicitly when set so in-process env
	// changes (such as tests targeting a private or absent bus) bypass
	// libdbus's static session-address cache.
	if env_addr, found := os.lookup_env("DBUS_SESSION_BUS_ADDRESS", context.allocator); found {
		defer delete(env_addr)
		if len(env_addr) == 0 {
			return nil, .Unavailable
		}
		caddr, cerr := strings.clone_to_cstring(env_addr)
		if cerr != nil || caddr == nil {
			delete(caddr)
			return nil, .Out_Of_Memory
		}
		defer delete(caddr)

		c := api.connection_open_private(caddr, &derr)
		if c == nil || api.error_is_set(&derr) != 0 {
			if c != nil {
				api.connection_close(c)
				api.connection_unref(c)
			}
			return nil, .Unavailable
		}
		api.connection_set_exit_on_disconnect(c, 0)
		if api.bus_register(c, &derr) == 0 || api.error_is_set(&derr) != 0 {
			api.connection_close(c)
			api.connection_unref(c)
			return nil, .Unavailable
		}
		return c, .None
	}

	c := api.bus_get_private(CRED_DBUS_BUS_SESSION, &derr)
	if c == nil || api.error_is_set(&derr) != 0 {
		if c != nil {
			api.connection_close(c)
			api.connection_unref(c)
		}
		return nil, .Unavailable
	}
	api.connection_set_exit_on_disconnect(c, 0)
	return c, .None
}

@(private = "file")
ss_connect_and_open_session :: proc(api: ^Cred_DBus_API) -> (conn: rawptr, session_path: string, err: Credential_Error) {
	c, bus_err := ss_open_session_bus(api)
	if bus_err != .None {
		return nil, "", bus_err
	}

	derr: Cred_DBus_Error
	api.error_init(&derr)
	defer api.error_free(&derr)

	call := api.message_new_method_call(SS_BUS_NAME, SS_SERVICE_PATH, SS_SERVICE_IFACE, "OpenSession")
	if call == nil {
		api.connection_close(c)
		api.connection_unref(c)
		return nil, "", .Out_Of_Memory
	}
	defer api.message_unref(call)

	it, v_sub: Cred_DBus_Iter
	api.message_iter_init_append(call, &it)
	alg: cstring = "plain"
	empty_str: cstring = ""
	if api.message_iter_append_basic(&it, CRED_DBUS_TYPE_STRING, &alg) == 0 ||
	   api.message_iter_open_container(&it, CRED_DBUS_TYPE_VARIANT, "s", &v_sub) == 0 ||
	   api.message_iter_append_basic(&v_sub, CRED_DBUS_TYPE_STRING, &empty_str) == 0 ||
	   api.message_iter_close_container(&it, &v_sub) == 0 {
		api.connection_close(c)
		api.connection_unref(c)
		return nil, "", .Out_Of_Memory
	}

	reply := api.connection_send_with_reply_and_block(c, call, CRED_DBUS_TIMEOUT_MS, &derr)
	if reply == nil || api.error_is_set(&derr) != 0 {
		if reply != nil {
			api.message_unref(reply)
		}
		mapped := ss_error_from_dbus(api, &derr)
		api.connection_close(c)
		api.connection_unref(c)
		return nil, "", mapped
	}
	defer api.message_unref(reply)

	// OpenSession returns (output: v, result: o).
	rit: Cred_DBus_Iter
	if api.message_iter_init(reply, &rit) == 0 ||
	   api.message_iter_next(&rit) == 0 ||
	   api.message_iter_get_arg_type(&rit) != CRED_DBUS_TYPE_OBJECT_PATH {
		api.connection_close(c)
		api.connection_unref(c)
		return nil, "", .Failed
	}
	cpath: cstring
	api.message_iter_get_basic(&rit, &cpath)
	if cpath == nil || len(string(cpath)) == 0 {
		api.connection_close(c)
		api.connection_unref(c)
		return nil, "", .Failed
	}
	cloned, cerr := strings.clone(string(cpath))
	if cerr != nil {
		api.connection_close(c)
		api.connection_unref(c)
		return nil, "", .Out_Of_Memory
	}
	return c, cloned, .None
}

@(private = "file")
ss_close_session :: proc(api: ^Cred_DBus_API, conn: rawptr, session_path: string) {
	if conn == nil || len(session_path) == 0 {
		return
	}
	cpath, cerr := strings.clone_to_cstring(session_path)
	if cerr != nil || cpath == nil {
		delete(cpath)
		return
	}
	defer delete(cpath)

	call := api.message_new_method_call(SS_BUS_NAME, cpath, SS_SESSION_IFACE, "Close")
	if call == nil {
		return
	}
	defer api.message_unref(call)

	derr: Cred_DBus_Error
	api.error_init(&derr)
	defer api.error_free(&derr)
	reply := api.connection_send_with_reply_and_block(conn, call, CRED_DBUS_TIMEOUT_MS, &derr)
	if reply != nil {
		api.message_unref(reply)
	}
}

@(private = "file")
ss_read_default_collection :: proc(api: ^Cred_DBus_API, conn: rawptr) -> (path: string, err: Credential_Error) {
	call := api.message_new_method_call(SS_BUS_NAME, SS_SERVICE_PATH, SS_SERVICE_IFACE, "ReadAlias")
	if call == nil {
		return "", .Out_Of_Memory
	}
	defer api.message_unref(call)

	it: Cred_DBus_Iter
	api.message_iter_init_append(call, &it)
	alias: cstring = "default"
	if api.message_iter_append_basic(&it, CRED_DBUS_TYPE_STRING, &alias) == 0 {
		return "", .Out_Of_Memory
	}

	derr: Cred_DBus_Error
	api.error_init(&derr)
	defer api.error_free(&derr)
	reply := api.connection_send_with_reply_and_block(conn, call, CRED_DBUS_TIMEOUT_MS, &derr)
	if reply == nil || api.error_is_set(&derr) != 0 {
		if reply != nil {
			api.message_unref(reply)
		}
		return "", ss_error_from_dbus(api, &derr)
	}
	defer api.message_unref(reply)

	rit: Cred_DBus_Iter
	if api.message_iter_init(reply, &rit) == 0 || api.message_iter_get_arg_type(&rit) != CRED_DBUS_TYPE_OBJECT_PATH {
		return "", .Failed
	}
	cpath: cstring
	api.message_iter_get_basic(&rit, &cpath)
	if cpath == nil {
		return "", .Unavailable
	}
	s := string(cpath)
	if len(s) == 0 || s == "/" {
		return "", .Unavailable
	}
	cloned, cerr := strings.clone(s)
	if cerr != nil {
		return "", .Out_Of_Memory
	}
	return cloned, .None
}

@(private = "file")
ss_run_prompt :: proc(api: ^Cred_DBus_API, conn: rawptr, prompt_path: string) -> Credential_Error {
	if len(prompt_path) == 0 || prompt_path == "/" {
		return .None
	}
	cpath, perr := strings.clone_to_cstring(prompt_path)
	if perr != nil || cpath == nil {
		delete(cpath)
		return .Out_Of_Memory
	}
	defer delete(cpath)

	rule, rerr := strings.concatenate({"type='signal',interface='org.freedesktop.Secret.Prompt',member='Completed',path='", prompt_path, "'"})
	if rerr != nil {
		return .Out_Of_Memory
	}
	defer delete(rule)
	crule, crerr := strings.clone_to_cstring(rule)
	if crerr != nil || crule == nil {
		delete(crule)
		return .Out_Of_Memory
	}
	defer delete(crule)

	derr: Cred_DBus_Error
	api.error_init(&derr)
	defer api.error_free(&derr)

	api.bus_add_match(conn, crule, &derr)
	if api.error_is_set(&derr) != 0 {
		return ss_error_from_dbus(api, &derr)
	}
	defer {
		rm_err: Cred_DBus_Error
		api.error_init(&rm_err)
		api.bus_remove_match(conn, crule, &rm_err)
		api.error_free(&rm_err)
	}

	call := api.message_new_method_call(SS_BUS_NAME, cpath, SS_PROMPT_IFACE, "Prompt")
	if call == nil {
		return .Out_Of_Memory
	}
	defer api.message_unref(call)
	it: Cred_DBus_Iter
	api.message_iter_init_append(call, &it)
	win_id: cstring = ""
	if api.message_iter_append_basic(&it, CRED_DBUS_TYPE_STRING, &win_id) == 0 {
		return .Out_Of_Memory
	}

	reply := api.connection_send_with_reply_and_block(conn, call, CRED_DBUS_TIMEOUT_MS, &derr)
	if reply == nil || api.error_is_set(&derr) != 0 {
		if reply != nil {
			api.message_unref(reply)
		}
		return ss_error_from_dbus(api, &derr)
	}
	api.message_unref(reply)

	start := time.tick_now()
	for {
		elapsed_ms := i64(time.duration_milliseconds(time.tick_since(start)))
		if elapsed_ms >= CRED_PROMPT_TIMEOUT_MS {
			return .Locked
		}
		if api.connection_read_write(conn, 200) == 0 {
			return .Unavailable
		}
		for {
			msg := api.connection_pop_message(conn)
			if msg == nil {
				break
			}
			is_completed := false
			dismissed := false
			if api.message_get_type(msg) == CRED_DBUS_MESSAGE_TYPE_SIGNAL {
				mp := api.message_get_path(msg)
				mi := api.message_get_interface(msg)
				mm := api.message_get_member(msg)
				if mp != nil && mi != nil && mm != nil &&
				   string(mp) == prompt_path &&
				   string(mi) == "org.freedesktop.Secret.Prompt" &&
				   string(mm) == "Completed" {
					is_completed = true
					sit: Cred_DBus_Iter
					if api.message_iter_init(msg, &sit) != 0 && api.message_iter_get_arg_type(&sit) == CRED_DBUS_TYPE_BOOLEAN {
						b: Cred_DBus_Bool
						api.message_iter_get_basic(&sit, &b)
						dismissed = b != 0
					}
				}
			}
			api.message_unref(msg)
			if is_completed {
				return dismissed ? .Access_Denied : .None
			}
		}
	}
}

@(private = "file")
ss_unlock_path :: proc(api: ^Cred_DBus_API, conn: rawptr, obj_path: string) -> Credential_Error {
	call := api.message_new_method_call(SS_BUS_NAME, SS_SERVICE_PATH, SS_SERVICE_IFACE, "Unlock")
	if call == nil {
		return .Out_Of_Memory
	}
	defer api.message_unref(call)

	it, arr: Cred_DBus_Iter
	api.message_iter_init_append(call, &it)
	if api.message_iter_open_container(&it, CRED_DBUS_TYPE_ARRAY, "o", &arr) == 0 {
		return .Out_Of_Memory
	}
	ok := ss_append_cstr_basic(api, &arr, CRED_DBUS_TYPE_OBJECT_PATH, obj_path)
	if api.message_iter_close_container(&it, &arr) == 0 || !ok {
		return .Out_Of_Memory
	}

	derr: Cred_DBus_Error
	api.error_init(&derr)
	defer api.error_free(&derr)
	reply := api.connection_send_with_reply_and_block(conn, call, CRED_DBUS_TIMEOUT_MS, &derr)
	if reply == nil || api.error_is_set(&derr) != 0 {
		if reply != nil {
			api.message_unref(reply)
		}
		return ss_error_from_dbus(api, &derr)
	}
	defer api.message_unref(reply)

	// Unlock returns (unlocked: ao, prompt: o).
	rit: Cred_DBus_Iter
	if api.message_iter_init(reply, &rit) == 0 ||
	   api.message_iter_next(&rit) == 0 ||
	   api.message_iter_get_arg_type(&rit) != CRED_DBUS_TYPE_OBJECT_PATH {
		return .Failed
	}
	cprompt: cstring
	api.message_iter_get_basic(&rit, &cprompt)
	if cprompt != nil && len(string(cprompt)) > 0 && string(cprompt) != "/" {
		return ss_run_prompt(api, conn, string(cprompt))
	}
	return .None
}

@(private = "file")
ss_search_items :: proc(api: ^Cred_DBus_API, conn: rawptr, coll_path: string, service: string, account: string) -> (paths: [dynamic]string, err: Credential_Error) {
	cpath, cerr := strings.clone_to_cstring(coll_path)
	if cerr != nil || cpath == nil {
		delete(cpath)
		return nil, .Out_Of_Memory
	}
	defer delete(cpath)

	call := api.message_new_method_call(SS_BUS_NAME, cpath, SS_COLLECTION_IFACE, "SearchItems")
	if call == nil {
		return nil, .Out_Of_Memory
	}
	defer api.message_unref(call)

	it: Cred_DBus_Iter
	api.message_iter_init_append(call, &it)
	if !ss_append_attributes(api, &it, service, account) {
		return nil, .Out_Of_Memory
	}

	derr: Cred_DBus_Error
	api.error_init(&derr)
	defer api.error_free(&derr)
	reply := api.connection_send_with_reply_and_block(conn, call, CRED_DBUS_TIMEOUT_MS, &derr)
	if reply == nil || api.error_is_set(&derr) != 0 {
		if reply != nil {
			api.message_unref(reply)
		}
		return nil, ss_error_from_dbus(api, &derr)
	}
	defer api.message_unref(reply)

	// Collection.SearchItems returns (results: ao).
	rit: Cred_DBus_Iter
	if api.message_iter_init(reply, &rit) == 0 || api.message_iter_get_arg_type(&rit) != CRED_DBUS_TYPE_ARRAY {
		return nil, .Failed
	}
	arr: Cred_DBus_Iter
	api.message_iter_recurse(&rit, &arr)
	for api.message_iter_get_arg_type(&arr) == CRED_DBUS_TYPE_OBJECT_PATH {
		ip: cstring
		api.message_iter_get_basic(&arr, &ip)
		if ip != nil && len(string(ip)) > 0 {
			cloned, cl_err := strings.clone(string(ip))
			if cl_err != nil {
				for p in paths {
					delete(p)
				}
				delete(paths)
				return nil, .Out_Of_Memory
			}
			if _, aerr := append(&paths, cloned); aerr != nil {
				delete(cloned)
				for p in paths {
					delete(p)
				}
				delete(paths)
				return nil, .Out_Of_Memory
			}
		}
		if api.message_iter_next(&arr) == 0 {
			break
		}
	}
	return paths, .None
}

@(private = "package")
platform_credential_set :: proc(service: string, account: string, secret: string) -> Credential_Error {
	if len(secret) > int(max(c.int)) {
		return .Invalid_Argument
	}
	api, ok := cred_dbus_get_api()
	if !ok {
		return .Unavailable
	}

	conn, session_path, open_err := ss_connect_and_open_session(api)
	if open_err != .None {
		return open_err
	}
	defer {
		ss_close_session(api, conn, session_path)
		delete(session_path)
		api.connection_close(conn)
		api.connection_unref(conn)
	}

	coll_path, coll_err := ss_read_default_collection(api, conn)
	if coll_err != .None {
		return coll_err
	}
	defer delete(coll_path)

	if uerr := ss_unlock_path(api, conn, coll_path); uerr != .None {
		return uerr
	}

	ccoll, ccoll_err := strings.clone_to_cstring(coll_path)
	if ccoll_err != nil || ccoll == nil {
		delete(ccoll)
		return .Out_Of_Memory
	}
	defer delete(ccoll)

	label, lerr := strings.concatenate({service, ": ", account})
	if lerr != nil {
		return .Out_Of_Memory
	}
	defer delete(label)

	call := api.message_new_method_call(SS_BUS_NAME, ccoll, SS_COLLECTION_IFACE, "CreateItem")
	if call == nil {
		return .Out_Of_Memory
	}
	defer api.message_unref(call)

	it: Cred_DBus_Iter
	api.message_iter_init_append(call, &it)

	// 1. properties: a{sv}
	props: Cred_DBus_Iter
	if api.message_iter_open_container(&it, CRED_DBUS_TYPE_ARRAY, "{sv}", &props) == 0 {
		return .Out_Of_Memory
	}
	// Label
	{
		entry, v: Cred_DBus_Iter
		if api.message_iter_open_container(&props, CRED_DBUS_TYPE_DICT_ENTRY, nil, &entry) == 0 {
			_ = api.message_iter_close_container(&it, &props)
			return .Out_Of_Memory
		}
		k_ok := ss_append_cstr_basic(api, &entry, CRED_DBUS_TYPE_STRING, "org.freedesktop.Secret.Item.Label")
		v_ok := k_ok && api.message_iter_open_container(&entry, CRED_DBUS_TYPE_VARIANT, "s", &v) != 0
		if v_ok {
			v_ok = ss_append_cstr_basic(api, &v, CRED_DBUS_TYPE_STRING, label)
			v_ok = api.message_iter_close_container(&entry, &v) != 0 && v_ok
		}
		if api.message_iter_close_container(&props, &entry) == 0 || !v_ok {
			_ = api.message_iter_close_container(&it, &props)
			return .Out_Of_Memory
		}
	}
	// Attributes
	{
		entry, v: Cred_DBus_Iter
		if api.message_iter_open_container(&props, CRED_DBUS_TYPE_DICT_ENTRY, nil, &entry) == 0 {
			_ = api.message_iter_close_container(&it, &props)
			return .Out_Of_Memory
		}
		k_ok := ss_append_cstr_basic(api, &entry, CRED_DBUS_TYPE_STRING, "org.freedesktop.Secret.Item.Attributes")
		v_ok := k_ok && api.message_iter_open_container(&entry, CRED_DBUS_TYPE_VARIANT, "a{ss}", &v) != 0
		if v_ok {
			v_ok = ss_append_attributes(api, &v, service, account)
			v_ok = api.message_iter_close_container(&entry, &v) != 0 && v_ok
		}
		if api.message_iter_close_container(&props, &entry) == 0 || !v_ok {
			_ = api.message_iter_close_container(&it, &props)
			return .Out_Of_Memory
		}
	}
	if api.message_iter_close_container(&it, &props) == 0 {
		return .Out_Of_Memory
	}

	// 2. secret: (oayays)
	st: Cred_DBus_Iter
	if api.message_iter_open_container(&it, CRED_DBUS_TYPE_STRUCT, nil, &st) == 0 {
		return .Out_Of_Memory
	}
	st_ok := ss_append_cstr_basic(api, &st, CRED_DBUS_TYPE_OBJECT_PATH, session_path)
	if st_ok {
		params_arr: Cred_DBus_Iter
		if api.message_iter_open_container(&st, CRED_DBUS_TYPE_ARRAY, "y", &params_arr) != 0 {
			empty_byte: u8 = 0
			empty_ptr: ^u8 = &empty_byte
			st_ok = api.message_iter_append_fixed_array(&params_arr, CRED_DBUS_TYPE_BYTE, &empty_ptr, 0) != 0
			st_ok = api.message_iter_close_container(&st, &params_arr) != 0 && st_ok
		} else {
			st_ok = false
		}
	}
	if st_ok {
		val_arr: Cred_DBus_Iter
		if api.message_iter_open_container(&st, CRED_DBUS_TYPE_ARRAY, "y", &val_arr) != 0 {
			empty_byte: u8 = 0
			sec_ptr: ^u8 = len(secret) > 0 ? raw_data(secret) : &empty_byte
			// libdbus append_fixed_array takes the address of the pointer variable.
			st_ok = api.message_iter_append_fixed_array(&val_arr, CRED_DBUS_TYPE_BYTE, &sec_ptr, c.int(len(secret))) != 0
			st_ok = api.message_iter_close_container(&st, &val_arr) != 0 && st_ok
		} else {
			st_ok = false
		}
	}
	if st_ok {
		ctype: cstring = utf8.valid_string(secret) ? "text/plain; charset=utf8" : "application/octet-stream"
		st_ok = api.message_iter_append_basic(&st, CRED_DBUS_TYPE_STRING, &ctype) != 0
	}
	if api.message_iter_close_container(&it, &st) == 0 || !st_ok {
		return .Out_Of_Memory
	}

	// 3. replace: b = true
	replace_flag := Cred_DBus_Bool(1)
	if api.message_iter_append_basic(&it, CRED_DBUS_TYPE_BOOLEAN, &replace_flag) == 0 {
		return .Out_Of_Memory
	}

	derr: Cred_DBus_Error
	api.error_init(&derr)
	defer api.error_free(&derr)
	reply := api.connection_send_with_reply_and_block(conn, call, CRED_DBUS_TIMEOUT_MS, &derr)
	if reply == nil || api.error_is_set(&derr) != 0 {
		if reply != nil {
			api.message_unref(reply)
		}
		return ss_error_from_dbus(api, &derr)
	}
	defer api.message_unref(reply)

	// CreateItem returns (item: o, prompt: o).
	rit: Cred_DBus_Iter
	if api.message_iter_init(reply, &rit) == 0 ||
	   api.message_iter_next(&rit) == 0 ||
	   api.message_iter_get_arg_type(&rit) != CRED_DBUS_TYPE_OBJECT_PATH {
		return .Failed
	}
	cprompt: cstring
	api.message_iter_get_basic(&rit, &cprompt)
	if cprompt != nil && len(string(cprompt)) > 0 && string(cprompt) != "/" {
		return ss_run_prompt(api, conn, string(cprompt))
	}
	return .None
}

@(private = "package")
platform_credential_get :: proc(service: string, account: string, allocator := context.allocator) -> (secret: string, err: Credential_Error) {
	api, ok := cred_dbus_get_api()
	if !ok {
		return "", .Unavailable
	}

	conn, session_path, open_err := ss_connect_and_open_session(api)
	if open_err != .None {
		return "", open_err
	}
	defer {
		ss_close_session(api, conn, session_path)
		delete(session_path)
		api.connection_close(conn)
		api.connection_unref(conn)
	}

	coll_path, coll_err := ss_read_default_collection(api, conn)
	if coll_err != .None {
		return "", coll_err
	}
	defer delete(coll_path)

	items, search_err := ss_search_items(api, conn, coll_path, service, account)
	if search_err != .None {
		return "", search_err
	}
	defer {
		for p in items {
			delete(p)
		}
		delete(items)
	}
	if len(items) == 0 {
		return "", .Not_Found
	}

	item_path := items[0]
	if uerr := ss_unlock_path(api, conn, item_path); uerr != .None {
		return "", uerr
	}

	citem, ci_err := strings.clone_to_cstring(item_path)
	if ci_err != nil || citem == nil {
		delete(citem)
		return "", .Out_Of_Memory
	}
	defer delete(citem)

	call := api.message_new_method_call(SS_BUS_NAME, citem, SS_ITEM_IFACE, "GetSecret")
	if call == nil {
		return "", .Out_Of_Memory
	}
	defer api.message_unref(call)

	it: Cred_DBus_Iter
	api.message_iter_init_append(call, &it)
	if !ss_append_cstr_basic(api, &it, CRED_DBUS_TYPE_OBJECT_PATH, session_path) {
		return "", .Out_Of_Memory
	}

	derr: Cred_DBus_Error
	api.error_init(&derr)
	defer api.error_free(&derr)
	reply := api.connection_send_with_reply_and_block(conn, call, CRED_DBUS_TIMEOUT_MS, &derr)
	if reply == nil || api.error_is_set(&derr) != 0 {
		if reply != nil {
			api.message_unref(reply)
		}
		return "", ss_error_from_dbus(api, &derr)
	}
	defer api.message_unref(reply)

	// GetSecret returns secret: (session: o, parameters: ay, value: ay, content_type: s).
	rit, st, val_arr: Cred_DBus_Iter
	if api.message_iter_init(reply, &rit) == 0 || api.message_iter_get_arg_type(&rit) != CRED_DBUS_TYPE_STRUCT {
		return "", .Failed
	}
	api.message_iter_recurse(&rit, &st)
	// Skip session (o) and parameters (ay) to reach value (ay).
	if api.message_iter_next(&st) == 0 || api.message_iter_next(&st) == 0 {
		return "", .Failed
	}
	if api.message_iter_get_arg_type(&st) != CRED_DBUS_TYPE_ARRAY ||
	   api.message_iter_get_element_type(&st) != CRED_DBUS_TYPE_BYTE {
		return "", .Failed
	}
	api.message_iter_recurse(&st, &val_arr)

	src: ^u8
	n_elems: c.int
	api.message_iter_get_fixed_array(&val_arr, &src, &n_elems)
	if n_elems < 0 {
		return "", .Failed
	}
	if n_elems == 0 {
		return "", .None
	}
	if src == nil {
		return "", .Failed
	}
	n := int(n_elems)
	buf, alloc_err := make([]u8, n, allocator)
	if alloc_err != nil || len(buf) != n {
		delete(buf, allocator)
		return "", .Out_Of_Memory
	}
	mem.copy(raw_data(buf), src, n)
	return string(buf), .None
}

@(private = "package")
platform_credential_delete :: proc(service: string, account: string) -> Credential_Error {
	api, ok := cred_dbus_get_api()
	if !ok {
		return .Unavailable
	}

	conn, session_path, open_err := ss_connect_and_open_session(api)
	if open_err != .None {
		return open_err
	}
	defer {
		ss_close_session(api, conn, session_path)
		delete(session_path)
		api.connection_close(conn)
		api.connection_unref(conn)
	}

	coll_path, coll_err := ss_read_default_collection(api, conn)
	if coll_err != .None {
		return coll_err
	}
	defer delete(coll_path)

	items, search_err := ss_search_items(api, conn, coll_path, service, account)
	if search_err != .None {
		return search_err
	}
	defer {
		for p in items {
			delete(p)
		}
		delete(items)
	}
	if len(items) == 0 {
		return .Not_Found
	}

	for item_path in items {
		citem, ci_err := strings.clone_to_cstring(item_path)
		if ci_err != nil || citem == nil {
			delete(citem)
			return .Out_Of_Memory
		}
		call := api.message_new_method_call(SS_BUS_NAME, citem, SS_ITEM_IFACE, "Delete")
		delete(citem)
		if call == nil {
			return .Out_Of_Memory
		}
		derr: Cred_DBus_Error
		api.error_init(&derr)
		reply := api.connection_send_with_reply_and_block(conn, call, CRED_DBUS_TIMEOUT_MS, &derr)
		api.message_unref(call)
		if reply == nil || api.error_is_set(&derr) != 0 {
			if reply != nil {
				api.message_unref(reply)
			}
			mapped := ss_error_from_dbus(api, &derr)
			api.error_free(&derr)
			return mapped
		}
		api.error_free(&derr)

		rit: Cred_DBus_Iter
		prompt_err := Credential_Error.None
		if api.message_iter_init(reply, &rit) != 0 && api.message_iter_get_arg_type(&rit) == CRED_DBUS_TYPE_OBJECT_PATH {
			cprompt: cstring
			api.message_iter_get_basic(&rit, &cprompt)
			if cprompt != nil && len(string(cprompt)) > 0 && string(cprompt) != "/" {
				prompt_err = ss_run_prompt(api, conn, string(cprompt))
			}
		}
		api.message_unref(reply)
		if prompt_err != .None {
			return prompt_err
		}
	}
	return .None
}
