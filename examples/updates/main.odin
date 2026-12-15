package main

import "core:fmt"
import "core:log"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"
import "dagda:dagda/update"

// Updates example (#353, docs/updates.md): the app shows its own "update
// available" and "restart to update" UI; dagda/update does the checking,
// downloading, verifying and installing.
//
// Build-time settings. A shipped app compiles its public key and manifest
// URL in; the version comes from the same place as the packager's --version.
APP_VERSION :: #config(DAGDA_UPDATES_EXAMPLE_VERSION, "1.0.0")
PUBLIC_KEY :: #config(DAGDA_UPDATE_PUBLIC_KEY, "")
MANIFEST_URL :: #config(DAGDA_UPDATE_MANIFEST_URL, "https://updates.example.invalid/dagda-updates/update.json")
// Tests only: lets the end-to-end test serve the release from 127.0.0.1.
ALLOW_HTTP_LOOPBACK :: #config(DAGDA_UPDATE_ALLOW_HTTP_LOOPBACK, false)

VERSION_ID :: 1
STATUS_ID :: 2
CHECK_ID :: 3
DOWNLOAD_ID :: 4
INSTALL_ID :: 5

App :: struct {
	updater:      update.Updater,
	changes:      int,
	version_buf:  [64]u8,
	status_buf:   [320]u8,
	download_buf: [64]u8,
	elements:     [5]dagda.Canvas_Element,
	label_styles: [1]dagda.Label_Style_Entry,
}

status_text :: proc(a: ^App, s: update.Status) -> string {
	switch s.state {
	case .Idle:
		return fmt.bprintf(a.status_buf[:], "Not checked yet")
	case .Checking:
		return fmt.bprintf(a.status_buf[:], "Checking for updates…")
	case .Up_To_Date:
		return fmt.bprintf(a.status_buf[:], "Dagda Updates is up to date")
	case .Available:
		return fmt.bprintf(a.status_buf[:], "Version %s is available", s.version)
	case .Downloading:
		pct := s.total > 0 ? s.downloaded * 100 / s.total : 0
		return fmt.bprintf(a.status_buf[:], "Downloading %s: %d%%", s.version, pct)
	case .Verifying:
		return fmt.bprintf(a.status_buf[:], "Verifying %s…", s.version)
	case .Ready:
		if s.error != .None {
			return fmt.bprintf(a.status_buf[:], "Could not install %s: %s", s.version, s.detail)
		}
		return fmt.bprintf(a.status_buf[:], "%s is ready. Restart to update.", s.version)
	case .Installing:
		return fmt.bprintf(a.status_buf[:], "Installing %s…", s.version)
	case .Installed:
		return fmt.bprintf(a.status_buf[:], "%s is installed and starts next time", s.version)
	case .Relaunching:
		return fmt.bprintf(a.status_buf[:], "Restarting…")
	case .Failed:
		if s.error == .Not_Configured {
			return fmt.bprintf(a.status_buf[:], "Updates are not configured: %s", s.detail)
		}
		return fmt.bprintf(a.status_buf[:], "Update failed: %s", s.detail)
	}
	return ""
}

