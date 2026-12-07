#+test
package sdlhost

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Tests for GH #155: sdlhost.show_open_dialog / show_save_dialog,
// host-thread callback delivery, cancel vs error distinction, multi-select,
// builder/pending guards, teardown while pending, and driver dialog answers.

@(private = "file")
FD_OPEN_ID :: dagda.Object_Id(10)
@(private = "file")
FD_SAVE_ID :: dagda.Object_Id(11)

@(private = "file")
FD_App :: struct {
	elements:         [2]dagda.Canvas_Element,
	last_kind:        File_Dialog_Kind,
	last_status:      File_Dialog_Status,
	last_filter:      int,
	last_error:       string,
	last_paths:       [dynamic]string,
	callbacks:        int,
	try_in_builder:   bool,
	in_builder_ok:    bool,
	open_allow_many:  bool,
}

@(private = "file")
fd_app_destroy :: proc(a: ^FD_App) {
	for p in a.last_paths {
		delete(p)
	}
	delete(a.last_paths)
	delete(a.last_error)
}

@(private = "file")
fd_on_result :: proc(data: rawptr, res: File_Dialog_Result) -> bool {
	a := (^FD_App)(data)
	a.callbacks += 1
	a.last_kind = res.kind
	a.last_status = res.status
	a.last_filter = res.filter_index
	delete(a.last_error)
	a.last_error = strings.clone(res.error_message)
	for p in a.last_paths {
		delete(p)
	}
	clear(&a.last_paths)
	for p in res.paths {
		append(&a.last_paths, strings.clone(p))
	}
	return true
}

@(private = "file")
fd_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^FD_App)(data)
	if a.try_in_builder {
		a.in_builder_ok = show_open_dialog({title = "Bad"}, fd_on_result, a)
	}
	a.elements = {
		{info = {id = FD_OPEN_ID, role = "cmd.open"}, kind = .Button, text = "Open...", bounds = {20, 20, 120, 40}},
		{info = {id = FD_SAVE_ID, role = "cmd.save_as"}, kind = .Button, text = "Save As...", bounds = {160, 20, 120, 40}},
	}
	return {size = {360, 120}, elements = a.elements[:]}
}

@(private = "file")
fd_handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	a := (^FD_App)(data)
	if action != .Activate {
		return false
	}
	filters := [2]File_Dialog_Filter{
		{name = "Presentations", pattern = "vdeck;pptx"},
		{name = "All files", pattern = "*"},
	}
	if id == FD_OPEN_ID {
		return show_open_dialog({
			title            = "Open Deck",
			filters          = filters[:],
			default_location = "/tmp",
			default_name     = "deck.vdeck",
			allow_many       = a.open_allow_many,
		}, fd_on_result, a)
	}
	if id == FD_SAVE_ID {
		return show_save_dialog({
			title            = "Save Deck As",
			filters          = filters[:],
			default_location = "/tmp",
			default_name     = "export.vdeck",
		}, fd_on_result, a)
	}
	return false
}

@(private = "file")
fd_test_call :: proc(t: ^testing.T, h: ^Host, line: string) -> (reply: string, applied: bool) {
	req, ok := driver.parse_request(line)
	testing.expect(t, ok)
	defer driver.request_destroy(&req)
	return host_driver_dialog_op(h, h.frame, req)
}

