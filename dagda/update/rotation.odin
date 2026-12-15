package update

import "core:crypto/ed25519"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

// Signing-key rotation and persistence (#372, docs/updates.md).
//
// Lifecycle from compiled-in key K1 to rotated key K2:
//
//   1. Initial state: active_key = K1, has_next_key = false.
//   2. Transition announced: a valid, unexpired manifest for this app (with
//      version >= current_version) signed by K1 carries "next_key": "<K2>".
//      The app persists {base_key: K1, active_key: K1, next_key: K2} in its
//      app data directory. Both K1 and K2 are trusted during the transition.
//   3. Cutover: once the publisher signs a valid, unexpired manifest for this
//      app (with version >= current_version) with K2, the app promotes
//      active_key = K2, drops K1, and persists {base_key: K1, active_key: K2}
//      (plus a new next_key if that manifest already announces K3).
//   4. After transition: K1 is refused (Bad_Signature), even across restarts
//      of the old binary whose compiled-in key is still K1.
//   5. Shipping a new binary: when a new app binary is compiled with a
//      different Config.public_key:
//        - if it matches persisted active_key (the binary caught up to K2),
//          active_key stays K2 and any staged next_key (e.g. K3) is kept;
//        - otherwise (e.g. an out-of-band recovery build with a fresh key),
//          the old persisted state is ignored and only the compiled-in key is
//          trusted.

KEY_STATE_FORMAT :: 1
KEY_STATE_FILE :: "update-keys.json"
MAX_KEY_STATE_BYTES :: 4096

// Key_State holds the updater's current trust root and optional staged next key.
Key_State :: struct {
	base_key:     [32]u8, // compiled-in public key this state is rooted at
	active_key:   [32]u8, // current primary trusted key
	next_key:     [32]u8, // staged next key during transition
	has_next_key: bool,
}

// valid_public_key reports whether key is a valid, non-small-order Ed25519
// public key.
valid_public_key :: proc(key: [32]u8) -> bool {
	k := key
	pub: ed25519.Public_Key
	if !ed25519.public_key_set_bytes(&pub, k[:]) {
		return false
	}
	defer ed25519.public_key_clear(&pub)
	return pub._is_valid
}

// format_key_hex formats a 32-byte key as 64 lowercase hex digits.
format_key_hex :: proc(key: [32]u8, allocator := context.allocator) -> string {
	b := strings.builder_make_len_cap(0, 64, allocator)
	for x in key {
		fmt.sbprintf(&b, "%02x", x)
	}
	return strings.to_string(b)
}

