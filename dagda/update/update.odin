package update

import "base:runtime"
import "core:crypto/hash"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// Package update checks for, downloads, verifies and installs new versions
// of a Dagda app (#353, docs/updates.md). The app shows its own "update
// available" and "restart to update" UI; this package holds the state and
// runs the actions:
//
//   check     fetch the manifest and its signature, verify the Ed25519
//             signature with the app's public key, and compare versions
//   download  fetch this platform's artifact and verify its size and SHA-256
//   install   replace the .app bundle (macOS) or AppImage (Linux), or hand
//             the installer to a helper that runs it after the app exits
//             (Windows); with relaunch, start the new version once this
//             process has exited
//
// Network and file work runs on one worker thread at a time. The actions,
// status and pump are for the app's host thread. The sdlhost integration
// (App.updater) wakes the host when the worker changes state, calls
// Config.on_change there, and answers the "update" driver ops.

State :: enum u8 {
	Idle,        // nothing checked yet
	Checking,    // fetching and verifying the manifest
	Up_To_Date,  // the signed manifest offers nothing newer
	Available,   // a newer version is offered (Status.version)
	Downloading, // fetching the artifact (Status.downloaded of Status.total)
	Verifying,   // checking the artifact's size and SHA-256
	Ready,       // downloaded and verified; install when the app is ready
	Installing,  // replacing the installed copy
	Installed,   // the new version runs at the next start
	Relaunching, // installed; a helper starts the new version once this process exits
	Failed,      // see Status.error and Status.detail; check or download again
}

Error :: enum u8 {
	None,
	Not_Configured,    // Config is missing a field or has an invalid one
	Network,           // the download tool failed (Status.detail has its message)
	Too_Large,         // the server sent more bytes than allowed
	Bad_Signature,     // the manifest's signature does not verify: nothing in it was used
	Bad_Manifest,      // signed, but not a manifest of the documented shape
	Wrong_App,         // signed for another app id
	No_Artifact,       // no artifact for this platform
	Bad_Url,           // an artifact URL the transport policy refuses
	Size_Mismatch,     // the artifact's size differs from the manifest
	Checksum_Mismatch, // the artifact's SHA-256 differs from the manifest
	Not_Installable,   // this copy cannot update itself (Status.detail says why)
	Install_Failed,    // replacing the installed copy failed; the old one is kept
	Cancelled,         // cancel() stopped the download
	Manifest_Expired,  // the manifest's signed "expires" timestamp has passed (beyond clock_tolerance)
	State_Error,       // persisted key-rotation state is unreadable, malformed, has unsafe permissions, or cannot be saved
}

// Status is a snapshot for the host thread. Its strings stay valid until the
// next status or pump call on the same Updater.
Status :: struct {
	state:           State,
	error:           Error,
	detail:          string, // a human-readable reason for error, else ""
	current_version: string,
	version:         string, // the offered version, once a check found one
	notes:           string, // the offered version's notes
	downloaded:      i64,
	total:           i64,
	revision:        u64,    // grows with every change
}

// Change_Handler runs on the host thread after the worker changed the state.
// Return true to rebuild the frame (the sdlhost integration always rebuilds
// once after a change, so this is informative).
Change_Handler :: #type proc(user_data: rawptr, status: Status)

// Waker is called from the worker thread after each state change. The
// sdlhost integration installs one that calls request_rebuild.
Waker :: #type proc(data: rawptr)