@(test)
test_file_dialog_guards_cancel_error_multiselect_and_teardown :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: FD_App
	a.open_allow_many = true
	defer fd_app_destroy(&a)

	h: Host
	h.viewport = {360, 120}
	h.app = {
		user_data = &a,
		canvas    = fd_canvas,
		handle    = fd_handle,
	}
	defer {
		file_dialog_destroy(&h.file_dialog)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	testing.expect(t, host_rebuild_frame(&h))

	// Outside host callback -> returns false.
	testing.expect(t, !show_open_dialog({title = "Outside"}, fd_on_result, &a))
	testing.expect(t, !show_save_dialog({title = "Outside"}, fd_on_result, &a))

	// Inside builder -> returns false.
	a.try_in_builder = true
	a.in_builder_ok = true
	testing.expect(t, host_rebuild_frame(&h))
	a.try_in_builder = false
	testing.expect(t, !a.in_builder_ok)
	testing.expect(t, !h.file_dialog.pending)

	// No pending dialog -> driver query reports pending:false, answer fails cleanly.
	r_none, _ := fd_test_call(t, &h, `{"op":"dialog"}`)
	defer delete(r_none)
	testing.expect(t, strings.contains(r_none, `"pending":false`))

	r_err, _ := fd_test_call(t, &h, `{"op":"dialog-answer","cancel":true}`)
	defer delete(r_err)
	testing.expect(t, strings.contains(r_err, `"No_Pending_Dialog"`))

	// Open multi-select dialog inside host callback; second concurrent open fails.
	{
		prev := dispatch_host
		dispatch_host = &h
		defer dispatch_host = prev
		testing.expect(t, !show_open_dialog({title = "NilCb"}, nil, &a))
		testing.expect(t, fd_handle(rawptr(&a), FD_OPEN_ID, .Activate))
		testing.expect(t, !fd_handle(&a, FD_SAVE_ID, .Activate)) // already pending
	}

	r_pend, _ := fd_test_call(t, &h, `{"op":"dialog"}`)
	defer delete(r_pend)
	testing.expect(t, strings.contains(r_pend, `"pending":true`))
	testing.expect(t, strings.contains(r_pend, `"kind":"open"`))
	testing.expect(t, strings.contains(r_pend, `"allow_many":true`))

	// Answer with 2 paths + filter index 0.
	r_ok, app_ok := fd_test_call(t, &h, `{"op":"dialog-answer","paths":["/tmp/a.vdeck","/tmp/b.pptx"],"filter":0}`)
	defer delete(r_ok)
	testing.expect(t, app_ok)
	testing.expect(t, strings.contains(r_ok, `"status":"ok"`))
	testing.expect_value(t, a.callbacks, 1)
	testing.expect_value(t, a.last_kind, File_Dialog_Kind.Open)
	testing.expect_value(t, a.last_status, File_Dialog_Status.Ok)
	testing.expect_value(t, a.last_filter, 0)
	testing.expect_value(t, len(a.last_paths), 2)
	testing.expect_value(t, a.last_paths[0], "/tmp/a.vdeck")
	testing.expect_value(t, a.last_paths[1], "/tmp/b.pptx")
	testing.expect(t, !h.file_dialog.pending)

	// Save dialog rejects multiple paths, then accepts Cancel distinct from Error.
	{
		prev := dispatch_host
		dispatch_host = &h
		defer dispatch_host = prev
		testing.expect(t, fd_handle(&a, FD_SAVE_ID, .Activate))
	}
	r_many, _ := fd_test_call(t, &h, `{"op":"dialog-answer","paths":["/tmp/1.vdeck","/tmp/2.vdeck"]}`)
	defer delete(r_many)
	testing.expect(t, strings.contains(r_many, `"Too_Many_Paths"`))
	testing.expect(t, h.file_dialog.pending) // still pending after invalid answer

	r_cancel, _ := fd_test_call(t, &h, `{"op":"dialog-answer","cancel":true}`)
	defer delete(r_cancel)
	testing.expect_value(t, a.callbacks, 2)
	testing.expect_value(t, a.last_kind, File_Dialog_Kind.Save)
	testing.expect_value(t, a.last_status, File_Dialog_Status.Cancelled)
	testing.expect_value(t, len(a.last_paths), 0)
	testing.expect_value(t, a.last_error, "")

	// Error is distinct from Cancel.
	{
		prev := dispatch_host
		dispatch_host = &h
		defer dispatch_host = prev
		testing.expect(t, fd_handle(&a, FD_SAVE_ID, .Activate))
	}
	r_fail, _ := fd_test_call(t, &h, `{"op":"dialog-answer","error":"Portal unavailable"}`)
	defer delete(r_fail)
	testing.expect_value(t, a.callbacks, 3)
	testing.expect_value(t, a.last_status, File_Dialog_Status.Error)
	testing.expect_value(t, a.last_error, "Portal unavailable")

	// Pending dialog torn down cleanly on host destroy without invoking callback.
	{
		prev := dispatch_host
		dispatch_host = &h
		defer dispatch_host = prev
		testing.expect(t, fd_handle(rawptr(&a), FD_OPEN_ID, .Activate))
	}
	testing.expect(t, h.file_dialog.pending)
	file_dialog_destroy(&h.file_dialog)
	testing.expect(t, !h.file_dialog.pending)
	testing.expect_value(t, a.callbacks, 3)
}

