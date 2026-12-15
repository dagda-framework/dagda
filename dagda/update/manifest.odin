package update

import "core:crypto"
import "core:crypto/ed25519"
import "core:encoding/base64"
import "core:encoding/json"
import "core:strconv"
import "core:strings"
import "core:time"

// The update manifest (format 1), served at Config.manifest_url, with its
// Ed25519 signature at Config.signature_url (default: manifest_url + ".sig").
// scripts/dagda-package.py update-manifest writes both; docs/updates.md
// describes every field.
//
//   {
//     "format": 1,
//     "id": "dev.dagda.Updates",
//     "version": "1.1.0",
//     "notes": "Fixes the frobnicator.",
//     "artifacts": [
//       {"platform": "macos-arm64", "kind": "app-zip",
//        "url": "updates-1.1.0-macos-arm64.app.zip",
//        "size": 1234567, "sha256": "<64 hex digits>"}
//     ]
//   }
//
// The signature file holds the base64 encoding of the 64-byte Ed25519
// signature over the manifest file's exact bytes. Nothing in the manifest is
// read before that signature verifies.

MANIFEST_FORMAT :: 1
MAX_NOTES_BYTES :: 4096
MAX_VERSION_BYTES :: 64
MAX_URL_BYTES :: 2048
MAX_SIGNATURE_FILE_BYTES :: 1024

// Artifact kinds, one per platform install mechanism.
KIND_APP_ZIP :: "app-zip"     // macOS: a zip of the .app bundle (ditto -c -k --keepParent)
KIND_APPIMAGE :: "appimage"   // Linux: the AppImage file itself
KIND_INSTALLER :: "installer" // Windows: the Inno Setup installer the packager builds

// Platform names used in the manifest.
PLATFORM_MACOS_ARM64 :: "macos-arm64"
PLATFORM_MACOS_X86_64 :: "macos-x86_64"
PLATFORM_LINUX_X86_64 :: "linux-x86_64"
PLATFORM_LINUX_ARM64 :: "linux-arm64"
PLATFORM_WINDOWS_X64 :: "windows-x64"

// current_platform is this build's manifest platform name, or "" for a target
// Dagda does not install updates on.
current_platform :: proc() -> string {
	when ODIN_OS == .Darwin {
		when ODIN_ARCH == .arm64 {
			return PLATFORM_MACOS_ARM64
		} else when ODIN_ARCH == .amd64 {
			return PLATFORM_MACOS_X86_64
		}
	} else when ODIN_OS == .Linux {
		when ODIN_ARCH == .amd64 {
			return PLATFORM_LINUX_X86_64
		} else when ODIN_ARCH == .arm64 {
			return PLATFORM_LINUX_ARM64
		}
	} else when ODIN_OS == .Windows {
		when ODIN_ARCH == .amd64 {
			return PLATFORM_WINDOWS_X64
		}
	}
	return ""
}

// platform_kind is the artifact kind a platform installs.
platform_kind :: proc(platform: string) -> string {
	switch {
	case strings.has_prefix(platform, "macos-"):
		return KIND_APP_ZIP
	case strings.has_prefix(platform, "linux-"):
		return KIND_APPIMAGE
	case strings.has_prefix(platform, "windows-"):
		return KIND_INSTALLER
	}
	return ""
}

// Offer is the verified manifest entry for this app and platform. Its
// strings are owned by whoever called parse_manifest (offer_destroy frees
// them).
Offer :: struct {
	version:         string,
	notes:           string,
	kind:            string,
	url:             string, // absolute, already checked against the URL policy
	size:            i64,
	sha256:          [32]u8,
	expires:         time.Time,
	has_expires:     bool,
	next_key:        [32]u8,
	has_next_key:    bool,
	issued:          time.Time,
	has_issued:      bool,
	cancel_next_key: bool,
}

// Manifest_Header is the validated header of a signed manifest, parsed before
// matching this platform's artifact.
Manifest_Header :: struct {
	version:         string,
	notes:           string,
	expires:         time.Time,
	has_expires:     bool,
	issued:          time.Time,
	has_issued:      bool,
	next_key:        [32]u8,
	has_next_key:    bool,
	cancel_next_key: bool,
}

