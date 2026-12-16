#+test
package update

import "core:crypto/ed25519"
import "core:crypto/hash"
import "core:encoding/base64"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

// RFC 8032 section 7.1: four independent Ed25519 key pairs.
KEY1_SECRET :: "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60"
KEY1_PUBLIC :: "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"

KEY2_SECRET :: "4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb"
KEY2_PUBLIC :: "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c"

KEY3_SECRET :: "c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7"
KEY3_PUBLIC :: "fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025"

KEY4_SECRET :: "833fe62409237b9d62ec77587520911e9a759cec1d19755b7da901b96dca3d42"
KEY4_PUBLIC :: "ec172b93ad5e563bf4932c70e1245034c35467ef2efd4d64ebf819683467e2bf"

// Small-order point (the identity point on Curve25519).
SMALL_ORDER_PUBLIC :: "0100000000000000000000000000000000000000000000000000000000000000"

@(private = "file")
er_hex_bytes :: proc(h: string, allocator := context.temp_allocator) -> []u8 {
	out := make([]u8, len(h) / 2, allocator)
	for i in 0 ..< len(out) {
		hi, _ := hex_digit(h[2 * i])
		lo, _ := hex_digit(h[2 * i + 1])
		out[i] = hi << 4 | lo
	}
	return out
}

@(private = "file")
er_sign :: proc(secret_hex: string, message: []u8, allocator := context.temp_allocator) -> string {
	priv: ed25519.Private_Key
	ok := ed25519.private_key_set_bytes(&priv, er_hex_bytes(secret_hex))
	assert(ok)
	defer ed25519.private_key_clear(&priv)
	sig: [ed25519.SIGNATURE_SIZE]u8
	ed25519.sign(&priv, message, sig[:])
	return base64.encode(sig[:], allocator = allocator)
}

@(private = "file")
er_sha_hex :: proc(data: []u8) -> string {
	digest := hash.hash_bytes(.SHA256, data, context.temp_allocator)
	b := strings.builder_make(context.temp_allocator)
	for x in digest {
		fmt.sbprintf(&b, "%02x", x)
	}
	return strings.to_string(b)
}

// er_manifest builds a test manifest JSON.
// next_key == "null" emits `"next_key":null` (explicit cancel); "" omits the field.
@(private = "file")
er_manifest :: proc(
	id: string,
	version: string,
	expires: string,
	next_key: string,
	sha: string,
	size: int,
	issued := "",
	platform := "linux-x86_64",
	kind := "appimage",
	allocator := context.temp_allocator,
) -> string {
	b := strings.builder_make(allocator)
	fmt.sbprintf(&b, `{{"format":1,"id":%q,"version":%q,"notes":"Release"`, id, version)
	if len(issued) > 0 {
		fmt.sbprintf(&b, `,"issued":%q`, issued)
	}
	if len(expires) > 0 {
		fmt.sbprintf(&b, `,"expires":%q`, expires)
	}
	if next_key == "null" {
		strings.write_string(&b, `,"next_key":null`)
	} else if len(next_key) > 0 {
		fmt.sbprintf(&b, `,"next_key":%q`, next_key)
	}
	fmt.sbprintf(&b, `,"artifacts":[{{"platform":%q,"kind":%q,"url":"app.AppImage","size":%d,"sha256":"%s"}}]}}`, platform, kind, size, sha)
	return strings.to_string(b)
}

@(private = "file")
Fake_Clock :: struct {
	t: time.Time,
}

@(private = "file")
fake_now :: proc(data: rawptr) -> time.Time {
	return (^Fake_Clock)(data).t
}

@(private = "file")
ER_Server :: struct {
	files: map[string][]u8,
}

@(private = "file")
er_fetch :: proc(data: rawptr, req: Fetch_Request) -> (Fetch_Result, string) {
	srv := (^ER_Server)(data)
	body, ok := srv.files[req.url]
	if !ok {
		return .Failed, "404"
	}
	if req.max_bytes > 0 && i64(len(body)) > req.max_bytes {
		return .Too_Large, ""
	}
	if os.write_entire_file(req.out_path, body) != nil {
		return .Failed, "write"
	}
	return .Ok, ""
}

@(private = "file")
er_wait :: proc(t: ^testing.T, u: ^Updater) -> Status {
	deadline := time.tick_now()
	for busy(u) {
		if time.tick_since(deadline) > 10 * time.Second {
			testing.fail_now(t, "worker did not finish")
		}
		time.sleep(5 * time.Millisecond)
	}
	return status(u)
}

@(private = "file")
er_serve :: proc(srv: ^ER_Server, manifest: string, secret_hex: string) {
	srv.files["https://example.com/app/update.json"] = transmute([]u8)manifest
	srv.files["https://example.com/app/update.json.sig"] = transmute([]u8)er_sign(secret_hex, transmute([]u8)manifest)
}

@(private = "file")
er_make_updater :: proc(
	dir, state_dir, pub_key, cur_ver: string,
	srv: ^ER_Server,
	clk: ^Fake_Clock,
	platform := "linux-x86_64",
	allow_key_recovery := false,
) -> Updater {
	u: Updater
	init(&u, {
		manifest_url       = "https://example.com/app/update.json",
		public_key         = pub_key,
		app_id             = "dev.x.App",
		current_version    = cur_ver,
		platform           = platform,
		download_dir       = fmt.tprintf("%s/dl", dir),
		state_dir          = state_dir,
		fetch              = er_fetch,
		fetch_data         = srv,
		now                = fake_now,
		now_data           = clk,
		allow_key_recovery = allow_key_recovery,
	})
	return u
}

@(test)
test_parse_rfc3339_strict_validation :: proc(t: ^testing.T) {
	t1, ok1 := parse_rfc3339("2027-01-15T12:30:45Z")
	testing.expect(t, ok1)
	t2, ok2 := parse_rfc3339("2027-01-15t14:30:45+02:00")
	testing.expect(t, ok2)
	testing.expect(t, t1._nsec == t2._nsec, "UTC+02:00 normalizes to same UTC instant")
	t3, ok3 := parse_rfc3339("2027-01-15T06:30:45-06:00")
	testing.expect(t, ok3)
	testing.expect(t, t1._nsec == t3._nsec, "UTC-06:00 normalizes to same UTC instant")
	_, ok4 := parse_rfc3339("2027-01-15T12:30:45.123456789z")
	testing.expect(t, ok4)
	_, ok5 := parse_rfc3339("2024-02-29T00:00:00Z") // leap year
	testing.expect(t, ok5)
	_, ok6 := parse_rfc3339("2027-12-31T23:59:60Z") // leap second
	testing.expect(t, ok6)

	invalid := []string{
		"",
		"2027-01-15",
		"2027-01-15T12:30:45",         // missing timezone
		"2027-01-15 12:30:45Z",        // space instead of T
		"2027-01-15T12:30:45Z ",       // trailing whitespace
		" 2027-01-15T12:30:45Z",       // leading whitespace
		"2027-01-15T12:30:45Zextra",   // trailing junk
		"2027-01-15T12:30:45.Z",       // dot with no fractional digits
		"2027-13-01T00:00:00Z",        // month 13
		"2025-02-29T00:00:00Z",        // non-leap year Feb 29
		"2027-01-15T24:00:00Z",        // hour 24
		"2027-01-15T12:30:45+24:00",   // offset hour 24
		"2027-01-15T12:30:45+01:60",   // offset minute 60
		"2027-01-15T12:30:45+0100",    // missing colon in offset
		"1969-12-31T23:59:59Z",        // before 1970
		"2300-01-01T00:00:00Z",        // past i64 nanosecond safe bound
	}
	for s in invalid {
		_, ok := parse_rfc3339(s)
		testing.expectf(t, !ok, "%q should be rejected", s)
	}
}

@(test)
test_manifest_expiry_and_clock_tolerance :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "dagda-update-exp-*", context.allocator)
	testing.expect(t, derr == nil)
	defer {
		os.remove_all(dir)
		delete(dir)
	}
	artifact := transmute([]u8)string("\x7fELF v1.1.0")
	sha := er_sha_hex(artifact)

	srv: ER_Server
	defer delete(srv.files)

	exp_time, exp_ok := parse_rfc3339("2027-06-01T12:00:00Z")
	testing.expect(t, exp_ok)
	clk := Fake_Clock{t = exp_time}

	u: Updater
	init(&u, {
		manifest_url    = "https://example.com/app/update.json",
		public_key      = KEY1_PUBLIC,
		app_id          = "dev.x.App",
		current_version = "1.0.0",
		platform        = "linux-x86_64",
		download_dir    = fmt.tprintf("%s/dl", dir),
		state_dir       = fmt.tprintf("%s/state", dir),
		fetch           = er_fetch,
		fetch_data      = &srv,
		now             = fake_now,
		now_data        = &clk,
	})
	defer destroy(&u)

	// 1. Default policy refuses a legacy manifest with no "expires".
	no_exp := er_manifest("dev.x.App", "1.1.0", "", "", sha, len(artifact))
	er_serve(&srv, no_exp, KEY1_SECRET)
	testing.expect(t, check(&u))
	s := er_wait(t, &u)
	testing.expectf(t, s.state == .Failed && s.error == .Bad_Manifest, "missing expires: %v %v %s", s.state, s.error, s.detail)

	// 2. Signed manifest with valid expires: accepted before and at expiry.
	good := er_manifest("dev.x.App", "1.1.0", "2027-06-01T12:00:00Z", "", sha, len(artifact))
	er_serve(&srv, good, KEY1_SECRET)
	clk.t = time.time_add(exp_time, -time.Hour)
	testing.expect(t, check(&u))
	testing.expect(t, er_wait(t, &u).state == .Available)

	clk.t = exp_time
	testing.expect(t, check(&u))
	testing.expect(t, er_wait(t, &u).state == .Available)

	// 3. Clock skew within default 24 h tolerance: accepted right up to +24 h.
	clk.t = time.time_add(exp_time, 23 * time.Hour + 59 * time.Minute)
	testing.expect(t, check(&u))
	testing.expect(t, er_wait(t, &u).state == .Available)

	clk.t = time.time_add(exp_time, DEFAULT_CLOCK_TOLERANCE)
	testing.expect(t, check(&u))
	testing.expect(t, er_wait(t, &u).state == .Available)

	// 4. Past default 24 h tolerance (+24 h 1 s): refused with Manifest_Expired.
	clk.t = time.time_add(exp_time, DEFAULT_CLOCK_TOLERANCE + time.Second)
	testing.expect(t, check(&u))
	s = er_wait(t, &u)
	testing.expectf(t, s.state == .Failed && s.error == .Manifest_Expired, "expired: %v %v %s", s.state, s.error, s.detail)
	testing.expect(t, s.version == "", "expired manifest offers nothing")
	testing.expect(t, !download(&u))

	// 5. Tampering with "expires" after signing fails signature verification.
	tampered := strings.clone(good, context.temp_allocator)
	tampered, _ = strings.replace_all(tampered, "2027-06-01T12:00:00Z", "2029-06-01T12:00:00Z", context.temp_allocator)
	srv.files["https://example.com/app/update.json"] = transmute([]u8)tampered
	testing.expect(t, check(&u))
	s = er_wait(t, &u)
	testing.expectf(t, s.state == .Failed && s.error == .Bad_Signature, "tampered expires: %v %v", s.state, s.error)

	// 6. Custom clock_tolerance (1 hour).
	u_custom: Updater
	init(&u_custom, {
		manifest_url    = "https://example.com/app/update.json",
		public_key      = KEY1_PUBLIC,
		app_id          = "dev.x.App",
		current_version = "1.0.0",
		platform        = "linux-x86_64",
		download_dir    = fmt.tprintf("%s/dl2", dir),
		state_dir       = fmt.tprintf("%s/state2", dir),
		fetch           = er_fetch,
		fetch_data      = &srv,
		clock_tolerance = time.Hour,
		now             = fake_now,
		now_data        = &clk,
	})
	defer destroy(&u_custom)
	er_serve(&srv, good, KEY1_SECRET)
	clk.t = time.time_add(exp_time, time.Hour)
	testing.expect(t, check(&u_custom))
	testing.expect(t, er_wait(t, &u_custom).state == .Available)
	clk.t = time.time_add(exp_time, time.Hour + time.Second)
	testing.expect(t, check(&u_custom))
	s = er_wait(t, &u_custom)
	testing.expect(t, s.state == .Failed && s.error == .Manifest_Expired)

	// 7. Strict clock_tolerance = 0 (Maybe(time.Duration)): refuses 1s past expires.
	u_strict: Updater
	init(&u_strict, {
		manifest_url    = "https://example.com/app/update.json",
		public_key      = KEY1_PUBLIC,
		app_id          = "dev.x.App",
		current_version = "1.0.0",
		platform        = "linux-x86_64",
		download_dir    = fmt.tprintf("%s/dl_zero", dir),
		state_dir       = fmt.tprintf("%s/state_zero", dir),
		fetch           = er_fetch,
		fetch_data      = &srv,
		clock_tolerance = time.Duration(0),
		now             = fake_now,
		now_data        = &clk,
	})
	defer destroy(&u_strict)
	clk.t = exp_time
	testing.expect(t, check(&u_strict))
	testing.expect(t, er_wait(t, &u_strict).state == .Available)
	clk.t = time.time_add(exp_time, time.Second)
	testing.expect(t, check(&u_strict))
	s = er_wait(t, &u_strict)
	testing.expectf(t, s.state == .Failed && s.error == .Manifest_Expired, "strict 0s tolerance: %v %v", s.state, s.error)

	// 8. Opt-in allow_no_expiry accepts legacy manifests without "expires",
	//    but still refuses manifests whose "expires" has passed.
	u_legacy: Updater
	init(&u_legacy, {
		manifest_url    = "https://example.com/app/update.json",
		public_key      = KEY1_PUBLIC,
		app_id          = "dev.x.App",
		current_version = "1.0.0",
		platform        = "linux-x86_64",
		download_dir    = fmt.tprintf("%s/dl3", dir),
		state_dir       = fmt.tprintf("%s/state3", dir),
		fetch           = er_fetch,
		fetch_data      = &srv,
		allow_no_expiry = true,
		now             = fake_now,
		now_data        = &clk,
	})
	defer destroy(&u_legacy)
	er_serve(&srv, no_exp, KEY1_SECRET)
	testing.expect(t, check(&u_legacy))
	testing.expect(t, er_wait(t, &u_legacy).state == .Available)

	er_serve(&srv, good, KEY1_SECRET)
	clk.t = time.time_add(exp_time, DEFAULT_CLOCK_TOLERANCE + time.Hour)
	testing.expect(t, check(&u_legacy))
	s = er_wait(t, &u_legacy)
	testing.expect(t, s.state == .Failed && s.error == .Manifest_Expired)
}

