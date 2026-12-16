package update

import "base:runtime"
import "core:crypto/ed25519"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:time"

// Signing-key rotation and authenticated chain persistence (#372, docs/updates.md).
//
// Persisted state stores the signed announcement chain (exact update.json
// bytes + update.json.sig bytes for each link) and the set of retired keys
// rather than bare unauthenticated public keys. On load, the chain is
// re-verified cryptographically from the file's base_key and the compiled-in
// key must appear along that verified chain (or match the staged next_key) for
// the chain to be trusted, so tampering with update-keys.json cannot install
// an attacker-chosen key without possessing the private key.
//
// Lifecycle from compiled-in key K1 to rotated key K2:
//
//   1. Initial state: active_key = K1, has_next_key = false, retired_keys = [].
//   2. Transition announced: a valid, unexpired manifest for this app (with
//      version >= current_version) signed by K1 carries "next_key": "<K2>".
//      Staging is monotonic: a change to the staged key (set, replace, or
//      explicit cancel via "next_key": null) is accepted only from a manifest
//      strictly newer than the last staging/cancel manifest (by signed
//      "issued", falling back to "expires"). The app persists the signed link
//      atomically (mode 0600, under a lock + monotonic re-read-and-merge).
//   3. Cutover: once the publisher signs a valid, unexpired manifest for this
//      app (with version >= current_version) with K2, the app promotes
//      active_key = K2, adds K1 to retired_keys, and appends the cutover link.
//   4. After transition: K1 is permanently refused (Bad_Signature), even
//      across restarts or after a K2-compiled binary re-roots the chain and
//      drops superseded pre-K2 links (K1 remains in retired_keys).
//   5. Shipping a new binary:
//        - if Config.public_key matches a key along the verified chain, the
//          chain re-roots at Config.public_key, drops superseded links before
//          it, and preserves retired_keys;
//        - if Config.public_key matches the currently staged next_key (a build
//          compiled with K2 run before cutover), this is treated as an early
//          cutover: re-root at Config.public_key, drop superseded pre-K2
//          links, and retire the previous active key;
//        - if Config.public_key is in retired_keys (e.g. an old K1 binary run
//          after a K2 binary re-rooted), it is refused with Bad_Signature;
//        - otherwise (an unrelated key, e.g. a dev/test build sharing app_id):
//          by default (Config.allow_key_recovery == false), trust only
//          Config.public_key and persist a new chain only on signed rotation;
//          when Config.allow_key_recovery == true (an
//          intentional out-of-band recovery build), supersede the persisted
//          chain, trust only Config.public_key, and retire the prior keys.

KEY_STATE_FORMAT :: 1
KEY_STATE_FORMAT_WITH_FLOOR :: 2
KEY_STATE_FILE :: "update-keys.json"
KEY_STATE_LOCK_FILE :: "update-keys.lock"
MAX_KEY_STATE_BYTES :: 512 * 1024
MAX_KEY_STATE_LINKS :: 32
MAX_RETIRED_KEYS :: 64

// Key_State_Link is one signed manifest + detached signature that caused a
// staging, cancellation, or cutover step in the key rotation chain.
@(private)
Key_State_Link :: struct {
	manifest: []u8,
	sig:      []u8,
}

// Staging_Stamp records the signed timestamp of the manifest that last set,
// replaced, or cancelled the staged next_key for the current active_key.
@(private)
Staging_Stamp :: struct {
	has_stamp:   bool,
	has_issued:  bool,
	issued:      time.Time,
	has_expires: bool,
	expires:     time.Time,
}

// Key_State holds the updater's verified trust root, optional staged next key,
// retired keys, and the minimal signed announcement chain backing them.
@(private)
Key_State :: struct {
	base_key:     [32]u8, // compiled-in public key this state is rooted at
	active_key:   [32]u8, // current primary trusted key
	next_key:     [32]u8, // staged next key during transition
	has_next_key: bool,
	staged_stamp: Staging_Stamp,
	retired_keys: [dynamic][32]u8,
	links:        [dynamic]Key_State_Link,
	needs_save:   bool, // true when re-rooting or recovery should compact/update disk
	staging_floor: Staging_Stamp, // high-water mark inherited from displaced chains
}

