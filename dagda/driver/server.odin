package driver

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "dagda:dagda"

MAX_CLIENTS :: 64
MAX_REQUEST_BYTES :: 1 << 20 // 1 MiB per-connection input line cap

Client_Conn :: struct {
	fd:            Socket_Handle,
	in_buf:        [dynamic]u8,
	out_buf:       [dynamic]u8,
	out_sent:      int,
	eof:           bool,
	drop:          bool,
	authenticated: bool,
	scopes:        Scopes,
}

// Poll plumbing shared by server.odin.
Socket_Poll_Request :: struct {
	fd:        Socket_Handle,
	want_read: bool,
	want_write: bool,
}

Socket_Poll_Result :: struct {
	read:  bool,
	write: bool,
	err:   bool,
	hup:   bool,
}

// Server is a non-blocking Unix-domain socket server that runs on the host's
// main thread so idle or partially written clients never stall UI rendering.
Server :: struct {
	active:                    bool,
	path:                      string,
	path_allocator:            mem.Allocator,
	listen_fd:                 Socket_Handle,
	identity:                  Endpoint_Identity,
	clients:                   [dynamic]Client_Conn,
	// Ops the host answers itself (see host_ops.odin), registered with
	// server_register_op or server_register_view.
	host_ops:                  [MAX_HOST_OPS]Host_Op,
	host_op_count:             int,
	policy:                    Policy,
	has_generated_token:       bool,
	generated_token_buf:       [64]u8,
	generated_token_path:      string,
	generated_token_handle:    Token_File_Handle,
	generated_token_allocator: mem.Allocator,
	authenticated_clients:     int,
	// Optional; sees every request line and its reply (see Request_Observer).
	observer:                  Request_Observer,
}

// Request_Observer watches requests for a trace (sdlhost --trace). request
// runs before the line is validated or dispatched, so callbacks the request
// causes come after it; reply runs once the reply is made, before any
// rebuild. line and reply are borrowed for the call only. Neither may answer,
// change or block the request; the observer is not an authorization hook.
Request_Observer :: struct {
	ctx:     rawptr,
	request: proc(ctx: rawptr, line: string),
	reply:   proc(ctx: rawptr, line: string, reply: string, applied: bool),
}

@(private = "package")
Socket_Send_Proc :: proc(fd: Socket_Handle, data: rawptr, length: int) -> (int, Socket_Error)

@(private = "package", thread_local)
server_send_override: Socket_Send_Proc

compact_out_buf :: proc(client: ^Client_Conn) {
	if client.out_sent <= 0 {
		return
	}
	remaining := len(client.out_buf) - client.out_sent
	if remaining > 0 {
		copy(client.out_buf[:remaining], client.out_buf[client.out_sent:])
		resize(&client.out_buf, remaining)
	} else {
		clear(&client.out_buf)
	}
	client.out_sent = 0
}

server_start :: proc(srv: ^Server, path: string) -> (started: bool) {
	return server_start_with_policy(srv, path, {})
}

// server_start_with_policy starts the driver server on path and enables
// authentication/authorization when policy.enabled is true. If
// policy.token_file is set, a fresh 256-bit hex per-launch token is generated
// and written owner-only (0600 on POSIX) before accepting connections.
server_start_with_policy :: proc(srv: ^Server, path: string, policy: Policy) -> (started: bool) {
	if os.exists(path) {
		fmt.eprintf("socket path already exists: %s\n", path)
		return false
	}
	allocator := context.allocator
	owned_path, err := strings.clone(path, allocator)
	if err != nil || len(owned_path) != len(path) {
		return false
	}
	defer {
		if !started {
			delete(owned_path, allocator)
		}
	}
	listen_fd, identity, ok := listen_unix(path)
	if !ok {
		fmt.eprintf("could not listen on %s\n", path)
		return false
	}
	if policy.enabled {
		restrict_socket_owner_only(path)
	}
	if !set_nonblocking_socket(listen_fd) {
		close_socket(listen_fd)
		remove_unix_owned(path, identity)
		fmt.eprintf("could not configure non-blocking socket on %s\n", path)
		return false
	}

	gen_buf: [64]u8
	has_gen := false
	owned_tok_path := ""
	gen_tok_handle: Token_File_Handle
	if policy.enabled && len(policy.token_file) > 0 {
		if !generate_launch_token(&gen_buf) {
			close_socket(listen_fd)
			remove_unix_owned(path, identity)
			fmt.eprintln("could not generate driver auth token")
			return false
		}
		tok_handle, ok_tok := write_private_token_file(policy.token_file, string(gen_buf[:]))
		if !ok_tok {
			gen_buf = {}
			close_socket(listen_fd)
			remove_unix_owned(path, identity)
			fmt.eprintf("could not write driver auth token file: %s\n", policy.token_file)
			return false
		}
		tp, terr := strings.clone(policy.token_file, allocator)
		if terr != nil || len(tp) != len(policy.token_file) {
			gen_buf = {}
			remove_private_token_file(policy.token_file, &tok_handle)
			close_socket(listen_fd)
			remove_unix_owned(path, identity)
			return false
		}
		owned_tok_path = tp
		gen_tok_handle = tok_handle
		has_gen = true
	}

	srv.active = true
	srv.path = owned_path
	srv.path_allocator = allocator
	srv.listen_fd = listen_fd
	srv.identity = identity
	srv.policy = policy
	srv.has_generated_token = has_gen
	srv.generated_token_buf = gen_buf
	srv.generated_token_path = owned_tok_path
	srv.generated_token_handle = gen_tok_handle
	srv.generated_token_allocator = allocator
	srv.authenticated_clients = 0
	fmt.printf("Listening %s\n", srv.path)
	_ = os.flush(os.stdout)
	return true
}

