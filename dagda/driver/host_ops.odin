package driver

import "core:encoding/json"
import "core:strings"
import "dagda:dagda"

// Host operations are driver requests a host answers itself, because the
// pure frame cannot: capture and tree need the renderer (#146), file dialogs
// need the dialog state (#155). A host registers each op by name once; the
// server routes a request whose "op" names a registered op to its handler and
// every other request to the ordinary dispatch, unchanged.
//
// Every op, built-in or registered, has an access class. When Policy.enabled
// is true, driver authorization (#175) checks every request centrally before
// invoking either a registered Host_Op or ordinary dispatch.

Op_Access :: enum u8 {
	Read,    // observes semantic state: inspect, hit-test, tree, edits
	Capture, // reads painted pixels, which may show what the tree withholds
	Mutate,  // changes app state: invoke, preview, commit, answering a dialog
}

// Host_Op_Proc answers one request line for a registered op. The reply is
// owned by the caller (as dispatch's). applied reports a state change: the
// server then rebuilds the frame before replying, as after an invoke.
Host_Op_Proc :: #type proc(ctx: rawptr, frame: dagda.Frame, line: string) -> (reply: string, applied: bool)

Host_Op :: struct {
	name:   string, // the request's "op" value; must outlive the server
	access: Op_Access,
	ctx:    rawptr,
	handle: Host_Op_Proc,
}

MAX_HOST_OPS :: 16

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
	{"preview", .Read},
	{"commit", .Mutate},
}

// server_register_op adds op to srv. A name can be registered once per
// server, and never one of the built-in ops (or "auth"), so two host features
// cannot silently replace each other's handler.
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

// request_op returns the unique top-level "op" string of a request line; the
// caller deletes it. Nested "op" keys are ignored. Ambiguous requests with
// duplicate top-level "op" keys or non-string "op" values return ok=false so
// authorization, host extensions, and built-in dispatch share one identity.
request_op :: proc(line: string, allocator := context.allocator) -> (op: string, ok: bool) {
	t := json.make_tokenizer(line, .JSON, true)
	depth := 0
	key_matches := false
	pending := false
	found := false
	result := ""
	for {
		token, err := json.get_token(&t)
		if token.kind == .EOF {
			if found {
				return result, true
			}
			return "", false
		}
		if err != .None {
			if found {
				delete(result, allocator)
			}
			return "", false
		}
		if pending {
			pending = false
			if depth == 1 {
				if token.kind != .String || found {
					if found {
						delete(result, allocator)
					}
					return "", false
				}
				v, perr := json.parse_string(token.text, .JSON, true, allocator)
				if perr != .None {
					return "", false
				}
				s, is_str := v.(json.String)
				if !is_str {
					json.destroy_value(v, allocator)
					return "", false
				}
				result = string(s)
				found = true
			}
		}
		#partial switch token.kind {
		case .Open_Brace, .Open_Bracket:
			depth += 1
		case .Close_Brace, .Close_Bracket:
			depth -= 1
		case .String:
			if depth == 1 {
				key_matches = is_key_name(token.text, "op")
			}
		case .Colon:
			if depth == 1 && key_matches {
				pending = true
			}
			key_matches = false
		}
	}
}

// find_host_op_by_name returns the registered host op matching a validated
// top-level op name.
find_host_op_by_name :: proc(srv: ^Server, name: string) -> (op: Host_Op, ok: bool) {
	for h in srv.host_ops[:srv.host_op_count] {
		if h.name == name {
			return h, true
		}
	}
	return {}, false
}

// find_host_op returns the registered op a request line names.
find_host_op :: proc(srv: ^Server, line: string) -> (op: Host_Op, ok: bool) {
	if srv.host_op_count == 0 {
		return {}, false
	}
	name, has := request_op(line)
	if !has {
		return {}, false
	}
	defer delete(name)
	return find_host_op_by_name(srv, name)
}
