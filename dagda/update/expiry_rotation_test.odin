#+test
package update

import "core:crypto/ed25519"
import "core:crypto/hash"
import "core:encoding/base64"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import "core:time"

// RFC 8032 section 7.1 TEST 1, TEST 2, TEST 3: three independent Ed25519 key pairs.
KEY1_SECRET :: "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60"
KEY1_PUBLIC :: "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"

KEY2_SECRET :: "4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb"
KEY2_PUBLIC :: "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c"

KEY3_SECRET :: "c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7"
KEY3_PUBLIC :: "fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025"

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
er_sign :: proc(secret_hex: string, message: []u8) -> string {
	priv: ed25519.Private_Key
	ok := ed25519.private_key_set_bytes(&priv, er_hex_bytes(secret_hex))
	assert(ok)
	defer ed25519.private_key_clear(&priv)
	sig: [ed25519.SIGNATURE_SIZE]u8
	ed25519.sign(&priv, message, sig[:])
	return base64.encode(sig[:], allocator = context.temp_allocator)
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

@(private = "file")
er_manifest :: proc(
	id: string,
	version: string,
	expires: string,
	next_key: string,
	sha: string,
	size: int,
) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"format":1,"id":%q,"version":%q,"notes":"Release"`, id, version)
	if len(expires) > 0 {
		fmt.sbprintf(&b, `,"expires":%q`, expires)
	}
	if len(next_key) > 0 {
		fmt.sbprintf(&b, `,"next_key":%q`, next_key)
	}
	fmt.sbprintf(&b, `,"artifacts":[{{"platform":"linux-x86_64","kind":"appimage","url":"app.AppImage","size":%d,"sha256":"%s"}}]}}`, size, sha)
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
	u_strict: Updater
	init(&u_strict, {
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
	defer destroy(&u_strict)
	er_serve(&srv, good, KEY1_SECRET)
	clk.t = time.time_add(exp_time, time.Hour)
	testing.expect(t, check(&u_strict))
	testing.expect(t, er_wait(t, &u_strict).state == .Available)
	clk.t = time.time_add(exp_time, time.Hour + time.Second)
	testing.expect(t, check(&u_strict))
	s = er_wait(t, &u_strict)
	testing.expect(t, s.state == .Failed && s.error == .Manifest_Expired)

	// 7. Opt-in allow_no_expiry accepts legacy manifests without "expires",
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
test_parse_manifest_validates_expires_and_next_key :: proc(t: ^testing.T) {
	sha := er_sha_hex(transmute([]u8)string("x"))
	base := "https://example.com/app/update.json"

	// Legacy manifest without expires or next_key still parses.
	legacy := er_manifest("dev.x.App", "1.1.0", "", "", sha, 10)
	o, err, detail := parse_manifest(transmute([]u8)legacy, "dev.x.App", "linux-x86_64", base, false, 0, context.allocator)
	testing.expect(t, err == .None, detail)
	testing.expect(t, !o.has_expires && !o.has_next_key)
	offer_destroy(&o)

	// Manifest with both expires and next_key parses both fields.
	both := er_manifest("dev.x.App", "1.1.0", "2027-06-01T12:00:00Z", KEY2_PUBLIC, sha, 10)
	o2, err2, detail2 := parse_manifest(transmute([]u8)both, "dev.x.App", "linux-x86_64", base, false, 0, context.allocator)
	testing.expect(t, err2 == .None, detail2)
	testing.expect(t, o2.has_expires && o2.has_next_key)
	want_k2, _ := parse_public_key(KEY2_PUBLIC)
	testing.expect(t, o2.next_key == want_k2)
	offer_destroy(&o2)

	// Invalid expires / next_key values are rejected.
	bad_manifests := []string{
		er_manifest("dev.x.App", "1.1.0", "not-a-date", "", sha, 10),
		er_manifest("dev.x.App", "1.1.0", "2027-06-01T12:00:00", "", sha, 10),
		er_manifest("dev.x.App", "1.1.0", "2027-06-01T12:00:00Z", "abcd", sha, 10),
		er_manifest("dev.x.App", "1.1.0", "2027-06-01T12:00:00Z", SMALL_ORDER_PUBLIC, sha, 10),
		fmt.tprintf(`{{"format":1,"id":"dev.x.App","version":"1.1.0","expires":12345,"artifacts":[{{"platform":"linux-x86_64","kind":"appimage","url":"a","size":1,"sha256":"%s"}}]}}`, sha),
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

	now_t, _ := parse_rfc3339("2027-06-01T00:00:00Z")
	clk := Fake_Clock{t = now_t}

	make_updater :: proc(dir, state_dir, pub_key, cur_ver: string, srv: ^ER_Server, clk: ^Fake_Clock) -> Updater {
		u: Updater
		init(&u, {
			manifest_url    = "https://example.com/app/update.json",
			public_key      = pub_key,
			app_id          = "dev.x.App",
			current_version = cur_ver,
			platform        = "linux-x86_64",
			download_dir    = fmt.tprintf("%s/dl", dir),
			state_dir       = state_dir,
			fetch           = er_fetch,
			fetch_data      = srv,
			now             = fake_now,
			now_data        = clk,
		})
		return u
	}

	u := make_updater(dir, state_dir, KEY1_PUBLIC, "1.0.0", &srv, &clk)
	defer destroy(&u)

	// 1. Before rotation, a manifest signed by K2 is refused.
	m_k2 := er_manifest("dev.x.App", "1.1.0", "2027-07-01T00:00:00Z", "", sha, len(artifact))
	er_serve(&srv, m_k2, KEY2_SECRET)
	testing.expect(t, check(&u))
	s := er_wait(t, &u)
	testing.expectf(t, s.state == .Failed && s.error == .Bad_Signature, "unannounced K2: %v %v", s.state, s.error)

	// 2. Tampering with next_key breaks the signature and writes no state.
	m_rot := er_manifest("dev.x.App", "1.0.0", "2027-07-01T00:00:00Z", KEY2_PUBLIC, sha, len(artifact))
	er_serve(&srv, m_rot, KEY1_SECRET)
	tampered_rot, _ := strings.replace_all(m_rot, KEY2_PUBLIC, KEY3_PUBLIC, context.temp_allocator)
	srv.files["https://example.com/app/update.json"] = transmute([]u8)tampered_rot
	testing.expect(t, check(&u))
	s = er_wait(t, &u)
	testing.expect(t, s.state == .Failed && s.error == .Bad_Signature)
	testing.expect(t, !os.exists(fmt.tprintf("%s/%s", state_dir, KEY_STATE_FILE)))

	// 3. next_key equal to signing key is refused.
	m_self := er_manifest("dev.x.App", "1.1.0", "2027-07-01T00:00:00Z", KEY1_PUBLIC, sha, len(artifact))
	er_serve(&srv, m_self, KEY1_SECRET)
	testing.expect(t, check(&u))
	s = er_wait(t, &u)
	testing.expect(t, s.state == .Failed && s.error == .Bad_Manifest)

	// 4. Expired manifest announcing next_key=K3 is refused and does not persist.
	m_exp_rot := er_manifest("dev.x.App", "1.1.0", "2027-05-01T00:00:00Z", KEY3_PUBLIC, sha, len(artifact))
	er_serve(&srv, m_exp_rot, KEY1_SECRET)
	testing.expect(t, check(&u))
	s = er_wait(t, &u)
	testing.expect(t, s.state == .Failed && s.error == .Manifest_Expired)
	testing.expect(t, !os.exists(fmt.tprintf("%s/%s", state_dir, KEY_STATE_FILE)))

	// 5. Wrong-app manifest announcing next_key=K3 is refused and does not persist.
	m_wrong_app := er_manifest("dev.other.App", "1.1.0", "2027-07-01T00:00:00Z", KEY3_PUBLIC, sha, len(artifact))
	er_serve(&srv, m_wrong_app, KEY1_SECRET)
	testing.expect(t, check(&u))
	s = er_wait(t, &u)
	testing.expect(t, s.state == .Failed && s.error == .Wrong_App)
	testing.expect(t, !os.exists(fmt.tprintf("%s/%s", state_dir, KEY_STATE_FILE)))

	// 6. Older-version manifest announcing next_key=K3 does not alter key state.
	m_old_ver := er_manifest("dev.x.App", "0.9.0", "2027-07-01T00:00:00Z", KEY3_PUBLIC, sha, len(artifact))
	er_serve(&srv, m_old_ver, KEY1_SECRET)
	testing.expect(t, check(&u))
	s = er_wait(t, &u)
	testing.expect(t, s.state == .Up_To_Date)
	testing.expect(t, !os.exists(fmt.tprintf("%s/%s", state_dir, KEY_STATE_FILE)))

	// 7. Announce rotation K1 -> K2 on same version (1.0.0, Up_To_Date):
	//    app accepts and persists {base: K1, active: K1, next: K2}.
	er_serve(&srv, m_rot, KEY1_SECRET)
	testing.expect(t, check(&u))
	s = er_wait(t, &u)
	testing.expectf(t, s.state == .Up_To_Date, "announce rotation: %v %v %s", s.state, s.error, s.detail)
	testing.expect(t, os.exists(fmt.tprintf("%s/%s", state_dir, KEY_STATE_FILE)))

	// 8. During transition, old key K1 is still accepted (even a manifest without
	//    next_key must not cancel the staged K2).
	m_k1_plain := er_manifest("dev.x.App", "1.1.0", "2027-07-01T00:00:00Z", "", sha, len(artifact))
	er_serve(&srv, m_k1_plain, KEY1_SECRET)
	testing.expect(t, check(&u))
	s = er_wait(t, &u)
	testing.expectf(t, s.state == .Available && s.version == "1.1.0", "K1 during transition: %v %v", s.state, s.error)

	// 9. Restart the app (fresh Updater still compiled with K1): during
	//    transition, both K1 and K2 are trusted. First check K1 still works...
	u_restarted := make_updater(dir, state_dir, KEY1_PUBLIC, "1.0.0", &srv, &clk)
	defer destroy(&u_restarted)
	testing.expect(t, check(&u_restarted))
	testing.expect(t, er_wait(t, &u_restarted).state == .Available)

	// 10. ...then cut over: server signs 1.1.0 with K2 -> accepted!
	//     This promotes K2 to active_key and drops K1.
	er_serve(&srv, m_k2, KEY2_SECRET)
	testing.expect(t, check(&u_restarted))
	s = er_wait(t, &u_restarted)
	testing.expectf(t, s.state == .Available && s.version == "1.1.0", "K2 cutover: %v %v %s", s.state, s.error, s.detail)

	// 11. After transition: old key K1 is now REFUSED (in the same process...
	er_serve(&srv, m_k1_plain, KEY1_SECRET)
	testing.expect(t, check(&u_restarted))
	s = er_wait(t, &u_restarted)
	testing.expectf(t, s.state == .Failed && s.error == .Bad_Signature, "K1 after cutover: %v %v", s.state, s.error)

	//     ...and after another restart of the binary still compiled with K1!).
	u_after := make_updater(dir, state_dir, KEY1_PUBLIC, "1.0.0", &srv, &clk)
	defer destroy(&u_after)
	testing.expect(t, check(&u_after))
	s = er_wait(t, &u_after)
	testing.expectf(t, s.state == .Failed && s.error == .Bad_Signature, "K1 after cutover+restart: %v %v", s.state, s.error)

	// 12. K2 continues to work after cutover.
	er_serve(&srv, m_k2, KEY2_SECRET)
	testing.expect(t, check(&u_after))
	testing.expect(t, er_wait(t, &u_after).state == .Available)

	// 13. Chained rotation K2 -> K3 without shipping a new binary:
	//     K2 announces K3, then K3 signs -> K2 is dropped and refused.
	m_k2_to_k3 := er_manifest("dev.x.App", "1.2.0", "2027-07-01T00:00:00Z", KEY3_PUBLIC, sha, len(artifact))
	er_serve(&srv, m_k2_to_k3, KEY2_SECRET)
	testing.expect(t, check(&u_after))
	testing.expect(t, er_wait(t, &u_after).state == .Available)

	// A new binary compiled with K2 (matching active_key) keeps staged K3.
	u_compiled_k2 := make_updater(dir, state_dir, KEY2_PUBLIC, "1.2.0", &srv, &clk)
	defer destroy(&u_compiled_k2)
	m_k3 := er_manifest("dev.x.App", "1.3.0", "2027-07-01T00:00:00Z", "", sha, len(artifact))
	er_serve(&srv, m_k3, KEY3_SECRET)
	testing.expect(t, check(&u_compiled_k2))
	s = er_wait(t, &u_compiled_k2)
	testing.expectf(t, s.state == .Available && s.version == "1.3.0", "K3 cutover from K2 binary: %v %v %s", s.state, s.error, s.detail)

	// Now K2 is refused too.
	er_serve(&srv, m_k2, KEY2_SECRET)
	testing.expect(t, check(&u_compiled_k2))
	s = er_wait(t, &u_compiled_k2)
	testing.expect(t, s.state == .Failed && s.error == .Bad_Signature)

	// 14. Out-of-band recovery binary compiled with a fresh key (K1 here,
	//     which matches neither persisted base_key=K2 nor active_key=K3)
	//     supersedes the persisted state and trusts its compiled-in key.
	u_recovery := make_updater(dir, state_dir, KEY1_PUBLIC, "2.0.0", &srv, &clk)
	defer destroy(&u_recovery)
	m_rec := er_manifest("dev.x.App", "2.1.0", "2027-07-01T00:00:00Z", "", sha, len(artifact))
	er_serve(&srv, m_rec, KEY1_SECRET)
	testing.expect(t, check(&u_recovery))
	s = er_wait(t, &u_recovery)
	testing.expectf(t, s.state == .Available && s.version == "2.1.0", "recovery binary: %v %v %s", s.state, s.error, s.detail)

	// 15. Corrupted persisted key state fails closed (never silently reverts).
	state_file := fmt.tprintf("%s/%s", state_dir, KEY_STATE_FILE)
	_ = os.write_entire_file(state_file, transmute([]u8)string("{not json"))
	testing.expect(t, check(&u_recovery))
	s = er_wait(t, &u_recovery)
	testing.expectf(t, s.state == .Failed && s.error == .Bad_Signature, "corrupted state: %v %v", s.state, s.error)
}

@(test)
test_state_dir_sanitizes_app_id :: proc(t: ^testing.T) {
	s1, ok1 := sanitize_app_id("dev.dagda.Updates", context.temp_allocator)
	testing.expect(t, ok1 && s1 == "dev.dagda.Updates")
	s2, ok2 := sanitize_app_id("../evil/app", context.temp_allocator)
	testing.expect(t, ok2 && !strings.contains(s2, "/") && s2 != "..")
	_, ok3 := sanitize_app_id("..", context.temp_allocator)
	testing.expect(t, !ok3)
	_, ok4 := sanitize_app_id("", context.temp_allocator)
	testing.expect(t, !ok4)

	cfg := Config{app_id = "dev.dagda.Updates", state_dir = "/tmp/custom-state"}
	p, p_ok := key_state_path(cfg, context.temp_allocator)
	testing.expect(t, p_ok && filepath.base(p) == KEY_STATE_FILE && strings.has_prefix(p, "/tmp/custom-state"))
}
