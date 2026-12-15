#+test
package update

import "core:crypto/ed25519"
import "core:crypto/hash"
import "core:encoding/base64"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// RFC 8032 section 7.1, TEST 1 (empty message).
RFC_SECRET :: "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60"
RFC_PUBLIC :: "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"
RFC_SIG_HEX :: "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b"

@(private = "file")
hex_bytes :: proc(h: string, allocator := context.temp_allocator) -> []u8 {
	out := make([]u8, len(h) / 2, allocator)
	for i in 0 ..< len(out) {
		hi, _ := hex_digit(h[2 * i])
		lo, _ := hex_digit(h[2 * i + 1])
		out[i] = hi << 4 | lo
	}
	return out
}

@(private = "file")
sign_text :: proc(secret_hex: string, message: []u8) -> string {
	priv: ed25519.Private_Key
	ok := ed25519.private_key_set_bytes(&priv, hex_bytes(secret_hex))
	assert(ok)
	defer ed25519.private_key_clear(&priv)
	sig: [ed25519.SIGNATURE_SIZE]u8
	ed25519.sign(&priv, message, sig[:])
	return base64.encode(sig[:], allocator = context.temp_allocator)
}

@(private = "file")
sha_hex :: proc(data: []u8) -> string {
	digest := hash.hash_bytes(.SHA256, data, context.temp_allocator)
	b := strings.builder_make(context.temp_allocator)
	for x in digest {
		fmt.sbprintf(&b, "%02x", x)
	}
	return strings.to_string(b)
}

@(test)
test_versions_follow_semver_precedence :: proc(t: ^testing.T) {
	ordered := []string{"0.9.9", "1.0.0-alpha", "1.0.0-alpha.1", "1.0.0-alpha.beta", "1.0.0-beta", "1.0.0-beta.2", "1.0.0-beta.11", "1.0.0-rc.1", "1.0.0", "1.0.1", "1.1.0", "2.0.0", "10.0.0"}
	for a, i in ordered {
		for b, j in ordered {
			va, ok_a := parse_version(a)
			vb, ok_b := parse_version(b)
			testing.expectf(t, ok_a && ok_b, "parse %s / %s", a, b)
			want := i < j ? -1 : (i > j ? 1 : 0)
			testing.expectf(t, compare_versions(va, vb) == want, "%s vs %s: got %d want %d", a, b, compare_versions(va, vb), want)
		}
	}
	for bad in ([]string{"", "1", "1.2", "1.2.3.4", "01.2.3", "1.2.x", "1.2.3-", "1.2.3-01", "1.2.3-a..b", "v1.2.3", "1.2.3+"}) {
		_, ok := parse_version(bad)
		testing.expectf(t, !ok, "%q should not parse", bad)
	}
	testing.expect(t, is_newer("1.1.0", "1.0.0"))
	testing.expect(t, !is_newer("1.0.0", "1.0.0"))
	testing.expect(t, !is_newer("1.0.0+build.2", "1.0.0"))
	testing.expect(t, !is_newer("0.9.0", "1.0.0"))
	testing.expect(t, !is_newer("garbage", "1.0.0"))
}