Config :: struct {
	// The signed manifest, e.g. "https://example.com/myapp/update.json".
	manifest_url:        string,
	// Its signature; "" means manifest_url + ".sig".
	signature_url:       string,
	// The Ed25519 public key as 64 hex digits, compiled into the app
	// (dagda-package.py update-keygen prints it).
	public_key:          string,
	// Must equal the manifest's "id" (the package.json id).
	app_id:              string,
	// This build's version, the same string the packager got.
	current_version:     string,
	// "" means current_platform().
	platform:            string,
	// Allow plain http:// to 127.0.0.1, localhost and [::1]. For tests
	// against a local server only; leave false in shipped builds.
	allow_http_loopback: bool,
	// What install replaces. "" means: the running .app bundle (macOS), the
	// running AppImage ($APPIMAGE, Linux), or the running installed .exe
	// (Windows).
	install_path:        string,
	// Where downloads go. "" means a new private directory in the system
	// temporary directory, removed by destroy.
	download_dir:        string,
	max_manifest_bytes:  i64, // 0 means 256 KiB
	max_artifact_bytes:  i64, // 0 means 2 GiB
	// Arguments the relaunched app gets; nil means this process's own
	// (os.args[1:]). On Windows a Dagda setup.exe passes them on; an Inno
	// Setup installer's helper starts the app without arguments.
	relaunch_args:       []string,
	on_change:           Change_Handler,
	user_data:           rawptr,
	// nil means platform_fetch (fetch.odin).
	fetch:               Fetch_Proc,
	fetch_data:          rawptr,
	// Maximum amount the local clock may be ahead of a manifest's signed
	// "expires" timestamp before refusing it. nil means DEFAULT_CLOCK_TOLERANCE (24 h);
	// set to 0 for strict expiry matching update-verify --clock-tolerance 0s.
	clock_tolerance:     Maybe(time.Duration),
	// Allow signed manifests that omit "expires" (pre-#372 legacy manifests).
	// Default false: manifests without "expires" are refused to prevent
	// indefinite replay of old signed manifests.
	allow_no_expiry:     bool,
	// Directory where persistent signing-key rotation state (update-keys.json)
	// is stored. "" means <user_data_dir>/<app_id>/update. Tests should point
	// this at a temporary directory.
	state_dir:           string,
	// Current UTC wall-clock time source; nil means time.now(). For tests.
	now:                 Now_Proc,
	now_data:            rawptr,
	// Allow an unrelated compiled-in public_key (neither in the persisted
	// rotation chain nor in retired_keys) to supersede and retire the
	// persisted chain on disk. Leave false in normal and developer builds so a
	// dev/test build replaces shared state only on its own signed rotation,
	// preserving retired keys. Set true only on an
	// intentional out-of-band recovery release replacing a compromised key.
	allow_key_recovery:  bool,
}

DEFAULT_MAX_MANIFEST_BYTES :: 256 * 1024
DEFAULT_MAX_ARTIFACT_BYTES :: 2 * 1024 * 1024 * 1024

@(private)
Job :: enum u8 {
	Check,
	Download,
	Install,
	Install_Relaunch,
}

Updater :: struct {
	config:           Config,
	allocator:        runtime.Allocator,
	public_key:       [32]u8,
	platform:         string,
	signature_url:    string, // owned
	config_error:     string, // static; "" when configured

	mu:               sync.Mutex,
	// Shared with the worker, under mu.
	state:            State,
	error:            Error,
	detail_buf:       [256]u8,
	detail_len:       int,
	offer:            Offer, // owned (allocator)
	has_offer:        bool,
	download_path:    string, // owned; the verified artifact once Ready
	downloaded:       i64,
	total:            i64,
	revision:         u64,
	waker:            Waker,
	waker_data:       rawptr,
	cancel_requested: bool, // atomic
	work_dir:         string, // owned
	work_dir_owned:   bool,
	keep_work_dir:    bool, // a Windows helper still needs the installer

	// Host thread only.
	worker:           ^thread.Thread,
	delivered:        u64,
	snap_detail:      [256]u8,
	snap_version:     [MAX_VERSION_BYTES]u8,
	snap_notes:       [MAX_NOTES_BYTES]u8,
}