@(test)
test_parse_manifest_validates_expires_issued_and_next_key :: proc(t: ^testing.T) {
	sha := er_sha_hex(transmute([]u8)string("x"))
	base := "https://example.com/app/update.json"

	// Legacy manifest without expires, issued, or next_key still parses.
	legacy := er_manifest("dev.x.App", "1.1.0", "", "", sha, 10)
	o, err, detail := parse_manifest(transmute([]u8)legacy, "dev.x.App", "linux-x86_64", base, false, 0, context.allocator)
	testing.expect(t, err == .None, detail)
	testing.expect(t, !o.has_expires && !o.has_issued && !o.has_next_key && !o.cancel_next_key)
	offer_destroy(&o)

	// Manifest with expires, issued, and next_key parses all fields.
	both := er_manifest("dev.x.App", "1.1.0", "2027-06-01T12:00:00Z", KEY2_PUBLIC, sha, 10, "2027-05-01T12:00:00Z")
	o2, err2, detail2 := parse_manifest(transmute([]u8)both, "dev.x.App", "linux-x86_64", base, false, 0, context.allocator)
	testing.expect(t, err2 == .None, detail2)
	testing.expect(t, o2.has_expires && o2.has_issued && o2.has_next_key && !o2.cancel_next_key)
	want_k2, _ := parse_public_key(KEY2_PUBLIC)
	testing.expect(t, o2.next_key == want_k2)
	offer_destroy(&o2)

	// Manifest with "next_key": null parses as explicit cancel_next_key.
	cancel := er_manifest("dev.x.App", "1.1.0", "2027-06-01T12:00:00Z", "null", sha, 10, "2027-05-02T12:00:00Z")
	o3, err3, detail3 := parse_manifest(transmute([]u8)cancel, "dev.x.App", "linux-x86_64", base, false, 0, context.allocator)
	testing.expect(t, err3 == .None, detail3)
	testing.expect(t, !o3.has_next_key && o3.cancel_next_key)
	offer_destroy(&o3)

	// Invalid expires / issued / next_key values are rejected.
	bad_manifests := []string{
		er_manifest("dev.x.App", "1.1.0", "not-a-date", "", sha, 10),
		er_manifest("dev.x.App", "1.1.0", "2027-06-01T12:00:00", "", sha, 10),
		er_manifest("dev.x.App", "1.1.0", "2027-06-01T12:00:00Z", "", sha, 10, "not-a-date"),
		er_manifest("dev.x.App", "1.1.0", "2027-06-01T12:00:00Z", "abcd", sha, 10),
		er_manifest("dev.x.App", "1.1.0", "2027-06-01T12:00:00Z", SMALL_ORDER_PUBLIC, sha, 10),
		fmt.tprintf(`{{"format":1,"id":"dev.x.App","version":"1.1.0","expires":12345,"artifacts":[{{"platform":"linux-x86_64","kind":"appimage","url":"a","size":1,"sha256":"%s"}}]}}`, sha),
		fmt.tprintf(`{{"format":1,"id":"dev.x.App","version":"1.1.0","issued":12345,"artifacts":[{{"platform":"linux-x86_64","kind":"appimage","url":"a","size":1,"sha256":"%s"}}]}}`, sha),
		fmt.tprintf(`{{"format":1,"id":"dev.x.App","version":"1.1.0","next_key":12345,"artifacts":[{{"platform":"linux-x86_64","kind":"appimage","url":"a","size":1,"sha256":"%s"}}]}}`, sha),
	}
	for m, i in bad_manifests {
		bo, be, _ := parse_manifest(transmute([]u8)m, "dev.x.App", "linux-x86_64", base, false, 0, context.allocator)
		testing.expectf(t, be == .Bad_Manifest, "case %d: got %v want Bad_Manifest", i, be)
		offer_destroy(&bo)
	}
}

