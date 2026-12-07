#+test
package driver

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "core:time"
import "dagda:dagda"

@(private = "file")
perm_send_recv :: proc(t: ^testing.T, srv: ^Server, frame: ^dagda.Frame, handler: dagda.Action_Handler, user_data: rawptr, source: Edit_Source, use_edits: bool, fd: Socket_Handle, req: string) -> string {
	line := fmt.aprintf("%s\n", req)
	defer delete(line)
	sent := 0
	send_start := time.tick_now()
	for sent < len(line) {
		n, err := socket_send(fd, raw_data(line[sent:]), len(line) - sent)
		if n > 0 {
			sent += n
		} else if err == .Again {
			if time.tick_since(send_start) >= 2 * time.Second {
				testing.expect(t, false, "perm_send_recv send timeout")
				return strings.clone("")
			}
			time.sleep(2 * time.Millisecond)
		} else {
			testing.expect(t, false, "perm_send_recv permanent send error")
			return strings.clone("")
		}
	}

	out: [dynamic]u8
	defer delete(out)
	buf: [4096]u8
	deadline := time.tick_now()
	for time.tick_since(deadline) < 2 * time.Second {
		if use_edits {
			_, _ = server_poll_edits(srv, frame, handler, user_data, source, nil, nil)
		} else {
			_, _ = server_poll(srv, frame, handler, user_data, nil, nil)
		}
		n, err := socket_recv(fd, raw_data(buf[:]), len(buf))
		if n > 0 {
			append(&out, ..buf[:n])
			for b, idx in out {
				if b == '\n' {
					return strings.clone(string(out[:idx]))
				}
			}
		} else if err != .Again {
			break
		}
		time.sleep(2 * time.Millisecond)
	}
	return strings.clone(string(out[:]))
}

@(private = "file")
perm_join :: proc(elems: []string) -> string {
	p, _ := filepath.join(elems, context.allocator)
	return p
}

@(private = "file")
perm_temp_dir :: proc(prefix: string) -> string {
	name := fmt.aprintf("%s-%d", prefix, os.get_pid())
	defer delete(name)
	base, err := os.temp_dir(context.allocator)
	if err != nil || len(base) == 0 {
		if len(base) > 0 { delete(base) }
		return perm_join({"/tmp", name})
	}
	defer delete(base)
	return perm_join({base, name})
}