server_authenticated_count :: proc(srv: ^Server) -> int {
	return srv.authenticated_clients
}

client_destroy :: proc(client: ^Client_Conn) {
	if client.fd != INVALID_SOCKET_HANDLE {
		close_socket(client.fd)
		client.fd = INVALID_SOCKET_HANDLE
	}
	delete(client.in_buf)
	delete(client.out_buf)
	client.in_buf = nil
	client.out_buf = nil
	client.out_sent = 0
}

server_stop :: proc(srv: ^Server) {
	if !srv.active {
		return
	}
	for &client in srv.clients {
		client_destroy(&client)
	}
	delete(srv.clients)
	srv.clients = nil
	if srv.listen_fd != INVALID_SOCKET_HANDLE {
		close_socket(srv.listen_fd)
		srv.listen_fd = INVALID_SOCKET_HANDLE
	}
	remove_unix_owned(srv.path, srv.identity)
	srv.identity = {}
	delete(srv.path, srv.path_allocator)
	srv.path = ""
	srv.path_allocator = {}
	if srv.has_generated_token {
		remove_private_token_file(srv.generated_token_path, &srv.generated_token_handle)
		delete(srv.generated_token_path, srv.generated_token_allocator)
		srv.generated_token_path = ""
		srv.generated_token_allocator = {}
		srv.generated_token_buf = {}
		srv.has_generated_token = false
	}
	srv.authenticated_clients = 0
	srv.host_op_count = 0
	srv.active = false
}

// server_dispatch_line answers one request line exactly as a connected
// client's: validated once by parse_request, then a registered host op, the
// edit source (use_edits), or the built-in dispatch. The reply is owned by the
// caller. It does not rebuild: when applied, the caller rebuilds the frame
// before the next request, as server_poll does. Script runners use it so a
// scripted driver request takes the socket's path.
server_dispatch_line :: proc(
	srv: ^Server,
	frame: dagda.Frame,
	handler: dagda.Action_Handler,
	user_data: rawptr,
	source: Edit_Source,
	use_edits: bool,
	line: string,
	client: ^Client_Conn = nil,
) -> (reply: string, applied: bool) {
	req, parsed := parse_request(line)
	defer if parsed { request_destroy(&req) }

	// Redact auth requests (and any malformed line mentioning "token") before
	// invoking the trace observer so secrets never reach trace logs while every
	// external response—including Unauthorized and Permission_Denied—is still observed.
	observed_line := line
	if parsed && req.op == "auth" {
		observed_line = `{"op":"auth","token":"[REDACTED]"}`
	} else if !parsed && strings.contains(line, "\"token\"") {
		observed_line = `{"redacted":true}`
	}
	if srv.observer.request != nil {
		srv.observer.request(srv.observer.ctx, observed_line)
	}
	defer if srv.observer.reply != nil {
		srv.observer.reply(srv.observer.ctx, observed_line, reply, applied)
	}

	if !parsed {
		return reply_error("Malformed_Request"), false
	}
	if client != nil && srv.policy.enabled {
		if req.op == "auth" {
			count_changed: bool
			reply, count_changed = handle_auth_request(srv, client, req)
			if count_changed && srv.policy.on_clients_changed != nil {
				if srv.policy.on_clients_changed(srv.policy.on_clients_changed_data, srv.authenticated_clients) {
					applied = true
				}
			}
			return reply, applied
		}
		if !client.authenticated {
			return reply_error("Unauthorized"), false
		}
		if ok_auth, err_code := authorize_request(srv, frame, client.scopes, req); !ok_auth {
			return reply_error(err_code), false
		}
	}
	if host_op, is_host := find_host_op(srv, req.op); is_host {
		return host_op.handle(host_op.ctx, frame, req)
	}
	if use_edits {
		return dispatch_edits_op(frame, handler, user_data, source, req)
	}
	return dispatch_op(frame, handler, user_data, req)
}

