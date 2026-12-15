package driver

import "core:crypto"
import "core:encoding/json"
import "core:strings"
import "dagda:dagda"

// Scope names a permission class a driver client may hold.
// Scopes cover both current built-in driver ops and incoming host ops
// (capture/tree, trace/script, and native dialogs) so authorization stays
// unified as those tracks land.
Scope :: enum u8 {
	Inspect, // inspect, hit-test, edits, tree
	Preview, // read-only edit validation: preview (also granted by .Edit)
	Invoke,  // invoke (further constrained by Policy.allowed_invoke_roles)
	Edit,    // mutating edits: commit (and preview; further constrained by Policy.allowed_edit_roles)
	Capture, // capture, screenshot
	Trace,   // trace, script, run-script, replay, perf, logs
	Dialog,  // dialog, dialog-mode, dialog-answer, file-dialog, dialog-open, dialog-save, native-dialog
	// Input: synthetic local input (click, key, text) through the input host
	// op (#148). It reaches whatever a person could, so it is never implied by
	// another scope, and is refused outright while the policy sets role
	// allowlists (input cannot be confined to listed roles).
	Input,
}

Scopes :: bit_set[Scope]

// Token_Grant binds a secret token to the scopes it grants a client connection.
// Empty tokens are never valid and never match.
Token_Grant :: struct {
	token:  string,
	scopes: Scopes,
}

// Policy configures per-launch driver authentication and per-operation
// authorization. Policy and its token grants are fixed for the lifetime of a
// running Server; stop and restart the server to reconfigure them. The zero
// value (enabled == false) preserves unauthenticated local driver access for
// existing apps and tests.
Policy :: struct {
	enabled:                 bool,
	tokens:                  []Token_Grant,
	token_file:              string, // optional: server generates a 256-bit hex token and writes it 0600 here
	token_file_scopes:       Scopes, // scopes granted to token_file; defaults to {.Inspect} when empty
	allowed_invoke_roles:    []string,
	allowed_edit_roles:      []string,
	on_clients_changed:      proc(user_data: rawptr, authenticated_clients: int) -> bool,
	on_clients_changed_data: rawptr,
}

scope_name :: proc(s: Scope) -> string {
	switch s {
	case .Inspect: return "inspect"
	case .Preview: return "preview"
	case .Invoke:  return "invoke"
	case .Edit:    return "edit"
	case .Capture: return "capture"
	case .Trace:   return "trace"
	case .Dialog:  return "dialog"
	case .Input:   return "input"
	}
	return ""
}

// required_scope_for_op maps a driver request "op" to its required Scope.
// Unknown ops return known=false so authorize_request can consult registered
// Host_Op access classes or fail closed.
required_scope_for_op :: proc(op: string) -> (scope: Scope, known: bool) {
	switch op {
	case "inspect", "hit-test", "edits", "tree", "windows", "tray":
		return .Inspect, true
	case "preview":
		return .Preview, true
	case "invoke":
		return .Invoke, true
	case "commit":
		return .Edit, true
	case "capture", "screenshot", "snap", "snapshot":
		return .Capture, true
	case "trace", "script", "run-script", "replay", "perf", "logs":
		return .Trace, true
	case "dialog", "dialog-mode", "dialog-answer", "file-dialog", "dialog-open", "dialog-save", "native-dialog":
		return .Dialog, true
	case "input":
		return .Input, true
	}
	return .Inspect, false
}

// constant_time_equal compares two non-empty secret strings in constant time
// over the shorter length and requires equal length. Empty strings never match.
@(private = "package")
constant_time_equal :: proc(a, b: string) -> bool {
	if len(a) == 0 || len(b) == 0 || len(a) != len(b) {
		return false
	}
	diff: u8 = 0
	for i in 0 ..< len(a) {
		diff |= a[i] ~ b[i]
	}
	return diff == 0
}