@(test)
test_key_rotation_transition_persistence_and_refusal_after_cutover :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "dagda-update-rot-*", context.allocator)
	testing.expect(t, derr == nil)
	defer {
		os.remove_all(dir)
		delete(dir)
	}
	state_dir := fmt.tprintf("%s/state", dir)
	artifact := transmute([]u8)string("\x7fELF v1.1.0")
	sha := er_sha_hex(artifact)

	srv: ER_Server
	defer delete(srv.files)

	now_t, _ := parse_rfc3339("2027-06-10T00:00:00Z")
	clk := Fake_Clock{t = now_t}

	u := er_make_updater(dir, state_dir, KEY1_PUBLIC, "1.0.0", &srv, &clk)
	defer destroy(&u)

	// 1. Before rotation, a manifest signed by K2 is refused.
	m_k2 := er_manifest("dev.x.App", "1.1.0", "2027-07-01T00:00:00Z", "", sha, len(artifact), "2027-06-01T00:00:00Z")
	er_serve(&srv, m_k2, KEY2_SECRET)
	testing.expect(t, check(&u))
	s := er_wait(t, &u)
	testing.expectf(t, s.state == .Failed && s.error == .Bad_Signature, "unannounced K2: %v %v", s.state, s.error)

	// 2. Tampering with next_key breaks the signature and writes no state.
	m_rot := er_manifest("dev.x.App", "1.0.0", "2027-07-01T00:00:00Z", KEY2_PUBLIC, sha, len(artifact), "2027-06-01T00:00:00Z")
	er_serve(&srv, m_rot, KEY1_SECRET)
	tampered_rot, _ := strings.replace_all(m_rot, KEY2_PUBLIC, KEY3_PUBLIC, context.temp_allocator)
	srv.files["https://example.com/app/update.json"] = transmute([]u8)tampered_rot
	testing.expect(t, check(&u))
	s = er_wait(t, &u)
	testing.expect(t, s.state == .Failed && s.error == .Bad_Signature)
	testing.expect(t, !os.exists(fmt.tprintf("%s/%s", state_dir, KEY_STATE_FILE)))

	// 3. next_key equal to signing key is refused.
	m_self := er_manifest("dev.x.App", "1.1.0", "2027-07-01T00:00:00Z", KEY1_PUBLIC, sha, len(artifact), "2027-06-01T00:00:00Z")
	er_serve(&srv, m_self, KEY1_SECRET)
	testing.expect(t, check(&u))
	s = er_wait(t, &u)
	testing.expect(t, s.state == .Failed && s.error == .Bad_Manifest)

	// 4. Expired manifest announcing next_key=K3 is refused and does not persist.
	m_exp_rot := er_manifest("dev.x.App", "1.1.0", "2027-05-01T00:00:00Z", KEY3_PUBLIC, sha, len(artifact), "2027-04-01T00:00:00Z")
	er_serve(&srv, m_exp_rot, KEY1_SECRET)
	testing.expect(t, check(&u))
	s = er_wait(t, &u)
	testing.expect(t, s.state == .Failed && s.error == .Manifest_Expired)
	testing.expect(t, !os.exists(fmt.tprintf("%s/%s", state_dir, KEY_STATE_FILE)))

	// 5. Wrong-app manifest announcing next_key=K3 is refused and does not persist.
	m_wrong_app := er_manifest("dev.other.App", "1.1.0", "2027-07-01T00:00:00Z", KEY3_PUBLIC, sha, len(artifact), "2027-06-01T00:00:00Z")
	er_serve(&srv, m_wrong_app, KEY1_SECRET)
	testing.expect(t, check(&u))
	s = er_wait(t, &u)
	testing.expect(t, s.state == .Failed && s.error == .Wrong_App)
	testing.expect(t, !os.exists(fmt.tprintf("%s/%s", state_dir, KEY_STATE_FILE)))

	// 6. Older-version manifest announcing next_key=K3 does not alter key state.
	m_old_ver := er_manifest("dev.x.App", "0.9.0", "2027-07-01T00:00:00Z", KEY3_PUBLIC, sha, len(artifact), "2027-06-01T00:00:00Z")
	er_serve(&srv, m_old_ver, KEY1_SECRET)
	testing.expect(t, check(&u))
	s = er_wait(t, &u)
	testing.expect(t, s.state == .Up_To_Date)
	testing.expect(t, !os.exists(fmt.tprintf("%s/%s", state_dir, KEY_STATE_FILE)))

	// 7. Announce rotation K1 -> K2 on same version (1.0.0, Up_To_Date):
	//    app verifies and persists signed link in update-keys.json.
	er_serve(&srv, m_rot, KEY1_SECRET)
	testing.expect(t, check(&u))
	s = er_wait(t, &u)
	testing.expectf(t, s.state == .Up_To_Date, "announce rotation: %v %v %s", s.state, s.error, s.detail)
	testing.expect(t, os.exists(fmt.tprintf("%s/%s", state_dir, KEY_STATE_FILE)))

	// 8. During transition, old key K1 is still accepted (even a manifest without
	//    next_key must not cancel the staged K2).
	m_k1_plain := er_manifest("dev.x.App", "1.1.0", "2027-07-01T00:00:00Z", "", sha, len(artifact), "2027-06-02T00:00:00Z")
	er_serve(&srv, m_k1_plain, KEY1_SECRET)
	testing.expect(t, check(&u))
	s = er_wait(t, &u)
	testing.expectf(t, s.state == .Available && s.version == "1.1.0", "K1 during transition: %v %v", s.state, s.error)

	// 9. Restart the app (fresh Updater still compiled with K1): during
	//    transition, both K1 and K2 are trusted.
	u_restarted := er_make_updater(dir, state_dir, KEY1_PUBLIC, "1.0.0", &srv, &clk)
	defer destroy(&u_restarted)
	testing.expect(t, check(&u_restarted))
	testing.expect(t, er_wait(t, &u_restarted).state == .Available)

	// 10. Cut over: server signs 1.1.0 with K2 -> accepted!
	//     Promotes K2 to active_key and retires K1.
	er_serve(&srv, m_k2, KEY2_SECRET)
	testing.expect(t, check(&u_restarted))
	s = er_wait(t, &u_restarted)
	testing.expectf(t, s.state == .Available && s.version == "1.1.0", "K2 cutover: %v %v %s", s.state, s.error, s.detail)

	// 11. After transition: old key K1 is REFUSED (same process and after restart).
	er_serve(&srv, m_k1_plain, KEY1_SECRET)
	testing.expect(t, check(&u_restarted))
	s = er_wait(t, &u_restarted)
	testing.expectf(t, s.state == .Failed && s.error == .Bad_Signature, "K1 after cutover: %v %v", s.state, s.error)

	u_after := er_make_updater(dir, state_dir, KEY1_PUBLIC, "1.0.0", &srv, &clk)
	defer destroy(&u_after)
	testing.expect(t, check(&u_after))
	s = er_wait(t, &u_after)
	testing.expectf(t, s.state == .Failed && s.error == .Bad_Signature, "K1 after cutover+restart: %v %v", s.state, s.error)

	// 12. K2 continues to work after cutover, and cannot re-introduce retired K1 as next_key.
	er_serve(&srv, m_k2, KEY2_SECRET)
	testing.expect(t, check(&u_after))
	testing.expect(t, er_wait(t, &u_after).state == .Available)

	m_k2_to_retired_k1 := er_manifest("dev.x.App", "1.2.0", "2027-07-01T00:00:00Z", KEY1_PUBLIC, sha, len(artifact), "2027-06-03T00:00:00Z")
	er_serve(&srv, m_k2_to_retired_k1, KEY2_SECRET)
	testing.expect(t, check(&u_after))
	s = er_wait(t, &u_after)
	testing.expectf(t, s.state == .Failed && s.error == .Bad_Manifest, "retired key as next_key: %v %v %s", s.state, s.error, s.detail)

	// 13. Chained rotation K2 -> K3: K2 announces K3, then a K2-compiled binary
	//     re-roots at K2 (dropping superseded pre-K2 links while keeping K1 retired)
	//     and cuts over to K3 (retiring K2 too).
	m_k2_to_k3 := er_manifest("dev.x.App", "1.2.0", "2027-07-01T00:00:00Z", KEY3_PUBLIC, sha, len(artifact), "2027-06-04T00:00:00Z")
	er_serve(&srv, m_k2_to_k3, KEY2_SECRET)
	testing.expect(t, check(&u_after))
	testing.expect(t, er_wait(t, &u_after).state == .Available)

	u_compiled_k2 := er_make_updater(dir, state_dir, KEY2_PUBLIC, "1.2.0", &srv, &clk)
	defer destroy(&u_compiled_k2)
	m_k3 := er_manifest("dev.x.App", "1.3.0", "2027-07-01T00:00:00Z", "", sha, len(artifact), "2027-06-05T00:00:00Z")
	er_serve(&srv, m_k3, KEY3_SECRET)
	testing.expect(t, check(&u_compiled_k2))
	s = er_wait(t, &u_compiled_k2)
	testing.expectf(t, s.state == .Available && s.version == "1.3.0", "K3 cutover from K2 binary: %v %v %s", s.state, s.error, s.detail)

	// Now K2 is refused too.
	er_serve(&srv, m_k2, KEY2_SECRET)
	testing.expect(t, check(&u_compiled_k2))
	s = er_wait(t, &u_compiled_k2)
	testing.expect(t, s.state == .Failed && s.error == .Bad_Signature)

	// Verify a K3-compiled binary compacts superseded links down to 0 while
	// preserving both K1 and K2 in retired_keys.
	u_compiled_k3 := er_make_updater(dir, state_dir, KEY3_PUBLIC, "1.3.0", &srv, &clk)
	defer destroy(&u_compiled_k3)
	er_serve(&srv, m_k3, KEY3_SECRET)
	testing.expect(t, check(&u_compiled_k3))
	testing.expect(t, er_wait(t, &u_compiled_k3).state == .Up_To_Date)
	state_file := fmt.tprintf("%s/%s", state_dir, KEY_STATE_FILE)
	k3_pub, _ := parse_public_key(KEY3_PUBLIC)
	k1_pub, _ := parse_public_key(KEY1_PUBLIC)
	k2_pub, _ := parse_public_key(KEY2_PUBLIC)
	loaded_k3, lerr, ldet := load_key_state(state_file, k3_pub, "dev.x.App", context.allocator)
	defer key_state_destroy(&loaded_k3)
	testing.expectf(t, lerr == .None, "load after K3 re-root: %v %s", lerr, ldet)
	testing.expectf(t, len(loaded_k3.links) == 0, "superseded links dropped after K3 re-root, got %d", len(loaded_k3.links))
	testing.expect(t, is_retired_key(loaded_k3, k1_pub) && is_retired_key(loaded_k3, k2_pub))

	// 14. Running an OLD K1-compiled binary after K2/K3 re-root MUST keep K1
	//     permanently refused (never treated as a recovery build!).
	u_old_k1 := er_make_updater(dir, state_dir, KEY1_PUBLIC, "1.0.0", &srv, &clk)
	defer destroy(&u_old_k1)
	m_k1_replay := er_manifest("dev.x.App", "2.1.0", "2027-07-01T00:00:00Z", "", sha, len(artifact), "2027-06-06T00:00:00Z")
	er_serve(&srv, m_k1_replay, KEY1_SECRET)
	testing.expect(t, check(&u_old_k1))
	s = er_wait(t, &u_old_k1)
	testing.expectf(t, s.state == .Failed && s.error == .Bad_Signature, "old K1 binary after re-root must stay refused: %v %v %s", s.state, s.error, s.detail)

	// Same for an old K2-compiled binary after K3 re-root.
	u_old_k2 := er_make_updater(dir, state_dir, KEY2_PUBLIC, "1.2.0", &srv, &clk)
	defer destroy(&u_old_k2)
	er_serve(&srv, m_k2, KEY2_SECRET)
	testing.expect(t, check(&u_old_k2))
	s = er_wait(t, &u_old_k2)
	testing.expectf(t, s.state == .Failed && s.error == .Bad_Signature, "old K2 binary after K3 re-root must stay refused: %v %v %s", s.state, s.error, s.detail)

	// 15. A real out-of-band recovery binary compiled with a FRESH key (K4,
	//     never retired) with explicit allow_key_recovery = true supersedes
	//     the persisted state, trusts K4, and keeps K1/K2/K3 retired.
	u_recovery := er_make_updater(dir, state_dir, KEY4_PUBLIC, "2.0.0", &srv, &clk, allow_key_recovery = true)
	defer destroy(&u_recovery)
	m_rec := er_manifest("dev.x.App", "2.1.0", "2027-07-01T00:00:00Z", "", sha, len(artifact), "2027-06-07T00:00:00Z")
	er_serve(&srv, m_rec, KEY4_SECRET)
	testing.expect(t, check(&u_recovery))
	s = er_wait(t, &u_recovery)
	testing.expectf(t, s.state == .Available && s.version == "2.1.0", "fresh recovery binary: %v %v %s", s.state, s.error, s.detail)

	// Even K3 is now retired after recovery to K4.
	er_serve(&srv, m_k3, KEY3_SECRET)
	testing.expect(t, check(&u_compiled_k3))
	s = er_wait(t, &u_compiled_k3)
	testing.expectf(t, s.state == .Failed && s.error == .Bad_Signature, "K3 retired after K4 recovery: %v %v %s", s.state, s.error, s.detail)

	// 16. Corrupted persisted key state fails closed (never silently reverts).
	_ = os.write_entire_file(state_file, transmute([]u8)string("{not json"))
	testing.expect(t, check(&u_recovery))
	s = er_wait(t, &u_recovery)
	testing.expectf(t, s.state == .Failed && s.error == .State_Error, "corrupted state: %v %v %s", s.state, s.error, s.detail)
}

@(test)
test_monotonic_staging_replay_refusal_and_signed_cancel :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "dagda-update-mono-*", context.allocator)
	testing.expect(t, derr == nil)
	defer {
		os.remove_all(dir)
		delete(dir)
	}
	state_dir := fmt.tprintf("%s/state", dir)
	artifact := transmute([]u8)string("\x7fELF v1.1.0")
	sha := er_sha_hex(artifact)

	srv: ER_Server
	defer delete(srv.files)
	now_t, _ := parse_rfc3339("2027-06-05T00:00:00Z")
	clk := Fake_Clock{t = now_t}

	u := er_make_updater(dir, state_dir, KEY1_PUBLIC, "1.0.0", &srv, &clk)
	defer destroy(&u)

	// 1. K1 stages K2 at T1 (2027-06-01).
	m_stage_k2 := er_manifest("dev.x.App", "1.0.0", "2027-07-01T00:00:00Z", KEY2_PUBLIC, sha, len(artifact), "2027-06-01T00:00:00Z")
	er_serve(&srv, m_stage_k2, KEY1_SECRET)
	testing.expect(t, check(&u))
	testing.expect(t, er_wait(t, &u).state == .Up_To_Date)

	// 2. K1 replaces staged key with K3 at T2 (2027-06-02 > T1).
	m_stage_k3 := er_manifest("dev.x.App", "1.0.0", "2027-07-02T00:00:00Z", KEY3_PUBLIC, sha, len(artifact), "2027-06-02T00:00:00Z")
	er_serve(&srv, m_stage_k3, KEY1_SECRET)
	testing.expect(t, check(&u))
	testing.expect(t, er_wait(t, &u).state == .Up_To_Date)

	// 3. Mirror attacker replays older still-unexpired T1 manifest announcing K2.
	//    Monotonic staging refuses to replace K3 with K2!
	er_serve(&srv, m_stage_k2, KEY1_SECRET)
	testing.expect(t, check(&u))
	testing.expect(t, er_wait(t, &u).state == .Up_To_Date)

	// K2 must NOT be trusted (refused with Bad_Signature).
	m_by_k2 := er_manifest("dev.x.App", "1.1.0", "2027-07-02T00:00:00Z", "", sha, len(artifact), "2027-06-03T00:00:00Z")
	er_serve(&srv, m_by_k2, KEY2_SECRET)
	testing.expect(t, check(&u))
	s := er_wait(t, &u)
	testing.expectf(t, s.state == .Failed && s.error == .Bad_Signature, "replayed older K2 must be refused: %v %v", s.state, s.error)

	// 4. An un-issued manifest (lacking "issued") also cannot override an issued-stamped staging.
	m_unissued_k2 := er_manifest("dev.x.App", "1.0.0", "2027-07-10T00:00:00Z", KEY2_PUBLIC, sha, len(artifact))
	er_serve(&srv, m_unissued_k2, KEY1_SECRET)
	testing.expect(t, check(&u))
	testing.expect(t, er_wait(t, &u).state == .Up_To_Date)
	er_serve(&srv, m_by_k2, KEY2_SECRET)
	testing.expect(t, check(&u))
	testing.expect(t, er_wait(t, &u).error == .Bad_Signature)

	// 5. Explicit signed cancel ("next_key": null) at T3 (2027-06-03 > T2) clears K3.
	m_cancel := er_manifest("dev.x.App", "1.0.0", "2027-07-03T00:00:00Z", "null", sha, len(artifact), "2027-06-03T00:00:00Z")
	er_serve(&srv, m_cancel, KEY1_SECRET)
	testing.expect(t, check(&u))
	testing.expect(t, er_wait(t, &u).state == .Up_To_Date)

	// K3 is now refused!
	m_by_k3 := er_manifest("dev.x.App", "1.1.0", "2027-07-03T00:00:00Z", "", sha, len(artifact), "2027-06-04T00:00:00Z")
	er_serve(&srv, m_by_k3, KEY3_SECRET)
	testing.expect(t, check(&u))
	s = er_wait(t, &u)
	testing.expectf(t, s.state == .Failed && s.error == .Bad_Signature, "cancelled K3 must be refused: %v %v", s.state, s.error)

	// 6. Replaying T2 (stage K3) after T3 cancel MUST NOT re-stage K3!
	er_serve(&srv, m_stage_k3, KEY1_SECRET)
	testing.expect(t, check(&u))
	testing.expect(t, er_wait(t, &u).state == .Up_To_Date)
	er_serve(&srv, m_by_k3, KEY3_SECRET)
	testing.expect(t, check(&u))
	s = er_wait(t, &u)
	testing.expectf(t, s.state == .Failed && s.error == .Bad_Signature, "replayed K3 after cancel must be refused: %v %v", s.state, s.error)

	// 7. A strictly newer announcement T4 (2027-06-04 > T3) staging fresh K4 DOES work.
	m_stage_k4 := er_manifest("dev.x.App", "1.0.0", "2027-07-04T00:00:00Z", KEY4_PUBLIC, sha, len(artifact), "2027-06-04T00:00:00Z")
	er_serve(&srv, m_stage_k4, KEY1_SECRET)
	testing.expect(t, check(&u))
	testing.expect(t, er_wait(t, &u).state == .Up_To_Date)

	m_by_k4 := er_manifest("dev.x.App", "1.1.0", "2027-07-04T00:00:00Z", "", sha, len(artifact), "2027-06-05T00:00:00Z")
	er_serve(&srv, m_by_k4, KEY4_SECRET)
	testing.expect(t, check(&u))
	s = er_wait(t, &u)
	testing.expectf(t, s.state == .Available && s.version == "1.1.0", "fresh K4 after cancel: %v %v %s", s.state, s.error, s.detail)

	// 8. A fresh client that never saw K2 sees the T3 cancel first; replaying T1 (K2)
	//    afterwards must NOT stage abandoned K2.
	state_dir_fresh := fmt.tprintf("%s/state-fresh", dir)
	u_fresh := er_make_updater(dir, state_dir_fresh, KEY1_PUBLIC, "1.0.0", &srv, &clk)
	defer destroy(&u_fresh)
	er_serve(&srv, m_cancel, KEY1_SECRET)
	testing.expect(t, check(&u_fresh))
	testing.expect(t, er_wait(t, &u_fresh).state == .Up_To_Date)
	er_serve(&srv, m_stage_k2, KEY1_SECRET)
	testing.expect(t, check(&u_fresh))
	testing.expect(t, er_wait(t, &u_fresh).state == .Up_To_Date)
	er_serve(&srv, m_by_k2, KEY2_SECRET)
	testing.expect(t, check(&u_fresh))
	testing.expect(t, er_wait(t, &u_fresh).error == .Bad_Signature)

	// 9. Monotonic fallback using "expires" when "issued" is omitted.
	state_dir_exp := fmt.tprintf("%s/state-exp-mono", dir)
	u_exp := er_make_updater(dir, state_dir_exp, KEY1_PUBLIC, "1.0.0", &srv, &clk)
	defer destroy(&u_exp)
	m_e1 := er_manifest("dev.x.App", "1.0.0", "2027-07-01T00:00:00Z", KEY2_PUBLIC, sha, len(artifact))
	m_e2 := er_manifest("dev.x.App", "1.0.0", "2027-07-10T00:00:00Z", KEY3_PUBLIC, sha, len(artifact))
	er_serve(&srv, m_e1, KEY1_SECRET)
	testing.expect(t, check(&u_exp))
	testing.expect(t, er_wait(t, &u_exp).state == .Up_To_Date)
	er_serve(&srv, m_e2, KEY1_SECRET)
	testing.expect(t, check(&u_exp))
	testing.expect(t, er_wait(t, &u_exp).state == .Up_To_Date)
	// Replay older m_e1 -> refused to re-stage K2.
	er_serve(&srv, m_e1, KEY1_SECRET)
	testing.expect(t, check(&u_exp))
	testing.expect(t, er_wait(t, &u_exp).state == .Up_To_Date)
	er_serve(&srv, m_by_k2, KEY2_SECRET)
	testing.expect(t, check(&u_exp))
	testing.expect(t, er_wait(t, &u_exp).error == .Bad_Signature)
	er_serve(&srv, m_by_k3, KEY3_SECRET)
	testing.expect(t, check(&u_exp))
	testing.expect(t, er_wait(t, &u_exp).state == .Available)
}