@(test)
test_url_policy_is_https_or_loopback_http :: proc(t: ^testing.T) {
	testing.expect(t, url_allowed("https://example.com/app/update.json", false))
	testing.expect(t, !url_allowed("http://example.com/update.json", false))
	testing.expect(t, !url_allowed("http://example.com/update.json", true))
	testing.expect(t, !url_allowed("http://127.0.0.1:8080/update.json", false))
	testing.expect(t, url_allowed("http://127.0.0.1:8080/update.json", true))
	testing.expect(t, url_allowed("http://localhost/update.json", true))
	testing.expect(t, url_allowed("http://[::1]:9/update.json", true))
	testing.expect(t, !url_allowed("http://127.0.0.1.evil.com/update.json", true))
	testing.expect(t, !url_allowed("https://user@example.com/update.json", false))
	testing.expect(t, !url_allowed("file:///etc/passwd", true))
	testing.expect(t, !url_allowed("https://example.com/a b", false))
	testing.expect(t, !url_allowed("https://example.com/a\"b", false))
	testing.expect(t, !url_allowed("https://", false))
	testing.expect(t, !url_allowed("-K/tmp/x", false))

	r, ok := resolve_url("https://example.com/app/update.json", "app-1.1.0.zip", context.temp_allocator)
	testing.expect(t, ok && r == "https://example.com/app/app-1.1.0.zip", r)
	r, ok = resolve_url("https://example.com", "a.zip", context.temp_allocator)
	testing.expect(t, ok && r == "https://example.com/a.zip", r)
	r, ok = resolve_url("https://example.com/u.json", "https://cdn.example.com/a.zip", context.temp_allocator)
	testing.expect(t, ok && r == "https://cdn.example.com/a.zip", r)
	for bad in ([]string{"../a.zip", "/a.zip", "ftp://x/a", "a.zip?x=1"}) {
		_, ok = resolve_url("https://example.com/app/update.json", bad, context.temp_allocator)
		testing.expectf(t, !ok, "%q should not resolve", bad)
	}
}

@(test)
test_signature_verifies_rfc8032_vector_and_rejects_tampering :: proc(t: ^testing.T) {
	key, ok := parse_public_key(RFC_PUBLIC)
	testing.expect(t, ok)
	sig := base64.encode(hex_bytes(RFC_SIG_HEX), allocator = context.temp_allocator)
	testing.expect(t, verify_signature(key, nil, transmute([]u8)sig))
	testing.expect(t, verify_signature(key, nil, transmute([]u8)strings.concatenate({sig, "\n"}, context.temp_allocator)))
	testing.expect(t, !verify_signature(key, []u8{0}, transmute([]u8)sig))
	testing.expect(t, !verify_signature(key, nil, transmute([]u8)string("")))
	testing.expect(t, !verify_signature(key, nil, transmute([]u8)string("not base64!")))
	other := key
	other[0] ~= 1
	testing.expect(t, !verify_signature(other, nil, transmute([]u8)sig))

	msg := transmute([]u8)string(`{"format":1}`)
	s := sign_text(RFC_SECRET, msg)
	testing.expect(t, verify_signature(key, msg, transmute([]u8)s))
	_, bad := parse_public_key("abc")
	testing.expect(t, !bad)
}

@(private = "file")
manifest_text :: proc(id, version, platform, kind, url: string, size: int, sha: string, notes := "", expires := "2030-01-01T00:00:00Z") -> string {
	if len(expires) > 0 {
		return fmt.tprintf(`{{"format":1,"id":%q,"version":%q,"notes":%q,"expires":%q,"artifacts":[{{"platform":"other-x","kind":"zip","url":"o.zip","size":1,"sha256":"%s"}},{{"platform":%q,"kind":%q,"url":%q,"size":%d,"sha256":"%s"}}]}}`,
			id, version, notes, expires, sha, platform, kind, url, size, sha)
	}
	return fmt.tprintf(`{{"format":1,"id":%q,"version":%q,"notes":%q,"artifacts":[{{"platform":"other-x","kind":"zip","url":"o.zip","size":1,"sha256":"%s"}},{{"platform":%q,"kind":%q,"url":%q,"size":%d,"sha256":"%s"}}]}}`,
		id, version, notes, sha, platform, kind, url, size, sha)
}