@(test)
test_file_dialog_host_run_and_driver :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	Run_State :: struct {
		app:       FD_App,
		handle:    Rebuild_Handle,
		done:      bool,
		sock_path: string,
		connected: bool,
		open_ok:   bool,
		save_ok:   bool,
		worker:    ^thread.Thread,
		watchdog:  ^thread.Thread,
	}
	rs: Run_State
	rs.app.open_allow_many = false
	defer fd_app_destroy(&rs.app)

	tmp_dir, _ := os.temp_dir(context.temp_allocator)
	sock_dir := fmt.tprintf("%s/dagda-fd-%d", tmp_dir, os.get_pid())
	_ = os.make_directory(sock_dir)
	defer _ = os.remove(sock_dir)
	rs.sock_path = fmt.tprintf("%s/x.sock", sock_dir)
	defer _ = os.remove(rs.sock_path)

	app := App{
		title     = "File Dialog Driver Test",
		width     = 360,
		height    = 120,
		user_data = &rs,
		canvas    = proc(d: rawptr) -> dagda.Canvas { return fd_canvas(&(^Run_State)(d).app) },
		handle    = proc(d: rawptr, id: dagda.Object_Id, act: dagda.Action) -> bool { return fd_handle(&(^Run_State)(d).app, id, act) },
		on_ready  = proc(d: rawptr, handle: Rebuild_Handle) {
			s := (^Run_State)(d)
			s.handle = handle
			s.watchdog = thread.create_and_start_with_data(s, proc(p: rawptr) {
				st := (^Run_State)(p)
				for _ in 0 ..< 200 {
					if sync.atomic_load_explicit(&st.done, .Acquire) {
						return
					}
					time.sleep(10 * time.Millisecond)
				}
				request_close(st.handle)
			})
			s.worker = thread.create_and_start_with_data(s, proc(p: rawptr) {
				st := (^Run_State)(p)
				defer {
					sync.atomic_store_explicit(&st.done, true, .Release)
					request_close(st.handle)
				}
				fd, ok := driver.connect_unix(st.sock_path)
				if !ok {
					return
				}
				st.connected = true
				defer driver.close_socket(fd)
				reader := driver.Line_Reader{fd = fd}

				roundtrip :: proc(fd: driver.Socket_Handle, r: ^driver.Line_Reader, req: string) -> (string, bool) {
					if !driver.write_all(fd, req) { return "", false }
					return driver.read_line(r)
				}

				// 1. Invoke Open..., verify pending, answer with path.
				if line, rok := roundtrip(fd, &reader, "{\"op\":\"invoke\",\"id\":10,\"action\":\"activate\"}\n"); rok {
					delete(line)
				} else { return }
				if line, rok := roundtrip(fd, &reader, "{\"op\":\"dialog\"}\n"); rok {
					ok_p := strings.contains(line, `"pending":true`) && strings.contains(line, `"kind":"open"`)
					delete(line)
					if !ok_p { return }
				} else { return }
				if line, rok := roundtrip(fd, &reader, "{\"op\":\"dialog-answer\",\"path\":\"/tmp/picked.vdeck\"}\n"); rok {
					st.open_ok = strings.contains(line, `"ok":true`)
					delete(line)
				} else { return }

				// 2. Invoke Save As..., verify pending, answer with path.
				if line, rok := roundtrip(fd, &reader, "{\"op\":\"invoke\",\"id\":11,\"action\":\"activate\"}\n"); rok {
					delete(line)
				} else { return }
				if line, rok := roundtrip(fd, &reader, "{\"op\":\"dialog\"}\n"); rok {
					ok_p := strings.contains(line, `"pending":true`) && strings.contains(line, `"kind":"save"`)
					delete(line)
					if !ok_p { return }
				} else { return }
				if line, rok := roundtrip(fd, &reader, "{\"op\":\"dialog-answer\",\"path\":\"/tmp/saved.vdeck\"}\n"); rok {
					st.save_ok = strings.contains(line, `"ok":true`)
					delete(line)
				} else { return }
			})
		},
	}

	code := run(app, {socket_path = rs.sock_path})
	sync.atomic_store_explicit(&rs.done, true, .Release)
	if rs.worker != nil {
		thread.join(rs.worker)
		thread.destroy(rs.worker)
	}
	if rs.watchdog != nil {
		thread.join(rs.watchdog)
		thread.destroy(rs.watchdog)
	}

	testing.expect_value(t, code, 0)
	testing.expect(t, rs.connected)
	testing.expect(t, rs.open_ok)
	testing.expect(t, rs.save_ok)
	testing.expect_value(t, rs.app.callbacks, 2)
	testing.expect_value(t, rs.app.last_kind, File_Dialog_Kind.Save)
	testing.expect_value(t, rs.app.last_status, File_Dialog_Status.Ok)
	testing.expect_value(t, len(rs.app.last_paths), 1)
	testing.expect_value(t, rs.app.last_paths[0], "/tmp/saved.vdeck")
}

