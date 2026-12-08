package driver

import "dagda:dagda"

// Host operations are driver requests a host answers itself, because the
// pure frame cannot: capture and tree need the renderer (#146), file dialogs
// need the dialog state (#155). A host registers each op by name once; the
// server routes a request whose "op" names a registered op to its handler and
// every other request to the ordinary dispatch, unchanged.
//
// Every op, built-in or registered, has an access class. The server does not
// enforce it yet: it is the single point where driver authorization (#175)
// decides whether a connection may run a request.

Op_Access :: enum u8 {
	Read,    // observes semantic state: inspect, hit-test, tree, edits
	Capture, // reads painted pixels, which may show what the tree withholds
	Mutate,  // changes app state: invoke, preview, commit, answering a dialog
}

// Host_Op_Proc answers one request for a registered op. req is already
// validated and parsed (see parse_request): read arguments from req.obj; it
// is freed after the call. The reply is owned by the caller (as dispatch's). applied reports a state change: the
// server then rebuilds the frame before replying, as after an invoke.
Host_Op_Proc :: #type proc(ctx: rawptr, frame: dagda.Frame, req: Request) -> (reply: string, applied: bool)

Host_Op :: struct {
	name:   string, // the request's "op" value; must outlive the server
	access: Op_Access,
	ctx:    rawptr,
	handle: Host_Op_Proc,
}

MAX_HOST_OPS :: 48 // run registers 31 with the inspector (#296); room for more

Host_Op_Error :: enum u8 {
	None,
	Invalid,   // empty name or nil handler
	Built_In,  // the name is an ordinary driver op
	Duplicate, // the name is already registered on this server
	Full,      // MAX_HOST_OPS reached
}

BUILT_IN_OPS :: [?]struct {
	name:   string,
	access: Op_Access,
}{
	{"inspect", .Read},
	{"hit-test", .Read},
	{"edits", .Read},
	{"invoke", .Mutate},
	{"preview", .Mutate},
	{"commit", .Mutate},
}

// server_register_op adds op to srv. A name can be registered once per
// server, and never one of the built-in ops, so two host features cannot
// silently replace each other's handler.
server_register_op :: proc(srv: ^Server, op: Host_Op) -> Host_Op_Error {
	if len(op.name) == 0 || op.handle == nil {
		return .Invalid
	}
	if op.name == "auth" {
		return .Built_In
	}
	for b in BUILT_IN_OPS {
		if b.name == op.name {
			return .Built_In
		}
	}
	for existing in srv.host_ops[:srv.host_op_count] {
		if existing.name == op.name {
			return .Duplicate
		}
	}
	if srv.host_op_count >= MAX_HOST_OPS {
		return .Full
	}
	srv.host_ops[srv.host_op_count] = op
	srv.host_op_count += 1
	return .None
}

// op_access is the access class of a request's op on srv: a built-in op or a
// registered one. ok is false for an op the server does not know.
op_access :: proc(srv: ^Server, op: string) -> (access: Op_Access, ok: bool) {
	for b in BUILT_IN_OPS {
		if b.name == op {
			return b.access, true
		}
	}
	for h in srv.host_ops[:srv.host_op_count] {
		if h.name == op {
			return h.access, true
		}
	}
	return .Read, false
}

// find_host_op returns the registered op named op, the canonical name
// parse_request returned for a request.
find_host_op :: proc(srv: ^Server, op: string) -> (host_op: Host_Op, ok: bool) {
	for h in srv.host_ops[:srv.host_op_count] {
		if h.name == op {
			return h, true
		}
	}
	return {}, false
}

// request_access is what an authorization gate (#175) asks before a request
// runs: the canonical op of line and its access class. scanned is false for a
// request the server answers Malformed_Request without dispatching; known is
// false for an op neither built in nor registered (Unknown_Operation).
request_access :: proc(srv: ^Server, line: string) -> (access: Op_Access, known: bool, scanned: bool) {
	req, ok := parse_request(line)
	if !ok {
		return .Read, false, false
	}
	defer request_destroy(&req)
	access, known = op_access(srv, req.op)
	return access, known, true
}
