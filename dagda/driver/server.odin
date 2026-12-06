package driver

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "dagda:dagda"

Client_Conn :: struct {
	fd:       Socket_Handle,
	in_buf:   [dynamic]u8,
	out_buf:  [dynamic]u8,
	out_sent: int,
	eof:      bool,
	drop:     bool,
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
	active:         bool,
	path:           string,
	path_allocator: mem.Allocator,
	listen_fd:      Socket_Handle,
	identity:       Endpoint_Identity,
	clients:        [dynamic]Client_Conn,
	// Ops the host answers itself (see host_ops.odin), registered with
	// server_register_op or server_register_view.
	host_ops:       [MAX_HOST_OPS]Host_Op,
	host_op_count:  int,
	// Optional; sees every request line and its reply (see Request_Observer).
	observer:       Request_Observer,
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
	if !set_nonblocking_socket(listen_fd) {
		close_socket(listen_fd)
		remove_unix_owned(path, identity)
		fmt.eprintf("could not configure non-blocking socket on %s\n", path)
		return false
	}
	srv.active = true
	srv.path = owned_path
	srv.path_allocator = allocator
	srv.listen_fd = listen_fd
	srv.identity = identity
	fmt.printf("Listening %s\n", srv.path)
	_ = os.flush(os.stdout)
	return true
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
) -> (reply: string, applied: bool) {
	if srv.observer.request != nil {
		srv.observer.request(srv.observer.ctx, line)
	}
	defer if srv.observer.reply != nil {
		srv.observer.reply(srv.observer.ctx, line, reply, applied)
	}
	req, parsed := parse_request(line)
	if !parsed {
		return reply_error("Malformed_Request"), false
	}
	defer request_destroy(&req)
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
	if !srv.active {
		return false, false
	}

	for {
		conn, accepted := socket_accept(srv.listen_fd)
		if !accepted {
			break
		}
		if !set_nonblocking_socket(conn) {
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
						reply: string
						applied: bool
						reply, applied = server_dispatch_line(srv, frame^, handler, user_data, source, use_edits, line)

						remaining := len(client.in_buf) - (nl + 1)
						if remaining > 0 {
							copy(client.in_buf[:remaining], client.in_buf[nl + 1:])
						}
						resize(&client.in_buf, remaining)

						if applied {
							any_applied = true
							if rebuild_frame != nil && !rebuild_frame(rebuild_ctx) {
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
			client_destroy(client)
			ordered_remove(&srv.clients, i)
			for k := i; k + 1 < len(poll_results); k += 1 {
				poll_results[k] = poll_results[k + 1]
				poll_requests[k] = poll_requests[k + 1]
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