@(test)
test_file_dialog_async_cb_partial_alloc_chaining_and_late_shutdown :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	// 1. Native-like async completion via file_dialog_sdl_cb:
	//    - saves box.allocator by value before host_complete_file_dialog frees box
	//    - returning false from callback produces needs_rebuild == false
	//    - chaining a Save dialog from inside Open callback works cleanly
	Chain_State :: struct {
		calls:       int,
		last_status: File_Dialog_Status,
		last_kind:   File_Dialog_Kind,
		last_path:   string,
		chain_save:  bool,
		chained_ok:  bool,
	}
	cs: Chain_State
	chain_cb :: proc(data: rawptr, res: File_Dialog_Result) -> bool {
		s := (^Chain_State)(data)
		s.calls += 1
		s.last_status = res.status
		s.last_kind = res.kind
		delete(s.last_path)
		s.last_path = len(res.paths) > 0 ? strings.clone(res.paths[0]) : ""
		if s.chain_save && res.kind == .Open && res.status == .Ok {
			s.chain_save = false
			s.chained_ok = show_save_dialog({title = "Chained Save"}, chain_cb, s)
		}
		return false // decline rebuild
	}
	defer delete(cs.last_path)

	h: Host
	h.viewport = {320, 120}
	defer file_dialog_destroy(&h.file_dialog)

	box, _ := new(File_Dialog_Box)
	box^ = {ref_count = 2, allocator = context.allocator}
	h.file_dialog = {
		pending   = true,
		kind      = .Open,
		cb        = chain_cb,
		user_data = &cs,
		allocator = context.allocator,
		box       = box,
	}
	cs.chain_save = true

	// Simulate async SDL callback thread delivering one path.
	files := [2]cstring{"/tmp/async.vdeck", nil}
	file_dialog_sdl_cb(box, raw_data(files[:]), 0)

	// Poll on host thread: delivers result, frees box cleanly, chains Save dialog, declines rebuild.
	needs_rebuild := host_poll_file_dialog(&h)
	testing.expect(t, !needs_rebuild)
	testing.expect_value(t, cs.calls, 1)
	testing.expect_value(t, cs.last_status, File_Dialog_Status.Ok)
	testing.expect_value(t, cs.last_path, "/tmp/async.vdeck")
	testing.expect(t, cs.chained_ok)
	testing.expect(t, h.file_dialog.pending && h.file_dialog.kind == .Save)
	file_dialog_destroy(&h.file_dialog)

	// 2. Partial allocation failure in file_dialog_sdl_cb:
	//    Allow 1st path clone to succeed, fail 2nd -> must report .Error (never truncated .Ok) with zero leaks.
	Budget_Alloc :: struct {
		backing: runtime.Allocator,
		limit:   int,
		count:   int,
	}
	ba := Budget_Alloc{backing = context.allocator, limit = 2} // allows 1st path clone + dynamic array grow, fails 2nd path clone
	budget_proc :: proc(allocator_data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc: runtime.Source_Code_Location) -> ([]byte, mem.Allocator_Error) {
		b := (^Budget_Alloc)(allocator_data)
		if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
			if b.count >= b.limit {
				return nil, .Out_Of_Memory
			}
			b.count += 1
		}
		return b.backing.procedure(b.backing.data, mode, size, alignment, old_memory, old_size, loc)
	}
	b_alloc := mem.Allocator{procedure = budget_proc, data = &ba}

	box_oom, _ := new(File_Dialog_Box)
	box_oom^ = {ref_count = 2, allocator = b_alloc}
	h.file_dialog = {
		pending   = true,
		kind      = .Open,
		cb        = chain_cb,
		user_data = &cs,
		allocator = context.allocator,
		box       = box_oom,
	}
	two_files := [3]cstring{"/tmp/first.vdeck", "/tmp/second.vdeck", nil}
	file_dialog_sdl_cb(box_oom, raw_data(two_files[:]), 0)
	_ = host_poll_file_dialog(&h)
	testing.expect_value(t, cs.calls, 2)
	testing.expect_value(t, cs.last_status, File_Dialog_Status.Error)
	testing.expect_value(t, cs.last_path, "")

	// 3. Late async completion after host teardown: no callback, no crash, zero leaks.
	box_late, _ := new(File_Dialog_Box)
	box_late^ = {ref_count = 2, allocator = context.allocator}
	h.file_dialog = {
		pending   = true,
		kind      = .Save,
		cb        = chain_cb,
		user_data = &cs,
		allocator = context.allocator,
		box       = box_late,
	}
	file_dialog_destroy(&h.file_dialog)
	file_dialog_sdl_cb(box_late, raw_data(files[:]), 0)
	testing.expect_value(t, cs.calls, 2) // callback NOT invoked after teardown
}

