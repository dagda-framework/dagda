package sdlhost

import "core:strings"

// Launch at login registration (#432).
//
// Lets an app query and toggle whether the operating system starts it
// automatically when the user signs in:
//   - Linux:   XDG autostart entry at $XDG_CONFIG_HOME/autostart/<app_id>.desktop
//              (default ~/.config/autostart/<app_id>.desktop). Uses $APPIMAGE as
//              the Exec path when running from an AppImage. Flatpak sandboxes
//              currently report .Unavailable (TODO: Background portal).
//   - Windows: HKCU\Software\Microsoft\Windows\CurrentVersion\Run with the
//              quoted executable path plus args. Reading back also honours
//              HKCU\...\Explorer\StartupApproved\Run so a Task Manager or
//              Settings disable reads as .Off.
//   - macOS:   SMAppService.mainAppService (macOS 13+). Unbundled dev builds
//              report .Unavailable. SMAppService passes no launch arguments;
//              apps wanting a hidden login start on macOS should set
//              Tray_Config.start_hidden whenever launch_at_login() == .On.

// Launch_At_Login reports the OS registration state for starting this app at
// user login.
Launch_At_Login :: enum {
	Off,
	On,
	// macOS SMAppService reports that the user must approve the app in
	// System Settings -> Login Items before it will launch at login.
	Needs_Approval,
	// Login-item registration is not available in the current environment
	// (e.g. an unbundled macOS dev binary, a Flatpak sandbox, invalid app_id,
	// or an unsupported platform).
	Unavailable,
}

// Launch_At_Login_Config identifies the app for login-item registration.
Launch_At_Login_Config :: struct {
	// Stable reverse-DNS application identifier (e.g. "dev.dagda.Tray").
	// Required on Linux (filename stem <app_id>.desktop) and Windows (Run
	// value name). Use package.json "id", not the "windows.app_id" GUID: the
	// Dagda installer removes the Run value named "id" on uninstall, and a
	// value under any other name keeps launching the deleted app at sign-in.
	app_id: string,
	// Human-readable display name written to Name= in the Linux .desktop
	// entry. Falls back to app_id when empty.
	name:   string,
}

// launch_at_login queries the operating system for the current launch-at-login
// state of cfg. Always reads the real OS state (including Task Manager disables
// on Windows and System Settings changes on macOS/Linux).
launch_at_login :: proc(cfg: Launch_At_Login_Config) -> Launch_At_Login {
	if !launch_at_login_valid_app_id(cfg.app_id) {
		return .Unavailable
	}
	return launch_at_login_platform(cfg)
}

// set_launch_at_login enables or disables launching the running executable at
// user login with optional command-line args (for example {"--hidden"}).
//
// Note: macOS SMAppService.mainAppService does not pass custom launch
// arguments; args is ignored on macOS.
//
// Returns true when the OS accepted the request (including when macOS records
// the item as .Needs_Approval). Call launch_at_login(cfg) afterwards to read
// back the resulting Launch_At_Login state.
set_launch_at_login :: proc(cfg: Launch_At_Login_Config, enabled: bool, args: []string = nil) -> bool {
	if !launch_at_login_valid_app_id(cfg.app_id) {
		return false
	}
	return set_launch_at_login_platform(cfg, enabled, args)
}

// --- Pure cross-platform helpers (unit-tested on all platforms) ---

// launch_at_login_valid_app_id rejects empty IDs, path traversal, path
// separators, and control characters so app_id is safe as a filename stem and
// registry value name.
@(private = "package")
launch_at_login_valid_app_id :: proc(app_id: string) -> bool {
	if len(app_id) == 0 || len(app_id) > 200 {
		return false
	}
	if app_id == "." || app_id == ".." || strings.contains(app_id, "..") {
		return false
	}
	for i in 0 ..< len(app_id) {
		c := app_id[i]
		if c < 0x20 || c == 0x7f || c == '/' || c == '\\' || c == ':' {
			return false
		}
	}
	return true
}

// linux_launch_at_login_exe_path chooses the executable path written into a
// Linux .desktop autostart entry. Inside an AppImage, /proc/self/exe lives in
// a temporary /tmp/.mount_* mount that disappears after exit, so $APPIMAGE
// must be used whenever it is set.
@(private = "package")
linux_launch_at_login_exe_path :: proc(appimage_env, self_exe: string) -> string {
	if len(appimage_env) > 0 {
		return appimage_env
	}
	return self_exe
}

