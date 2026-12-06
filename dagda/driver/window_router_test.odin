package driver

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "dagda:dagda"

@(test)
test_extract_optional_window_id :: proc(t: ^testing.T) {
	id, has, ok := extract_optional_window_id(`{"op":"inspect"}`)
	testing.expect(t, !has && ok && id == 0)

	id, has, ok = extract_optional_window_id(`{"op":"inspect","window":2}`)
	testing.expect(t, has && ok && id == 2)

	id, has, ok = extract_optional_window_id(`{"op":"inspect","window":-1}`)
	testing.expect(t, has && !ok)

	id, has, ok = extract_optional_window_id(`{"op":"inspect","window":"two"}`)
	testing.expect(t, has && !ok)
}

@(test)
test_format_windows_reply :: proc(t: ^testing.T) {
	wins := [2]Window_Info{
		{id = 1, title = "Doc A", active = true, width = 520, height = 340},
		{id = 2, title = "Doc B", active = false, width = 600, height = 400},
	}
	r := format_windows_reply(wins[:], true, 1)
	defer delete(r)
	testing.expect_value(
		t,
		r,
		`{"ok":true,"active_window":1,"windows":[{"id":1,"title":"Doc A","active":true,"width":520,"height":340},{"id":2,"title":"Doc B","active":false,"width":600,"height":400}]}`,
	)

	empty := format_windows_reply(nil, false, 0)
	defer delete(empty)
	testing.expect_value(t, empty, `{"ok":true,"active_window":null,"windows":[]}`)
}

@(test)
test_server_dispatch_line_routed_per_window_isolation :: proc(t: ^testing.T) {
	// Two windows with identical Object_Id(1) and Object_Id(2) — proves per-window scoping.
	els1 := [2]dagda.Element{
		{info = {id = 1, role = "doc.body"}, kind = .Label, text = "Alpha"},
		{info = {id = 2, role = "doc.save"}, kind = .Button, text = "Save"},
	}
	els2 := [2]dagda.Element{
		{info = {id = 1, role = "doc.body"}, kind = .Label, text = "Beta"},
		{info = {id = 2, role = "doc.save"}, kind = .Button, text = "Save"},
	}
	f1, ok1 := dagda.resolve({elements = els1[:]}, {400, 200})
	testing.expect(t, ok1)
	defer dagda.frame_destroy(&f1)
	f2, ok2 := dagda.resolve({elements = els2[:]}, {400, 200})
	testing.expect(t, ok2)
	defer dagda.frame_destroy(&f2)

	Router_State :: struct {
		f1, f2:       dagda.Frame,
		active:       u64,
		invoked_win1: int,
		invoked_win2: int,
	}
	st := Router_State{f1 = f1, f2 = f2, active = 1}

	h1 :: proc(ud: rawptr, id: dagda.Object_Id, act: dagda.Action) -> bool {
		s := (^Router_State)(ud)
		if id == 2 && act == .Activate {
			s.invoked_win1 += 1
			return true
		}
		return false
	}
	h2 :: proc(ud: rawptr, id: dagda.Object_Id, act: dagda.Action) -> bool {
		s := (^Router_State)(ud)
		if id == 2 && act == .Activate {
			s.invoked_win2 += 1
			return true
		}
		return false
	}

	resolve :: proc(ctx: rawptr, has_window: bool, window_id: u64) -> (Window_Target, string, bool) {
		s := (^Router_State)(ctx)
		target_id := has_window ? window_id : s.active
		if target_id == 1 {
			return {frame = s.f1, handler = h1, user_data = s}, "", true
		}
		if target_id == 2 {
			return {frame = s.f2, handler = h2, user_data = s}, "", true
		}
		return {}, "Unknown_Window", false
	}

	srv: Server
	// Default (omitted "window") inspects active window 1 ("Alpha").
	r_def, applied_def, _, _ := server_dispatch_line_routed(&srv, &st, resolve, `{"op":"inspect","role":"doc.body"}`)
	defer delete(r_def)
	testing.expect(t, !applied_def)
	testing.expect(t, strings.contains(r_def, `"text":"Alpha"`))

	// Explicit "window":2 inspects inactive window 2 ("Beta") without changing active window.
	r_w2, applied_w2, _, _ := server_dispatch_line_routed(&srv, &st, resolve, `{"op":"inspect","window":2,"role":"doc.body"}`)
	defer delete(r_w2)
	testing.expect(t, !applied_w2)
	testing.expect(t, strings.contains(r_w2, `"text":"Beta"`))
	testing.expect_value(t, st.active, u64(1))

	// Explicit "window":2 invoke hits window 2 handler only.
	r_inv2, applied_inv2, _, _ := server_dispatch_line_routed(&srv, &st, resolve, `{"op":"invoke","window":2,"id":2,"action":"activate"}`)
	defer delete(r_inv2)
	testing.expect(t, applied_inv2)
	testing.expect(t, strings.contains(r_inv2, `"ok":true`))
	testing.expect_value(t, st.invoked_win1, 0)
	testing.expect_value(t, st.invoked_win2, 1)
	testing.expect_value(t, st.active, u64(1))

	// Unknown window returns Unknown_Window.
	r_unk, applied_unk, _, _ := server_dispatch_line_routed(&srv, &st, resolve, `{"op":"inspect","window":99}`)
	defer delete(r_unk)
	testing.expect(t, !applied_unk)
	testing.expect_value(t, r_unk, `{"ok":false,"error":"Unknown_Window"}`)

	// Malformed window returns Malformed_Request.
	r_bad, applied_bad, _, _ := server_dispatch_line_routed(&srv, &st, resolve, `{"op":"inspect","window":"bad"}`)
	defer delete(r_bad)
	testing.expect(t, !applied_bad)
	testing.expect_value(t, r_bad, `{"ok":false,"error":"Malformed_Request"}`)
}