@(test)
test_permissions_auth_scopes_preview_roles_and_host_ops :: proc(t: ^testing.T) {
	dir := perm_temp_dir("dp")
	defer delete(dir)
	_ = os.make_directory(dir)
	defer os.remove_all(dir)
	sock_path := perm_join({dir, "app.sock"})
	defer delete(sock_path)
	tok_path := perm_join({dir, "launch.token"})
	defer delete(tok_path)

	TITLE_ID :: dagda.Object_Id(10)
	NOTES_ID :: dagda.Object_Id(11)
	OFF_FRAME_ID :: dagda.Object_Id(99)
	SAFE_BTN :: dagda.Object_Id(20)
	DANGER_BTN :: dagda.Object_Id(21)

	view := dagda.View{
		elements = []dagda.Element{
			{info = {id = TITLE_ID, role = "doc.title"}, kind = .Label, text = "Hello"},
			{info = {id = NOTES_ID, role = "doc.notes"}, kind = .Label, text = "Secret"},
			{info = {id = SAFE_BTN, role = "action.safe"}, kind = .Button, text = "Safe"},
			{info = {id = DANGER_BTN, role = "action.danger"}, kind = .Button, text = "Danger"},
		},
	}
	frame, ok := dagda.resolve(view, {400, 300})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)

	State :: struct {
		invokes:        int,
		commits:        int,
		capture_calls:  int,
		dialog_calls:   int,
		client_updates: [8]int,
		update_count:   int,
	}
	st: State

	action_h :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
		(^State)(data).invokes += 1
		return true
	}
	edit_h :: proc(data: rawptr, target: dagda.Action_Target, edit: string, arg: dagda.Edit_Argument) -> dagda.Edit_Result {
		(^State)(data).commits += 1
		return .Applied
	}
	rev_of :: proc(data: rawptr, id: dagda.Object_Id) -> (dagda.Revision, bool) {
		return 1, id == TITLE_ID || id == NOTES_ID || id == OFF_FRAME_ID
	}

	edits := [3]dagda.Advertised_Edit{
		{object_id = TITLE_ID, edit = "set_text", argument = .Text},
		{object_id = NOTES_ID, edit = "set_text", argument = .Text},
		{object_id = OFF_FRAME_ID, edit = "set_text", argument = .Text},
	}
	source := Edit_Source{
		edits       = edits[:],
		handler     = edit_h,
		user_data   = &st,
		revision_of = rev_of,
	}

	grants := [5]Token_Grant{
		{token = "inspect-tok", scopes = {.Inspect}},
		{token = "preview-tok", scopes = {.Inspect, .Preview}},
		{token = "edit-tok", scopes = {.Inspect, .Edit, .Invoke}},
		{token = "cap-tok", scopes = {.Inspect, .Capture, .Dialog, .Trace}},
		{token = "", scopes = {.Inspect, .Edit, .Invoke}}, // empty token must never match
	}
	allowed_invoke := [1]string{"action.safe"}
	allowed_edit := [1]string{"doc.title"}

	policy := Policy{
		enabled                 = true,
		tokens                  = grants[:],
		token_file              = tok_path,
		token_file_scopes       = {.Inspect},
		allowed_invoke_roles    = allowed_invoke[:],
		allowed_edit_roles      = allowed_edit[:],
		on_clients_changed_data = &st,
		on_clients_changed      = proc(data: rawptr, count: int) -> bool {
			s := (^State)(data)
			if s.update_count < len(s.client_updates) {
				s.client_updates[s.update_count] = count
				s.update_count += 1
			}
			return false
		},
	}

	srv: Server
	if !testing.expect(t, server_start_with_policy(&srv, sock_path, policy)) {
		return
	}
	defer server_stop(&srv)

	// Attempting to start another server reusing an existing token_file fails closed on all OSs.
	dup_sock := perm_join({dir, "dup.sock"})
	defer delete(dup_sock)
	dup_srv: Server
	testing.expect(t, !server_start_with_policy(&dup_srv, dup_sock, policy))

	// Register incoming host ops (capture #146 and dialog #155/#191) to verify central enforcement before callbacks.
	testing.expect_value(t, server_register_op(&srv, {
		name   = "capture",
		access = .Capture,
		ctx    = &st,
		handle = proc(ctx: rawptr, _: dagda.Frame, _: Request) -> (string, bool) {
			(^State)(ctx).capture_calls += 1
			return strings.clone(`{"ok":true,"png":"stub"}`), false
		},
	}), Host_Op_Error.None)
	testing.expect_value(t, server_register_op(&srv, {
		name   = "dialog",
		access = .Read,
		ctx    = &st,
		handle = proc(ctx: rawptr, _: dagda.Frame, _: Request) -> (string, bool) {
			(^State)(ctx).dialog_calls += 1
			return strings.clone(`{"ok":true,"pending":false}`), false
		},
	}), Host_Op_Error.None)
	testing.expect_value(t, server_register_op(&srv, {
		name   = "dialog-mode",
		access = .Mutate,
		ctx    = &st,
		handle = proc(ctx: rawptr, _: dagda.Frame, _: Request) -> (string, bool) {
			(^State)(ctx).dialog_calls += 1
			return strings.clone(`{"ok":true,"mode":"driver"}`), false
		},
	}), Host_Op_Error.None)
	testing.expect_value(t, server_register_op(&srv, {
		name   = "dialog-answer",
		access = .Mutate,
		ctx    = &st,
		handle = proc(ctx: rawptr, _: dagda.Frame, _: Request) -> (string, bool) {
			(^State)(ctx).dialog_calls += 1
			return strings.clone(`{"ok":true,"answered":true}`), false
		},
	}), Host_Op_Error.None)
	// Built-in and "auth" names cannot be shadowed by host ops.
	testing.expect_value(t, server_register_op(&srv, {
		name   = "auth",
		access = .Read,
		handle = proc(_: rawptr, _: dagda.Frame, _: Request) -> (string, bool) { return "", false },
	}), Host_Op_Error.Built_In)

	// Verify per-launch token file on all OSs (64 hex chars + owner-only 0600 on POSIX / protected owner-only DACL on Windows).
	tok_bytes, tok_err := os.read_entire_file_from_path(tok_path, context.allocator)
	testing.expect(t, tok_err == nil)
	defer {
		for i in 0 ..< len(tok_bytes) { tok_bytes[i] = 0 }
		delete(tok_bytes)
	}
	launch_tok := strings.trim_space(string(tok_bytes))
	testing.expect_value(t, len(launch_tok), 64)
	testing.expect(t, token_file_is_owner_only(tok_path))

	// Client 1: unauthenticated -> bad tokens -> per-launch inspect-only token.
	c1, ok1 := connect_unix(sock_path)
	if !testing.expect(t, ok1) {
		return
	}
	testing.expect(t, set_nonblocking_socket(c1))
	defer close_socket(c1)

	r := perm_send_recv(t, &srv, &frame, action_h, &st, source, true, c1, `{"op":"inspect"}`)
	testing.expect(t, strings.contains(r, `"Unauthorized"`))
	delete(r)

	r = perm_send_recv(t, &srv, &frame, action_h, &st, source, true, c1, `{"op":"auth","token":""}`)
	testing.expect(t, strings.contains(r, `"Unauthorized"`))
	delete(r)

	r = perm_send_recv(t, &srv, &frame, action_h, &st, source, true, c1, `{"op":"auth","token":"wrong"}`)
	testing.expect(t, strings.contains(r, `"Unauthorized"`))
	delete(r)
	testing.expect_value(t, server_authenticated_count(&srv), 0)

	auth1 := strings.concatenate({"{\"op\":\"auth\",\"token\":\"", launch_tok, "\"}"})
	defer delete(auth1)
	r = perm_send_recv(t, &srv, &frame, action_h, &st, source, true, c1, auth1)
	testing.expect(t, strings.contains(r, `"authenticated":true`) && strings.contains(r, `"inspect"`))
	delete(r)
	testing.expect_value(t, server_authenticated_count(&srv), 1)

	// Inspect-only client can inspect, hit-test, and list edits, but cannot preview, commit, invoke, capture, trace, dialog-answer, or run unknown ops.
	r = perm_send_recv(t, &srv, &frame, action_h, &st, source, true, c1, `{"op":"inspect"}`)
	testing.expect(t, strings.contains(r, `"ok":true`))
	delete(r)

	for denied_req in ([?]string{
		`{"op":"preview","id":10,"edit":"set_text","base_revision":1,"argument":{"kind":"text","text":"X"}}`,
		`{"op":"commit","id":10,"edit":"set_text","base_revision":1,"argument":{"kind":"text","text":"X"}}`,
		`{"op":"invoke","id":20,"action":"activate"}`,
		`{"op":"capture"}`,
		`{"op":"trace"}`,
		`{"op":"script"}`,
		`{"op":"dialog"}`,
		`{"op":"dialog-mode","mode":"driver"}`,
		`{"op":"dialog-answer","path":"/tmp/x"}`,
		`{"op":"unknown-future-op"}`,
	}) {
		r = perm_send_recv(t, &srv, &frame, action_h, &st, source, true, c1, denied_req)
		testing.expect(t, strings.contains(r, `"Permission_Denied"`))
		delete(r)
	}
	// Ambiguous requests with duplicate top-level "op" keys are rejected with Malformed_Request
	// before authorization or dispatch (both built-ins and registered host ops).
	for ambig in ([?]string{
		`{"op":"inspect","op":"commit","id":10,"edit":"set_text","revision":1,"arg":{"kind":"text","text":"Sneak"}}`,
		`{"op":"inspect","op":"capture"}`,
		`{"op":"capture","op":"inspect"}`,
	}) {
		r = perm_send_recv(t, &srv, &frame, action_h, &st, source, true, c1, ambig)
		testing.expect(t, strings.contains(r, `"Malformed_Request"`))
		delete(r)
	}
	testing.expect_value(t, st.capture_calls, 0)
	testing.expect_value(t, st.dialog_calls, 0)
	testing.expect_value(t, st.invokes, 0)
	testing.expect_value(t, st.commits, 0)

	// Client 2: preview-only validator (can preview allowed role doc.title, denied doc.notes and denied commit).
	c2, ok2 := connect_unix(sock_path)
	testing.expect(t, ok2)
	testing.expect(t, set_nonblocking_socket(c2))
	defer close_socket(c2)

	r = perm_send_recv(t, &srv, &frame, action_h, &st, source, true, c2, `{"op":"auth","token":"preview-tok"}`)
	testing.expect(t, strings.contains(r, `"preview"`))
	delete(r)
	testing.expect_value(t, server_authenticated_count(&srv), 2)

	r = perm_send_recv(t, &srv, &frame, action_h, &st, source, true, c2, `{"op":"preview","id":10,"edit":"set_text","base_revision":1,"argument":{"kind":"text","text":"New"}}`)
	testing.expect(t, strings.contains(r, `"ok":true`))
	delete(r)
	r = perm_send_recv(t, &srv, &frame, action_h, &st, source, true, c2, `{"op":"preview","id":11,"edit":"set_text","base_revision":1,"argument":{"kind":"text","text":"New"}}`)
	testing.expect(t, strings.contains(r, `"Permission_Denied"`))
	delete(r)
	r = perm_send_recv(t, &srv, &frame, action_h, &st, source, true, c2, `{"op":"commit","id":10,"edit":"set_text","base_revision":1,"argument":{"kind":"text","text":"New"}}`)
	testing.expect(t, strings.contains(r, `"Permission_Denied"`))
	delete(r)

	// Client 3: edit + invoke client (allowed doc.title & action.safe; denied doc.notes & action.danger).
	c3, ok3 := connect_unix(sock_path)
	testing.expect(t, ok3)
	testing.expect(t, set_nonblocking_socket(c3))
	defer close_socket(c3)

	r = perm_send_recv(t, &srv, &frame, action_h, &st, source, true, c3, `{"op":"auth","token":"edit-tok"}`)
	testing.expect(t, strings.contains(r, `"edit"`))
	delete(r)

	r = perm_send_recv(t, &srv, &frame, action_h, &st, source, true, c3, `{"op":"commit","id":10,"edit":"set_text","base_revision":1,"argument":{"kind":"text","text":"Updated"}}`)
	testing.expect(t, strings.contains(r, `"ok":true`))
	delete(r)
	testing.expect_value(t, st.commits, 1)

	r = perm_send_recv(t, &srv, &frame, action_h, &st, source, true, c3, `{"op":"commit","id":11,"edit":"set_text","base_revision":1,"argument":{"kind":"text","text":"Nope"}}`)
	testing.expect(t, strings.contains(r, `"Permission_Denied"`))
	delete(r)
	testing.expect_value(t, st.commits, 1)

	// Edit source target beyond frame.elements must fail closed under allowed_edit_roles.
	r = perm_send_recv(t, &srv, &frame, action_h, &st, source, true, c3, `{"op":"commit","id":99,"edit":"set_text","base_revision":1,"argument":{"kind":"text","text":"OffFrame"}}`)
	testing.expect(t, strings.contains(r, `"Permission_Denied"`))
	delete(r)
	testing.expect_value(t, st.commits, 1)

	r = perm_send_recv(t, &srv, &frame, action_h, &st, source, true, c3, `{"op":"invoke","id":20,"action":"activate"}`)
	testing.expect(t, strings.contains(r, `"ok":true`))
	delete(r)
	testing.expect_value(t, st.invokes, 1)

	r = perm_send_recv(t, &srv, &frame, action_h, &st, source, true, c3, `{"op":"invoke","id":21,"action":"activate"}`)
	testing.expect(t, strings.contains(r, `"Permission_Denied"`))
	delete(r)
	testing.expect_value(t, st.invokes, 1)

	// Client 4: capture + dialog + trace client reaches registered host_op callbacks.
	c4, ok4 := connect_unix(sock_path)
	testing.expect(t, ok4)
	testing.expect(t, set_nonblocking_socket(c4))
	defer close_socket(c4)

	r = perm_send_recv(t, &srv, &frame, action_h, &st, source, true, c4, `{"op":"auth","token":"cap-tok"}`)
	testing.expect(t, strings.contains(r, `"capture"`) && strings.contains(r, `"dialog"`))
	delete(r)

	r = perm_send_recv(t, &srv, &frame, action_h, &st, source, true, c4, `{"op":"capture"}`)
	testing.expect(t, strings.contains(r, `"ok":true`))
	delete(r)
	testing.expect_value(t, st.capture_calls, 1)

	r = perm_send_recv(t, &srv, &frame, action_h, &st, source, true, c4, `{"op":"dialog"}`)
	testing.expect(t, strings.contains(r, `"ok":true`))
	delete(r)
	r = perm_send_recv(t, &srv, &frame, action_h, &st, source, true, c4, `{"op":"dialog-mode","mode":"driver"}`)
	testing.expect(t, strings.contains(r, `"ok":true`))
	delete(r)
	r = perm_send_recv(t, &srv, &frame, action_h, &st, source, true, c4, `{"op":"dialog-answer","path":"/tmp/x"}`)
	testing.expect(t, strings.contains(r, `"ok":true`))
	delete(r)
	testing.expect_value(t, st.dialog_calls, 3)

	// Trace client without Edit/Invoke cannot escalate via script child steps.
	r = perm_send_recv(t, &srv, &frame, action_h, &st, source, true, c4, `{"op":"script","steps":[{"op":"commit","id":10,"edit":"set_text","base_revision":1,"argument":{"kind":"text","text":"Sneak"}}]}`)
	testing.expect(t, strings.contains(r, `"Permission_Denied"`))
	delete(r)
	r = perm_send_recv(t, &srv, &frame, action_h, &st, source, true, c4, `{"op":"script","steps":[{"op":"invoke","id":20,"action":"activate"}]}`)
	testing.expect(t, strings.contains(r, `"Permission_Denied"`))
	delete(r)
	testing.expect_value(t, st.commits, 1)
	testing.expect_value(t, st.invokes, 1)

	// Stop server removes per-launch token file cleanly.
	server_stop(&srv)
	testing.expect(t, !os.exists(tok_path))
}