@(test)
test_parse_manifest_picks_this_platform_and_checks_fields :: proc(t: ^testing.T) {
	sha := sha_hex(transmute([]u8)string("x"))
	base := "https://example.com/app/update.json"
	m := manifest_text("dev.x.App", "1.2.0", "linux-x86_64", KIND_APPIMAGE, "App-1.2.0.AppImage", 10, sha, "Notes")
	offer, err, detail := parse_manifest(transmute([]u8)m, "dev.x.App", "linux-x86_64", base, false, 0, context.allocator)
	testing.expect(t, err == .None, detail)
	testing.expect(t, offer.version == "1.2.0")
	testing.expect(t, offer.notes == "Notes")
	testing.expect(t, offer.url == "https://example.com/app/App-1.2.0.AppImage")
	testing.expect(t, offer.size == 10)
	offer_destroy(&offer)

	cases := []struct {
		text:     string,
		platform: string,
		want:     Manifest_Error,
	}{
		{manifest_text("dev.other.App", "1.2.0", "linux-x86_64", KIND_APPIMAGE, "a", 10, sha), "linux-x86_64", .Wrong_App},
		{manifest_text("dev.x.App", "1.2.0", "linux-x86_64", KIND_APPIMAGE, "a", 10, sha), "windows-x64", .No_Artifact},
		{manifest_text("dev.x.App", "1.2.0", "linux-x86_64", KIND_INSTALLER, "a", 10, sha), "linux-x86_64", .Bad_Manifest},
		{manifest_text("dev.x.App", "1.2", "linux-x86_64", KIND_APPIMAGE, "a", 10, sha), "linux-x86_64", .Bad_Manifest},
		{manifest_text("dev.x.App", "1.2.0", "linux-x86_64", KIND_APPIMAGE, "a", 0, sha), "linux-x86_64", .Bad_Manifest},
		{manifest_text("dev.x.App", "1.2.0", "linux-x86_64", KIND_APPIMAGE, "a", 10, "abc"), "linux-x86_64", .Bad_Manifest},
		{manifest_text("dev.x.App", "1.2.0", "linux-x86_64", KIND_APPIMAGE, "http://example.com/a", 10, sha), "linux-x86_64", .Bad_Url},
		{manifest_text("dev.x.App", "1.2.0", "linux-x86_64", KIND_APPIMAGE, "../a", 10, sha), "linux-x86_64", .Bad_Url},
		{manifest_text("dev.x.App", "1.2.0", "linux-x86_64", KIND_APPIMAGE, "a", 10, sha, strings.repeat("n", MAX_NOTES_BYTES + 1, context.temp_allocator)), "linux-x86_64", .Bad_Manifest},
		{`{"format":2,"id":"dev.x.App"}`, "linux-x86_64", .Bad_Manifest},
		{`[]`, "linux-x86_64", .Bad_Manifest},
		{`not json`, "linux-x86_64", .Bad_Manifest},
	}
	for c, i in cases {
		o, e, _ := parse_manifest(transmute([]u8)c.text, "dev.x.App", c.platform, base, false, 0, context.allocator)
		testing.expectf(t, e == c.want, "case %d: got %v want %v", i, e, c.want)
		offer_destroy(&o)
	}
	_, e, _ := parse_manifest(transmute([]u8)manifest_text("dev.x.App", "1.2.0", "linux-x86_64", KIND_APPIMAGE, "a", 11, sha), "dev.x.App", "linux-x86_64", base, false, 10, context.allocator)
	testing.expect(t, e == .Bad_Manifest, "size over max_artifact_bytes")
}

