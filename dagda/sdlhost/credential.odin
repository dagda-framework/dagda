package sdlhost

import "core:mem"
import "core:strings"
import "core:unicode/utf8"

// OS credential store API (#351).
//
// Stores, retrieves and deletes secrets (such as session tokens or API keys)
// in the operating system's credential store rather than in files:
//   - macOS:   Keychain Services (generic password items via Security.framework)
//   - Windows: Credential Manager (generic credentials via advapi32)
//   - Linux:   Secret Service over D-Bus (org.freedesktop.secrets via libdbus-1)
//
// Blocking and thread safety:
//   credential_set, credential_get and credential_delete perform blocking OS
//   IPC or disk I/O and may trigger a system unlock prompt. Call them from a
//   worker thread, NEVER from the host thread (App.view, App.canvas,
//   App.handle, or any App.on_* callback). Publish the non-secret outcome under
//   your own synchronization and wake the host with sdlhost.request_rebuild.
//   All three procedures are safe to call concurrently from worker threads.
//
// No leaks:
//   Secrets are never written to Dagda traces, host logs or driver output.
//   Error values and credential_error_string never include service, account or
//   secret text. Callers should release secrets returned by credential_get with
//   credential_secret_destroy so secret bytes are explicitly zeroed before
//   being freed.

Credential_Error :: enum {
	None,
	Invalid_Argument, // empty, NUL-containing or non-UTF-8 service/account, or oversized secret
	Not_Found,        // no credential stored for (service, account)
	Unavailable,      // no OS credential store / keyring is running or reachable
	Locked,           // credential store / keychain is locked or interaction is disallowed
	Access_Denied,    // OS denied access or the user cancelled an unlock prompt
	Out_Of_Memory,    // memory allocation failed
	Unsupported,      // target OS has no credential store backend
	Failed,           // other OS credential store failure
}

// credential_error_string returns a fixed, human-readable description of err.
// It never includes any service, account or secret bytes.
credential_error_string :: proc(err: Credential_Error) -> string {
	switch err {
	case .None:             return "ok"
	case .Invalid_Argument: return "invalid credential argument"
	case .Not_Found:        return "credential not found"
	case .Unavailable:      return "credential store unavailable"
	case .Locked:           return "credential store locked"
	case .Access_Denied:    return "credential store access denied"
	case .Out_Of_Memory:    return "out of memory"
	case .Unsupported:      return "credential store unsupported on this platform"
	case .Failed:           return "credential store operation failed"
	}
	return "credential store operation failed"
}

// credential_zero explicitly wipes buf in place so secret bytes are not left
// behind in memory.
credential_zero :: proc "contextless" (buf: []u8) {
	if len(buf) > 0 {
		mem.zero_explicit(raw_data(buf), len(buf))
	}
}

// credential_secret_destroy explicitly zeroes a secret string returned by
// credential_get, frees it using allocator, and clears secret^ to "".
credential_secret_destroy :: proc(secret: ^string, allocator := context.allocator) {
	if secret == nil {
		return
	}
	if len(secret^) > 0 {
		mem.zero_explicit(raw_data(secret^), len(secret^))
		delete(secret^, allocator)
	}
	secret^ = ""
}

// credential_valid_key validates a service or account identifier: non-empty,
// valid UTF-8, and free of embedded NUL bytes (required by C, Win32 and D-Bus
// string APIs).
@(private = "package")
credential_valid_key :: proc(s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	if strings.index_byte(s, 0) >= 0 {
		return false
	}
	return utf8.valid_string(s)
}

// credential_encode_target_name builds an injective, readable target name from
// (service, account) for stores keyed by a single target string (Windows
// Credential Manager). Escapes '\' as "\\" and ':' as "\:" so the single
// unescaped ':' separator is unambiguous for all valid inputs.
@(private = "package")
credential_encode_target_name :: proc(service: string, account: string, allocator := context.allocator) -> (target: string, ok: bool) {
	extra := 1 // separator ':'
	for i in 0 ..< len(service) {
		if service[i] == '\\' || service[i] == ':' {
			extra += 1
		}
	}
	for i in 0 ..< len(account) {
		if account[i] == '\\' || account[i] == ':' {
			extra += 1
		}
	}
	total := len(service) + len(account) + extra
	buf, err := make([]u8, total, allocator)
	if err != nil || len(buf) != total {
		delete(buf, allocator)
		return "", false
	}
	pos := 0
	for i in 0 ..< len(service) {
		ch := service[i]
		if ch == '\\' || ch == ':' {
			buf[pos] = '\\'
			pos += 1
		}
		buf[pos] = ch
		pos += 1
	}
	buf[pos] = ':'
	pos += 1
	for i in 0 ..< len(account) {
		ch := account[i]
		if ch == '\\' || ch == ':' {
			buf[pos] = '\\'
			pos += 1
		}
		buf[pos] = ch
		pos += 1
	}
	return string(buf), true
}

// credential_set stores or overwrites secret under (service, account) in the
// OS credential store.
//
// Blocking: safe to call from a worker thread; do not call on the host thread.
credential_set :: proc(service: string, account: string, secret: string) -> Credential_Error {
	if !credential_valid_key(service) || !credential_valid_key(account) {
		return .Invalid_Argument
	}
	return platform_credential_set(service, account, secret)
}

// credential_get retrieves the secret stored under (service, account) from the
// OS credential store.
//
// Ownership: when err == .None, secret is owned by the caller (allocated with
// allocator when non-empty). Wipe and release it with
// credential_secret_destroy(&secret, allocator). When err != .None, secret is
// "" and nothing needs to be freed.
//
// Blocking: safe to call from a worker thread; do not call on the host thread.
credential_get :: proc(service: string, account: string, allocator := context.allocator) -> (secret: string, err: Credential_Error) {
	if !credential_valid_key(service) || !credential_valid_key(account) {
		return "", .Invalid_Argument
	}
	return platform_credential_get(service, account, allocator)
}

// credential_delete removes the secret stored under (service, account) from
// the OS credential store. Returns .Not_Found if no matching credential exists.
//
// Blocking: safe to call from a worker thread; do not call on the host thread.
credential_delete :: proc(service: string, account: string) -> Credential_Error {
	if !credential_valid_key(service) || !credential_valid_key(account) {
		return .Invalid_Argument
	}
	return platform_credential_delete(service, account)
}
