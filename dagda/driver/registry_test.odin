#+test
#+build !windows
package driver

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "dagda:dagda"

// The registry tests share DAGDA_RUNTIME_DIR, so they run as one test.
@(test)
test_registry_lifecycle_and_safety :: proc(t: ^testing.T) {
	base, terr := os.make_directory_temp("", "dagda-registry-test-*", context.allocator)
	testing.expect(t, terr == nil)
	defer os.remove_all(base)
	defer delete(base)
	dir, _ := filepath.join({base, "rt"}, context.allocator)
	defer delete(dir)
	saved, had := os.lookup_env_alloc("DAGDA_RUNTIME_DIR", context.allocator)
	defer {
		if had { _ = os.set_env("DAGDA_RUNTIME_DIR", saved) } else { _ = os.unset_env("DAGDA_RUNTIME_DIR") }
		delete(saved)
	}
	_ = os.set_env("DAGDA_RUNTIME_DIR", dir)

	// Created 0700 on first use.
	d, ok := registry_dir(true, context.temp_allocator)
	testing.expect(t, ok && d == dir)
	st: posix.stat_t
	cdir := strings.clone_to_cstring(dir, context.temp_allocator)
	testing.expect(t, posix.lstat(cdir, &st) == .OK && st.st_mode & (posix.S_IRWXG | posix.S_IRWXO) == {})

	me := os.get_pid()
	rec := Registry_Record{pid = me, app = "unit", title = `Ti"tle`, exe = "/x/unit", socket = "/x/unit.sock", started_ms = 42, auth = true}
	testing.expect(t, registry_register(rec))
	path := fmt.tprintf("%s/%d.json", dir, me)
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	testing.expect(t, posix.lstat(cpath, &st) == .OK && st.st_mode & (posix.S_IRWXG | posix.S_IRWXO) == {}, "record is 0600")
	data, _ := os.read_entire_file_from_path(path, context.temp_allocator)
	testing.expect(t, !strings.contains(string(data), "token"))

	list, listed := registry_list(context.temp_allocator)
	testing.expect(t, listed && len(list) == 1)
	if len(list) == 1 {
		got := list[0]
		testing.expect(t, got.pid == me && got.app == "unit" && got.title == `Ti"tle` && got.socket == "/x/unit.sock" && got.started_ms == 42 && got.auth)
	}

	// A record for a dead process is dropped and removed by readers.
	dead := Registry_Record{pid = 0x3ffffff0, app = "gone", socket = "/x/gone.sock"}
	testing.expect(t, !process_alive(dead.pid))
	testing.expect(t, registry_register(dead))
	list, _ = registry_list(context.temp_allocator)
	testing.expect(t, len(list) == 1)
	testing.expect(t, !os.exists(fmt.tprintf("%s/%d.json", dir, dead.pid)))

	// A dead pid's file goes even when it is not a well-formed record.
	ghost := fmt.tprintf("%s/%d.json", dir, 0x3ffffff1)
	_ = os.write_entire_file(ghost, transmute([]u8)string(`{"pid":1073741809,"app":"ghost"}`))
	ghost_tmp := fmt.tprintf("%s/%d.json.tmp", dir, 0x3ffffff2)
	_ = os.write_entire_file(ghost_tmp, transmute([]u8)string("partial"))
	other := fmt.tprintf("%s/notes.json", dir)
	_ = os.write_entire_file(other, transmute([]u8)string("{}"))
	list, _ = registry_list(context.temp_allocator)
	testing.expect(t, len(list) == 1)
	testing.expect(t, !os.exists(ghost) && !os.exists(ghost_tmp), "dead pid files removed")
	testing.expect(t, os.exists(other), "files that are not <pid>.json are left alone")

	// Garbage for a live pid is ignored, not fatal (pid 1 is alive).
	_ = os.write_entire_file(fmt.tprintf("%s/1.json", dir), transmute([]u8)string("{not json"))
	list, _ = registry_list(context.temp_allocator)
	testing.expect(t, len(list) == 1)

	// Unregister only removes our own record for that socket.
	registry_unregister(me, "/x/other.sock")
	testing.expect(t, os.exists(path))
	registry_unregister(me, "/x/unit.sock")
	testing.expect(t, !os.exists(path))

	// --driver's socket path lives in the registry directory.
	sp, sok := registry_socket_path(me, context.temp_allocator)
	testing.expect(t, sok && sp == fmt.tprintf("%s/%d.sock", dir, me))

	// A directory others can read is refused, as is a symlink to a good one.
	_ = posix.chmod(cdir, {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP})
	_, ok = registry_dir(true, context.temp_allocator)
	testing.expect(t, !ok, "group-readable directory refused")
	testing.expect(t, !registry_register(rec))
	_ = posix.chmod(cdir, {.IRUSR, .IWUSR, .IXUSR})
	link, _ := filepath.join({base, "link"}, context.temp_allocator)
	_ = posix.symlink(cdir, strings.clone_to_cstring(link, context.temp_allocator))
	_ = os.set_env("DAGDA_RUNTIME_DIR", link)
	_, ok = registry_dir(true, context.temp_allocator)
	testing.expect(t, !ok, "symlinked directory refused")

	testing.expect(t, app_name_of_exe("/a/b/counter") == "counter")
	testing.expect(t, app_name_of_exe(`C:\a\Counter.EXE`) == "Counter" || ODIN_OS != .Windows)
	_ = dagda.Object_Id(0)
}

@(test)
test_input_scope_fails_closed :: proc(t: ^testing.T) {
	scope, known := required_scope_for_op("input")
	testing.expect(t, known && scope == .Input)
	testing.expect(t, scope_name(.Input) == "input")

	req, ok := parse_request(`{"op":"input","kind":"key","key":"enter"}`)
	testing.expect(t, ok)
	defer request_destroy(&req)
	srv: Server
	srv.policy.enabled = true
	allowed, code := authorize_request(&srv, {}, {.Inspect, .Invoke, .Edit, .Preview, .Capture}, req)
	testing.expect(t, !allowed && code == "Permission_Denied", "Input is not implied by other scopes")
	allowed, _ = authorize_request(&srv, {}, {.Inspect, .Input}, req)
	testing.expect(t, allowed)
	roles := []string{"doc.title"}
	srv.policy.allowed_invoke_roles = roles
	allowed, code = authorize_request(&srv, {}, {.Inspect, .Input}, req)
	testing.expect(t, !allowed && code == "Permission_Denied", "role allowlists refuse input")
	srv.policy.allowed_invoke_roles = nil
	srv.policy.allowed_edit_roles = roles
	allowed, _ = authorize_request(&srv, {}, {.Inspect, .Input}, req)
	testing.expect(t, !allowed)
}