@(test)
test_init_refuses_bad_config_with_a_reason :: proc(t: ^testing.T) {
	good := Config {
		manifest_url    = "https://example.com/u.json",
		public_key      = RFC_PUBLIC,
		app_id          = "dev.x.App",
		current_version = "1.0.0",
		platform        = "linux-x86_64",
	}
	u: Updater
	init(&u, good)
	testing.expect(t, status(&u).state == .Idle)
	testing.expect(t, u.signature_url == "https://example.com/u.json.sig")
	destroy(&u)

	bads := []Config{
		{manifest_url = "http://example.com/u.json", public_key = RFC_PUBLIC, app_id = "a.b", current_version = "1.0.0", platform = "linux-x86_64"},
		{manifest_url = "https://example.com/u.json", public_key = "00", app_id = "a.b", current_version = "1.0.0", platform = "linux-x86_64"},
		{manifest_url = "https://example.com/u.json", public_key = RFC_PUBLIC, current_version = "1.0.0", platform = "linux-x86_64"},
		{manifest_url = "https://example.com/u.json", public_key = RFC_PUBLIC, app_id = "a.b", current_version = "one", platform = "linux-x86_64"},
		{manifest_url = "https://example.com/u.json", public_key = RFC_PUBLIC, app_id = "a.b", current_version = "1.0.0", platform = "plan9-x"},
		{public_key = RFC_PUBLIC, app_id = "a.b", current_version = "1.0.0", platform = "linux-x86_64"},
		{manifest_url = "https://example.com/u.json", public_key = RFC_PUBLIC, app_id = "a.b", current_version = "1.0.0", platform = "linux-x86_64", clock_tolerance = -time.Second},
	}
	for c, i in bads {
		init(&u, c)
		s := status(&u)
		testing.expectf(t, s.state == .Failed && s.error == .Not_Configured && len(s.detail) > 0, "case %d: %v %v %q", i, s.state, s.error, s.detail)
		testing.expectf(t, !check(&u), "case %d: check must refuse", i)
		destroy(&u)
	}
}

// --- The updater against a fake server -------------------------------------

@(private = "file")
Fake_Server :: struct {
	files: map[string][]u8,
}

@(private = "file")
fake_fetch :: proc(data: rawptr, req: Fetch_Request) -> (Fetch_Result, string) {
	srv := (^Fake_Server)(data)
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
	fetch_progress(req, i64(len(body)))
	return .Ok, ""
}