// generate_launch_token produces 32 CSPRNG bytes encoded as 64 lowercase hex
// characters for a per-launch driver authentication token.
@(private = "package")
generate_launch_token :: proc(out: ^[64]u8) -> bool {
	hex := "0123456789abcdef"
	raw: [32]u8
	crypto.rand_bytes(raw[:])
	all_zero := true
	for b, i in raw {
		if b != 0 {
			all_zero = false
		}
		out[i * 2] = hex[b >> 4]
		out[i * 2 + 1] = hex[b & 0x0f]
	}
	return !all_zero
}

@(private = "file")
role_in_allowlist :: proc(role: string, allowed: []string) -> bool {
	for r in allowed {
		if r == role {
			return true
		}
	}
	return false
}

@(private = "package")
write_scopes_reply :: proc(scopes: Scopes) -> string {
	b: strings.Builder
	strings.builder_init(&b)
	strings.write_string(&b, "{\"ok\":true,\"authenticated\":true,\"scopes\":[")
	first := true
	for s in Scope {
		if s in scopes {
			if !first {
				strings.write_byte(&b, ',')
			}
			write_json_string(&b, scope_name(s))
			first = false
		}
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b)
}

// handle_auth_request processes {"op":"auth","token":"..."} from a canonical
// parsed Request against the server's generated per-launch token and configured
// Token_Grants.
@(private = "package")
handle_auth_request :: proc(srv: ^Server, client: ^Client_Conn, req: Request) -> (reply: string, count_changed: bool) {
	token, has_token := get_string(req.obj, "token")
	if !has_token || len(token) == 0 {
		return reply_error("Unauthorized"), false
	}

	matched := false
	granted: Scopes
	if srv.has_generated_token {
		gen := string(srv.generated_token_buf[:])
		if constant_time_equal(token, gen) {
			matched = true
			granted = srv.policy.token_file_scopes
			if granted == {} {
				granted = {.Inspect}
			}
		}
	}
	if !matched {
		for grant in srv.policy.tokens {
			if constant_time_equal(token, grant.token) {
				matched = true
				granted = grant.scopes
				break
			}
		}
	}
	if !matched {
		return reply_error("Unauthorized"), false
	}

	was_auth := client.authenticated
	client.authenticated = true
	client.scopes = granted
	if !was_auth {
		srv.authenticated_clients += 1
		count_changed = true
	}
	return write_scopes_reply(granted), count_changed
}

// authorize_request checks whether an authenticated client holding scopes may
// execute canonical req against frame under srv.policy (checking built-in op
// scopes, registered Host_Op access classes, role allowlists, and script child
// operations).
@(private = "package")
authorize_request :: proc(
	srv: ^Server,
	frame: dagda.Frame,
	scopes: Scopes,
	req: Request,
) -> (allowed: bool, err_code: string) {
	policy := srv.policy
	op := req.op
	req_scope, known := required_scope_for_op(op)
	if !known {
		// Fall back to registered Host_Op access class; unknown ops fail closed.
		access, reg := op_access(srv, op)
		if !reg {
			return false, "Permission_Denied"
		}
		switch access {
		case .Read:    req_scope = .Inspect
		case .Capture: req_scope = .Capture
		case .Mutate:  req_scope = .Invoke
		}
	}
	if req_scope == .Preview {
		if !(.Preview in scopes) && !(.Edit in scopes) {
			return false, "Permission_Denied"
		}
	} else if !(req_scope in scopes) {
		return false, "Permission_Denied"
	}

	if req_scope == .Input && (len(policy.allowed_invoke_roles) > 0 || len(policy.allowed_edit_roles) > 0) {
		return false, "Permission_Denied"
	}

	if op == "invoke" && len(policy.allowed_invoke_roles) > 0 {
		id_val, found_id, ok_id := extract_top_level_u64(req.line, "id")
		if !found_id || !ok_id {
			return false, "Permission_Denied"
		}
		target_id := dagda.Object_Id(id_val)
		if el, found := dagda.find(frame, target_id); found {
			if !role_in_allowlist(el.info.role, policy.allowed_invoke_roles) {
				return false, "Permission_Denied"
			}
		} else if link, is_link := dagda.text_link_find_action(frame, target_id); is_link {
			link_role := link.role
			if len(link_role) == 0 {
				if parent, has_parent := dagda.find(frame, link.id); has_parent {
					link_role = parent.info.role
				}
			}
			if !role_in_allowlist(link_role, policy.allowed_invoke_roles) {
				return false, "Permission_Denied"
			}
		} else {
			return false, "Permission_Denied"
		}
	}

	if (op == "preview" || op == "commit") && len(policy.allowed_edit_roles) > 0 {
		id_val, found_id, ok_id := extract_top_level_u64(req.line, "id")
		if !found_id || !ok_id {
			return false, "Permission_Denied"
		}
		el, found := dagda.find(frame, dagda.Object_Id(id_val))
		if !found || !role_in_allowlist(el.info.role, policy.allowed_edit_roles) {
			return false, "Permission_Denied"
		}
	}

	// If a script/replay request carries child operations ("steps" or "ops"),
	// every child op must also be authorized under the client's scopes and
	// role allowlists (no privilege escalation through script dispatch).
	if op == "script" || op == "run-script" || op == "replay" {
		if !authorize_script_children(srv, frame, scopes, req.obj) {
			return false, "Permission_Denied"
		}
	}

	return true, ""
}