// init validates config and readies u. It never fails: an invalid Config
// leaves the updater in Failed with Error.Not_Configured and a detail, so
// the app's UI and the driver can show why. Strings in config are borrowed
// for u's lifetime.
init :: proc(u: ^Updater, config: Config, allocator := context.allocator) {
	u^ = {}
	u.config = config
	u.allocator = allocator
	u.platform = len(config.platform) > 0 ? config.platform : current_platform()
	sig := config.signature_url
	if len(sig) == 0 && len(config.manifest_url) > 0 {
		u.signature_url = strings.concatenate({config.manifest_url, ".sig"}, allocator)
	} else {
		u.signature_url = strings.clone(sig, allocator)
	}
	key, key_ok := parse_public_key(config.public_key)
	u.public_key = key
	switch {
	case len(config.manifest_url) == 0:
		u.config_error = "no manifest URL"
	case !url_allowed(config.manifest_url, config.allow_http_loopback):
		u.config_error = "the manifest URL is not https"
	case !url_allowed(u.signature_url, config.allow_http_loopback):
		u.config_error = "the signature URL is not https"
	case !key_ok:
		u.config_error = "the public key is not 64 hex digits"
	case len(config.app_id) == 0:
		u.config_error = "no app id"
	case len(config.current_version) > MAX_VERSION_BYTES:
		u.config_error = "the current version is too long"
	case:
		if tol, has_tol := config.clock_tolerance.?; has_tol && tol < 0 {
			u.config_error = "clock_tolerance cannot be negative"
		} else if _, ok := parse_version(config.current_version); !ok {
			u.config_error = "the current version is not MAJOR.MINOR.PATCH[-PRERELEASE]"
		} else if len(u.platform) == 0 || len(platform_kind(u.platform)) == 0 {
			u.config_error = "updates are not supported on this platform"
		}
	}
	if len(u.config_error) > 0 {
		u.state = .Failed
		u.error = .Not_Configured
		set_detail(u, u.config_error)
		u.revision = 1
	}
}

// destroy stops any download, waits for the worker, and frees everything,
// including the private download directory (unless a Windows install helper
// still needs it).
destroy :: proc(u: ^Updater) {
	sync.atomic_store(&u.cancel_requested, true)
	if u.worker != nil {
		thread.join(u.worker)
		thread.destroy(u.worker)
		u.worker = nil
	}
	sync.mutex_lock(&u.mu)
	u.waker = nil
	u.waker_data = nil
	sync.mutex_unlock(&u.mu)
	if u.work_dir_owned && !u.keep_work_dir && len(u.work_dir) > 0 {
		_ = os.remove_all(u.work_dir)
	}
	delete(u.work_dir, u.allocator)
	delete(u.download_path, u.allocator)
	delete(u.signature_url, u.allocator)
	offer_destroy(&u.offer, u.allocator)
	u^ = {}
}

// set_waker installs the proc the worker calls after each state change
// (any thread). The sdlhost integration sets it while App.updater's window
// runs; apps without sdlhost can set their own.
set_waker :: proc(u: ^Updater, waker: Waker, data: rawptr) {
	sync.mutex_lock(&u.mu)
	u.waker = waker
	u.waker_data = data
	sync.mutex_unlock(&u.mu)
}

// waker_data_of reports the data the current waker was installed with.
waker_data_of :: proc(u: ^Updater) -> rawptr {
	sync.mutex_lock(&u.mu)
	defer sync.mutex_unlock(&u.mu)
	return u.waker_data
}

// check starts a manifest check. Host thread. False when a job is running
// or the updater is not configured.
check :: proc(u: ^Updater) -> bool {
	return start_job(u, .Check)
}

// download starts downloading and verifying the offered artifact (state
// Available, or Failed after a download). Host thread.
download :: proc(u: ^Updater) -> bool {
	return start_job(u, .Download)
}

// install replaces the installed copy with the verified download (state
// Ready). With relaunch, a helper process starts the new version once this
// process has exited: the state becomes Relaunching and the app should quit
// (the sdlhost integration closes the window). Host thread.
install :: proc(u: ^Updater, relaunch := true) -> bool {
	return start_job(u, relaunch ? .Install_Relaunch : .Install)
}