@(private = "file")
wait_idle :: proc(t: ^testing.T, u: ^Updater) -> Status {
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
Changes :: struct {
	count: int,
	last:  State,
}

@(private = "file")
on_change :: proc(user_data: rawptr, s: Status) {
	c := (^Changes)(user_data)
	c.count += 1
	c.last = s.state
}

@(private = "file")
Wake_Count :: struct {
	n: int, // atomic: the worker writes it
}

@(private = "file")
count_wake :: proc(data: rawptr) {
	sync.atomic_add(&(^Wake_Count)(data).n, 1)
}

@(test)
test_check_download_verify_and_refusals_against_a_fake_server :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "dagda-update-test-*", context.allocator)
	testing.expect(t, derr == nil)
	defer {
		os.remove_all(dir)
		delete(dir)
	}
	artifact := transmute([]u8)string("\x7fELF pretend AppImage v1.1.0")
	sha := sha_hex(artifact)
	manifest := manifest_text("dev.x.App", "1.1.0", "linux-x86_64", KIND_APPIMAGE, "App-1.1.0.AppImage", len(artifact), sha, "New things")
	srv: Fake_Server
	defer delete(srv.files)
	srv.files["https://example.com/app/update.json"] = transmute([]u8)manifest
	srv.files["https://example.com/app/update.json.sig"] = transmute([]u8)sign_text(RFC_SECRET, transmute([]u8)manifest)
	srv.files["https://example.com/app/App-1.1.0.AppImage"] = artifact

	changes: Changes
	wakes: Wake_Count
	u: Updater
	init(&u, {
		manifest_url    = "https://example.com/app/update.json",
		public_key      = RFC_PUBLIC,
		app_id          = "dev.x.App",
		current_version = "1.0.0",
		platform        = "linux-x86_64",
		download_dir    = fmt.tprintf("%s/downloads", dir),
		state_dir       = fmt.tprintf("%s/state", dir),
		fetch           = fake_fetch,
		fetch_data      = &srv,
		on_change       = on_change,
		user_data       = &changes,
	})
	defer destroy(&u)
	set_waker(&u, count_wake, &wakes)

	testing.expect(t, !download(&u), "download before a check")
	testing.expect(t, !install(&u), "install before a download")
	testing.expect(t, check(&u))
	s := wait_idle(t, &u)
	testing.expectf(t, s.state == .Available, "after check: %v %v %s", s.state, s.error, s.detail)
	testing.expect(t, s.version == "1.1.0" && s.notes == "New things" && s.total == i64(len(artifact)))
	testing.expect(t, sync.atomic_load(&wakes.n) >= 1)
	testing.expect(t, pump(&u))
	testing.expect(t, !pump(&u), "a second pump without a change delivers nothing")
	testing.expect(t, changes.last == .Available)

	testing.expect(t, download(&u))
	s = wait_idle(t, &u)
	testing.expectf(t, s.state == .Ready, "after download: %v %v %s", s.state, s.error, s.detail)
	testing.expect(t, s.downloaded == i64(len(artifact)))
	testing.expect(t, os.is_file(u.download_path))

	// The same version again is not newer.
	srv.files["https://example.com/app/update.json"] = transmute([]u8)manifest
	u.config.current_version = "1.1.0"
	testing.expect(t, check(&u))
	s = wait_idle(t, &u)
	testing.expectf(t, s.state == .Up_To_Date, "same version: %v", s.state)
	testing.expect(t, len(u.download_path) == 0, "a new check drops the old download")
	u.config.current_version = "1.0.0"

	// A manifest changed after signing is refused before anything in it is read.
	tampered := manifest_text("dev.x.App", "9.9.9", "linux-x86_64", KIND_APPIMAGE, "App-1.1.0.AppImage", len(artifact), sha, "New things")
	srv.files["https://example.com/app/update.json"] = transmute([]u8)tampered
	testing.expect(t, check(&u))
	s = wait_idle(t, &u)
	testing.expectf(t, s.state == .Failed && s.error == .Bad_Signature, "tampered manifest: %v %v", s.state, s.error)
	testing.expect(t, s.version == "", "nothing from a bad manifest is offered")
	testing.expect(t, !download(&u), "no download without a verified offer")

	// A failed check after a good one leaves nothing to download.
	srv.files["https://example.com/app/update.json"] = transmute([]u8)manifest
	testing.expect(t, check(&u))
	testing.expect(t, wait_idle(t, &u).state == .Available)
	srv.files["https://example.com/app/update.json"] = transmute([]u8)tampered
	testing.expect(t, check(&u))
	s = wait_idle(t, &u)
	testing.expect(t, s.error == .Bad_Signature && s.version == "")
	testing.expect(t, !download(&u), "the earlier offer is gone")

	// A wrong key refuses a correctly signed manifest too.
	srv.files["https://example.com/app/update.json"] = transmute([]u8)manifest
	saved := u.public_key
	u.public_key[5] ~= 0x40
	testing.expect(t, check(&u))
	s = wait_idle(t, &u)
	testing.expect(t, s.error == .Bad_Signature)
	u.public_key = saved

	// An artifact that differs from the signed digest is refused and removed.
	testing.expect(t, check(&u))
	s = wait_idle(t, &u)
	testing.expect(t, s.state == .Available)
	evil := transmute([]u8)string("\x7fELF pretend AppImage v6.6.6")
	srv.files["https://example.com/app/App-1.1.0.AppImage"] = evil
	testing.expect(t, download(&u))
	s = wait_idle(t, &u)
	testing.expectf(t, s.state == .Failed && s.error == .Checksum_Mismatch, "tampered artifact: %v %v", s.state, s.error)
	testing.expect(t, len(u.download_path) == 0)
	testing.expect(t, !install(&u))

	// A shorter artifact is a size mismatch; a longer one is too large.
	srv.files["https://example.com/app/App-1.1.0.AppImage"] = artifact[:5]
	testing.expect(t, download(&u), "download again after a failure")
	s = wait_idle(t, &u)
	testing.expect(t, s.error == .Size_Mismatch)
	longer := strings.concatenate({string(artifact), "!"}, context.temp_allocator)
	srv.files["https://example.com/app/App-1.1.0.AppImage"] = transmute([]u8)longer
	testing.expect(t, download(&u))
	s = wait_idle(t, &u)
	testing.expect(t, s.error == .Too_Large)

	// A missing file is a network error with the tool's detail.
	delete_key(&srv.files, "https://example.com/app/App-1.1.0.AppImage")
	testing.expect(t, download(&u))
	s = wait_idle(t, &u)
	testing.expect(t, s.error == .Network && s.detail == "404")

	// Install refuses an install path that is not this platform's kind of
	// installed copy, keeping the verified download for another try.
	srv.files["https://example.com/app/App-1.1.0.AppImage"] = artifact
	testing.expect(t, download(&u))
	s = wait_idle(t, &u)
	testing.expect(t, s.state == .Ready)
	u.config.install_path = dir // a directory: neither an .app bundle nor an AppImage file
	testing.expect(t, install(&u, false))
	s = wait_idle(t, &u)
	when ODIN_OS == .Darwin || ODIN_OS == .Linux {
		testing.expectf(t, s.state == .Ready && s.error == .Not_Installable, "install into a directory: %v %v %s", s.state, s.error, s.detail)
	}
	pump(&u)
	testing.expect(t, changes.count >= 2)
}