// desktop_entry_escape_string escapes a value of type string per the
// FreeDesktop Desktop Entry Specification (for keys such as Name=).
@(private = "package")
desktop_entry_escape_string :: proc(s: string, allocator := context.allocator) -> string {
	b: strings.Builder
	strings.builder_init(&b, 0, len(s), allocator)
	for i in 0 ..< len(s) {
		switch s[i] {
		case '\\':
			strings.write_string(&b, `\\`)
		case '\n':
			strings.write_string(&b, `\n`)
		case '\r':
			strings.write_string(&b, `\r`)
		case '\t':
			strings.write_string(&b, `\t`)
		case:
			strings.write_byte(&b, s[i])
		}
	}
	return strings.to_string(b)
}

// desktop_entry_needs_exec_quoting reports whether an Exec= argument contains
// any reserved character from the FreeDesktop Desktop Entry Specification or
// is empty.
@(private = "file")
desktop_entry_needs_exec_quoting :: proc(arg: string) -> bool {
	if len(arg) == 0 {
		return true
	}
	for i in 0 ..< len(arg) {
		switch arg[i] {
		case ' ', '\t', '\n', '\r', '"', '\'', '\\', '>', '<', '~', '|', '&', ';', '$', '*', '?', '#', '(', ')', '`':
			return true
		}
	}
	return false
}

// desktop_entry_quote_arg quotes one argument for the Exec= key per the
// FreeDesktop Desktop Entry Specification:
//   - Arguments containing reserved characters (or empty) are wrapped in "...".
//   - Inside quotes, '"', '`', '$', and '\' are escaped with '\'.
//   - Because Desktop Entry string-value unescaping runs BEFORE Exec= parsing,
//     every '\' is doubled (so a literal '\' becomes '\\\\' and a literal '$'
//     becomes '\\$').
//   - Literal '%' is escaped as '%%' so it is not expanded as a field code.
@(private = "package")
desktop_entry_quote_arg :: proc(arg: string, allocator := context.allocator) -> string {
	b: strings.Builder
	strings.builder_init(&b, 0, len(arg) + 4, allocator)
	quoted := desktop_entry_needs_exec_quoting(arg)
	if quoted {
		strings.write_byte(&b, '"')
	}
	for i in 0 ..< len(arg) {
		ch := arg[i]
		switch ch {
		case '%':
			strings.write_string(&b, "%%")
		case '\n':
			strings.write_string(&b, `\n`)
		case '\r':
			strings.write_string(&b, `\r`)
		case '\t':
			strings.write_string(&b, `\t`)
		case '"', '`', '$':
			// Inside quotes, Exec= requires a backslash before these chars,
			// and Desktop Entry string unescaping requires doubling that '\'.
			strings.write_string(&b, `\\`)
			strings.write_byte(&b, ch)
		case '\\':
			// Inside quotes, literal '\' is '\\' in Exec=, which becomes
			// '\\\\' after Desktop Entry string-level escaping.
			strings.write_string(&b, `\\\\`)
		case:
			strings.write_byte(&b, ch)
		}
	}
	if quoted {
		strings.write_byte(&b, '"')
	}
	return strings.to_string(b)
}

// desktop_entry_format_exec formats the Exec= value for exe followed by args.
@(private = "package")
desktop_entry_format_exec :: proc(exe: string, args: []string, allocator := context.allocator) -> string {
	b: strings.Builder
	strings.builder_init(&b, 0, len(exe) + 16, allocator)
	q_exe := desktop_entry_quote_arg(exe, context.temp_allocator)
	strings.write_string(&b, q_exe)
	for arg in args {
		strings.write_byte(&b, ' ')
		q_arg := desktop_entry_quote_arg(arg, context.temp_allocator)
		strings.write_string(&b, q_arg)
	}
	return strings.to_string(b)
}

// desktop_entry_format produces the complete XDG autostart .desktop file
// content for an application.
@(private = "package")
desktop_entry_format :: proc(name, exe: string, args: []string, allocator := context.allocator) -> string {
	esc_name := desktop_entry_escape_string(name, context.temp_allocator)
	exec_val := desktop_entry_format_exec(exe, args, context.temp_allocator)
	b: strings.Builder
	strings.builder_init(&b, 0, len(esc_name) + len(exec_val) + 96, allocator)
	strings.write_string(&b, "[Desktop Entry]\n")
	strings.write_string(&b, "Type=Application\n")
	strings.write_string(&b, "Version=1.0\n")
	strings.write_string(&b, "Name=")
	strings.write_string(&b, esc_name)
	strings.write_byte(&b, '\n')
	strings.write_string(&b, "Exec=")
	strings.write_string(&b, exec_val)
	strings.write_byte(&b, '\n')
	strings.write_string(&b, "X-GNOME-Autostart-enabled=true\n")
	return strings.to_string(b)
}