@(test)
test_file_dialog_native_setup_allocator_failures :: proc(t: ^testing.T) {
	Budget_Alloc :: struct {
		backing: runtime.Allocator,
		limit:   int,
		count:   int,
	}
	budget_proc :: proc(allocator_data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc: runtime.Source_Code_Location) -> ([]byte, mem.Allocator_Error) {
		b := (^Budget_Alloc)(allocator_data)
		if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
			if b.count >= b.limit {
				return nil, .Out_Of_Memory
			}
			b.count += 1
		}
		return b.backing.procedure(b.backing.data, mode, size, alignment, old_memory, old_size, loc)
	}

	filters := [2]File_Dialog_Filter{
		{name = "Presentations", pattern = "vdeck;pptx"},
		{name = "All files", pattern = "*"},
	}

	// Exhaustively fail every allocation index 0..N-1 in file_dialog_build_native_box
	// until full setup succeeds; every partial failure must return ok=false and leak 0 bytes.
	succeeded := false
	for limit in 0 ..< 32 {
		ba := Budget_Alloc{backing = context.allocator, limit = limit}
		b_alloc := mem.Allocator{procedure = budget_proc, data = &ba}
		box, ok := file_dialog_build_native_box("Open Deck", "/tmp/deck.vdeck", filters[:], 0, 0, b_alloc)
		if ok {
			testing.expect(t, box != nil)
			testing.expect_value(t, len(box.c_filters), 2)
			testing.expect_value(t, string(box.c_title), "Open Deck")
			testing.expect_value(t, string(box.c_location), "/tmp/deck.vdeck")
			testing.expect_value(t, string(box.c_filters[0].name), "Presentations")
			testing.expect_value(t, string(box.c_filters[1].pattern), "*")
			file_dialog_box_release(box)
			succeeded = true
			break
		}
		testing.expect(t, box == nil)
	}
	testing.expect(t, succeeded)

	// Verify SDL properties setup succeeds cleanly with a dummy window.
	sync.mutex_guard(&sdl_test_mu)
	if sdl.Init({.VIDEO}) {
		defer sdl.Quit()
		win := sdl.CreateWindow("Props Test", 200, 120, {})
		if win != nil {
			defer sdl.DestroyWindow(win)
			box, ok := file_dialog_build_native_box("Open Deck", "/tmp/deck.vdeck", filters[:], 0, 0, context.allocator)
			testing.expect(t, ok && box != nil)
			defer file_dialog_box_release(box)
			props, pok := file_dialog_configure_props(win, .Open, true, box)
			testing.expect(t, pok && props != 0)
			if props != 0 {
				testing.expect_value(t, sdl.GetNumberProperty(props, sdl.PROP_FILE_DIALOG_NFILTERS_NUMBER, -1), i64(2))
				testing.expect(t, sdl.GetBooleanProperty(props, sdl.PROP_FILE_DIALOG_MANY_BOOLEAN, false))
				sdl.DestroyProperties(props)
			}
		}
	}
}