when ODIN_OS == .Linux {
	@(test)
	test_linux_install_replaces_the_appimage_atomically :: proc(t: ^testing.T) {
		dir, _ := os.make_directory_temp("", "dagda-update-test-*", context.allocator)
		defer {
			os.remove_all(dir)
			delete(dir)
		}
		target := fmt.tprintf("%s/App.AppImage", dir)
		_ = os.write_entire_file(target, transmute([]u8)string("\x7fELF old"))
		artifact := transmute([]u8)string("\x7fELF new version")
		manifest := manifest_text("dev.x.App", "1.1.0", "linux-x86_64", KIND_APPIMAGE, "App.AppImage", len(artifact), sha_hex(artifact))
		srv: Fake_Server
		defer delete(srv.files)
		srv.files["https://example.com/update.json"] = transmute([]u8)manifest
		srv.files["https://example.com/update.json.sig"] = transmute([]u8)sign_text(RFC_SECRET, transmute([]u8)manifest)
		srv.files["https://example.com/App.AppImage"] = artifact
		u: Updater
		init(&u, {
			manifest_url = "https://example.com/update.json", public_key = RFC_PUBLIC, app_id = "dev.x.App",
			current_version = "1.0.0", platform = "linux-x86_64", install_path = target,
			state_dir = fmt.tprintf("%s/state", dir),
			fetch = fake_fetch, fetch_data = &srv,
		})
		defer destroy(&u)
		testing.expect(t, check(&u))
		testing.expect(t, wait_idle(t, &u).state == .Available)
		testing.expect(t, download(&u))
		testing.expect(t, wait_idle(t, &u).state == .Ready)
		testing.expect(t, install(&u, false))
		s := wait_idle(t, &u)
		testing.expectf(t, s.state == .Installed, "%v %v %s", s.state, s.error, s.detail)
		data, _ := os.read_entire_file(target, context.temp_allocator)
		testing.expect(t, string(data) == string(artifact))
		fi, _ := os.stat(target, context.temp_allocator)
		testing.expect(t, .Execute_User in fi.mode)
		entries, _ := os.read_directory_by_path(dir, -1, context.temp_allocator)
		testing.expectf(t, len(entries) == 1, "no staging left beside the AppImage: %d entries", len(entries))
	}
}

when ODIN_OS == .Darwin {
	@(test)
	test_bundle_of_executable :: proc(t: ^testing.T) {
		p, _, ok := bundle_of_executable("/Applications/My App.app/Contents/MacOS/my-app")
		testing.expect(t, ok && p == "/Applications/My App.app")
		_, _, ok = bundle_of_executable("/usr/local/bin/my-app")
		testing.expect(t, !ok)
		_, why, ok2 := bundle_of_executable("/private/var/folders/x/AppTranslocation/ABC/d/My.app/Contents/MacOS/my")
		testing.expect(t, !ok2 && strings.contains(why, "Applications"))
	}
}