@(test)
test_tampered_state_file_and_posix_permissions_refused :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "dagda-update-sec-*", context.allocator)
	testing.expect(t, derr == nil)
	defer {
		os.remove_all(dir)
		delete(dir)
	}
	k1, _ := parse_public_key(KEY1_PUBLIC)
	k2, _ := parse_public_key(KEY2_PUBLIC)
	sha := er_sha_hex(transmute([]u8)string("bin"))

	// 1. Unauthenticated bare-key JSON (attacker installs K2 without K1's signature) is refused.
	bare_dir := fmt.tprintf("%s/bare", dir)
	_ = os.make_directory(bare_dir, {.Read_User, .Write_User, .Execute_User})
	bare_path := fmt.tprintf("%s/%s", bare_dir, KEY_STATE_FILE)
	bare_body := fmt.tprintf(`{{"format":1,"base_key":%q,"active_key":%q}}`, KEY1_PUBLIC, KEY2_PUBLIC)
	_ = os.write_entire_file(bare_path, transmute([]u8)bare_body)
	_ = os.chmod(bare_path, {.Read_User, .Write_User})
	_, err1, _ := load_key_state(bare_path, k1, "dev.x.App", context.temp_allocator)
	testing.expectf(t, err1 == .State_Error, "bare unauthenticated state must be refused, got %v", err1)

	// 2. Forged chain link signed by attacker key K2 claiming K1 -> K2 is refused with Bad_Signature.
	forged_m := er_manifest("dev.x.App", "1.0.0", "2027-07-01T00:00:00Z", KEY2_PUBLIC, sha, 3, "2027-06-01T00:00:00Z")
	forged_sig := er_sign(KEY2_SECRET, transmute([]u8)forged_m) // wrong signer!
	forged_body := fmt.tprintf(
		`{{"format":1,"base_key":%q,"retired_keys":[],"links":[{{"manifest_b64":%q,"sig_b64":%q}}]}}`,
		KEY1_PUBLIC,
		base64.encode(transmute([]u8)forged_m, allocator = context.temp_allocator),
		base64.encode(transmute([]u8)forged_sig, allocator = context.temp_allocator),
	)
	_ = os.write_entire_file(bare_path, transmute([]u8)forged_body)
	_ = os.chmod(bare_path, {.Read_User, .Write_User})
	_, err2, _ := load_key_state(bare_path, k1, "dev.x.App", context.temp_allocator)
	testing.expectf(t, err2 == .Bad_Signature, "forged chain link must be refused with Bad_Signature, got %v", err2)

	// 3. Cross-app link (signed by K1, but for dev.other.App) is refused with Bad_Signature.
	cross_m := er_manifest("dev.other.App", "1.0.0", "2027-07-01T00:00:00Z", KEY2_PUBLIC, sha, 3, "2027-06-01T00:00:00Z")
	cross_sig := er_sign(KEY1_SECRET, transmute([]u8)cross_m)
	cross_body := fmt.tprintf(
		`{{"format":1,"base_key":%q,"retired_keys":[],"links":[{{"manifest_b64":%q,"sig_b64":%q}}]}}`,
		KEY1_PUBLIC,
		base64.encode(transmute([]u8)cross_m, allocator = context.temp_allocator),
		base64.encode(transmute([]u8)cross_sig, allocator = context.temp_allocator),
	)
	_ = os.write_entire_file(bare_path, transmute([]u8)cross_body)
	_ = os.chmod(bare_path, {.Read_User, .Write_User})
	_, err3, _ := load_key_state(bare_path, k1, "dev.x.App", context.temp_allocator)
	testing.expectf(t, err3 == .Bad_Signature, "cross-app link must be refused with Bad_Signature, got %v", err3)

	// 4. Valid signed link succeeds cleanly.
	good_m := er_manifest("dev.x.App", "1.0.0", "2027-07-01T00:00:00Z", KEY2_PUBLIC, sha, 3, "2027-06-01T00:00:00Z")
	good_sig := er_sign(KEY1_SECRET, transmute([]u8)good_m)
	good_body := fmt.tprintf(
		`{{"format":1,"base_key":%q,"retired_keys":[],"links":[{{"manifest_b64":%q,"sig_b64":%q}}]}}`,
		KEY1_PUBLIC,
		base64.encode(transmute([]u8)good_m, allocator = context.temp_allocator),
		base64.encode(transmute([]u8)good_sig, allocator = context.temp_allocator),
	)
	_ = os.write_entire_file(bare_path, transmute([]u8)good_body)
	_ = os.chmod(bare_path, {.Read_User, .Write_User})
	ks_ok, err4, det4 := load_key_state(bare_path, k1, "dev.x.App", context.allocator)
	defer key_state_destroy(&ks_ok)
	testing.expectf(t, err4 == .None && ks_ok.has_next_key && ks_ok.next_key == k2, "valid link: %v %s", err4, det4)

	when ODIN_OS == .Darwin || ODIN_OS == .Linux {
		// 5. Group-writable state file is refused with State_Error.
		_ = os.chmod(bare_path, {.Read_User, .Write_User, .Read_Group, .Write_Group})
		_, err_gw, det_gw := load_key_state(bare_path, k1, "dev.x.App", context.temp_allocator)
		testing.expectf(t, err_gw == .State_Error && strings.contains(det_gw, "writable"), "group-writable file: %v %q", err_gw, det_gw)

		// 6. World-writable state file is refused with State_Error.
		_ = os.chmod(bare_path, {.Read_User, .Write_User, .Read_Other, .Write_Other})
		_, err_ww, det_ww := load_key_state(bare_path, k1, "dev.x.App", context.temp_allocator)
		testing.expectf(t, err_ww == .State_Error && strings.contains(det_ww, "writable"), "world-writable file: %v %q", err_ww, det_ww)
		_ = os.chmod(bare_path, {.Read_User, .Write_User})

		// 7. Group- or world-writable parent directory is refused with State_Error.
		_ = os.chmod(bare_dir, {.Read_User, .Write_User, .Execute_User, .Read_Group, .Write_Group, .Execute_Group})
		_, err_gd, det_gd := load_key_state(bare_path, k1, "dev.x.App", context.temp_allocator)
		testing.expectf(t, err_gd == .State_Error && strings.contains(det_gd, "writable"), "group-writable dir: %v %q", err_gd, det_gd)

		_ = os.chmod(bare_dir, {.Read_User, .Write_User, .Execute_User, .Read_Other, .Write_Other, .Execute_Other})
		_, err_wd, det_wd := load_key_state(bare_path, k1, "dev.x.App", context.temp_allocator)
		testing.expectf(t, err_wd == .State_Error && strings.contains(det_wd, "writable"), "world-writable dir: %v %q", err_wd, det_wd)
		_ = os.chmod(bare_dir, {.Read_User, .Write_User, .Execute_User})

		// 8. Symlink at state file path is refused with State_Error.
		sym_dir := fmt.tprintf("%s/sym", dir)
		_ = os.make_directory(sym_dir, {.Read_User, .Write_User, .Execute_User})
		sym_path := fmt.tprintf("%s/%s", sym_dir, KEY_STATE_FILE)
		_ = os.symlink(bare_path, sym_path)
		_, err_sym, det_sym := load_key_state(sym_path, k1, "dev.x.App", context.temp_allocator)
		testing.expectf(t, err_sym == .State_Error && strings.contains(det_sym, "regular file"), "symlink state: %v %q", err_sym, det_sym)

		// 8b. Symlinked parent directory is refused with State_Error on load and save.
		sym_parent := fmt.tprintf("%s/sym-parent", dir)
		_ = os.symlink(bare_dir, sym_parent)
		sym_parent_file := fmt.tprintf("%s/%s", sym_parent, KEY_STATE_FILE)
		_, err_sp, det_sp := load_key_state(sym_parent_file, k1, "dev.x.App", context.temp_allocator)
		testing.expectf(t, err_sp == .State_Error && strings.contains(det_sp, "not a directory"), "symlink parent load: %v %q", err_sp, det_sp)
		ok_sp_save, err_sp_save, det_sp_save := save_key_state(sym_parent_file, ks_ok)
		testing.expectf(t, !ok_sp_save && err_sp_save == .State_Error, "symlink parent save: %v %v %q", ok_sp_save, err_sp_save, det_sp_save)

		// 9. Unreadable parent directory fails closed with State_Error (never silently reverts).
		noaccess_parent := fmt.tprintf("%s/noaccess", dir)
		noaccess_sub := fmt.tprintf("%s/sub", noaccess_parent)
		_ = os.make_directory(noaccess_parent, {.Read_User, .Write_User, .Execute_User})
		_ = os.make_directory(noaccess_sub, {.Read_User, .Write_User, .Execute_User})
		noaccess_path := fmt.tprintf("%s/%s", noaccess_sub, KEY_STATE_FILE)
		_ = os.write_entire_file(noaccess_path, transmute([]u8)good_body)
		_ = os.chmod(noaccess_path, {.Read_User, .Write_User})
		_ = os.chmod(noaccess_parent, {})
		defer {
			_ = os.chmod(noaccess_parent, {.Read_User, .Write_User, .Execute_User})
		}
		_, err_na, _ := load_key_state(noaccess_path, k1, "dev.x.App", context.temp_allocator)
		testing.expectf(t, err_na == .State_Error, "unreadable parent must fail closed with State_Error, got %v", err_na)
	}

	// 10. Failed state save reports State_Error (not Install_Failed).
	file_not_dir := fmt.tprintf("%s/regular-file", dir)
	_ = os.write_entire_file(file_not_dir, transmute([]u8)string("x"))
	srv: ER_Server
	defer delete(srv.files)
	now_t, _ := parse_rfc3339("2027-06-10T00:00:00Z")
	clk := Fake_Clock{t = now_t}
	u_badsave := er_make_updater(dir, file_not_dir, KEY1_PUBLIC, "1.0.0", &srv, &clk)
	defer destroy(&u_badsave)
	er_serve(&srv, good_m, KEY1_SECRET)
	testing.expect(t, check(&u_badsave))
	s := er_wait(t, &u_badsave)
	testing.expectf(t, s.state == .Failed && s.error == .State_Error, "unwritable state_dir: %v %v %s", s.state, s.error, s.detail)
}