offer_destroy :: proc(o: ^Offer, allocator := context.allocator) {
	delete(o.version, allocator)
	delete(o.notes, allocator)
	delete(o.kind, allocator)
	delete(o.url, allocator)
	o^ = {}
}

// parse_public_key decodes a 64-hex-digit Ed25519 public key.
parse_public_key :: proc(hex: string) -> (key: [32]u8, ok: bool) {
	h := strings.trim_space(hex)
	if len(h) != 64 {
		return {}, false
	}
	return decode_hex32(h)
}

@(private)
decode_hex32 :: proc(h: string) -> (out: [32]u8, ok: bool) {
	if len(h) != 64 {
		return {}, false
	}
	for i in 0 ..< 32 {
		hi, ok_hi := hex_digit(h[2 * i])
		lo, ok_lo := hex_digit(h[2 * i + 1])
		if !ok_hi || !ok_lo {
			return {}, false
		}
		out[i] = hi << 4 | lo
	}
	return out, true
}

@(private)
hex_digit :: proc(c: u8) -> (u8, bool) {
	switch c {
	case '0' ..= '9':
		return c - '0', true
	case 'a' ..= 'f':
		return c - 'a' + 10, true
	case 'A' ..= 'F':
		return c - 'A' + 10, true
	}
	return 0, false
}

// verify_signature checks the detached signature file (base64 of a 64-byte
// Ed25519 signature, surrounding whitespace ignored) over message.
verify_signature :: proc(public_key: [32]u8, message: []u8, signature_file: []u8) -> bool {
	text := strings.trim_space(string(signature_file))
	if len(text) == 0 || len(text) > MAX_SIGNATURE_FILE_BYTES {
		return false
	}
	sig_buf: [ed25519.SIGNATURE_SIZE + 4]u8
	sig, err := base64.decode_into_buf(sig_buf[:], text)
	if err != nil || len(sig) != ed25519.SIGNATURE_SIZE {
		return false
	}
	pub: ed25519.Public_Key
	key := public_key
	if !ed25519.public_key_set_bytes(&pub, key[:]) {
		return false
	}
	defer ed25519.public_key_clear(&pub)
	return ed25519.verify(&pub, message, sig)
}

// Manifest_Error says why a signed manifest was refused.
Manifest_Error :: enum u8 {
	None,
	Bad_Manifest, // not format-1 JSON of the documented shape
	Wrong_App,    // signed for another app id
	No_Artifact,  // nothing for this platform
	Bad_Url,      // an artifact URL the policy refuses
}

// parse_manifest_header parses and validates the top-level manifest fields
// (format, app_id, version, notes, expires, issued, next_key, and artifacts
// list presence) without requiring a matching platform artifact. Strings in
// hdr are allocated with allocator.
parse_manifest_header :: proc(
	data: []u8,
	app_id: string,
	allocator := context.temp_allocator,
) -> (hdr: Manifest_Header, err: Manifest_Error, detail: string) {
	_, parsed, perr, pdetail := parse_manifest_root(data, app_id)
	if perr != .None {
		return {}, perr, pdetail
	}
	parsed.version = strings.clone(parsed.version, allocator)
	parsed.notes = strings.clone(parsed.notes, allocator)
	return parsed, .None, ""
}