@(test)
test_permissions_token_file_replacement_preserved :: proc(t: ^testing.T) {
	dir := perm_temp_dir("dpo")
	defer delete(dir)
	_ = os.make_directory(dir)
	defer os.remove_all(dir)
	sock_path := perm_join({dir, "app.sock"})
	defer delete(sock_path)
	tok_path := perm_join({dir, "launch.token"})
	defer delete(tok_path)

	srv: Server
	policy := Policy{enabled = true, token_file = tok_path, token_file_scopes = {.Inspect}}
	if !testing.expect(t, server_start_with_policy(&srv, sock_path, policy)) {
		return
	}
	testing.expect(t, os.exists(tok_path))

	// Replace tok_path with a sibling file while server is running.
	// On POSIX unlink+create tests immediate inode reuse protection; on Windows
	// rename+create moves the pinned file aside while keeping its handle open.
	moved_path := perm_join({dir, "old.token"})
	defer delete(moved_path)
	when ODIN_OS == .Windows {
		testing.expect(t, os.rename(tok_path, moved_path) == nil)
	} else {
		testing.expect(t, os.remove(tok_path) == nil)
	}
	testing.expect(t, os.write_entire_file(tok_path, transmute([]u8)string("sibling-token\n")) == nil)

	// Stopping the original server must NOT delete the replaced sibling file.
	server_stop(&srv)
	when ODIN_OS == .Windows {
		_ = os.remove(moved_path)
	}
	testing.expect(t, os.exists(tok_path))
	// A normal directory-inherited file (not created with our protected owner-only ACL/0600) must fail token_file_is_owner_only.
	testing.expect(t, !token_file_is_owner_only(tok_path))
	got, gerr := os.read_entire_file_from_path(tok_path, context.allocator)
	testing.expect(t, gerr == nil)
	defer delete(got)
	testing.expect_value(t, string(got), "sibling-token\n")

	// After removing the sibling file, a normal rerun creates and cleans up its own token file.
	testing.expect(t, os.remove(tok_path) == nil)
	srv2: Server
	testing.expect(t, server_start_with_policy(&srv2, sock_path, policy))
	testing.expect(t, os.exists(tok_path) && token_file_is_owner_only(tok_path))
	server_stop(&srv2)
	testing.expect(t, !os.exists(tok_path))
}