@(test)
test_concurrent_saves_do_not_roll_back_cutover :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "dagda-update-conc-*", context.allocator)
	testing.expect(t, derr == nil)
	defer {
		os.remove_all(dir)
		delete(dir)
	}
	state_path := fmt.tprintf("%s/state/%s", dir, KEY_STATE_FILE)
	k1, _ := parse_public_key(KEY1_PUBLIC)
	k2, _ := parse_public_key(KEY2_PUBLIC)
	sha := er_sha_hex(transmute([]u8)string("bin"))

	// Start with K2 staged by K1 at T1.
	m_stage := er_manifest("dev.x.App", "1.0.0", "2027-07-01T00:00:00Z", KEY2_PUBLIC, sha, 3, "2027-06-01T00:00:00Z", allocator = context.allocator)
	defer delete(m_stage)
	s_stage := er_sign(KEY1_SECRET, transmute([]u8)m_stage, context.allocator)
	defer delete(s_stage)
	h_stage, _, _ := parse_manifest_header(transmute([]u8)m_stage, "dev.x.App", context.allocator)
	defer {
		delete(h_stage.version)
		delete(h_stage.notes)
	}
	e0, d0 := commit_key_rotation(state_path, k1, "dev.x.App", transmute([]u8)m_stage, transmute([]u8)s_stage, h_stage)
	testing.expectf(t, e0 == .None, "initial stage: %v %s", e0, d0)

	// Prepare a K1 manifest trying to replace staged key with K3 at T2, and a
	// K2 cutover manifest promoting K2 and retiring K1.
	m_k1_new := er_manifest("dev.x.App", "1.0.0", "2027-07-02T00:00:00Z", KEY3_PUBLIC, sha, 3, "2027-06-02T00:00:00Z", allocator = context.allocator)
	defer delete(m_k1_new)
	s_k1_new := er_sign(KEY1_SECRET, transmute([]u8)m_k1_new, context.allocator)
	defer delete(s_k1_new)
	h_k1_new, _, _ := parse_manifest_header(transmute([]u8)m_k1_new, "dev.x.App", context.allocator)
	defer {
		delete(h_k1_new.version)
		delete(h_k1_new.notes)
	}

	m_cut := er_manifest("dev.x.App", "1.1.0", "2027-07-02T00:00:00Z", "", sha, 3, "2027-06-02T00:00:00Z", allocator = context.allocator)
	defer delete(m_cut)
	s_cut := er_sign(KEY2_SECRET, transmute([]u8)m_cut, context.allocator)
	defer delete(s_cut)
	h_cut, _, _ := parse_manifest_header(transmute([]u8)m_cut, "dev.x.App", context.allocator)
	defer {
		delete(h_cut.version)
		delete(h_cut.notes)
	}

	// Cut over to K2 first, then race 6 concurrent threads trying to commit K1
	// staging and K2 cutover simultaneously; K2 must remain active and K1 retired.
	e_cut, d_cut := commit_key_rotation(state_path, k1, "dev.x.App", transmute([]u8)m_cut, transmute([]u8)s_cut, h_cut)
	testing.expectf(t, e_cut == .None, "cutover: %v %s", e_cut, d_cut)

	Race_Arg :: struct {
		path:     string,
		k1:       [32]u8,
		manifest: []u8,
		sig:      []u8,
		hdr:      Manifest_Header,
		ready:    ^sync.Barrier,
		k1_errs:  ^int,
	}

	worker :: proc(arg: ^Race_Arg) {
		defer free_all(context.temp_allocator)
		sync.barrier_wait(arg.ready)
		for _ in 0 ..< 10 {
			err, _ := commit_key_rotation(arg.path, arg.k1, "dev.x.App", arg.manifest, arg.sig, arg.hdr)
			if err == .Bad_Signature {
				sync.atomic_add(arg.k1_errs, 1)
			}
		}
	}

	N :: 6
	bar: sync.Barrier
	sync.barrier_init(&bar, N)
	k1_refused := 0

	args: [N]Race_Arg
	threads: [N]^thread.Thread
	for i in 0 ..< N {
		if i % 2 == 0 {
			args[i] = {state_path, k1, transmute([]u8)m_k1_new, transmute([]u8)s_k1_new, h_k1_new, &bar, &k1_refused}
		} else {
			args[i] = {state_path, k1, transmute([]u8)m_cut, transmute([]u8)s_cut, h_cut, &bar, &k1_refused}
		}
		threads[i] = thread.create_and_start_with_poly_data(&args[i], worker)
	}
	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}

	testing.expect(t, k1_refused == 30, "every stale K1 concurrent write after cutover must be refused")
	final_ks, ferr, fdet := load_key_state(state_path, k1, "dev.x.App", context.allocator)
	defer key_state_destroy(&final_ks)
	testing.expectf(t, ferr == .None, "reload after concurrent race: %v %s", ferr, fdet)
	testing.expect(t, final_ks.active_key == k2, "cutover to K2 must never be rolled back")
	testing.expect(t, is_retired_key(final_ks, k1), "K1 must remain retired")
}

@(test)
test_rotation_reaches_platform_missing_from_manifest :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "dagda-update-noart-*", context.allocator)
	testing.expect(t, derr == nil)
	defer {
		os.remove_all(dir)
		delete(dir)
	}
	state_dir := fmt.tprintf("%s/state", dir)
	sha := er_sha_hex(transmute([]u8)string("mac-only"))

	srv: ER_Server
	defer delete(srv.files)
	now_t, _ := parse_rfc3339("2027-06-10T00:00:00Z")
	clk := Fake_Clock{t = now_t}

	// Updater is on linux-x86_64, while manifests only contain macos-arm64.
	u := er_make_updater(dir, state_dir, KEY1_PUBLIC, "1.0.0", &srv, &clk, "linux-x86_64")
	defer destroy(&u)

	// 1. K1 publishes macos-only manifest announcing next_key=K2.
	//    Check fails with No_Artifact, yet K2 MUST be staged and persisted.
	m_mac_rot := er_manifest("dev.x.App", "1.1.0", "2027-07-01T00:00:00Z", KEY2_PUBLIC, sha, 8,
		"2027-06-01T00:00:00Z", "macos-arm64", KIND_APP_ZIP)
	er_serve(&srv, m_mac_rot, KEY1_SECRET)
	testing.expect(t, check(&u))
	s := er_wait(t, &u)
	testing.expectf(t, s.state == .Failed && s.error == .No_Artifact, "missing platform reports No_Artifact: %v %v", s.state, s.error)

	// 2. K2 publishes macos-only cutover manifest.
	//    Check still reports No_Artifact, yet K2 MUST be promoted and K1 retired!
	m_mac_k2 := er_manifest("dev.x.App", "1.2.0", "2027-07-01T00:00:00Z", "", sha, 8,
		"2027-06-02T00:00:00Z", "macos-arm64", KIND_APP_ZIP)
	er_serve(&srv, m_mac_k2, KEY2_SECRET)
	testing.expect(t, check(&u))
	s = er_wait(t, &u)
	testing.expectf(t, s.state == .Failed && s.error == .No_Artifact, "K2 cutover on missing platform: %v %v %s", s.state, s.error, s.detail)

	// 3. Old key K1 is now refused even on a manifest with linux-x86_64.
	m_linux_k1 := er_manifest("dev.x.App", "1.3.0", "2027-07-01T00:00:00Z", "", sha, 8, "2027-06-03T00:00:00Z")
	er_serve(&srv, m_linux_k1, KEY1_SECRET)
	testing.expect(t, check(&u))
	s = er_wait(t, &u)
	testing.expectf(t, s.state == .Failed && s.error == .Bad_Signature, "K1 refused after missing-platform cutover: %v %v", s.state, s.error)

	// 4. A subsequent K2 manifest with linux-x86_64 succeeds.
	m_linux_k2 := er_manifest("dev.x.App", "1.3.0", "2027-07-01T00:00:00Z", "", sha, 8, "2027-06-03T00:00:00Z")
	er_serve(&srv, m_linux_k2, KEY2_SECRET)
	testing.expect(t, check(&u))
	s = er_wait(t, &u)
	testing.expectf(t, s.state == .Available && s.version == "1.3.0", "K2 linux release: %v %v %s", s.state, s.error, s.detail)
}

@(test)
test_state_dir_sanitizes_app_id :: proc(t: ^testing.T) {
	s1, ok1 := sanitize_app_id("dev.dagda.Updates", context.temp_allocator)
	testing.expect(t, ok1 && s1 == "dev.dagda.Updates")
	s2, ok2 := sanitize_app_id("../evil/app", context.temp_allocator)
	testing.expect(t, ok2 && !strings.contains(s2, "/") && s2 != "..")
	_, ok3 := sanitize_app_id("..", context.temp_allocator)
	testing.expect(t, !ok3)
	_, ok4 := sanitize_app_id(".", context.temp_allocator)
	testing.expect(t, !ok4)
	_, ok5 := sanitize_app_id("", context.temp_allocator)
	testing.expect(t, !ok5)

	// Injective escaping: "a/b", "a_b", and "a_2fb" must all map to distinct dirs.
	sa, oka := sanitize_app_id("a/b", context.temp_allocator)
	sb, okb := sanitize_app_id("a_b", context.temp_allocator)
	sc, okc := sanitize_app_id("a_2fb", context.temp_allocator)
	testing.expect(t, oka && okb && okc)
	testing.expectf(t, sa != sb, "a/b (%q) and a_b (%q) must not collide", sa, sb)
	testing.expectf(t, sa != sc, "a/b (%q) and a_2fb (%q) must not collide", sa, sc)
	testing.expectf(t, sb != sc, "a_b (%q) and a_2fb (%q) must not collide", sb, sc)

	cfg := Config{app_id = "dev.dagda.Updates", state_dir = "/tmp/custom-state"}
	p, p_ok := key_state_path(cfg, context.temp_allocator)
	// filepath.join normalises separators (backslashes on Windows), so compare
	// against the same join rather than a literal POSIX prefix.
	want, _ := filepath.join({cfg.state_dir, KEY_STATE_FILE}, context.temp_allocator)
	testing.expectf(t, p_ok && p == want, "key_state_path = %q, want %q", p, want)
}