app_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^App)(user_data)
	s := update.status(&a.updater)
	vp, ok := sdlhost.current_viewport()
	size := ok ? vp : dagda.Size{420, 320}
	version := fmt.bprintf(a.version_buf[:], "Dagda Updates %s", APP_VERSION)
	status := status_text(a, s)
	download := "Download"
	if len(s.version) > 0 {
		download = fmt.bprintf(a.download_buf[:], "Download %s", s.version)
	}
	can_download := len(s.version) > 0 && (s.state == .Available || (s.state == .Failed && s.error != .Not_Configured))
	busy := update.busy(&a.updater)
	a.elements = {
		{info = {id = VERSION_ID, role = "updates.version"}, kind = .Label, text = version},
		{info = {id = STATUS_ID, role = "updates.status"}, kind = .Label, text = status},
		{info = {id = CHECK_ID, role = "updates.check"}, kind = .Button, text = "Check for updates", disabled = busy || s.error == .Not_Configured},
		{info = {id = DOWNLOAD_ID, role = "updates.download"}, kind = .Button, text = download, disabled = !can_download},
		{info = {id = INSTALL_ID, role = "updates.install"}, kind = .Button, text = "Restart to update", disabled = s.state != .Ready},
	}
	canvas := dagda.Canvas{size = size, elements = a.elements[:]}
	items := [?]dagda.Layout_Node{
		dagda.layout_element(0, width = dagda.layout_percent(100), max_width = 388),
		dagda.layout_element(1, width = dagda.layout_percent(100), max_width = 388),
		dagda.layout_element(2, width = dagda.layout_percent(100), max_width = 388),
		dagda.layout_element(3, width = dagda.layout_percent(100), max_width = 388),
		dagda.layout_element(4, width = dagda.layout_percent(100), max_width = 388),
	}
	root := dagda.layout_column(items[:], gap = 8, padding = dagda.layout_padding_all(16), align = .Center, justify = .Center)
	_ = sdlhost.layout_canvas(&canvas, root)
	return canvas
}

// One handler: a click and a driver invoke both start the same action.
app_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	a := (^App)(user_data)
	if action != .Activate {
		return false
	}
	switch id {
	case CHECK_ID:
		return update.check(&a.updater)
	case DOWNLOAD_ID:
		return update.download(&a.updater)
	case INSTALL_ID:
		// Save documents before this in a real app: the window closes once
		// the new version is in place, and the helper starts it.
		return update.install(&a.updater, relaunch = true)
	}
	return false
}

// Called on the host thread after each state change.
app_update_changed :: proc(user_data: rawptr, s: update.Status) {
	a := (^App)(user_data)
	a.changes += 1
	log.infof("update: %s %s %s", update.state_name(s.state), update.error_name(s.error), s.detail)
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: updates [--socket <socket-path>]")
		os.exit(2)
	}
	// The end-to-end test reads the pid of the relaunched copy from here.
	if pid_file, has := os.lookup_env("DAGDA_UPDATES_EXAMPLE_PID_FILE", context.temp_allocator); has && len(pid_file) > 0 {
		_ = os.write_entire_file(pid_file, transmute([]u8)fmt.tprintf("%d\n", os.get_pid()))
	}
	manifest_url := MANIFEST_URL
	state_dir := ""
	when ALLOW_HTTP_LOOPBACK {
		// Test builds only: the e2e test's local server picks its port at run time,
		// and its persistent key-rotation state stays inside the test temp dir.
		if url, has := os.lookup_env("DAGDA_UPDATES_EXAMPLE_URL", context.allocator); has && len(url) > 0 {
			manifest_url = url
		}
		if dir, has := os.lookup_env("DAGDA_UPDATES_EXAMPLE_STATE_DIR", context.allocator); has && len(dir) > 0 {
			state_dir = dir
		}
	}
	a := new(App)
	defer free(a)
	update.init(&a.updater, {
		manifest_url        = manifest_url,
		public_key          = PUBLIC_KEY,
		app_id              = "dev.dagda.Updates",
		current_version     = APP_VERSION,
		allow_http_loopback = ALLOW_HTTP_LOOPBACK,
		on_change           = app_update_changed,
		user_data           = a,
		state_dir           = state_dir,
	})
	defer update.destroy(&a.updater)
	app := sdlhost.App{
		title     = "Dagda — Updates",
		width     = 420,
		height    = 320,
		user_data = a,
		canvas    = app_canvas,
		handle    = app_handle,
		updater   = &a.updater,
	}
	// The status line is long; draw it smaller, as plain text.
	a.label_styles = {{id = STATUS_ID, style = {box = dagda.Label_Box.None, font_size = 13}}}
	app.label_styles = a.label_styles[:]
	if code := sdlhost.run(app, opts); code != 0 {
		os.exit(code)
	}
}