@(test)
test_auth_connect_and_disconnect_rebuild_immediate_inspect :: proc(t: ^testing.T) {
	Auth_App :: struct {
		clients:  int,
		rebuilds: int,
		buf:      [64]u8,
		els:      [1]dagda.Element,
		frame:    dagda.Frame,
	}
	rebuild_auth_frame :: proc(ctx: rawptr) -> bool {
		a := (^Auth_App)(ctx)
		a.rebuilds += 1
		txt := fmt.bprintf(a.buf[:], "clients=%d", a.clients)
		a.els = {{info = {id = 1, role = "status.clients"}, kind = .Label, text = txt}}
		f, ok := dagda.resolve({elements = a.els[:]}, {200, 80})
		if !ok {
			return false
		}
		dagda.frame_destroy(&a.frame)
		a.frame = f
		return true
	}

	app: Auth_App
	testing.expect(t, rebuild_auth_frame(&app))
	defer dagda.frame_destroy(&app.frame)

	sock_dir := fmt.aprintf("/tmp/dagda-auth-rb-%d", os.get_pid())
	defer delete(sock_dir)
	_ = os.make_directory(sock_dir)
	defer _ = os.remove(sock_dir)
	sock_path := fmt.aprintf("%s/app.sock", sock_dir)
	defer delete(sock_path)

	grants := [1]Token_Grant{{token = "secret-tok", scopes = {.Inspect}}}
	policy := Policy{
		enabled                 = true,
		tokens                  = grants[:],
		on_clients_changed_data = &app,
		on_clients_changed      = proc(ud: rawptr, count: int) -> bool {
			a := (^Auth_App)(ud)
			a.clients = count
			return true
		},
	}

	srv: Server
	testing.expect(t, server_start_with_policy(&srv, sock_path, policy))
	defer server_stop(&srv)

	// Connect client and pipeline auth + immediate inspect in one write.
	fd, ok_conn := connect_unix(sock_path)
	testing.expect(t, ok_conn)
	defer if fd != INVALID_SOCKET_HANDLE { close_socket(fd) }

	req := "{\"op\":\"auth\",\"token\":\"secret-tok\"}\n{\"op\":\"inspect\",\"role\":\"status.clients\"}\n"
	testing.expect(t, write_all(fd, req))

	// Poll server until both replies are flushed.
	for _ in 0 ..< 20 {
		_, failed := server_poll(&srv, &app.frame, nil, nil, &app, rebuild_auth_frame)
		testing.expect(t, !failed)
		if app.clients == 1 && app.rebuilds >= 2 {
			break
		}
	}
	reader := Line_Reader{fd = fd}
	r_auth, ok_a := read_line(&reader)
	testing.expect(t, ok_a)
	defer delete(r_auth)
	testing.expect(t, strings.contains(r_auth, `"ok":true`))

	r_insp, ok_i := read_line(&reader)
	testing.expect(t, ok_i)
	defer delete(r_insp)
	// Immediate inspect after auth MUST see the rebuilt frame ("clients=1")!
	testing.expect(t, strings.contains(r_insp, `"text":"clients=1"`))

	// Disconnect client and poll server: disconnect must also rebuild back to "clients=0".
	close_socket(fd)
	fd = INVALID_SOCKET_HANDLE
	for _ in 0 ..< 20 {
		_, failed := server_poll(&srv, &app.frame, nil, nil, &app, rebuild_auth_frame)
		testing.expect(t, !failed)
		if app.clients == 0 {
			break
		}
	}
	testing.expect_value(t, app.clients, 0)
	el, found := dagda.find(app.frame, 1)
	testing.expect(t, found)
	testing.expect_value(t, el.text, "clients=0")
}