@(test)
test_early_cutover_compiled_with_staged_key :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "dagda-update-early-*", context.allocator)
	testing.expect(t, derr == nil)
	defer {
		os.remove_all(dir)
		delete(dir)
	}
	state_dir := fmt.tprintf("%s/state", dir)
	state_file := fmt.tprintf("%s/%s", state_dir, KEY_STATE_FILE)
	artifact := transmute([]u8)string("\x7fELF v1.2.0")
	sha := er_sha_hex(artifact)

	srv: ER_Server
	defer delete(srv.files)
	now_t, _ := parse_rfc3339("2027-06-10T00:00:00Z")
	clk := Fake_Clock{t = now_t}

	// 1. K1-compiled binary announces K2 (staged, no cutover yet).
	u_k1 := er_make_updater(dir, state_dir, KEY1_PUBLIC, "1.0.0", &srv, &clk)
	defer destroy(&u_k1)
	m_stage := er_manifest("dev.x.App", "1.0.0", "2027-07-10T00:00:00Z", KEY2_PUBLIC, sha, len(artifact), "2027-06-01T00:00:00Z")
	er_serve(&srv, m_stage, KEY1_SECRET)
	testing.expect(t, check(&u_k1))
	testing.expect(t, er_wait(t, &u_k1).state == .Up_To_Date)

	// 2. Before any cutover manifest arrives, a K2-compiled binary starts!
	//    It must treat this as an early cutover: trust K2, never retire K2,
	//    and refuse K1.
	u_k2 := er_make_updater(dir, state_dir, KEY2_PUBLIC, "1.1.0", &srv, &clk)
	defer destroy(&u_k2)

	// K1-signed manifest is refused with Bad_Signature.
	m_k1 := er_manifest("dev.x.App", "1.2.0", "2027-07-10T00:00:00Z", "", sha, len(artifact), "2027-06-02T00:00:00Z")
	er_serve(&srv, m_k1, KEY1_SECRET)
	testing.expect(t, check(&u_k2))
	s := er_wait(t, &u_k2)
	testing.expectf(t, s.state == .Failed && s.error == .Bad_Signature, "K1 refused by K2 early-cutover binary: %v %v", s.state, s.error)

	// K2-signed manifest IS accepted and persists the re-rooted state with K1 retired.
	m_k2 := er_manifest("dev.x.App", "1.2.0", "2027-07-10T00:00:00Z", "", sha, len(artifact), "2027-06-03T00:00:00Z")
	er_serve(&srv, m_k2, KEY2_SECRET)
	testing.expect(t, check(&u_k2))
	s = er_wait(t, &u_k2)
	testing.expectf(t, s.state == .Available && s.version == "1.2.0", "K2-signed manifest accepted: %v %v %s", s.state, s.error, s.detail)

	// 3. Reload state directly and via a fresh K2-compiled Updater: K2 is active,
	//    K1 is retired, K2 is NOT retired, and state survives reload cleanly.
	k1, _ := parse_public_key(KEY1_PUBLIC)
	k2, _ := parse_public_key(KEY2_PUBLIC)
	loaded, lerr, ldet := load_key_state(state_file, k2, "dev.x.App", context.allocator)
	defer key_state_destroy(&loaded)
	testing.expectf(t, lerr == .None, "reload after early cutover: %v %s", lerr, ldet)
	testing.expect(t, loaded.base_key == k2 && loaded.active_key == k2)
	testing.expect(t, is_retired_key(loaded, k1) && !is_retired_key(loaded, k2))

	u_k2_reload := er_make_updater(dir, state_dir, KEY2_PUBLIC, "1.1.0", &srv, &clk)
	defer destroy(&u_k2_reload)
	er_serve(&srv, m_k2, KEY2_SECRET)
	testing.expect(t, check(&u_k2_reload))
	s = er_wait(t, &u_k2_reload)
	testing.expectf(t, s.state == .Available && s.version == "1.2.0", "reloaded K2 binary accepts K2: %v %v %s", s.state, s.error, s.detail)

	// Old K1-compiled binary is now permanently refused.
	u_k1_after := er_make_updater(dir, state_dir, KEY1_PUBLIC, "1.0.0", &srv, &clk)
	defer destroy(&u_k1_after)
	er_serve(&srv, m_k1, KEY1_SECRET)
	testing.expect(t, check(&u_k1_after))
	s = er_wait(t, &u_k1_after)
	testing.expectf(t, s.state == .Failed && s.error == .Bad_Signature, "old K1 binary refused after early cutover: %v %v", s.state, s.error)

	// Subsequent K2 -> K3 staging also works and survives reload.
	m_k2_k3 := er_manifest("dev.x.App", "1.2.0", "2027-07-10T00:00:00Z", KEY3_PUBLIC, sha, len(artifact), "2027-06-04T00:00:00Z")
	er_serve(&srv, m_k2_k3, KEY2_SECRET)
	testing.expect(t, check(&u_k2_reload))
	testing.expect(t, er_wait(t, &u_k2_reload).state == .Available)

	k3, _ := parse_public_key(KEY3_PUBLIC)
	loaded2, lerr2, ldet2 := load_key_state(state_file, k2, "dev.x.App", context.allocator)
	defer key_state_destroy(&loaded2)
	testing.expectf(t, lerr2 == .None && loaded2.has_next_key && loaded2.next_key == k3, "K2->K3 after early cutover: %v %s", lerr2, ldet2)
	testing.expect(t, is_retired_key(loaded2, k1))
}

@(test)
test_unrelated_compiled_key_isolated_unless_recovery_opt_in :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "dagda-update-iso-*", context.allocator)
	testing.expect(t, derr == nil)
	defer {
		os.remove_all(dir)
		delete(dir)
	}
	state_dir := fmt.tprintf("%s/state", dir)
	state_file := fmt.tprintf("%s/%s", state_dir, KEY_STATE_FILE)
	artifact := transmute([]u8)string("\x7fELF v2.0.0")
	sha := er_sha_hex(artifact)

	srv: ER_Server
	defer delete(srv.files)
	now_t, _ := parse_rfc3339("2027-06-10T00:00:00Z")
	clk := Fake_Clock{t = now_t}

	// 1. Establish release state: K1 -> K2 cutover, K2 stages K3.
	u_rel := er_make_updater(dir, state_dir, KEY1_PUBLIC, "1.0.0", &srv, &clk)
	defer destroy(&u_rel)
	er_serve(&srv, er_manifest("dev.x.App", "1.0.0", "2027-07-10T00:00:00Z", KEY2_PUBLIC, sha, len(artifact), "2027-06-01T00:00:00Z"), KEY1_SECRET)
	testing.expect(t, check(&u_rel))
	testing.expect(t, er_wait(t, &u_rel).state == .Up_To_Date)
	er_serve(&srv, er_manifest("dev.x.App", "1.1.0", "2027-07-10T00:00:00Z", KEY3_PUBLIC, sha, len(artifact), "2027-06-02T00:00:00Z"), KEY2_SECRET)
	testing.expect(t, check(&u_rel))
	testing.expect(t, er_wait(t, &u_rel).state == .Available)

	before_bytes, berr := os.read_entire_file(state_file, context.allocator)
	testing.expect(t, berr == nil)
	defer delete(before_bytes)

	// 2. Developer/test build compiled with unrelated key K4 (default allow_key_recovery = false).
	u_dev := er_make_updater(dir, state_dir, KEY4_PUBLIC, "1.0.0", &srv, &clk)
	defer destroy(&u_dev)

	// Refuses production K2 manifest.
	m_prod := er_manifest("dev.x.App", "1.2.0", "2027-07-10T00:00:00Z", "", sha, len(artifact), "2027-06-03T00:00:00Z")
	er_serve(&srv, m_prod, KEY2_SECRET)
	testing.expect(t, check(&u_dev))
	s := er_wait(t, &u_dev)
	testing.expectf(t, s.state == .Failed && s.error == .Bad_Signature, "dev build refuses prod K2: %v %v", s.state, s.error)

	// An ordinary K4 release leaves the production state byte-for-byte intact.
	m_dev := er_manifest("dev.x.App", "1.2.0", "2027-07-10T00:00:00Z", "", sha, len(artifact), "2027-06-04T00:00:00Z")
	er_serve(&srv, m_dev, KEY4_SECRET)
	testing.expect(t, check(&u_dev))
	s = er_wait(t, &u_dev)
	testing.expectf(t, s.state == .Available && s.version == "1.2.0", "dev build trusts itself: %v %v %s", s.state, s.error, s.detail)

	after_dev_bytes, aerr := os.read_entire_file(state_file, context.allocator)
	testing.expect(t, aerr == nil)
	defer delete(after_dev_bytes)
	testing.expect(t, string(before_bytes) == string(after_dev_bytes), "dev build must not mutate persisted release state")

	// Production release build still works completely unaffected!
	er_serve(&srv, m_prod, KEY2_SECRET)
	testing.expect(t, check(&u_rel))
	s = er_wait(t, &u_rel)
	testing.expectf(t, s.state == .Available && s.version == "1.2.0", "prod build unaffected after dev run: %v %v %s", s.state, s.error, s.detail)

	// A rotation signed by the isolated key must still respect earlier retirements.
	er_serve(&srv, er_manifest("dev.x.App", "1.2.0", "2027-07-10T00:00:00Z", KEY1_PUBLIC, sha, len(artifact)), KEY4_SECRET)
	testing.expect(t, check(&u_dev))
	testing.expect(t, er_wait(t, &u_dev).error == .Bad_Manifest)
	unchanged, read_err := os.read_entire_file(state_file, context.temp_allocator)
	testing.expect(t, read_err == nil && string(unchanged) == string(before_bytes))

	// 3. Explicit recovery build (allow_key_recovery = true) DOES supersede state and retire K1/K2/K3.
	u_rec := er_make_updater(dir, state_dir, KEY4_PUBLIC, "2.0.0", &srv, &clk, allow_key_recovery = true)
	defer destroy(&u_rec)
	m_rec := er_manifest("dev.x.App", "2.1.0", "2027-07-10T00:00:00Z", "", sha, len(artifact), "2027-06-05T00:00:00Z")
	er_serve(&srv, m_rec, KEY4_SECRET)
	testing.expect(t, check(&u_rec))
	s = er_wait(t, &u_rec)
	testing.expectf(t, s.state == .Available && s.version == "2.1.0", "recovery build succeeds: %v %v %s", s.state, s.error, s.detail)

	k1, _ := parse_public_key(KEY1_PUBLIC)
	k2, _ := parse_public_key(KEY2_PUBLIC)
	k3, _ := parse_public_key(KEY3_PUBLIC)
	k4, _ := parse_public_key(KEY4_PUBLIC)
	ks_rec, rerr, rdet := load_key_state(state_file, k4, "dev.x.App", context.allocator)
	defer key_state_destroy(&ks_rec)
	testing.expectf(t, rerr == .None, "load after recovery: %v %s", rerr, rdet)
	testing.expect(t, !ks_rec.staging_floor.has_stamp)
	recovered, read_recovery_err := os.read_entire_file(state_file, context.temp_allocator)
	testing.expect(t, read_recovery_err == nil && strings.contains(string(recovered), `"format": 1,`))
	testing.expect(t, ks_rec.active_key == k4 && !is_retired_key(ks_rec, k4))
	testing.expect(t, is_retired_key(ks_rec, k1) && is_retired_key(ks_rec, k2) && is_retired_key(ks_rec, k3))

	// Previous production K2 binary is now permanently refused.
	u_prod_k2 := er_make_updater(dir, state_dir, KEY2_PUBLIC, "1.1.0", &srv, &clk)
	defer destroy(&u_prod_k2)
	er_serve(&srv, m_prod, KEY2_SECRET)
	testing.expect(t, check(&u_prod_k2))
	s = er_wait(t, &u_prod_k2)
	testing.expectf(t, s.state == .Failed && s.error == .Bad_Signature, "K2 retired after explicit recovery: %v %v", s.state, s.error)
}

@(test)
test_isolated_rotation_preserves_retirements_and_staging_order :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "dagda-update-cancel-*", context.allocator)
	testing.expect(t, derr == nil)
	defer {
		os.remove_all(dir)
		delete(dir)
	}
	path := fmt.tprintf("%s/%s", dir, KEY_STATE_FILE)
	k1, _ := parse_public_key(KEY1_PUBLIC)
	k2, _ := parse_public_key(KEY2_PUBLIC)
	k4, _ := parse_public_key(KEY4_PUBLIC)
	prod := make_initial_state(k2, context.temp_allocator)
	append(&prod.retired_keys, k1)
	srv: ER_Server
	defer delete(srv.files)
	now, _ := parse_rfc3339("2027-06-10T00:00:00Z")
	clk := Fake_Clock{t = now}
	u := er_make_updater(dir, dir, KEY4_PUBLIC, "1.0.0", &srv, &clk)
	defer destroy(&u)
	sha := er_sha_hex([]u8{1})
	k3, _ := parse_public_key(KEY3_PUBLIC)
	directives := [?]string{"null", KEY3_PUBLIC}
	for first, i in directives {
		ok, _, _ := save_key_state(path, prod)
		testing.expect(t, ok)
		// Replay the opposite (older) instruction after the signed re-root.
		older := directives[1 - i]
		er_serve(&srv, er_manifest("dev.x.App", "1.0.0", "2027-07-01T00:00:00Z", first, sha, 1, "2027-06-02T00:00:00Z"), KEY4_SECRET)
		testing.expect(t, check(&u))
		testing.expect(t, er_wait(t, &u).state == .Up_To_Date)
		er_serve(&srv, er_manifest("dev.x.App", "1.0.0", "2027-07-01T00:00:00Z", older, sha, 1, "2027-06-01T00:00:00Z"), KEY4_SECRET)
		testing.expect(t, check(&u))
		testing.expect(t, er_wait(t, &u).state == .Up_To_Date)

		ks, err, detail := load_key_state(path, k4, "dev.x.App", context.temp_allocator)
		testing.expectf(t, err == .None, "%v %s", err, detail)
		testing.expect(t, ks.active_key == k4 && len(ks.links) == 1)
		testing.expect(t, is_retired_key(ks, k1) && !is_retired_key(ks, k2))
		testing.expect(t, ks.has_next_key == (first == KEY3_PUBLIC))
		if ks.has_next_key {
			testing.expect(t, ks.next_key == k3)
		}
	}
}