// server_poll accepts connections, reads complete newline-delimited requests,
// dispatches them against the current frame, and flushes replies. When an
// invoke applies, rebuild_frame is called immediately before queueing the reply
// so pipelined requests see the updated state. If rebuild_frame returns false,
// Frame_Invalid is returned, further request processing stops immediately, and
// rebuild_failed is reported so the host can exit cleanly.
server_poll :: proc(
	srv: ^Server,
	frame: ^dagda.Frame,
	handler: dagda.Action_Handler,
	user_data: rawptr,
	rebuild_ctx: rawptr,
	rebuild_frame: proc(ctx: rawptr) -> bool,
) -> (any_applied: bool, rebuild_failed: bool) {
	return server_poll_source(srv, frame, handler, user_data, {}, false, rebuild_ctx, rebuild_frame)
}

// server_poll_edits is server_poll with an advertised-edit source:
// edits / preview / commit requests dispatch through it while
// inspect and invoke keep their existing behavior.
server_poll_edits :: proc(
	srv: ^Server,
	frame: ^dagda.Frame,
	handler: dagda.Action_Handler,
	user_data: rawptr,
	source: Edit_Source,
	rebuild_ctx: rawptr,
	rebuild_frame: proc(ctx: rawptr) -> bool,
) -> (any_applied: bool, rebuild_failed: bool) {
	return server_poll_source(srv, frame, handler, user_data, source, true, rebuild_ctx, rebuild_frame)
}

@(private = "file")
Single_Window_Router :: struct {
	frame:         ^dagda.Frame,
	handler:       dagda.Action_Handler,
	user_data:     rawptr,
	source:        Edit_Source,
	use_edits:     bool,
	rebuild_ctx:   rawptr,
	rebuild_frame: proc(ctx: rawptr) -> bool,
}

@(private = "file")
single_window_resolve :: proc(ctx: rawptr, has_window: bool, window_id: u64) -> (Window_Target, string, bool) {
	r := (^Single_Window_Router)(ctx)
	if has_window && window_id != 1 {
		return {}, "Unknown_Window", false
	}
	return Window_Target{
		frame         = r.frame^,
		handler       = r.handler,
		user_data     = r.user_data,
		source        = r.source,
		use_edits     = r.use_edits,
		rebuild_ctx   = r.rebuild_ctx,
		rebuild_frame = r.rebuild_frame,
	}, "", true
}

// server_wait_requests appends the sockets server_poll services, with the
// same read and write interest: the listening socket, then each client that
// can still send a request or has a reply left to write.
server_wait_requests :: proc(srv: ^Server, out: ^[dynamic]Socket_Poll_Request) {
	if !srv.active {
		return
	}
	append(out, Socket_Poll_Request{fd = srv.listen_fd, want_read = true})
	for client in srv.clients {
		req := Socket_Poll_Request{
			fd         = client.fd,
			want_read  = !client.eof,
			want_write = client.out_sent < len(client.out_buf),
		}
		if req.want_read || req.want_write {
			append(out, req)
		}
	}
}

server_poll_source :: proc(
	srv: ^Server,
	frame: ^dagda.Frame,
	handler: dagda.Action_Handler,
	user_data: rawptr,
	source: Edit_Source,
	use_edits: bool,
	rebuild_ctx: rawptr,
	rebuild_frame: proc(ctx: rawptr) -> bool,
) -> (any_applied: bool, rebuild_failed: bool) {
	router := Single_Window_Router{
		frame         = frame,
		handler       = handler,
		user_data     = user_data,
		source        = source,
		use_edits     = use_edits,
		rebuild_ctx   = rebuild_ctx,
		rebuild_frame = rebuild_frame,
	}
	return server_poll_internal(srv, &router, single_window_resolve)
}