// cancel stops a running download (any thread). The state returns to
// Failed with Error.Cancelled; download can start again.
cancel :: proc(u: ^Updater) {
	sync.atomic_store(&u.cancel_requested, true)
}

// busy reports whether a job is running.
busy :: proc(u: ^Updater) -> bool {
	sync.mutex_lock(&u.mu)
	defer sync.mutex_unlock(&u.mu)
	return state_busy(u.state)
}

@(private)
state_busy :: proc(s: State) -> bool {
	#partial switch s {
	case .Checking, .Downloading, .Verifying, .Installing, .Relaunching:
		return true
	}
	return false
}

// status returns the current state. Host thread; strings valid until the
// next status or pump call.
status :: proc(u: ^Updater) -> Status {
	sync.mutex_lock(&u.mu)
	defer sync.mutex_unlock(&u.mu)
	s := Status {
		state           = u.state,
		error           = u.error,
		current_version = u.config.current_version,
		downloaded      = u.downloaded,
		total           = u.total,
		revision        = u.revision,
	}
	n := copy(u.snap_detail[:], u.detail_buf[:u.detail_len])
	s.detail = string(u.snap_detail[:n])
	if u.has_offer {
		n = copy(u.snap_version[:], u.offer.version)
		s.version = string(u.snap_version[:n])
		n = copy(u.snap_notes[:], u.offer.notes)
		s.notes = string(u.snap_notes[:n])
	}
	return s
}

// pump delivers a pending change to Config.on_change. Host thread. Returns
// true when the state changed since the last pump (the caller rebuilds).
pump :: proc(u: ^Updater) -> bool {
	s := status(u)
	if s.revision == u.delivered {
		return false
	}
	u.delivered = s.revision
	if u.config.on_change != nil {
		u.config.on_change(u.config.user_data, s)
	}
	return true
}

// state_name is the state's driver name, e.g. "up_to_date".
state_name :: proc(s: State) -> string {
	switch s {
	case .Idle:        return "idle"
	case .Checking:    return "checking"
	case .Up_To_Date:  return "up_to_date"
	case .Available:   return "available"
	case .Downloading: return "downloading"
	case .Verifying:   return "verifying"
	case .Ready:       return "ready"
	case .Installing:  return "installing"
	case .Installed:   return "installed"
	case .Relaunching: return "relaunching"
	case .Failed:      return "failed"
	}
	return "unknown"
}

// error_name is the error's driver name, e.g. "bad_signature"; "" for None.
error_name :: proc(e: Error) -> string {
	switch e {
	case .None:              return ""
	case .Not_Configured:    return "not_configured"
	case .Network:           return "network"
	case .Too_Large:         return "too_large"
	case .Bad_Signature:     return "bad_signature"
	case .Bad_Manifest:      return "bad_manifest"
	case .Wrong_App:         return "wrong_app"
	case .No_Artifact:       return "no_artifact"
	case .Bad_Url:           return "bad_url"
	case .Size_Mismatch:     return "size_mismatch"
	case .Checksum_Mismatch: return "checksum_mismatch"
	case .Not_Installable:   return "not_installable"
	case .Install_Failed:    return "install_failed"
	case .Cancelled:         return "cancelled"
	case .Manifest_Expired:  return "manifest_expired"
	case .State_Error:       return "state_error"
	}
	return "unknown"
}

// --- Jobs -------------------------------------------------------------------