@(private = "file")
key_state_mu: sync.Mutex

@(private = "file")
tmp_file_seq: u64

@(private)
key_state_destroy :: proc(ks: ^Key_State, allocator := context.allocator) {
	for lnk in ks.links {
		delete(lnk.manifest, allocator)
		delete(lnk.sig, allocator)
	}
	delete(ks.links)
	delete(ks.retired_keys)
	ks^ = {}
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

// sanitize_app_id turns an app_id into a single safe, injective directory
// component. ASCII [a-zA-Z0-9.-] pass through unchanged; every other byte
// (including '_' itself, '/', '\', whitespace) is escaped as "_xx" (lowercase
// hex), so distinct app_ids never collide.
@(private)
sanitize_app_id :: proc(app_id: string, allocator := context.allocator) -> (string, bool) {
	if len(app_id) == 0 || app_id == "." || app_id == ".." {
		return "", false
	}
	b := strings.builder_make_len_cap(0, len(app_id), allocator)
	for i in 0 ..< len(app_id) {
		c := app_id[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '-' {
			strings.write_byte(&b, c)
		} else {
			fmt.sbprintf(&b, "_%02x", c)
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

// is_retired_key reports whether key is in ks.retired_keys.
@(private)
is_retired_key :: proc(ks: Key_State, key: [32]u8) -> bool {
	return key_in_slice(ks.retired_keys[:], key)
}

@(private = "file")
key_in_slice :: proc(keys: [][32]u8, key: [32]u8) -> bool {
	for k in keys {
		if k == key {
			return true
		}
	}
	return false
}

@(private = "file")
add_unique_key :: proc(keys: ^[dynamic][32]u8, key: [32]u8) {
	if !key_in_slice(keys[:], key) {
		append(keys, key)
	}
}

@(private)
header_staging_stamp :: proc(hdr: Manifest_Header) -> Staging_Stamp {
	return {
		has_stamp   = true,
		has_issued  = hdr.has_issued,
		issued      = hdr.issued,
		has_expires = hdr.has_expires,
		expires     = hdr.expires,
	}
}

// is_strictly_newer_stamp reports whether cand is strictly newer than prev for
// monotonic staging updates. When both carry signed "issued", compares
// "issued"; when neither carries "issued", falls back to "expires". An
// un-issued manifest never overrides an "issued"-stamped staging state.
@(private)
is_strictly_newer_stamp :: proc(cand, prev: Staging_Stamp) -> bool {
	if !prev.has_stamp {
		return true
	}
	if cand.has_issued && prev.has_issued {
		return cand.issued._nsec > prev.issued._nsec
	}
	if !cand.has_issued && !prev.has_issued {
		if !cand.has_expires {
			return false
		}
		if !prev.has_expires {
			return true
		}
		return cand.expires._nsec > prev.expires._nsec
	}
	if cand.has_issued && !prev.has_issued {
		if cand.has_expires && prev.has_expires {
			return cand.expires._nsec > prev.expires._nsec
		}
		if prev.has_expires {
			return cand.issued._nsec > prev.expires._nsec
		}
		return true
	}
	// !cand.has_issued && prev.has_issued
	return false
}

@(private)
clone_link :: proc(manifest, sig: []u8, allocator: runtime.Allocator) -> Key_State_Link {
	m := make([]u8, len(manifest), allocator)
	copy(m, manifest)
	s := make([]u8, len(sig), allocator)
	copy(s, sig)
	return Key_State_Link{manifest = m, sig = s}
}

@(private)
make_initial_state :: proc(compiled_key: [32]u8, allocator: runtime.Allocator) -> Key_State {
	return Key_State {
		base_key     = compiled_key,
		active_key   = compiled_key,
		retired_keys = make([dynamic][32]u8, 0, 0, allocator),
		links        = make([dynamic]Key_State_Link, 0, 0, allocator),
	}
}

// load_key_state reads and cryptographically re-verifies persisted key
// rotation state from path if present.
//
// On POSIX, refuses a state file or parent directory not owned by euid or
// writable by group or others (State_Error). If the file does not exist (and
// parent directory is absent or safe), returns the compiled-in key as active.
// If the file exists but cannot be read or parsed, fails closed (State_Error).
// If the signed announcement chain fails verification or compiled_key is in
// retired_keys, fails closed (Bad_Signature).
@(private)
load_key_state :: proc(
	path: string,
	compiled_key: [32]u8,
	app_id: string,
	allocator := context.allocator,
	allow_key_recovery := false,
) -> (ks: Key_State, err: Error, detail: string) {
	when ODIN_OS == .Windows {
		// An open reader can prevent MoveFileExW from replacing the file.
		// A missing state needs no file handle and no new lock directory.
		exists, sec_err, sec_detail := check_state_file_security(path)
		if sec_err != .None {
			return {}, sec_err, sec_detail
		}
		if !exists {
			return make_initial_state(compiled_key, allocator), .None, ""
		}
		lock, lerr, ldet := acquire_state_lock(filepath.dir(path))
		if lerr != .None {
			return {}, lerr, ldet
		}
		defer release_state_lock(&lock)
		return load_key_state_unlocked(path, compiled_key, app_id, allocator, allow_key_recovery)
	} else {
		return load_key_state_unlocked(path, compiled_key, app_id, allocator, allow_key_recovery)
	}
}

@(private = "file")
load_key_state_unlocked :: proc(
	path: string,
	compiled_key: [32]u8,
	app_id: string,
	allocator: runtime.Allocator,
	allow_key_recovery: bool,
) -> (ks: Key_State, err: Error, detail: string) {
	if len(path) == 0 {
		return make_initial_state(compiled_key, allocator), .None, ""
	}
	exists, sec_err, sec_detail := check_state_file_security(path)
	if sec_err != .None {
		return {}, sec_err, sec_detail
	}
	if !exists {
		return make_initial_state(compiled_key, allocator), .None, ""
	}

	data, rerr := os.read_entire_file(path, context.temp_allocator)
	if rerr != nil {
		return {}, .State_Error, "cannot read saved update key state"
	}
	if len(data) == 0 || len(data) > MAX_KEY_STATE_BYTES {
		return {}, .State_Error, "saved update key state is corrupted"
	}
	val, perr := json.parse(data, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	if perr != nil {
		return {}, .State_Error, "saved update key state is corrupted"
	}
	root, is_obj := val.(json.Object)
	if !is_obj {
		return {}, .State_Error, "saved update key state is corrupted"
	}
	format, has_format := root["format"].(json.Integer)
	if !has_format || (format != KEY_STATE_FORMAT && format != KEY_STATE_FORMAT_WITH_FLOOR) {
		return {}, .State_Error, "saved update key state has unsupported format"
	}
	// A floor can only restrict staging. Trust still requires a signed link,
	// and the updater bounds a signed issued timestamp by now + tolerance.
	floor: Staging_Stamp
	if format == KEY_STATE_FORMAT_WITH_FLOOR {
		obj, ok := root["staging_floor"].(json.Object)
		if !ok {
			return {}, .State_Error, "saved update key state is missing staging_floor"
		}
		floor.has_stamp = true
		for name, value in obj {
			ns, integer := value.(json.Integer)
			if !integer {
				return {}, .State_Error, "invalid staging_floor timestamp"
			}
			switch name {
			case "issued_ns":
				floor.has_issued = true
				floor.issued._nsec = ns
			case "expires_ns":
				floor.has_expires = true
				floor.expires._nsec = ns
			case:
				return {}, .State_Error, "unknown staging_floor field"
			}
		}
	}
	base_str, has_base := root["base_key"].(json.String)
	if !has_base {
		return {}, .State_Error, "saved update key state is missing base_key"
	}
	file_base_key, base_ok := parse_public_key(base_str)
	if !base_ok || !valid_public_key(file_base_key) {
		return {}, .State_Error, "saved update key state has an invalid base_key"
	}

	// Parse retired_keys (required array of valid 64-hex Ed25519 keys).
	raw_retired, has_retired := root["retired_keys"].(json.Array)
	if !has_retired || len(raw_retired) > MAX_RETIRED_KEYS {
		return {}, .State_Error, "saved update key state is missing valid retired_keys"
	}
	file_retired := make([dynamic][32]u8, 0, len(raw_retired), context.temp_allocator)
	for entry in raw_retired {
		s, is_str := entry.(json.String)
		if !is_str {
			return {}, .State_Error, "saved update key state has an invalid retired key"
		}
		rk, rk_ok := parse_public_key(s)
		if !rk_ok || !valid_public_key(rk) {
			return {}, .State_Error, "saved update key state has an invalid retired key"
		}
		add_unique_key(&file_retired, rk)
	}

	// Parse links (required array of signed manifest+sig pairs).
	raw_links, has_links := root["links"].(json.Array)
	if !has_links || len(raw_links) > MAX_KEY_STATE_LINKS {
		return {}, .State_Error, "saved update key state is missing valid signed links"
	}
	file_links := make([dynamic]Key_State_Link, 0, len(raw_links), context.temp_allocator)
	for entry in raw_links {
		obj, ok_obj := entry.(json.Object)
		if !ok_obj {
			return {}, .State_Error, "saved update key state link is not an object"
		}
		m_b64, has_m := obj["manifest_b64"].(json.String)
		s_b64, has_s := obj["sig_b64"].(json.String)
		if !has_m || !has_s || len(m_b64) == 0 || len(s_b64) == 0 {
			return {}, .State_Error, "saved update key state link is missing manifest or signature"
		}
		m_bytes, m_err := base64.decode(m_b64, allocator = context.temp_allocator)
		s_bytes, s_err := base64.decode(s_b64, allocator = context.temp_allocator)
		if m_err != nil || s_err != nil || len(m_bytes) == 0 || len(s_bytes) == 0 {
			return {}, .State_Error, "saved update key state link has invalid base64"
		}
		append(&file_links, Key_State_Link{manifest = m_bytes, sig = s_bytes})
	}

	// Replay and cryptographically verify the signed announcement chain from file_base_key.
	sim := Key_State {
		base_key     = file_base_key,
		active_key   = file_base_key,
		staging_floor = floor,
		retired_keys = make([dynamic][32]u8, 0, len(file_retired) + len(file_links), context.temp_allocator),
		links        = make([dynamic]Key_State_Link, 0, len(file_links), context.temp_allocator),
	}
	chain_keys := make([dynamic][32]u8, 0, len(file_links) + 1, context.temp_allocator)
	append(&chain_keys, file_base_key)

	reroot_found := compiled_key == file_base_key
	reroot_idx := 0

	for lnk, i in file_links {
		used_next, sig_ok := verify_with_keys(sim, lnk.manifest, lnk.sig)
		if !sig_ok {
			return {}, .Bad_Signature, "saved update key state signature chain failed verification"
		}
		hdr, herr, _ := parse_manifest_header(lnk.manifest, app_id, context.temp_allocator)
		if herr != .None {
			return {}, .Bad_Signature, "saved update key state contains an invalid manifest link"
		}
		signing_key := used_next ? sim.next_key : sim.active_key
		if hdr.has_next_key {
			if hdr.next_key == signing_key {
				return {}, .Bad_Signature, "saved update key state contains a self-referencing next_key"
			}
			if is_retired_key(sim, hdr.next_key) {
				return {}, .Bad_Signature, "saved update key state re-introduces a retired key"
			}
		}
		if used_next {
			promoted := sim.next_key
			if is_retired_key(sim, promoted) {
				return {}, .Bad_Signature, "saved update key state cuts over to a retired key"
			}
			promote_next_key(&sim, hdr)
			append(&chain_keys, promoted)
			if !reroot_found && promoted == compiled_key {
				reroot_found = true
				if sim.staged_stamp.has_stamp {
					reroot_idx = i
				} else {
					reroot_idx = i + 1
				}
			}
		} else {
			if !hdr.has_next_key && !hdr.cancel_next_key {
				return {}, .Bad_Signature, "saved update key state contains an unexpected link without next_key"
			}
			cand := header_staging_stamp(hdr)
			if !is_strictly_newer_stamp(cand, sim.staged_stamp) || !is_strictly_newer_stamp(cand, floor) {
				return {}, .Bad_Signature, "saved update key state contains a non-monotonic staging link"
			}
			if hdr.has_next_key {
				sim.next_key = hdr.next_key
				sim.has_next_key = true
			} else {
				sim.next_key = {}
				sim.has_next_key = false
			}
			sim.staged_stamp = cand
		}
	}

	// Keys listed in file_retired that were retired prior to file_base_key must
	// not appear anywhere in the chain or as the final active/next key.
	for rk in file_retired {
		if !is_retired_key(sim, rk) {
			if key_in_slice(chain_keys[:], rk) || sim.active_key == rk || (sim.has_next_key && sim.next_key == rk) {
				return {}, .Bad_Signature, "saved update key state trusts a retired key"
			}
		}
	}
	// Final active_key and staged next_key must never be in file_retired.
	if key_in_slice(file_retired[:], sim.active_key) || (sim.has_next_key && key_in_slice(file_retired[:], sim.next_key)) {
		return {}, .Bad_Signature, "saved update key state trusts a retired key"
	}

	// Build final retired set: prior retired keys + chain-derived retired keys.
	all_retired := make([dynamic][32]u8, 0, len(file_retired) + len(sim.retired_keys), context.temp_allocator)
	for rk in file_retired {
		add_unique_key(&all_retired, rk)
	}
	for rk in sim.retired_keys {
		add_unique_key(&all_retired, rk)
	}

	// Case 1-3: compiled_key anchors or lies along the verified chain.
	if reroot_found {
		out := Key_State {
			base_key     = compiled_key,
			active_key   = sim.active_key,
			next_key     = sim.next_key,
			has_next_key = sim.has_next_key,
			staged_stamp = sim.staged_stamp,
			staging_floor = floor,
			retired_keys = make([dynamic][32]u8, 0, len(all_retired), allocator),
			links        = make([dynamic]Key_State_Link, 0, len(file_links) - reroot_idx, allocator),
			needs_save   = compiled_key != file_base_key || reroot_idx > 0,
		}
		for rk in all_retired {
			append(&out.retired_keys, rk)
		}
		for i in reroot_idx ..< len(file_links) {
			append(&out.links, clone_link(file_links[i].manifest, file_links[i].sig, allocator))
		}
		return out, .None, ""
	}

	// Case 4: compiled_key was previously retired — permanently refuse it.
	if key_in_slice(all_retired[:], compiled_key) {
		return {}, .Bad_Signature, "compiled-in signing key has been retired"
	}

	// Case 4b: compiled_key matches the currently staged next_key (a build
	// compiled with K2 started before cutover). Treat as an early cutover:
	// re-root at compiled_key, drop superseded pre-K2 links, and retire the
	// previous active key.
	if sim.has_next_key && sim.next_key == compiled_key {
		out := make_initial_state(compiled_key, allocator)
		out.staging_floor = floor
		out.needs_save = true
		for rk in all_retired {
			if rk != compiled_key {
				add_unique_key(&out.retired_keys, rk)
			}
		}
		if sim.active_key != compiled_key {
			add_unique_key(&out.retired_keys, sim.active_key)
		}
		return out, .None, ""
	}

	// Case 5: compiled_key is unrelated to the verified on-disk chain (neither
	// in the chain, nor the staged next_key, nor in retired_keys).
	//
	// By default (allow_key_recovery == false), trust only compiled_key in
	// isolation. Only a signed rotation can make this state dirty.
	if !allow_key_recovery {
		iso := make_initial_state(compiled_key, allocator)
		// Only issued times order directives across feeds. With only an
		// expiry, require an issued directive so an undated replay cannot
		// restore a cancelled key. The minimum timestamp encodes that
		// restriction in format 2, including for existing readers.
		displaced := [?]Staging_Stamp{floor, sim.staged_stamp}
		for stamp in displaced {
			if !stamp.has_stamp {
				continue
			}
			issued := stamp.issued
			if !stamp.has_issued {
				issued = time.Time{_nsec = min(i64)}
			}
			if !iso.staging_floor.has_stamp || issued._nsec > iso.staging_floor.issued._nsec {
				iso.staging_floor = {has_stamp = true, has_issued = true, issued = issued}
			}
		}
		append(&iso.retired_keys, ..all_retired[:])
		return iso, .None, ""
	}

	// Explicit out-of-band recovery opt-in (Config.allow_key_recovery == true):
	// trust only compiled_key and retire the superseded chain's keys so they
	// cannot return. Never add compiled_key itself to retired_keys.
	rec := make_initial_state(compiled_key, allocator)
	rec.staging_floor = floor
	rec.needs_save = true
	for rk in all_retired {
		if rk != compiled_key {
			add_unique_key(&rec.retired_keys, rk)
		}
	}
	if sim.active_key != compiled_key {
		add_unique_key(&rec.retired_keys, sim.active_key)
	}
	if sim.has_next_key && sim.next_key != compiled_key {
		add_unique_key(&rec.retired_keys, sim.next_key)
	}
	return rec, .None, ""
}

// Only states carrying a floor need format 2. Older readers fail closed
// instead of ignoring the floor or dropping it on their next write.
@(private = "file")
serialize_key_state :: proc(ks: Key_State, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	base_hex := format_key_hex(ks.base_key, context.temp_allocator)
	strings.write_string(&b, "{\n")
	if floor := ks.staging_floor; floor.has_stamp {
		fmt.sbprintf(&b, "  \"format\": %d,\n", KEY_STATE_FORMAT_WITH_FLOOR)
		strings.write_string(&b, "  \"staging_floor\": {")
		if floor.has_issued {
			fmt.sbprintf(&b, "\"issued_ns\": %d", floor.issued._nsec)
		}
		if floor.has_expires {
			if floor.has_issued {
				strings.write_string(&b, ", ")
			}
			fmt.sbprintf(&b, "\"expires_ns\": %d", floor.expires._nsec)
		}
		strings.write_string(&b, "},\n")
	} else {
		fmt.sbprintf(&b, "  \"format\": %d,\n", KEY_STATE_FORMAT)
	}
	fmt.sbprintf(&b, "  \"base_key\": %q,\n", base_hex)
	strings.write_string(&b, "  \"retired_keys\": [")
	for rk, i in ks.retired_keys {
		if i > 0 {
			strings.write_string(&b, ", ")
		}
		fmt.sbprintf(&b, "%q", format_key_hex(rk, context.temp_allocator))
	}
	strings.write_string(&b, "],\n")
	strings.write_string(&b, "  \"links\": [")
	if len(ks.links) > 0 {
		strings.write_byte(&b, '\n')
		for lnk, i in ks.links {
			m_b64 := base64.encode(lnk.manifest, allocator = context.temp_allocator)
			s_b64 := base64.encode(lnk.sig, allocator = context.temp_allocator)
			strings.write_string(&b, "    {\n")
			fmt.sbprintf(&b, "      \"manifest_b64\": %q,\n", m_b64)
			fmt.sbprintf(&b, "      \"sig_b64\": %q\n", s_b64)
			if i + 1 < len(ks.links) {
				strings.write_string(&b, "    },\n")
			} else {
				strings.write_string(&b, "    }\n")
			}
		}
		strings.write_string(&b, "  ")
	}
	strings.write_string(&b, "]\n}\n")
	return strings.to_string(b)
}

@(private)
write_key_state_unlocked :: proc(path: string, ks: Key_State) -> (ok: bool, err: Error, detail: string) {
	if len(path) == 0 {
		return false, .State_Error, "cannot save update key state"
	}
	dir := filepath.dir(path)
	if derr, ddet := ensure_state_dir_for_write(dir); derr != .None {
		return false, derr, ddet
	}
	// If path already exists, ensure it has not been replaced by a symlink or
	// unsafe file before renaming over it.
	if _, serr, sdet := check_state_file_security(path); serr != .None {
		return false, serr, sdet
	}
	if len(ks.retired_keys) > MAX_RETIRED_KEYS {
		return false, .State_Error, "update key state exceeds maximum retired key count"
	}
	if len(ks.links) > MAX_KEY_STATE_LINKS {
		return false, .State_Error, "update key state exceeds maximum link count"
	}
	body := serialize_key_state(ks, context.temp_allocator)
	if len(body) == 0 || len(body) > MAX_KEY_STATE_BYTES {
		return false, .State_Error, "update key state exceeds maximum size"
	}
	seq := sync.atomic_add(&tmp_file_seq, 1)
	tmp_path := fmt.tprintf("%s.tmp.%d.%d", path, os.get_pid(), seq)
	if !write_private_temp_file(tmp_path, transmute([]u8)body) {
		return false, .State_Error, "cannot save update key state"
	}
	rename_err := os.rename(tmp_path, path)
	when ODIN_OS == .Windows {
		// Odin maps ERROR_SHARING_VIOLATION and ERROR_ACCESS_DENIED to
		// Permission_Denied. An external reader may briefly block replacement.
		// Antivirus and indexer handles can last hundreds of milliseconds, so
		// back off linearly for about 0.9 s in total before giving up.
		for retry in 1 ..= 8 {
			if rename_err != .Permission_Denied {
				break
			}
			time.sleep(time.Duration(retry) * 25 * time.Millisecond)
			rename_err = os.rename(tmp_path, path)
		}
	}
	if rename_err != nil {
		_ = os.remove(tmp_path)
		return false, .State_Error, "cannot save update key state"
	}
	return true, .None, ""
}

// save_key_state atomically writes ks to path under the state lock with
// private user permissions (mode 0600 on POSIX).
@(private)
save_key_state :: proc(path: string, ks: Key_State) -> (ok: bool, err: Error, detail: string) {
	if len(path) == 0 {
		return false, .State_Error, "cannot save update key state"
	}
	sync.mutex_lock(&key_state_mu)
	defer sync.mutex_unlock(&key_state_mu)

	dir := filepath.dir(path)
	if derr, ddet := ensure_state_dir_for_write(dir); derr != .None {
		return false, derr, ddet
	}
	lock, lerr, ldet := acquire_state_lock(dir)
	if lerr != .None {
		return false, lerr, ldet
	}
	defer release_state_lock(&lock)

	return write_key_state_unlocked(path, ks)
}

// commit_key_rotation acquires the state lock, re-reads the current on-disk
// key state, re-verifies (manifest, sig) against it, applies the rotation step
// monotonically, and atomically writes the merged state if changed. This
// prevents concurrent processes or threads from rolling back a cutover or
// overwriting a newer staged key.
@(private)
commit_key_rotation :: proc(
	path: string,
	compiled_key: [32]u8,
	app_id: string,
	manifest: []u8,
	sig: []u8,
	hdr: Manifest_Header,
	allow_key_recovery := false,
) -> (err: Error, detail: string) {
	if len(path) == 0 {
		return .State_Error, "cannot determine update key state path"
	}
	sync.mutex_lock(&key_state_mu)
	defer sync.mutex_unlock(&key_state_mu)

	dir := filepath.dir(path)
	if derr, ddet := ensure_state_dir_for_write(dir); derr != .None {
		return derr, ddet
	}
	lock, lerr, ldet := acquire_state_lock(dir)
	if lerr != .None {
		return lerr, ldet
	}
	defer release_state_lock(&lock)

	disk_ks, kerr, kdet := load_key_state_unlocked(path, compiled_key, app_id, context.temp_allocator, allow_key_recovery)
	if kerr != .None {
		return kerr, kdet
	}
	used_next, sig_ok := verify_with_keys(disk_ks, manifest, sig)
	if !sig_ok {
		return .Bad_Signature, "the manifest signature does not match the current trusted public key"
	}
	signing_key := used_next ? disk_ks.next_key : disk_ks.active_key
	if hdr.has_next_key {
		if hdr.next_key == signing_key {
			return .Bad_Manifest, "manifest \"next_key\" must differ from the signing key"
		}
		if is_retired_key(disk_ks, hdr.next_key) {
			return .Bad_Manifest, "manifest \"next_key\" is a retired signing key"
		}
	}
	changed := apply_key_rotation(&disk_ks, used_next, hdr, manifest, sig, context.temp_allocator)
	if changed || disk_ks.needs_save {
		disk_ks.needs_save = false
		if ok, werr, wdet := write_key_state_unlocked(path, disk_ks); !ok {
			return werr, wdet
		}
	}
	return .None, ""
}

// verify_with_keys checks the detached signature against active_key and, if
// staged, next_key. Reports whether verification succeeded and whether
// next_key was the key that verified it.
@(private)
verify_with_keys :: proc(ks: Key_State, message: []u8, signature_file: []u8) -> (used_next: bool, ok: bool) {
	if !is_retired_key(ks, ks.active_key) && verify_signature(ks.active_key, message, signature_file) {
		return false, true
	}
	if ks.has_next_key && !is_retired_key(ks, ks.next_key) && verify_signature(ks.next_key, message, signature_file) {
		return true, true
	}
	return false, false
}

// The signature establishes cutover even when a directive in the same
// manifest is too old to stage a subsequent key. Replay uses the same rule.
@(private = "file")
promote_next_key :: proc(ks: ^Key_State, hdr: Manifest_Header) {
	add_unique_key(&ks.retired_keys, ks.active_key)
	ks.active_key = ks.next_key
	ks.next_key = {}
	ks.has_next_key = false
	ks.staged_stamp = {}
	cand := header_staging_stamp(hdr)
	if hdr.has_next_key && (hdr.next_key == ks.active_key || is_retired_key(ks^, hdr.next_key)) {
		return
	}
	if (hdr.has_next_key || hdr.cancel_next_key) && is_strictly_newer_stamp(cand, ks.staging_floor) {
		ks.staged_stamp = cand
		ks.has_next_key = hdr.has_next_key
		ks.next_key = hdr.next_key
	}
}

// apply_key_rotation updates ks monotonically after a verified, unexpired
// manifest for this app (with version >= current_version) has been parsed.
// Returns true when ks changed and must be persisted.
//
// Rules:
//   - If the manifest was signed by next_key (used_next == true), next_key is
//     promoted to active_key, the old active_key is added to retired_keys, and
//     the cutover link is appended to ks.links. If this manifest also sets or
//     cancels a subsequent next_key, that state is recorded.
//   - If the manifest was signed by active_key (used_next == false):
//       * Absent "next_key" field NEVER modifies staged state.
//       * "next_key": "<K>" (valid, != active_key, not retired) or
//         "next_key": null (explicit cancel) is accepted ONLY if the manifest
//         is strictly newer than ks.staged_stamp (monotonic staging). When
//         accepted, the superseded link signed by active_key is replaced.
@(private)
apply_key_rotation :: proc(
	ks: ^Key_State,
	used_next: bool,
	hdr: Manifest_Header,
	manifest: []u8,
	sig: []u8,
	allocator := context.allocator,
) -> (changed: bool) {
	if used_next {
		if is_retired_key(ks^, ks.next_key) {
			return false
		}
		promote_next_key(ks, hdr)
		append(&ks.links, clone_link(manifest, sig, allocator))
		return true
	}
	if !hdr.has_next_key && !hdr.cancel_next_key {
		return false
	}
	if hdr.has_next_key && (hdr.next_key == ks.active_key || is_retired_key(ks^, hdr.next_key)) {
		return false
	}
	cand := header_staging_stamp(hdr)
	if !is_strictly_newer_stamp(cand, ks.staging_floor) || !is_strictly_newer_stamp(cand, ks.staged_stamp) {
		return false
	}
	if hdr.has_next_key {
		ks.next_key = hdr.next_key
		ks.has_next_key = true
	} else {
		ks.next_key = {}
		ks.has_next_key = false
	}
	ks.staged_stamp = cand
	lnk := clone_link(manifest, sig, allocator)
	if len(ks.links) > 0 {
		old := ks.links[len(ks.links) - 1]
		delete(old.manifest, allocator)
		delete(old.sig, allocator)
		ks.links[len(ks.links) - 1] = lnk
	} else {
		append(&ks.links, lnk)
	}
	return true
}