@(private)
parse_manifest_root :: proc(
	data: []u8,
	app_id: string,
) -> (artifacts: json.Array, hdr: Manifest_Header, err: Manifest_Error, detail: string) {
	value, perr := json.parse(data, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	if perr != nil {
		return nil, {}, .Bad_Manifest, "manifest is not valid JSON"
	}
	root, is_obj := value.(json.Object)
	if !is_obj {
		return nil, {}, .Bad_Manifest, "manifest is not a JSON object"
	}
	format, has_format := root["format"].(json.Integer)
	if !has_format || format != MANIFEST_FORMAT {
		return nil, {}, .Bad_Manifest, "manifest \"format\" is not 1"
	}
	id, has_id := root["id"].(json.String)
	if !has_id {
		return nil, {}, .Bad_Manifest, "manifest has no \"id\""
	}
	if id != app_id {
		return nil, {}, .Wrong_App, "manifest is for another app id"
	}
	version, has_version := root["version"].(json.String)
	if !has_version || len(version) > MAX_VERSION_BYTES {
		return nil, {}, .Bad_Manifest, "manifest has no valid \"version\""
	}
	if _, ok := parse_version(version); !ok {
		return nil, {}, .Bad_Manifest, "manifest \"version\" is not MAJOR.MINOR.PATCH[-PRERELEASE]"
	}
	notes := ""
	if raw_notes, has_notes := root["notes"]; has_notes {
		s, is_str := raw_notes.(json.String)
		if !is_str || len(s) > MAX_NOTES_BYTES {
			return nil, {}, .Bad_Manifest, "manifest \"notes\" must be a string of at most 4096 bytes"
		}
		notes = s
	}
	expires: time.Time
	has_expires := false
	if raw_expires, present := root["expires"]; present {
		s, is_str := raw_expires.(json.String)
		if !is_str {
			return nil, {}, .Bad_Manifest, "manifest \"expires\" must be an RFC 3339 timestamp string"
		}
		parsed_exp, exp_ok := parse_rfc3339(s)
		if !exp_ok {
			return nil, {}, .Bad_Manifest, "manifest \"expires\" is not a valid RFC 3339 timestamp"
		}
		expires = parsed_exp
		has_expires = true
	}
	issued: time.Time
	has_issued := false
	if raw_issued, present := root["issued"]; present {
		s, is_str := raw_issued.(json.String)
		if !is_str {
			return nil, {}, .Bad_Manifest, "manifest \"issued\" must be an RFC 3339 timestamp string"
		}
		parsed_iss, iss_ok := parse_rfc3339(s)
		if !iss_ok {
			return nil, {}, .Bad_Manifest, "manifest \"issued\" is not a valid RFC 3339 timestamp"
		}
		issued = parsed_iss
		has_issued = true
	}
	next_key: [32]u8
	has_next_key := false
	cancel_next_key := false
	if raw_next, present := root["next_key"]; present {
		_, is_null := raw_next.(json.Null)
		if is_null || raw_next == nil {
			cancel_next_key = true
		} else {
			s, is_str := raw_next.(json.String)
			if !is_str {
				return nil, {}, .Bad_Manifest, "manifest \"next_key\" must be a 64-hex-digit Ed25519 public key or null"
			}
			nk, nk_ok := parse_public_key(s)
			if !nk_ok || !valid_public_key(nk) {
				return nil, {}, .Bad_Manifest, "manifest \"next_key\" is not a valid Ed25519 public key"
			}
			next_key = nk
			has_next_key = true
		}
	}
	arts, has_artifacts := root["artifacts"].(json.Array)
	if !has_artifacts {
		return nil, {}, .Bad_Manifest, "manifest has no \"artifacts\" list"
	}
	hdr = Manifest_Header {
		version         = version,
		notes           = notes,
		expires         = expires,
		has_expires     = has_expires,
		issued          = issued,
		has_issued      = has_issued,
		next_key        = next_key,
		has_next_key    = has_next_key,
		cancel_next_key = cancel_next_key,
	}
	return arts, hdr, .None, ""
}

// parse_manifest reads a manifest whose signature already verified. It
// returns the entry for platform, with its URL resolved against manifest_url.
// detail names the offending field.
parse_manifest :: proc(
	data: []u8,
	app_id: string,
	platform: string,
	manifest_url: string,
	allow_http_loopback: bool,
	max_artifact_bytes: i64,
	allocator := context.allocator,
) -> (offer: Offer, err: Manifest_Error, detail: string) {
	artifacts, hdr, herr, hdetail := parse_manifest_root(data, app_id)
	if herr != .None {
		return {}, herr, hdetail
	}
	want_kind := platform_kind(platform)
	for entry in artifacts {
		a, a_ok := entry.(json.Object)
		if !a_ok {
			return {}, .Bad_Manifest, "an artifact is not an object"
		}
		p, p_ok := a["platform"].(json.String)
		if !p_ok {
			return {}, .Bad_Manifest, "an artifact has no \"platform\""
		}
		if p != platform {
			continue
		}
		kind, k_ok := a["kind"].(json.String)
		if !k_ok || kind != want_kind {
			return {}, .Bad_Manifest, "the artifact's \"kind\" does not match its platform"
		}
		url, u_ok := a["url"].(json.String)
		if !u_ok || len(url) == 0 || len(url) > MAX_URL_BYTES {
			return {}, .Bad_Manifest, "the artifact has no valid \"url\""
		}
		size, s_ok := a["size"].(json.Integer)
		if !s_ok || size <= 0 || (max_artifact_bytes > 0 && i64(size) > max_artifact_bytes) {
			return {}, .Bad_Manifest, "the artifact \"size\" is missing or over the limit"
		}
		sha, h_ok := a["sha256"].(json.String)
		if !h_ok {
			return {}, .Bad_Manifest, "the artifact has no \"sha256\""
		}
		digest, d_ok := decode_hex32(sha)
		if !d_ok {
			return {}, .Bad_Manifest, "the artifact \"sha256\" is not 64 hex digits"
		}
		resolved, r_ok := resolve_url(manifest_url, url, context.temp_allocator)
		if !r_ok {
			return {}, .Bad_Url, "the artifact \"url\" cannot be resolved"
		}
		if !url_allowed(resolved, allow_http_loopback) {
			return {}, .Bad_Url, "the artifact \"url\" is not https"
		}
		offer = Offer {
			version         = strings.clone(hdr.version, allocator),
			notes           = strings.clone(hdr.notes, allocator),
			kind            = strings.clone(kind, allocator),
			url             = strings.clone(resolved, allocator),
			size            = i64(size),
			sha256          = digest,
			expires         = hdr.expires,
			has_expires     = hdr.has_expires,
			next_key        = hdr.next_key,
			has_next_key    = hdr.has_next_key,
			issued          = hdr.issued,
			has_issued      = hdr.has_issued,
			cancel_next_key = hdr.cancel_next_key,
		}
		return offer, .None, ""
	}
	return {}, .No_Artifact, "the manifest has no artifact for this platform"
}

// --- URLs -------------------------------------------------------------------

// url_allowed is the transport policy: https URLs only, plus plain http to
// the loopback interface when allow_http_loopback is set (for tests against
// a local server). The URL must be printable ASCII without spaces, quotes,
// backslashes or user info, so it can be passed to the download tool as one
// argument.
url_allowed :: proc(url: string, allow_http_loopback: bool) -> bool {
	if len(url) == 0 || len(url) > MAX_URL_BYTES {
		return false
	}
	for i in 0 ..< len(url) {
		c := url[i]
		if c <= 0x20 || c >= 0x7f || c == '"' || c == '\'' || c == '\\' || c == '<' || c == '>' || c == '`' || c == '{' || c == '}' || c == '|' || c == '^' {
			return false
		}
	}
	rest: string
	https := false
	switch {
	case strings.has_prefix(url, "https://"):
		rest = url[len("https://"):]
		https = true
	case strings.has_prefix(url, "http://"):
		rest = url[len("http://"):]
	case:
		return false
	}
	authority := rest
	if i := strings.index_any(rest, "/?#"); i >= 0 {
		authority = rest[:i]
	}
	if len(authority) == 0 || strings.contains_rune(authority, '@') {
		return false
	}
	if https {
		return true
	}
	if !allow_http_loopback {
		return false
	}
	host := authority
	if strings.has_prefix(host, "[") {
		end := strings.index_byte(host, ']')
		if end < 0 {
			return false
		}
		host = host[:end + 1]
	} else if i := strings.last_index_byte(host, ':'); i >= 0 {
		host = host[:i]
	}
	return host == "127.0.0.1" || host == "localhost" || host == "[::1]"
}

// resolve_url resolves an artifact URL from the manifest: an absolute
// http(s) URL is kept; a relative one (no scheme, no leading '/', no "..")
// is taken relative to the manifest URL's directory.
resolve_url :: proc(manifest_url, ref: string, allocator := context.allocator) -> (string, bool) {
	if strings.has_prefix(ref, "https://") || strings.has_prefix(ref, "http://") {
		return strings.clone(ref, allocator), true
	}
	if strings.contains(ref, "://") || strings.has_prefix(ref, "/") || strings.contains(ref, "..") || strings.contains_any(ref, "?#") {
		return "", false
	}
	base := manifest_url
	if i := strings.index_any(base, "?#"); i >= 0 {
		base = base[:i]
	}
	scheme_end := strings.index(base, "://")
	if scheme_end < 0 {
		return "", false
	}
	slash := strings.last_index_byte(base, '/')
	if slash < scheme_end + 3 {
		// "https://host" with no path: the directory is the root.
		return strings.concatenate({base, "/", ref}, allocator), true
	}
	return strings.concatenate({base[:slash + 1], ref}, allocator), true
}

// --- Versions ---------------------------------------------------------------

// Version is a parsed MAJOR.MINOR.PATCH[-PRERELEASE][+BUILD] (Semantic
// Versioning 2.0). pre borrows from the parsed string.
Version :: struct {
	major, minor, patch: u64,
	pre:                 string,
}

parse_version :: proc(s: string) -> (v: Version, ok: bool) {
	text := s
	if i := strings.index_byte(text, '+'); i >= 0 {
		if !valid_identifiers(text[i + 1:], false) {
			return {}, false
		}
		text = text[:i]
	}
	if i := strings.index_byte(text, '-'); i >= 0 {
		v.pre = text[i + 1:]
		if !valid_identifiers(v.pre, true) {
			return {}, false
		}
		text = text[:i]
	}
	parts: [3]u64
	n := 0
	for part in strings.split_iterator(&text, ".") {
		if n >= 3 || !numeric_identifier(part) {
			return {}, false
		}
		val, val_ok := strconv.parse_u64_of_base(part, 10)
		if !val_ok {
			return {}, false
		}
		parts[n] = val
		n += 1
	}
	if n != 3 {
		return {}, false
	}
	v.major, v.minor, v.patch = parts[0], parts[1], parts[2]
	return v, true
}

@(private)
numeric_identifier :: proc(s: string) -> bool {
	if len(s) == 0 || (len(s) > 1 && s[0] == '0') {
		return false
	}
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

@(private)
valid_identifiers :: proc(s: string, no_leading_zero: bool) -> bool {
	if len(s) == 0 {
		return false
	}
	rest := s
	for id in strings.split_iterator(&rest, ".") {
		if len(id) == 0 {
			return false
		}
		all_digits := true
		for i in 0 ..< len(id) {
			c := id[i]
			switch c {
			case '0' ..= '9':
			case 'a' ..= 'z', 'A' ..= 'Z', '-':
				all_digits = false
			case:
				return false
			}
		}
		if no_leading_zero && all_digits && len(id) > 1 && id[0] == '0' {
			return false
		}
	}
	return true
}

// compare_versions orders two versions by Semantic Versioning precedence:
// -1 if a < b, 0 if equal, 1 if a > b. Build metadata is ignored.
compare_versions :: proc(a, b: Version) -> int {
	if a.major != b.major {
		return a.major < b.major ? -1 : 1
	}
	if a.minor != b.minor {
		return a.minor < b.minor ? -1 : 1
	}
	if a.patch != b.patch {
		return a.patch < b.patch ? -1 : 1
	}
	// A version without a pre-release has higher precedence.
	if a.pre == b.pre {
		return 0
	}
	if len(a.pre) == 0 {
		return 1
	}
	if len(b.pre) == 0 {
		return -1
	}
	ra, rb := a.pre, b.pre
	for {
		ia, more_a := strings.split_iterator(&ra, ".")
		ib, more_b := strings.split_iterator(&rb, ".")
		if !more_a && !more_b {
			return 0
		}
		if !more_a {
			return -1
		}
		if !more_b {
			return 1
		}
		na, a_num := strconv.parse_u64_of_base(ia, 10)
		nb, b_num := strconv.parse_u64_of_base(ib, 10)
		switch {
		case a_num && b_num:
			if na != nb {
				return na < nb ? -1 : 1
			}
		case a_num:
			return -1 // numeric identifiers sort before alphanumeric ones
		case b_num:
			return 1
		case:
			if c := strings.compare(ia, ib); c != 0 {
				return c < 0 ? -1 : 1
			}
		}
	}
}

// is_newer reports whether offered is a higher version than current. Either
// failing to parse is not newer.
is_newer :: proc(offered, current: string) -> bool {
	o, o_ok := parse_version(offered)
	c, c_ok := parse_version(current)
	if !o_ok || !c_ok {
		return false
	}
	return compare_versions(o, c) > 0
}

// digests_equal compares two SHA-256 digests in constant time.
digests_equal :: proc(a, b: [32]u8) -> bool {
	x, y := a, b
	return crypto.compare_constant_time(x[:], y[:]) == 1
}