@(private)
start_job :: proc(u: ^Updater, job: Job) -> bool {
	if len(u.config_error) > 0 {
		return false
	}
	sync.mutex_lock(&u.mu)
	ok := false
	if !state_busy(u.state) {
		switch job {
		case .Check:
			ok = true
			u.state = .Checking
			// A new check replaces the previous offer, whatever it finds.
			offer_destroy(&u.offer, u.allocator)
			u.has_offer = false
			u.downloaded = 0
			u.total = 0
			if len(u.download_path) > 0 {
				_ = os.remove(u.download_path)
				delete(u.download_path, u.allocator)
				u.download_path = ""
			}
		case .Download:
			if u.has_offer && (u.state == .Available || u.state == .Failed) {
				ok = true
				u.state = .Downloading
				u.downloaded = 0
				u.total = u.offer.size
			}
		case .Install, .Install_Relaunch:
			if u.state == .Ready {
				ok = true
				u.state = .Installing
			}
		}
	}
	waker, data := u.waker, u.waker_data
	if ok {
		u.error = .None
		u.detail_len = 0
		u.revision += 1
		sync.atomic_store(&u.cancel_requested, false)
	}
	sync.mutex_unlock(&u.mu)
	if !ok {
		return false
	}
	// Deliver the new busy state (Checking, Downloading, Installing) too.
	if waker != nil {
		waker(data)
	}
	// The previous worker set a final state before returning: join it now.
	if u.worker != nil {
		thread.join(u.worker)
		thread.destroy(u.worker)
		u.worker = nil
	}
	// The worker gets its own temp allocator: the host's temp arenas are
	// not thread-safe, and worker_main frees what it used.
	worker_ctx := context
	worker_ctx.temp_allocator = runtime.Allocator{procedure = runtime.default_temp_allocator_proc}
	u.worker = thread.create_and_start_with_poly_data2(u, job, worker_main, worker_ctx)
	if u.worker == nil {
		finish(u, .Failed, .Install_Failed, "cannot start the update worker thread")
		return false
	}
	return true
}

@(private)
worker_main :: proc(u: ^Updater, job: Job) {
	defer free_all(context.temp_allocator)
	switch job {
	case .Check:
		run_check(u)
	case .Download:
		run_download(u)
	case .Install, .Install_Relaunch:
		run_install(u, job == .Install_Relaunch)
	}
}

@(private)
set_detail :: proc(u: ^Updater, detail: string) {
	n := copy(u.detail_buf[:], detail)
	// Never cut a UTF-8 sequence in half.
	for n > 0 && n < len(detail) && (detail[n] & 0xC0) == 0x80 {
		n -= 1
	}
	u.detail_len = n
}

// finish sets a state from the worker (or start_job) and wakes the host.
@(private)
finish :: proc(u: ^Updater, state: State, err: Error = .None, detail := "") {
	sync.mutex_lock(&u.mu)
	u.state = state
	u.error = err
	set_detail(u, detail)
	u.revision += 1
	waker, data := u.waker, u.waker_data
	sync.mutex_unlock(&u.mu)
	if waker != nil {
		waker(data)
	}
}

@(private)
worker_progress :: proc(u: ^Updater, bytes: i64) {
	sync.mutex_lock(&u.mu)
	if u.downloaded == bytes {
		sync.mutex_unlock(&u.mu)
		return
	}
	u.downloaded = bytes
	u.revision += 1
	waker, data := u.waker, u.waker_data
	sync.mutex_unlock(&u.mu)
	if waker != nil {
		waker(data)
	}
}

@(private)
ensure_work_dir :: proc(u: ^Updater) -> bool {
	sync.mutex_lock(&u.mu)
	defer sync.mutex_unlock(&u.mu)
	if len(u.work_dir) > 0 {
		return true
	}
	if len(u.config.download_dir) > 0 {
		if !os.is_dir(u.config.download_dir) {
			if os.make_directory_all(u.config.download_dir, {.Read_User, .Write_User, .Execute_User}) != nil {
				return false
			}
		}
		u.work_dir = strings.clone(u.config.download_dir, u.allocator)
		return true
	}
	// A Dagda setup.exe leaves its finished download folder behind (#428).
	if tmp, terr := os.temp_directory(context.temp_allocator); terr == nil {
		_ = sweep_finished_update_dirs(tmp)
	}
	dir, err := os.make_directory_temp("", UPDATE_DIR_PREFIX + "*", u.allocator)
	if err != nil {
		return false
	}
	_ = os.chmod(dir, {.Read_User, .Write_User, .Execute_User})
	u.work_dir = dir
	u.work_dir_owned = true
	return true
}