@(test)
test_file_dialog_driver_paths_allocator_failures :: proc(t: ^testing.T) {
	Budget_Alloc :: struct {
		backing: runtime.Allocator,
		limit:   int,
		count:   int,
	}
	budget_proc :: proc(allocator_data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc: runtime.Source_Code_Location) -> ([]byte, mem.Allocator_Error) {
		b := (^Budget_Alloc)(allocator_data)
		if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
			if b.count >= b.limit {
				return nil, .Out_Of_Memory
			}
			b.count += 1
		}
		return b.backing.procedure(b.backing.data, mode, size, alignment, old_memory, old_size, loc)
	}

	// 1. Single "path" with zero allocation budget -> Out_Of_Memory, never truncated.
	parsed1, err1 := json.parse_string(`{"op":"dialog-answer","path":"/tmp/one.md"}`)
	testing.expect_value(t, err1, json.Error.None)
	defer json.destroy_value(parsed1)
	obj1 := parsed1.(json.Object)

	ba0 := Budget_Alloc{backing = context.allocator, limit = 0}
	out0: [dynamic]string
	out0.allocator = mem.Allocator{procedure = budget_proc, data = &ba0}
	defer delete(out0)
	code0, ok0 := file_dialog_parse_driver_paths(obj1, &out0, false, context.allocator)
	testing.expect(t, !ok0)
	testing.expect_value(t, code0, "Out_Of_Memory")
	testing.expect_value(t, len(out0), 0)

	// 2. Multi "paths" with cloned strings: fail at every budget 0..N-1 until all 3 succeed.
	parsed3, err3 := json.parse_string(`{"op":"dialog-answer","paths":["/tmp/a.md","/tmp/b.md","/tmp/c.md"]}`)
	testing.expect_value(t, err3, json.Error.None)
	defer json.destroy_value(parsed3)
	obj3 := parsed3.(json.Object)

	succeeded := false
	for limit in 0 ..< 16 {
		ba := Budget_Alloc{backing = context.allocator, limit = limit}
		b_alloc := mem.Allocator{procedure = budget_proc, data = &ba}
		out: [dynamic]string
		out.allocator = b_alloc
		code, ok := file_dialog_parse_driver_paths(obj3, &out, true, b_alloc)
		if ok {
			testing.expect_value(t, len(out), 3)
			testing.expect_value(t, out[0], "/tmp/a.md")
			testing.expect_value(t, out[2], "/tmp/c.md")
			succeeded = true
		} else {
			testing.expect_value(t, code, "Out_Of_Memory")
		}
		for p in out {
			delete(p, b_alloc)
		}
		delete(out)
		if succeeded {
			break
		}
	}
	testing.expect(t, succeeded)
}