// desktop_entry_is_disabled reports whether a .desktop file disables autostart
// via Hidden=true or X-GNOME-Autostart-enabled=false inside [Desktop Entry].
@(private = "package")
desktop_entry_is_disabled :: proc(content: string) -> bool {
	in_desktop_entry := false
	rest := content
	for len(rest) > 0 {
		line: string
		if nl := strings.index_byte(rest, '\n'); nl >= 0 {
			line = rest[:nl]
			rest = rest[nl + 1:]
		} else {
			line = rest
			rest = ""
		}
		trimmed := strings.trim_space(line)
		if len(trimmed) == 0 || trimmed[0] == '#' {
			continue
		}
		if trimmed[0] == '[' && trimmed[len(trimmed) - 1] == ']' {
			in_desktop_entry = trimmed == "[Desktop Entry]"
			continue
		}
		if !in_desktop_entry {
			continue
		}
		eq := strings.index_byte(trimmed, '=')
		if eq <= 0 {
			continue
		}
		key := strings.trim_space(trimmed[:eq])
		val := strings.trim_space(trimmed[eq + 1:])
		if key == "Hidden" && strings.equal_fold(val, "true") {
			return true
		}
		if key == "X-GNOME-Autostart-enabled" && strings.equal_fold(val, "false") {
			return true
		}
	}
	return false
}

// win_quote_run_arg quotes a single Windows command-line argument according to
// CommandLineToArgvW rules. When force_quote is true (used for the executable
// path), the result is always wrapped in double quotes.
@(private = "package")
win_quote_run_arg :: proc(arg: string, force_quote: bool, allocator := context.allocator) -> string {
	needs_quote := force_quote || len(arg) == 0
	if !needs_quote {
		for i in 0 ..< len(arg) {
			switch arg[i] {
			case ' ', '\t', '"':
				needs_quote = true
			}
			if needs_quote {
				break
			}
		}
	}
	if !needs_quote {
		return strings.clone(arg, allocator)
	}
	b: strings.Builder
	strings.builder_init(&b, 0, len(arg) + 4, allocator)
	strings.write_byte(&b, '"')
	backslashes := 0
	for i in 0 ..< len(arg) {
		ch := arg[i]
		if ch == '\\' {
			backslashes += 1
			continue
		}
		if ch == '"' {
			// Double all preceding backslashes, then escape the quote.
			for _ in 0 ..< backslashes * 2 + 1 {
				strings.write_byte(&b, '\\')
			}
			strings.write_byte(&b, '"')
			backslashes = 0
			continue
		}
		for _ in 0 ..< backslashes {
			strings.write_byte(&b, '\\')
		}
		backslashes = 0
		strings.write_byte(&b, ch)
	}
	// Double trailing backslashes before the closing quote.
	for _ in 0 ..< backslashes * 2 {
		strings.write_byte(&b, '\\')
	}
	strings.write_byte(&b, '"')
	return strings.to_string(b)
}

// win_format_run_command builds the HKCU\...\Run REG_SZ command string:
// always-quoted executable path followed by quoted args.
@(private = "package")
win_format_run_command :: proc(exe: string, args: []string, allocator := context.allocator) -> string {
	b: strings.Builder
	strings.builder_init(&b, 0, len(exe) + 16, allocator)
	q_exe := win_quote_run_arg(exe, true, context.temp_allocator)
	strings.write_string(&b, q_exe)
	for arg in args {
		strings.write_byte(&b, ' ')
		q_arg := win_quote_run_arg(arg, false, context.temp_allocator)
		strings.write_string(&b, q_arg)
	}
	return strings.to_string(b)
}

// win_startup_approved_is_disabled interprets the REG_BINARY value stored under
// HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run.
// Windows uses bit 0 of the first DWORD (byte 0): even values (0x02, 0x06) are
// enabled, odd values (0x03, 0x07) are disabled by Task Manager / Settings.
@(private = "package")
win_startup_approved_is_disabled :: proc(data: []u8) -> bool {
	if len(data) < 4 {
		return false
	}
	return (data[0] & 0x01) != 0
}

// darwin_sm_status_to_launch_at_login maps macOS SMAppServiceStatus raw values:
//   0 = SMAppServiceStatusNotRegistered     -> .Off
//   1 = SMAppServiceStatusEnabled           -> .On
//   2 = SMAppServiceStatusRequiresApproval  -> .Needs_Approval
//   3 = SMAppServiceStatusNotFound          -> .Unavailable
@(private = "package")
darwin_sm_status_to_launch_at_login :: proc(raw: i64) -> Launch_At_Login {
	switch raw {
	case 0: return .Off
	case 1: return .On
	case 2: return .Needs_Approval
	case 3: return .Unavailable
	}
	return .Unavailable
}