@(private)
do_fetch :: proc(u: ^Updater, url, out_path: string, max_bytes: i64) -> (Fetch_Result, string) {
	req := Fetch_Request {
		url        = url,
		out_path   = out_path,
		max_bytes  = max_bytes,
		allow_http = u.config.allow_http_loopback,
		updater    = u,
	}
	if u.config.fetch != nil {
		return u.config.fetch(u.config.fetch_data, req)
	}
	return platform_fetch(nil, req)
}

@(private)
fetch_error :: proc(r: Fetch_Result) -> Error {
	switch r {
	case .Ok:        return .None
	case .Failed:    return .Network
	case .Too_Large: return .Too_Large
	case .Cancelled: return .Cancelled
	}
	return .Network
}

@(private)
effective_clock_tolerance :: proc(u: ^Updater) -> time.Duration {
	if tol, has_tol := u.config.clock_tolerance.?; has_tol {
		return tol
	}
	return DEFAULT_CLOCK_TOLERANCE
}

@(private)
current_time :: proc(u: ^Updater) -> time.Time {
	if u.config.now != nil {
		return u.config.now(u.config.now_data)
	}
	return time.now()
}

@(private)
check_file_seq: u64

@(private)
run_check :: proc(u: ^Updater) {
	if !ensure_work_dir(u) {
		finish(u, .Failed, .Network, "cannot create the download directory")
		return
	}
	// Each check downloads to its own names. run_check reports its result
	// before its deferred cleanup runs, so with shared names a check started
	// right after (or by another Updater sharing download_dir) could have its
	// fresh manifest deleted by the previous check's cleanup.
	seq := sync.atomic_add(&check_file_seq, 1)
	manifest_path := fmt.tprintf("%s/update-%d.json", u.work_dir, seq)
	sig_path := fmt.tprintf("%s/update-%d.json.sig", u.work_dir, seq)
	defer {
		_ = os.remove(manifest_path)
		_ = os.remove(sig_path)
	}
	max_manifest := u.config.max_manifest_bytes > 0 ? u.config.max_manifest_bytes : DEFAULT_MAX_MANIFEST_BYTES
	if r, detail := do_fetch(u, u.config.manifest_url, manifest_path, max_manifest); r != .Ok {
		finish(u, .Failed, fetch_error(r), detail)
		return
	}
	if r, detail := do_fetch(u, u.signature_url, sig_path, MAX_SIGNATURE_FILE_BYTES); r != .Ok {
		finish(u, .Failed, fetch_error(r), detail)
		return
	}
	manifest, m_err := os.read_entire_file(manifest_path, context.temp_allocator)
	sig, s_err := os.read_entire_file(sig_path, context.temp_allocator)
	if m_err != nil || s_err != nil {
		finish(u, .Failed, .Network, "cannot read the downloaded manifest")
		return
	}
	state_path, has_state_path := key_state_path(u.config, context.temp_allocator)
	ks, ks_err, ks_detail := load_key_state(
		has_state_path ? state_path : "",
		u.public_key,
		u.config.app_id,
		context.temp_allocator,
		u.config.allow_key_recovery,
	)
	if ks_err != .None {
		finish(u, .Failed, ks_err, ks_detail)
		return
	}
	used_next, sig_ok := verify_with_keys(ks, manifest, sig)
	if !sig_ok {
		finish(u, .Failed, .Bad_Signature, "the manifest signature does not match a trusted public key")
		return
	}
	hdr, herr, hdetail := parse_manifest_header(manifest, u.config.app_id, context.temp_allocator)
	if herr != .None {
		finish(u, .Failed, manifest_to_error(herr), hdetail)
		return
	}
	signing_key := used_next ? ks.next_key : ks.active_key
	if hdr.has_next_key {
		if hdr.next_key == signing_key {
			finish(u, .Failed, .Bad_Manifest, "manifest \"next_key\" must differ from the signing key")
			return
		}
		if is_retired_key(ks, hdr.next_key) {
			finish(u, .Failed, .Bad_Manifest, "manifest \"next_key\" is a retired signing key")
			return
		}
	}
	now := current_time(u)
	tol := effective_clock_tolerance(u)
	exp_err, exp_detail := check_expiry(
		hdr.expires,
		hdr.has_expires,
		now,
		tol,
		u.config.allow_no_expiry,
	)
	if exp_err != .None {
		finish(u, .Failed, exp_err, exp_detail)
		return
	}
	offer_ver, o_ok := parse_version(hdr.version)
	cur_ver, c_ok := parse_version(u.config.current_version)
	cmp := (o_ok && c_ok) ? compare_versions(offer_ver, cur_ver) : -1
	if cmp >= 0 && (hdr.has_next_key || hdr.cancel_next_key) {
		if iss_err, iss_detail := check_issued_future(hdr.issued, hdr.has_issued, now, tol); iss_err != .None {
			finish(u, .Failed, iss_err, iss_detail)
			return
		}
	}
	// Apply key rotation after signature and expiry checks, BEFORE platform
	// artifact matching, so a release missing this platform still delivers
	// next_key / cancel / cutover.
	if cmp >= 0 && (used_next || hdr.has_next_key || hdr.cancel_next_key || ks.needs_save) {
		if !has_state_path {
			finish(u, .Failed, .State_Error, "cannot determine update key state path")
			return
		}
		rot_err, rot_detail := commit_key_rotation(
			state_path,
			u.public_key,
			u.config.app_id,
			manifest,
			sig,
			hdr,
			u.config.allow_key_recovery,
		)
		if rot_err != .None {
			finish(u, .Failed, rot_err, rot_detail)
			return
		}
	}
	max_artifact := u.config.max_artifact_bytes > 0 ? u.config.max_artifact_bytes : DEFAULT_MAX_ARTIFACT_BYTES
	offer, perr, detail := parse_manifest(manifest, u.config.app_id, u.platform, u.config.manifest_url,
		u.config.allow_http_loopback, max_artifact, u.allocator)
	if perr != .None {
		finish(u, .Failed, manifest_to_error(perr), detail)
		return
	}
	newer := cmp > 0
	sync.mutex_lock(&u.mu)
	if newer {
		u.offer = offer
		u.has_offer = true
		u.total = offer.size
		u.downloaded = 0
	} else {
		offer_destroy(&offer, u.allocator)
	}
	sync.mutex_unlock(&u.mu)
	finish(u, newer ? .Available : .Up_To_Date)
}