@(test)
test_file_dialog_desktop_policy_and_late_completion :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: FD_App
	a.open_allow_many = true
	defer fd_app_destroy(&a)

	h: Host
	h.viewport = {360, 120}
	h.app = {
		user_data = &a,
		canvas    = fd_canvas,
		handle    = fd_handle,
	}
	defer {
		file_dialog_destroy(&h.file_dialog)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	testing.expect(t, host_rebuild_frame(&h))

	// 1. Named op registry alignment with #146/#175.
	srv: driver.Server
	testing.expect_value(t, file_dialog_register_ops(&srv, &h), driver.Host_Op_Error.None)
	acc_dlg, ok_dlg := driver.op_access(&srv, "dialog")
	testing.expect(t, ok_dlg && acc_dlg == .Read)
	acc_mode, ok_mode := driver.op_access(&srv, "dialog-mode")
	testing.expect(t, ok_mode && acc_mode == .Mutate)
	acc_ans, ok_ans := driver.op_access(&srv, "dialog-answer")
	testing.expect(t, ok_ans && acc_ans == .Mutate)
	testing.expect_value(t, driver.server_register_op(&srv, {name = "dialog", access = .Read, ctx = &h, handle = host_driver_dialog_op}), driver.Host_Op_Error.Duplicate)
	testing.expect_value(t, driver.server_register_op(&srv, {name = "inspect", access = .Read, ctx = &h, handle = host_driver_dialog_op}), driver.Host_Op_Error.Built_In)

	// 2. When a native OS panel is genuinely open (native_open=true), driver
	//    dialog-answer and dialog-mode refuse with Native_Dialog_Open instead of
	//    calling the app while the modal OS panel stays open.
	box, _ := new(File_Dialog_Box)
	box^ = {ref_count = 3, allocator = context.allocator} // +1 extra ref to test duplicate/late cb
	h.file_dialog = {
		pending     = true,
		native_open = true,
		kind        = .Open,
		cb          = fd_on_result,
		user_data   = &a,
		allocator   = context.allocator,
		box         = box,
	}

	r_blk, _ := fd_test_call(t, &h, `{"op":"dialog-answer","path":"/tmp/nope.md"}`)
	defer delete(r_blk)
	testing.expect(t, strings.contains(r_blk, `"Native_Dialog_Open"`))
	testing.expect_value(t, a.callbacks, 0)
	testing.expect(t, h.file_dialog.pending && h.file_dialog.native_open)

	r_mblk, _ := fd_test_call(t, &h, `{"op":"dialog-mode","automated":true}`)
	defer delete(r_mblk)
	testing.expect(t, strings.contains(r_mblk, `"Native_Dialog_Open"`))

	// Native callback completes once; a second/late native callback on the same
	// box cannot deliver a second callback or leave the app blocked.
	files := [2]cstring{"/tmp/native.vdeck", nil}
	file_dialog_sdl_cb(box, raw_data(files[:]), 0)
	testing.expect(t, host_poll_file_dialog(&h))
	testing.expect_value(t, a.callbacks, 1)
	testing.expect(t, !h.file_dialog.pending && !h.file_dialog.native_open)

	// Late/duplicate native callback fires on the already-closed box -> ignored & freed cleanly.
	file_dialog_sdl_cb(box, raw_data(files[:]), 0)
	testing.expect(t, !host_poll_file_dialog(&h))
	testing.expect_value(t, a.callbacks, 1)

	// 3. Explicit automated mode and pre-armed answer policy.
	r_auto, _ := fd_test_call(t, &h, `{"op":"dialog-mode","automated":true}`)
	defer delete(r_auto)
	testing.expect(t, strings.contains(r_auto, `"automated":true`))

	r_arm, _ := fd_test_call(t, &h, `{"op":"dialog-answer","arm":true,"paths":["/tmp/p1.vdeck","/tmp/p2.vdeck"],"filter":1}`)
	defer delete(r_arm)
	testing.expect(t, strings.contains(r_arm, `"armed":true`))

	r_q, _ := fd_test_call(t, &h, `{"op":"dialog"}`)
	defer delete(r_q)
	testing.expect(t, strings.contains(r_q, `"automated":true`))
	testing.expect(t, strings.contains(r_q, `"armed":true`))

	{
		prev := dispatch_host
		dispatch_host = &h
		defer dispatch_host = prev
		testing.expect(t, fd_handle(rawptr(&a), FD_OPEN_ID, .Activate))
	}
	// Pre-armed answer is queued for host-thread poll without opening a native OS panel.
	testing.expect(t, h.file_dialog.pending && !h.file_dialog.native_open && !h.file_dialog.armed.active)
	testing.expect(t, host_poll_file_dialog(&h))
	testing.expect_value(t, a.callbacks, 2)
	testing.expect_value(t, a.last_status, File_Dialog_Status.Ok)
	testing.expect_value(t, a.last_filter, 1)
	testing.expect_value(t, len(a.last_paths), 2)
	testing.expect_value(t, a.last_paths[0], "/tmp/p1.vdeck")
	testing.expect_value(t, a.last_paths[1], "/tmp/p2.vdeck")
}