// sanitize_app_id turns an app_id into a single safe directory component.
@(private)
sanitize_app_id :: proc(app_id: string, allocator := context.allocator) -> (string, bool) {
	if len(app_id) == 0 {
		return "", false
	}
	b := strings.builder_make_len_cap(0, len(app_id), allocator)
	for i in 0 ..< len(app_id) {
		c := app_id[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '-' || c == '_' {
			strings.write_byte(&b, c)
		} else {
			strings.write_byte(&b, '_')
		}
	}
	out := strings.to_string(b)
	if out == "." || out == ".." {
		delete(out, allocator)
		return "", false
	}
	return out, true
}

// default_state_dir returns <user_data_dir>/<app_id>/update for persisting
// accepted signing-key rotation state.
default_state_dir :: proc(app_id: string, allocator := context.allocator) -> (dir: string, ok: bool) {
	safe_id, id_ok := sanitize_app_id(app_id, context.temp_allocator)
	if !id_ok {
		return "", false
	}
	base, err := os.user_data_dir(context.temp_allocator)
	if err != nil || len(base) == 0 {
		return "", false
	}
	joined, jerr := filepath.join({base, safe_id, "update"}, allocator)
	if jerr != nil {
		return "", false
	}
	return joined, true
}

// key_state_path returns the full path to update-keys.json for config.
key_state_path :: proc(config: Config, allocator := context.allocator) -> (path: string, ok: bool) {
	dir := config.state_dir
	if len(dir) == 0 {
		d, d_ok := default_state_dir(config.app_id, context.temp_allocator)
		if !d_ok {
			return "", false
		}
		dir = d
	}
	joined, jerr := filepath.join({dir, KEY_STATE_FILE}, allocator)
	if jerr != nil {
		return "", false
	}
	return joined, true
}

// load_key_state reads persisted key rotation state from path if present.
// When no state file exists yet, returns the compiled-in key as active.
// If the file exists but cannot be read or parsed, fails closed with
// Bad_Signature so a corrupted state file never silently re-enables a
// dropped key.
load_key_state :: proc(path: string, compiled_key: [32]u8) -> (ks: Key_State, err: Error, detail: string) {
	initial := Key_State {
		base_key   = compiled_key,
		active_key = compiled_key,
	}
	if len(path) == 0 || !os.exists(path) {
		return initial, .None, ""
	}
	data, rerr := os.read_entire_file(path, context.temp_allocator)
	if rerr != nil {
		return {}, .Bad_Signature, "cannot read saved update key state"
	}
	if len(data) == 0 || len(data) > MAX_KEY_STATE_BYTES {
		return {}, .Bad_Signature, "saved update key state is corrupted"
	}
	val, perr := json.parse(data, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	if perr != nil {
		return {}, .Bad_Signature, "saved update key state is corrupted"
	}
	root, is_obj := val.(json.Object)
	if !is_obj {
		return {}, .Bad_Signature, "saved update key state is corrupted"
	}
	format, has_format := root["format"].(json.Integer)
	if !has_format || format != KEY_STATE_FORMAT {
		return {}, .Bad_Signature, "saved update key state has unsupported format"
	}
	base_str, has_base := root["base_key"].(json.String)
	active_str, has_active := root["active_key"].(json.String)
	if !has_base || !has_active {
		return {}, .Bad_Signature, "saved update key state is missing required keys"
	}
	base_key, base_ok := parse_public_key(base_str)
	active_key, active_ok := parse_public_key(active_str)
	if !base_ok || !active_ok || !valid_public_key(base_key) || !valid_public_key(active_key) {
		return {}, .Bad_Signature, "saved update key state has an invalid public key"
	}
	loaded := Key_State {
		base_key   = base_key,
		active_key = active_key,
	}
	if raw_next, has_next := root["next_key"]; has_next {
		next_str, is_str := raw_next.(json.String)
		if !is_str {
			return {}, .Bad_Signature, "saved update key state has an invalid next_key"
		}
		nk, nk_ok := parse_public_key(next_str)
		if !nk_ok || !valid_public_key(nk) || nk == active_key {
			return {}, .Bad_Signature, "saved update key state has an invalid next_key"
		}
		loaded.next_key = nk
		loaded.has_next_key = true
	}

	if loaded.base_key == compiled_key {
		return loaded, .None, ""
	}
	if loaded.active_key == compiled_key {
		// The app binary was updated to compile in the rotated active key;
		// re-root at compiled_key while preserving any staged next_key.
		loaded.base_key = compiled_key
		return loaded, .None, ""
	}
	// A new app binary was shipped with a different compiled-in key (for
	// example an out-of-band recovery build): the compiled-in key supersedes
	// the old key chain.
	return initial, .None, ""
}

// save_key_state atomically writes ks to path with private user permissions.
save_key_state :: proc(path: string, ks: Key_State) -> bool {
	if len(path) == 0 {
		return false
	}
	dir := filepath.dir(path)
	if len(dir) > 0 && !os.is_dir(dir) {
		if os.make_directory_all(dir, {.Read_User, .Write_User, .Execute_User}) != nil {
			return false
		}
	}
	b := strings.builder_make(context.temp_allocator)
	base_hex := format_key_hex(ks.base_key, context.temp_allocator)
	active_hex := format_key_hex(ks.active_key, context.temp_allocator)
	strings.write_string(&b, "{\n")
	fmt.sbprintf(&b, "  \"format\": %d,\n", KEY_STATE_FORMAT)
	fmt.sbprintf(&b, "  \"base_key\": %q,\n", base_hex)
	if ks.has_next_key {
		next_hex := format_key_hex(ks.next_key, context.temp_allocator)
		fmt.sbprintf(&b, "  \"active_key\": %q,\n", active_hex)
		fmt.sbprintf(&b, "  \"next_key\": %q\n", next_hex)
	} else {
		fmt.sbprintf(&b, "  \"active_key\": %q\n", active_hex)
	}
	strings.write_string(&b, "}\n")

	tmp_path := fmt.tprintf("%s.tmp.%d", path, os.get_pid())
	if os.write_entire_file(tmp_path, transmute([]u8)strings.to_string(b)) != nil {
		_ = os.remove(tmp_path)
		return false
	}
	_ = os.chmod(tmp_path, {.Read_User, .Write_User})
	if os.rename(tmp_path, path) != nil {
		_ = os.remove(tmp_path)
		return false
	}
	return true
}

// verify_with_keys checks the detached signature against active_key and, if
// staged, next_key. Reports whether verification succeeded and whether
// next_key was the key that verified it.
verify_with_keys :: proc(ks: Key_State, message: []u8, signature_file: []u8) -> (used_next: bool, ok: bool) {
	if verify_signature(ks.active_key, message, signature_file) {
		return false, true
	}
	if ks.has_next_key && verify_signature(ks.next_key, message, signature_file) {
		return true, true
	}
	return false, false
}

// apply_key_rotation updates ks after a verified, unexpired manifest for this
// app (with version >= current_version) has been parsed. Returns true when ks
// changed and must be persisted.
//
// Rules:
//   - If the manifest was signed by next_key (used_next == true), next_key is
//     promoted to active_key and the old active_key is dropped immediately.
//     If this manifest also announces a subsequent next_key, it is staged.
//   - If the manifest was signed by active_key (used_next == false) and
//     announces a distinct next_key, next_key is staged (or updated).
//   - A manifest signed by active_key without a next_key NEVER clears an
//     already-staged next_key, so replaying a pre-rotation unexpired manifest
//     cannot cancel a rotation.
apply_key_rotation :: proc(
	ks: ^Key_State,
	used_next: bool,
	manifest_next_key: [32]u8,
	manifest_has_next_key: bool,
) -> (changed: bool) {
	if used_next {
		ks.active_key = ks.next_key
		ks.next_key = {}
		ks.has_next_key = false
		if manifest_has_next_key && manifest_next_key != ks.active_key {
			ks.next_key = manifest_next_key
			ks.has_next_key = true
		}
		return true
	}
	if manifest_has_next_key && manifest_next_key != ks.active_key {
		if !ks.has_next_key || ks.next_key != manifest_next_key {
			ks.next_key = manifest_next_key
			ks.has_next_key = true
			return true
		}
	}
	return false
}