@(private)
manifest_to_error :: proc(perr: Manifest_Error) -> Error {
	switch perr {
	case .None:         return .None
	case .Bad_Manifest: return .Bad_Manifest
	case .Wrong_App:    return .Wrong_App
	case .No_Artifact:  return .No_Artifact
	case .Bad_Url:      return .Bad_Url
	}
	return .Bad_Manifest
}

@(private)
artifact_file_name :: proc(u: ^Updater) -> string {
	ext := ""
	switch u.offer.kind {
	case KIND_APP_ZIP:   ext = ".app.zip"
	case KIND_APPIMAGE:  ext = ".AppImage"
	case KIND_INSTALLER: ext = "-setup.exe"
	}
	return strings.concatenate({u.work_dir, "/update-", u.offer.version, ext}, context.temp_allocator)
}

@(private)
run_download :: proc(u: ^Updater) {
	if !ensure_work_dir(u) {
		finish(u, .Failed, .Network, "cannot create the download directory")
		return
	}
	sync.mutex_lock(&u.mu)
	url := strings.clone(u.offer.url, context.temp_allocator)
	size := u.offer.size
	digest := u.offer.sha256
	final_path := artifact_file_name(u)
	if len(u.download_path) > 0 {
		_ = os.remove(u.download_path)
		delete(u.download_path, u.allocator)
		u.download_path = ""
	}
	sync.mutex_unlock(&u.mu)
	part := strings.concatenate({final_path, ".part"}, context.temp_allocator)
	r, detail := do_fetch(u, url, part, size)
	if r != .Ok {
		_ = os.remove(part)
		finish(u, .Failed, fetch_error(r), detail)
		return
	}
	sync.mutex_lock(&u.mu)
	u.state = .Verifying
	u.revision += 1
	waker, data := u.waker, u.waker_data
	sync.mutex_unlock(&u.mu)
	if waker != nil {
		waker(data)
	}
	if err, why := verify_file(part, size, digest); err != .None {
		_ = os.remove(part)
		finish(u, .Failed, err, why)
		return
	}
	_ = os.remove(final_path)
	if os.rename(part, final_path) != nil {
		_ = os.remove(part)
		finish(u, .Failed, .Network, "cannot move the verified download into place")
		return
	}
	sync.mutex_lock(&u.mu)
	u.download_path = strings.clone(final_path, u.allocator)
	sync.mutex_unlock(&u.mu)
	finish(u, .Ready)
}