@(test)
test_file_dialog_retired_host_allocator_and_no_stale_wake :: proc(t: ^testing.T) {
	// A host/app allocator that remains addressable in memory after sdlhost.run
	// returns, but is logically retired. Any post-run native SDL callback on an
	// in-flight File_Dialog_Box MUST NOT touch the retired host allocator, MUST
	// NOT invoke the app callback, and MUST NOT wake a subsequent host.
	Retiring_Alloc :: struct {
		backing:           runtime.Allocator,
		retired:           bool,
		post_retire_calls: int,
	}
	retiring_proc :: proc(allocator_data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc: runtime.Source_Code_Location) -> ([]byte, mem.Allocator_Error) {
		r := (^Retiring_Alloc)(allocator_data)
		if r.retired {
			r.post_retire_calls += 1
		}
		return r.backing.procedure(r.backing.data, mode, size, alignment, old_memory, old_size, loc)
	}
	ra := Retiring_Alloc{backing = context.allocator}
	r_alloc := mem.Allocator{procedure = retiring_proc, data = &ra}

	a: FD_App
	defer fd_app_destroy(&a)

	h: Host
	h.viewport = {320, 120}
	h.file_dialog.allocator = r_alloc
	h.rebuild = {event_type = 0, id = 42}

	filters := [1]File_Dialog_Filter{{name = "Decks", pattern = "vdeck"}}
	// Native box is built with process-lifetime runtime.heap_allocator()
	// independent of the host allocator r_alloc.
	box, ok := file_dialog_build_native_box("Open", "/tmp/a.vdeck", filters[:], h.rebuild.event_type, h.rebuild.id, runtime.heap_allocator())
	testing.expect(t, ok && box != nil)
	box.ref_count = 2

	title_s, _ := strings.clone("Open", r_alloc)
	loc_s, _ := strings.clone("/tmp/a.vdeck", r_alloc)
	h.file_dialog.pending = true
	h.file_dialog.native_open = true
	h.file_dialog.kind = .Open
	h.file_dialog.title = title_s
	h.file_dialog.default_location = loc_s
	h.file_dialog.cb = fd_on_result
	h.file_dialog.user_data = &a
	h.file_dialog.box = box

	// Host exits and destroys its local dialog state; caller's allocator retires.
	file_dialog_destroy(&h.file_dialog)
	ra.retired = true

	// Late SDL callback fires on another thread after sdlhost.run has returned.
	late_files := [2]cstring{"/tmp/late_after_run.vdeck", nil}
	file_dialog_sdl_cb(box, raw_data(late_files[:]), 0)

	testing.expect_value(t, ra.post_retire_calls, 0)
	testing.expect_value(t, a.callbacks, 0)

	// A subsequent host with a new rebuild ID has no pending dialog and receives no stale wake/callback.
	h2: Host
	h2.rebuild = {event_type = 0, id = 43}
	defer file_dialog_destroy(&h2.file_dialog)
	testing.expect(t, !host_poll_file_dialog(&h2))
	testing.expect_value(t, a.callbacks, 0)
}