@(test)
test_future_issued_timestamp_refused_when_staging :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "dagda-update-iss-*", context.allocator)
	testing.expect(t, derr == nil)
	defer {
		os.remove_all(dir)
		delete(dir)
	}
	state_dir := fmt.tprintf("%s/state", dir)
	state_file := fmt.tprintf("%s/%s", state_dir, KEY_STATE_FILE)
	artifact := transmute([]u8)string("\x7fELF v1.1.0")
	sha := er_sha_hex(artifact)

	srv: ER_Server
	defer delete(srv.files)
	now_t, _ := parse_rfc3339("2027-06-01T12:00:00Z")
	clk := Fake_Clock{t = now_t}

	u := er_make_updater(dir, state_dir, KEY1_PUBLIC, "1.0.0", &srv, &clk)
	defer destroy(&u)

	directives := [?]string{KEY2_PUBLIC, "null"}
	for directive in directives {
		old := er_manifest("dev.x.App", "0.9.0", "2099-07-01T00:00:00Z", directive, sha, len(artifact), "2099-01-01T00:00:00Z")
		er_serve(&srv, old, KEY1_SECRET)
		testing.expect(t, check(&u))
		testing.expect(t, er_wait(t, &u).state == .Up_To_Date)
		testing.expect(t, !os.exists(state_file))
	}

	// 1. Far-future issued (2099) while staging K2 is refused with Bad_Manifest
	//    and writes no state, so staging cannot be frozen.
	m_2099 := er_manifest("dev.x.App", "1.0.0", "2099-07-01T00:00:00Z", KEY2_PUBLIC, sha, len(artifact), "2099-01-01T00:00:00Z")
	er_serve(&srv, m_2099, KEY1_SECRET)
	testing.expect(t, check(&u))
	s := er_wait(t, &u)
	testing.expectf(t, s.state == .Failed && s.error == .Bad_Manifest, "2099 issued stage: %v %v %s", s.state, s.error, s.detail)
	testing.expect(t, !os.exists(state_file), "refused future-issued manifest must not write state")

	// 2. Just over clock_tolerance (+24h 1s) while cancelling is also refused.
	m_over_cancel := er_manifest("dev.x.App", "1.0.0", "2027-07-01T00:00:00Z", "null", sha, len(artifact), "2027-06-02T12:00:01Z")
	er_serve(&srv, m_over_cancel, KEY1_SECRET)
	testing.expect(t, check(&u))
	s = er_wait(t, &u)
	testing.expectf(t, s.state == .Failed && s.error == .Bad_Manifest, "+24h1s issued cancel: %v %v %s", s.state, s.error, s.detail)

	// 3. Exactly at clock_tolerance (+24h) IS accepted when staging, and a normal
	//    subsequent replacement/cancel still works cleanly.
	m_edge := er_manifest("dev.x.App", "1.0.0", "2027-07-01T00:00:00Z", KEY2_PUBLIC, sha, len(artifact), "2027-06-02T12:00:00Z")
	er_serve(&srv, m_edge, KEY1_SECRET)
	testing.expect(t, check(&u))
	s = er_wait(t, &u)
	testing.expectf(t, s.state == .Up_To_Date, "+24h issued boundary accepted: %v %v %s", s.state, s.error, s.detail)
	testing.expect(t, os.exists(state_file))

	// Strict clock_tolerance = 0 refuses even +1s future issued.
	iss_1s, _ := parse_rfc3339("2027-06-01T12:00:01Z")
	ie, _ := check_issued_future(iss_1s, true, now_t, 0)
	testing.expect(t, ie == .Bad_Manifest)
	ie_eq, _ := check_issued_future(now_t, true, now_t, 0)
	testing.expect(t, ie_eq == .None)
}

@(test)
test_key_state_write_limits_enforced :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "dagda-update-lim-*", context.allocator)
	testing.expect(t, derr == nil)
	defer {
		os.remove_all(dir)
		delete(dir)
	}
	state_path := fmt.tprintf("%s/state/%s", dir, KEY_STATE_FILE)
	k1, _ := parse_public_key(KEY1_PUBLIC)

	// First save a valid baseline file so we can verify over-limit writes never clobber it.
	valid_ks := make_initial_state(k1, context.allocator)
	defer key_state_destroy(&valid_ks)
	ok0, err0, det0 := save_key_state(state_path, valid_ks)
	testing.expectf(t, ok0 && err0 == .None, "baseline save: %v %s", err0, det0)
	baseline, berr := os.read_entire_file(state_path, context.allocator)
	testing.expect(t, berr == nil)
	defer delete(baseline)

	// 1. Too many links (> MAX_KEY_STATE_LINKS) refused cleanly with State_Error.
	many_links := make_initial_state(k1, context.allocator)
	defer key_state_destroy(&many_links)
	for _ in 0 ..= MAX_KEY_STATE_LINKS {
		append(&many_links.links, clone_link(transmute([]u8)string("{}"), transmute([]u8)string("sig"), context.allocator))
	}
	ok1, err1, _ := save_key_state(state_path, many_links)
	testing.expectf(t, !ok1 && err1 == .State_Error, "too many links must fail with State_Error, got %v %v", ok1, err1)

	// 2. Too many retired keys (> MAX_RETIRED_KEYS) refused cleanly with State_Error.
	many_ret := make_initial_state(k1, context.allocator)
	defer key_state_destroy(&many_ret)
	for i in 0 ..= MAX_RETIRED_KEYS {
		k: [32]u8
		k[0] = u8(i)
		append(&many_ret.retired_keys, k)
	}
	ok2, err2, _ := save_key_state(state_path, many_ret)
	testing.expectf(t, !ok2 && err2 == .State_Error, "too many retired keys must fail with State_Error, got %v %v", ok2, err2)

	// 3. Oversized serialized state (> MAX_KEY_STATE_BYTES) refused cleanly with State_Error.
	huge := make_initial_state(k1, context.allocator)
	defer key_state_destroy(&huge)
	big_blob := make([]u8, MAX_KEY_STATE_BYTES, context.allocator)
	defer delete(big_blob)
	append(&huge.links, clone_link(big_blob, transmute([]u8)string("sig"), context.allocator))
	ok3, err3, _ := save_key_state(state_path, huge)
	testing.expectf(t, !ok3 && err3 == .State_Error, "oversized state must fail with State_Error, got %v %v", ok3, err3)

	// Baseline file on disk was never clobbered and still loads cleanly.
	after, aerr := os.read_entire_file(state_path, context.allocator)
	testing.expect(t, aerr == nil)
	defer delete(after)
	testing.expect(t, string(baseline) == string(after), "over-limit save must not overwrite existing valid file")
	reloaded, rerr, rdet := load_key_state(state_path, k1, "dev.x.App", context.allocator)
	defer key_state_destroy(&reloaded)
	testing.expectf(t, rerr == .None, "existing file still loads: %v %s", rerr, rdet)
}

@(test)
test_cross_process_state_lock :: proc(t: ^testing.T) {
	// Child mode: invoked by the parent test process via -tests:test_cross_process_state_lock.
	if helper_dir, is_child := os.lookup_env("DAGDA_UPDATE_LOCK_HELPER_DIR", context.allocator); is_child {
		defer delete(helper_dir)
		lock, lerr, ldet := acquire_state_lock(helper_dir)
		testing.expectf(t, lerr == .None, "child acquire_state_lock: %v %s", lerr, ldet)
		if lerr != .None {
			return
		}
		acquired_path := fmt.tprintf("%s/child-acquired", helper_dir)
		waiting_path := fmt.tprintf("%s/parent-waiting", helper_dir)
		releasing_path := fmt.tprintf("%s/child-releasing", helper_dir)
		_ = os.write_entire_file(acquired_path, transmute([]u8)string("1"))
		deadline := time.tick_now()
		for !os.exists(waiting_path) && time.tick_since(deadline) < 10 * time.Second {
			time.sleep(10 * time.Millisecond)
		}
		time.sleep(200 * time.Millisecond)
		k1, _ := parse_public_key(KEY1_PUBLIC)
		k2, _ := parse_public_key(KEY2_PUBLIC)
		replacement := make_initial_state(k1, context.temp_allocator)
		append(&replacement.retired_keys, k2)
		path := fmt.tprintf("%s/%s", helper_dir, KEY_STATE_FILE)
		ok, err, detail := write_key_state_unlocked(path, replacement)
		testing.expectf(t, ok, "child replace state: %v %s", err, detail)
		_ = os.write_entire_file(releasing_path, transmute([]u8)string("1"))
		release_state_lock(&lock)
		return
	}

	dir, derr := os.make_directory_temp("", "dagda-update-xproc-*", context.allocator)
	testing.expect(t, derr == nil)
	defer {
		os.remove_all(dir)
		delete(dir)
	}
	state_dir := fmt.tprintf("%s/state", dir)
	if derr2, ddet2 := ensure_state_dir_for_write(state_dir); derr2 != .None {
		testing.fail_now(t, ddet2)
	}

	k1, _ := parse_public_key(KEY1_PUBLIC)
	path := fmt.tprintf("%s/%s", state_dir, KEY_STATE_FILE)
	ok, _, _ := save_key_state(path, make_initial_state(k1, context.temp_allocator))
	testing.expect(t, ok)

	exe, eerr := os.get_executable_path(context.allocator)
	testing.expect(t, eerr == nil && len(exe) > 0)
	defer delete(exe)

	env_var := fmt.tprintf("DAGDA_UPDATE_LOCK_HELPER_DIR=%s", state_dir)
	env := environ_with(context.temp_allocator, {env_var})
	proc_h, perr := os.process_start({
		command = {exe, "-tests:test_cross_process_state_lock"},
		env     = env,
	})
	testing.expectf(t, perr == nil, "spawn child lock helper: %v", perr)
	if perr != nil {
		return
	}

	acquired_path := fmt.tprintf("%s/child-acquired", state_dir)
	waiting_path := fmt.tprintf("%s/parent-waiting", state_dir)
	releasing_path := fmt.tprintf("%s/child-releasing", state_dir)

	deadline := time.tick_now()
	for !os.exists(acquired_path) {
		if time.tick_since(deadline) > 10 * time.Second {
			_ = os.process_kill(proc_h)
			_, _ = os.process_wait(proc_h)
			testing.fail_now(t, "child did not acquire lock in time")
		}
		time.sleep(10 * time.Millisecond)
	}

	// Signal the child that we are entering acquire_state_lock, then block until
	// the child writes child-releasing and unlocks.
	_ = os.write_entire_file(waiting_path, transmute([]u8)string("1"))
	when ODIN_OS == .Windows {
		ks, err, detail := load_key_state(path, k1, "dev.x.App", context.temp_allocator)
		k2, _ := parse_public_key(KEY2_PUBLIC)
		testing.expectf(t, err == .None && is_retired_key(ks, k2), "parent read replacement state: %v %s", err, detail)
	} else {
		lock, lerr, ldet := acquire_state_lock(state_dir)
		testing.expectf(t, lerr == .None, "parent acquire_state_lock: %v %s", lerr, ldet)
		if lerr == .None {
			release_state_lock(&lock)
		}
	}
	child_released_first := os.exists(releasing_path)
	state, werr := os.process_wait(proc_h)
	testing.expectf(t, werr == nil && state.exit_code == 0, "child exit: err=%v code=%d", werr, state.exit_code)
	testing.expect(t, child_released_first, "parent must block in OS lock until child releases it")
}