// verify_file checks a file's size and SHA-256 against the manifest.
verify_file :: proc(path: string, size: i64, digest: [32]u8) -> (Error, string) {
	f, err := os.open(path)
	if err != nil {
		return .Size_Mismatch, "the download is missing"
	}
	defer os.close(f)
	actual, size_err := os.file_size(f)
	if size_err != nil || actual != size {
		return .Size_Mismatch, "the download's size differs from the manifest"
	}
	ctx: hash.Context
	hash.init(&ctx, .SHA256)
	buf: [64 * 1024]u8
	for {
		n, rerr := os.read(f, buf[:])
		if n > 0 {
			hash.update(&ctx, buf[:n])
		}
		if rerr != nil || n == 0 {
			break
		}
	}
	got: [32]u8
	hash.final(&ctx, got[:])
	if !digests_equal(got, digest) {
		return .Checksum_Mismatch, "the download's SHA-256 differs from the signed manifest"
	}
	return .None, ""
}

@(private)
run_install :: proc(u: ^Updater, relaunch: bool) {
	sync.mutex_lock(&u.mu)
	path := strings.clone(u.download_path, context.temp_allocator)
	size := u.offer.size
	digest := u.offer.sha256
	version := strings.clone(u.offer.version, context.temp_allocator)
	sync.mutex_unlock(&u.mu)
	// Check again: the file sat in the download directory since download.
	if err, why := verify_file(path, size, digest); err != .None {
		finish(u, .Failed, err, why)
		return
	}
	target := u.config.install_path
	if len(target) == 0 {
		detected, why, ok := detect_install_path(context.temp_allocator)
		if !ok {
			finish_ready(u, .Not_Installable, why)
			return
		}
		target = detected
	}
	result := platform_install(u, path, target, version, relaunch)
	if result.err != .None {
		finish_ready(u, result.err, result.detail)
		return
	}
	if result.keep_download_dir {
		sync.mutex_lock(&u.mu)
		u.keep_work_dir = true
		sync.mutex_unlock(&u.mu)
	}
	finish(u, relaunch ? .Relaunching : .Installed)
}

// finish_ready reports an install error but keeps the verified download, so
// the app can try again (for example after the user moved the app).
@(private)
finish_ready :: proc(u: ^Updater, err: Error, detail: string) {
	sync.mutex_lock(&u.mu)
	u.state = .Ready
	u.error = err
	set_detail(u, detail)
	u.revision += 1
	waker, data := u.waker, u.waker_data
	sync.mutex_unlock(&u.mu)
	if waker != nil {
		waker(data)
	}
}

// Install_Result is what a platform installer reports.
Install_Result :: struct {
	err:               Error,
	detail:            string,
	keep_download_dir: bool,
}

// relaunch_argv is the relaunched app's arguments.
@(private)
relaunch_argv :: proc(u: ^Updater) -> []string {
	if u.config.relaunch_args != nil {
		return u.config.relaunch_args
	}
	if len(os.args) > 1 {
		return os.args[1:]
	}
	return nil
}