@(private = "package")
server_poll_internal :: proc(
	srv: ^Server,
	router_ctx: rawptr,
	resolve: Window_Resolve_Proc,
) -> (any_applied: bool, rebuild_failed: bool) {
	if !srv.active {
		return false, false
	}

	for {
		conn, accepted := socket_accept(srv.listen_fd)
		if !accepted {
			break
		}
		if len(srv.clients) >= MAX_CLIENTS || !set_nonblocking_socket(conn) {
			close_socket(conn)
			continue
		}
		append(&srv.clients, Client_Conn{fd = conn})
	}

	if len(srv.clients) == 0 {
		return false, false
	}

	poll_requests := make([]Socket_Poll_Request, len(srv.clients))
	defer delete(poll_requests)
	poll_results := make([]Socket_Poll_Result, len(srv.clients))
	defer delete(poll_results)
	for i in 0 ..< len(srv.clients) {
		poll_requests[i] = {
			fd         = srv.clients[i].fd,
			want_read  = !srv.clients[i].eof,
			want_write = srv.clients[i].out_sent < len(srv.clients[i].out_buf),
		}
	}

	ready := socket_poll(poll_requests, poll_results)
	if ready <= 0 {
		return false, false
	}

	read_buf: [4096]u8
	i := 0
	for i < len(srv.clients) {
		revents := poll_results[i]
		client := &srv.clients[i]

		if revents.err {
			client.drop = true
		}

		queued_reply := false
		if !client.drop && !rebuild_failed && (revents.read || revents.hup) && !client.eof {
			for {
				n, recv_err := socket_recv(client.fd, raw_data(read_buf[:]), len(read_buf))
				if n > 0 {
					append(&client.in_buf, ..read_buf[:n])
					if len(client.in_buf) > MAX_REQUEST_BYTES {
						err_reply := reply_error("Malformed_Request")
						append(&client.out_buf, ..transmute([]u8)err_reply)
						append(&client.out_buf, '\n')
						queued_reply = true
						delete(err_reply)
						clear(&client.in_buf)
						client.eof = true
						break
					}
					for !rebuild_failed {
						nl := -1
						for j in 0 ..< len(client.in_buf) {
							if client.in_buf[j] == '\n' {
								nl = j
								break
							}
						}
						if nl < 0 {
							break
						}
						line_end := nl
						if line_end > 0 && client.in_buf[line_end - 1] == '\r' {
							line_end -= 1
						}
						line := string(client.in_buf[:line_end])
						reply, applied, req_rebuild_ctx, req_rebuild_frame := server_dispatch_line_routed(
							srv,
							router_ctx,
							resolve,
							line,
							client,
						)

						remaining := len(client.in_buf) - (nl + 1)
						if remaining > 0 {
							copy(client.in_buf[:remaining], client.in_buf[nl + 1:])
						}
						resize(&client.in_buf, remaining)

						if applied {
							any_applied = true
							if req_rebuild_frame != nil && !req_rebuild_frame(req_rebuild_ctx) {
								delete(reply)
								err_reply := reply_error("Frame_Invalid")
								append(&client.out_buf, ..transmute([]u8)err_reply)
								append(&client.out_buf, '\n')
								queued_reply = true
								delete(err_reply)
								clear(&client.in_buf)
								rebuild_failed = true
								break
							}
						}

						append(&client.out_buf, ..transmute([]u8)reply)
						append(&client.out_buf, '\n')
						queued_reply = true
						delete(reply)
					}
					if rebuild_failed {
						break
					}
				} else if n == 0 {
					client.eof = true
					clear(&client.in_buf)
					break
				} else {
					if recv_err != .Again {
						client.drop = true
					}
					break
				}
			}
		}

		if !client.drop && client.out_sent < len(client.out_buf) && (revents.write || queued_reply) {
			send_fn: Socket_Send_Proc = socket_send
			if server_send_override != nil {
				send_fn = server_send_override
			}
			for client.out_sent < len(client.out_buf) {
				rem := client.out_buf[client.out_sent:]
				n, send_err := send_fn(client.fd, raw_data(rem), len(rem))
				if n > 0 {
					client.out_sent += n
				} else if send_err == .Again {
					break
				} else {
					client.drop = true
					break
				}
			}
			compact_out_buf(client)
		}

		if client.drop || (client.eof && client.out_sent >= len(client.out_buf)) {
			was_auth := client.authenticated
			client_destroy(client)
			ordered_remove(&srv.clients, i)
			for k := i; k + 1 < len(poll_results); k += 1 {
				poll_results[k] = poll_results[k + 1]
				poll_requests[k] = poll_requests[k + 1]
			}
			if was_auth && srv.authenticated_clients > 0 {
				srv.authenticated_clients -= 1
				if srv.policy.on_clients_changed != nil {
					if srv.policy.on_clients_changed(srv.policy.on_clients_changed_data, srv.authenticated_clients) {
						any_applied = true
						if resolve != nil {
							if t, _, ok_t := resolve(router_ctx, false, 0); ok_t && t.rebuild_frame != nil {
								if !t.rebuild_frame(t.rebuild_ctx) {
									rebuild_failed = true
								}
							}
						}
					}
				}
			}
			continue
		}
		if rebuild_failed {
			break
		}
		i += 1
	}

	return any_applied, rebuild_failed
}