@(test)
test_cancelled_stage_cannot_return_after_unrelated_rotation :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "dagda-update-replay-*", context.allocator)
	testing.expect(t, derr == nil)
	defer {
		os.remove_all(dir)
		delete(dir)
	}
	state_dir := fmt.tprintf("%s/state", dir)
	srv: ER_Server
	defer delete(srv.files)
	now, _ := parse_rfc3339("2027-06-10T00:00:00Z")
	clk := Fake_Clock{t = now}
	sha := er_sha_hex([]u8{1})
	prod := er_make_updater(dir, state_dir, KEY1_PUBLIC, "1.0.0", &srv, &clk)
	defer destroy(&prod)
	dev := er_make_updater(dir, state_dir, KEY4_PUBLIC, "1.0.0", &srv, &clk)
	defer destroy(&dev)

	stage_k2 := er_manifest("dev.x.App", "1.0.0", "2027-07-01T00:00:00Z", KEY2_PUBLIC, sha, 1, "2027-06-01T00:00:00Z")
	cancel := er_manifest("dev.x.App", "1.0.0", "2027-07-01T00:00:00Z", "null", sha, 1, "2027-06-02T00:00:00Z")
	// 1. Production stages K2, then cancels it (K2 leaked).
	er_serve(&srv, stage_k2, KEY1_SECRET)
	testing.expect(t, check(&prod))
	s := er_wait(t, &prod)
	testing.expectf(t, s.state == .Up_To_Date, "stage: %v %v", s.state, s.error)
	er_serve(&srv, cancel, KEY1_SECRET)
	testing.expect(t, check(&prod))
	s = er_wait(t, &prod)
	testing.expectf(t, s.state == .Up_To_Date, "cancel: %v %v", s.state, s.error)
	// 2. Replay of the old stage is refused (monotonic). K2 signature refused.
	er_serve(&srv, stage_k2, KEY1_SECRET)
	testing.expect(t, check(&prod))
	_ = er_wait(t, &prod)
	er_serve(&srv, er_manifest("dev.x.App", "1.0.0", "2027-07-01T00:00:00Z", "", sha, 1, "2027-06-05T00:00:00Z"), KEY2_SECRET)
	testing.expect(t, check(&prod))
	s = er_wait(t, &prod)
	testing.expectf(t, s.error == .Bad_Signature, "before reroot K2 refused: %v %v", s.state, s.error)

	// 3. A second feed (K4) sharing app_id/state dir announces its own rotation.
	er_serve(&srv, er_manifest("dev.x.App", "1.0.0", "2027-07-01T00:00:00Z", KEY3_PUBLIC, sha, 1, "2027-06-03T00:00:00Z"), KEY4_SECRET)
	testing.expect(t, check(&dev))
	s = er_wait(t, &dev)
	testing.expectf(t, s.state == .Up_To_Date, "dev reroot: %v %v %s", s.state, s.error, s.detail)

	path := fmt.tprintf("%s/%s", state_dir, KEY_STATE_FILE)
	before, berr := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, berr == nil)
	// 4. Network attacker replays the cancelled K1->K2 staging to production.
	er_serve(&srv, stage_k2, KEY1_SECRET)
	testing.expect(t, check(&prod))
	s = er_wait(t, &prod)
	testing.expectf(t, s.state == .Up_To_Date, "replay: %v %v", s.state, s.error)
	// 5. Attacker signs with leaked K2.
	er_serve(&srv, er_manifest("dev.x.App", "1.0.0", "2027-07-01T00:00:00Z", "", sha, 1, "2027-06-06T00:00:00Z"), KEY2_SECRET)
	testing.expect(t, check(&prod))
	s = er_wait(t, &prod)
	testing.expectf(t, s.state == .Failed && s.error == .Bad_Signature, "cancelled K2: %v %v", s.state, s.error)
	after, aerr := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, aerr == nil && string(before) == string(after))

	// The legitimate, isolated K4 -> K3 transition still completes and reloads.
	er_serve(&srv, er_manifest("dev.x.App", "1.0.0", "2027-07-01T00:00:00Z", "", sha, 1), KEY3_SECRET)
	testing.expect(t, check(&dev))
	testing.expect(t, er_wait(t, &dev).state == .Up_To_Date)
	k4, _ := parse_public_key(KEY4_PUBLIC)
	k3, _ := parse_public_key(KEY3_PUBLIC)
	ks, kerr, detail := load_key_state(path, k4, "dev.x.App", context.temp_allocator)
	testing.expectf(t, kerr == .None && ks.active_key == k3 && is_retired_key(ks, k4), "reload K3: %v %s", kerr, detail)
}

@(test)
test_legacy_expiry_does_not_delay_another_feed :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "dagda-update-legacy-floor-*", context.allocator)
	testing.expect(t, derr == nil)
	defer {
		os.remove_all(dir)
		delete(dir)
	}
	srv: ER_Server
	defer delete(srv.files)
	now, _ := parse_rfc3339("2027-06-10T00:00:00Z")
	clk := Fake_Clock{t = now}
	prod := er_make_updater(dir, dir, KEY1_PUBLIC, "1.0.0", &srv, &clk)
	dev := er_make_updater(dir, dir, KEY4_PUBLIC, "1.0.0", &srv, &clk)
	defer destroy(&prod)
	defer destroy(&dev)
	sha := er_sha_hex([]u8{1})
	stage := er_manifest("dev.x.App", "1.0.0", "2034-01-01T00:00:00Z", KEY2_PUBLIC, sha, 1)
	cancel := er_manifest("dev.x.App", "1.0.0", "2035-01-01T00:00:00Z", "null", sha, 1)
	directives := [?]string{stage, cancel}
	for directive in directives {
		er_serve(&srv, directive, KEY1_SECRET)
		testing.expect(t, check(&prod))
		testing.expect(t, er_wait(t, &prod).state == .Up_To_Date)
	}

	path := fmt.tprintf("%s/%s", dir, KEY_STATE_FILE)
	k1, _ := parse_public_key(KEY1_PUBLIC)
	cancelled, cerr, _ := load_key_state(path, k1, "dev.x.App", context.temp_allocator)
	expiry, _ := parse_rfc3339("2035-01-01T00:00:00Z")
	testing.expect(t, cerr == .None && !cancelled.has_next_key && !cancelled.staged_stamp.has_issued)
	testing.expect(t, cancelled.staged_stamp.has_expires && cancelled.staged_stamp.expires == expiry)

	er_serve(&srv, er_manifest("dev.x.App", "1.0.0", "2027-07-10T00:00:00Z", KEY3_PUBLIC, sha, 1, "2027-06-10T00:00:00Z"), KEY4_SECRET)
	testing.expect(t, check(&dev))
	testing.expect(t, er_wait(t, &dev).state == .Up_To_Date)
	// Recovery would retire K4 and K3. Keep the inherited floor even
	// though the staged K3 directive has a more recent issued timestamp.
	k4, _ := parse_public_key(KEY4_PUBLIC)
	stored, err, _ := load_key_state(path, k4, "dev.x.App", context.temp_allocator)
	testing.expect(t, err == .None && stored.staging_floor.has_stamp && stored.has_next_key)
	recovery, rec_err, _ := load_key_state(path, k1, "dev.x.App", context.temp_allocator, allow_key_recovery = true)
	testing.expect(t, rec_err == .None && recovery.staging_floor == stored.staging_floor)

	ordinary := er_manifest("dev.x.App", "1.0.0", "2027-07-10T00:00:00Z", "", sha, 1)
	er_serve(&srv, ordinary, KEY3_SECRET)
	testing.expect(t, check(&dev))
	testing.expect(t, er_wait(t, &dev).state == .Up_To_Date, "the other feed's staged key must cut over")

	// Cutover dropped the second feed's staged stamp. Only the floor now
	// prevents a replay of the first feed's cancelled announcement.
	er_serve(&srv, stage, KEY1_SECRET)
	testing.expect(t, check(&prod))
	testing.expect(t, er_wait(t, &prod).state == .Up_To_Date)
	er_serve(&srv, ordinary, KEY2_SECRET)
	testing.expect(t, check(&prod))
	testing.expect(t, er_wait(t, &prod).error == .Bad_Signature)
}

@(test)
test_rotating_feeds_share_a_staging_floor :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "dagda-update-feeds-*", context.allocator)
	testing.expect(t, derr == nil)
	defer {
		os.remove_all(dir)
		delete(dir)
	}
	srv: ER_Server
	defer delete(srv.files)
	now, _ := parse_rfc3339("2027-06-10T00:00:00Z")
	clk := Fake_Clock{t = now}
	prod := er_make_updater(dir, dir, KEY1_PUBLIC, "1.0.0", &srv, &clk)
	dev := er_make_updater(dir, dir, KEY4_PUBLIC, "1.0.0", &srv, &clk)
	defer destroy(&prod)
	defer destroy(&dev)
	path := fmt.tprintf("%s/%s", dir, KEY_STATE_FILE)
	sha := er_sha_hex([]u8{1})

	// A stale stage/cancel is ignored even if the manifest itself is current.
	// Check the file bytes after each replay and after each refused signature.
	steps := [?]struct {
		build: ^Updater,
		signer, directive: string,
		day: int,
		err: Error,
		writes: bool,
	}{
		{&prod, KEY1_SECRET, KEY2_PUBLIC, 1, .None, true},
		{&dev,  KEY4_SECRET, KEY3_PUBLIC, 2, .None, true},
		{&prod, KEY1_SECRET, KEY2_PUBLIC, 1, .None, false},
		{&prod, KEY1_SECRET, "null",      3, .None, true},
		{&dev,  KEY4_SECRET, KEY3_PUBLIC, 2, .None, false},
		{&dev,  KEY3_SECRET, "",          4, .Bad_Signature, false},
		{&dev,  KEY4_SECRET, KEY3_PUBLIC, 4, .None, true},
		{&prod, KEY1_SECRET, "null",      3, .None, false},
		// K3 cuts over, but its simultaneous stage at the displaced floor is stale.
		{&dev,  KEY3_SECRET, KEY2_PUBLIC, 3, .None, true},
		{&dev,  KEY2_SECRET, "",          5, .Bad_Signature, false},
		{&dev,  KEY3_SECRET, "",          5, .None, false},
		{&prod, KEY1_SECRET, "null",      3, .None, false},
		{&prod, KEY1_SECRET, KEY2_PUBLIC, 5, .None, true},
		{&prod, KEY2_SECRET, "",          6, .None, true},
		{&prod, KEY2_SECRET, KEY4_PUBLIC, 7, .Bad_Manifest, false},
		{&dev,  KEY4_SECRET, KEY3_PUBLIC, 8, .Bad_Signature, false},
		{&prod, KEY1_SECRET, KEY2_PUBLIC, 9, .Bad_Signature, false},
	}
	before: []u8
	for step in steps {
		issued := fmt.tprintf("2027-06-%02dT00:00:00Z", step.day)
		m := er_manifest("dev.x.App", "1.0.0", "2027-07-01T00:00:00Z", step.directive, sha, 1, issued)
		er_serve(&srv, m, step.signer)
		testing.expect(t, check(step.build))
		s := er_wait(t, step.build)
		testing.expectf(t, s.error == step.err, "day %d %s: %v %s", step.day, step.directive, s.error, s.detail)
		after, err := os.read_entire_file(path, context.temp_allocator)
		testing.expectf(t, err == nil && (string(after) != string(before)) == step.writes, "day %d %s state change", step.day, step.directive)
		before = after
	}
}

@(test)
test_cross_process_rotation_read_save_loop :: proc(t: ^testing.T) {
	k1, _ := parse_public_key(KEY1_PUBLIC)
	k2, _ := parse_public_key(KEY2_PUBLIC)
	if dir, child := os.lookup_env("DAGDA_UPDATE_READ_LOOP_DIR", context.allocator); child {
		defer delete(dir)
		path := fmt.tprintf("%s/%s", dir, KEY_STATE_FILE)
		ready := fmt.tprintf("%s/reader-ready", dir)
		done := fmt.tprintf("%s/writer-done", dir)
		start := time.tick_now()
		for i := 0; ; i += 1 {
			state, err, detail := load_key_state(path, k1, "dev.x.App", context.allocator)
			testing.expectf(t, err == .None && is_retired_key(state, k2), "read %d: %v %s", i, err, detail)
			key_state_destroy(&state)
			if i == 0 {
				testing.expect(t, os.write_entire_file(ready, "1") == nil)
			} else if os.exists(done) {
				break
			}
			if time.tick_since(start) > 30 * time.Second {
				testing.fail_now(t, "writer did not finish")
			}
		}
		return
	}

	dir, derr := os.make_directory_temp("", "dagda-update-stress-*", context.allocator)
	testing.expect(t, derr == nil)
	defer {
		os.remove_all(dir)
		delete(dir)
	}
	path := fmt.tprintf("%s/%s", dir, KEY_STATE_FILE)
	state := make_initial_state(k1, context.temp_allocator)
	append(&state.retired_keys, k2)
	ok, _, _ := save_key_state(path, state)
	testing.expect(t, ok)
	exe, eerr := os.get_executable_path(context.temp_allocator)
	testing.expect(t, eerr == nil)
	reader, perr := os.process_start({
		command = {exe, "-tests:test_cross_process_rotation_read_save_loop"},
		env = environ_with(context.temp_allocator, {fmt.tprintf("DAGDA_UPDATE_READ_LOOP_DIR=%s", dir)}),
	})
	if perr != nil {
		testing.fail_now(t, "could not start reader process")
	}
	ready := fmt.tprintf("%s/reader-ready", dir)
	start := time.tick_now()
	for !os.exists(ready) {
		if time.tick_since(start) > 10 * time.Second {
			_ = os.process_kill(reader)
			_, _ = os.process_wait(reader)
			testing.fail_now(t, "reader did not start")
		}
		time.sleep(5 * time.Millisecond)
	}
	for i in 0 ..< 128 {
		saved, err, detail := save_key_state(path, state)
		testing.expectf(t, saved, "save %d: %v %s", i, err, detail)
	}
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/writer-done", dir), "1") == nil)
	exit, werr := os.process_wait(reader)
	testing.expectf(t, werr == nil && exit.exit_code == 0, "reader exit: %v %d", werr, exit.exit_code)
}