@(private = "file")
authorize_script_children :: proc(srv: ^Server, frame: dagda.Frame, scopes: Scopes, obj: json.Object) -> bool {
	for field_name in ([2]string{"steps", "ops"}) {
		raw_list, has_list := obj[field_name]
		if !has_list {
			continue
		}
		arr, is_arr := raw_list.(json.Array)
		if !is_arr {
			return false
		}
		for item in arr {
			child_obj, ok_child := item.(json.Object)
			if !ok_child {
				return false
			}
			child_op, has_op := get_string(child_obj, "op")
			if !has_op || child_op == "auth" || child_op == "script" || child_op == "run-script" || child_op == "replay" {
				return false
			}
			req_scope, known := required_scope_for_op(child_op)
			if !known {
				access, reg := op_access(srv, child_op)
				if !reg {
					return false
				}
				switch access {
				case .Read:    req_scope = .Inspect
				case .Capture: req_scope = .Capture
				case .Mutate:  req_scope = .Invoke
				}
			}
			if req_scope == .Preview {
				if !(.Preview in scopes) && !(.Edit in scopes) {
					return false
				}
			} else if !(req_scope in scopes) {
				return false
			}
			if req_scope == .Input && (len(srv.policy.allowed_invoke_roles) > 0 || len(srv.policy.allowed_edit_roles) > 0) {
				return false
			}
			if child_op == "invoke" && len(srv.policy.allowed_invoke_roles) > 0 {
				id_v, ok_id := child_obj["id"]
				if !ok_id {
					return false
				}
				id_int, is_int := id_v.(json.Integer)
				if !is_int || id_int < 0 {
					return false
				}
				target_id := dagda.Object_Id(u64(id_int))
				if el, found := dagda.find(frame, target_id); found {
					if !role_in_allowlist(el.info.role, srv.policy.allowed_invoke_roles) {
						return false
					}
				} else if link, is_link := dagda.text_link_find_action(frame, target_id); is_link {
					// Same rule as a direct invoke: an empty link role falls back to its element's role.
					link_role := link.role
					if len(link_role) == 0 {
						if parent, has_parent := dagda.find(frame, link.id); has_parent {
							link_role = parent.info.role
						}
					}
					if !role_in_allowlist(link_role, srv.policy.allowed_invoke_roles) {
						return false
					}
				} else {
					return false
				}
			}
			if (child_op == "preview" || child_op == "commit") && len(srv.policy.allowed_edit_roles) > 0 {
				id_v, ok_id := child_obj["id"]
				if !ok_id {
					return false
				}
				id_int, is_int := id_v.(json.Integer)
				if !is_int || id_int < 0 {
					return false
				}
				el, found := dagda.find(frame, dagda.Object_Id(u64(id_int)))
				if !found || !role_in_allowlist(el.info.role, srv.policy.allowed_edit_roles) {
					return false
				}
			}
		}
	}
	return true
}
