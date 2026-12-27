package installer

import "core:strconv"
import "core:strings"

// Stub_Args holds parsed command-line options for setup.exe / uninstall.exe.
// Supports both native Dagda flags (--silent, --dir, ...) and Inno Setup
// compatibility aliases (/VERYSILENT, /SUPPRESSMSGBOXES, /NORESTART,
// /CURRENTUSER, /DIR=..., /LOG=...), so deployment scripts written for the
// Inno Setup installers of v0.29.0 and earlier keep working.
Stub_Args :: struct {
	silent:             bool,
	uninstall:          bool,
	relaunch:           bool,
	allow_downgrade:    bool,
	wait_pid:           u32,
	dir:                string,
	log_path:           string,
	// --cleanup-dir: the update download folder setup.exe runs from (#428).
	// After a silent install it empties it and marks it done, so the next
	// update check removes what is left (setup.exe itself, while it runs).
	cleanup_dir:        string,
	// --relaunch-args: the relaunched app's command line after the
	// executable, quoted for Windows (dagda/update passes the app's own).
	relaunch_args:      string,
	// Internal flags used when uninstall.exe copies itself to temp and relaunches.
	uninstall_from:     string,
	uninstall_wait_pid: u32,
}

strip_matching_quotes :: proc(s: string) -> string {
	if len(s) >= 2 && s[0] == '"' && s[len(s) - 1] == '"' {
		return s[1:len(s) - 1]
	}
	return s
}

// parse_stub_args parses argv[1:] (excluding argv[0]).
// Returned strings slice into the input args (no allocation).
parse_stub_args :: proc(args: []string) -> (out: Stub_Args, err_msg: string, ok: bool) {
	i := 0
	for i < len(args) {
		a := args[i]
		i += 1
		switch {
		case a == "--silent":
			out.silent = true
		case a == "--uninstall":
			out.uninstall = true
		case a == "--relaunch":
			out.relaunch = true
		case a == "--allow-downgrade":
			out.allow_downgrade = true
		case a == "--wait-pid":
			if i >= len(args) {
				return {}, "--wait-pid requires a process ID", false
			}
			v, pok := strconv.parse_u64_of_base(args[i], 10)
			if !pok || v > u64(max(u32)) {
				return {}, "invalid --wait-pid value", false
			}
			out.wait_pid = u32(v)
			i += 1
		case strings.has_prefix(a, "--wait-pid="):
			raw := a[len("--wait-pid="):]
			v, pok := strconv.parse_u64_of_base(raw, 10)
			if !pok || v > u64(max(u32)) {
				return {}, "invalid --wait-pid value", false
			}
			out.wait_pid = u32(v)
		case a == "--dir":
			if i >= len(args) {
				return {}, "--dir requires a path", false
			}
			out.dir = strip_matching_quotes(args[i])
			i += 1
		case strings.has_prefix(a, "--dir="):
			out.dir = strip_matching_quotes(a[len("--dir="):])
		case a == "--log":
			if i >= len(args) {
				return {}, "--log requires a path", false
			}
			out.log_path = strip_matching_quotes(args[i])
			i += 1
		case strings.has_prefix(a, "--log="):
			out.log_path = strip_matching_quotes(a[len("--log="):])
		case a == "--cleanup-dir":
			if i >= len(args) {
				return {}, "--cleanup-dir requires a path", false
			}
			out.cleanup_dir = strip_matching_quotes(args[i])
			i += 1
		case strings.has_prefix(a, "--cleanup-dir="):
			out.cleanup_dir = strip_matching_quotes(a[len("--cleanup-dir="):])
		case a == "--relaunch-args":
			if i >= len(args) {
				return {}, "--relaunch-args requires a command line", false
			}
			out.relaunch_args = args[i]
			i += 1
		case strings.has_prefix(a, "--relaunch-args="):
			out.relaunch_args = a[len("--relaunch-args="):]
		case a == "--uninstall-from":
			if i >= len(args) {
				return {}, "--uninstall-from requires a path", false
			}
			out.uninstall_from = strip_matching_quotes(args[i])
			i += 1
		case strings.has_prefix(a, "--uninstall-from="):
			out.uninstall_from = strip_matching_quotes(a[len("--uninstall-from="):])
		case a == "--uninstall-wait-pid":
			if i >= len(args) {
				return {}, "--uninstall-wait-pid requires a process ID", false
			}
			v, pok := strconv.parse_u64_of_base(args[i], 10)
			if !pok || v > u64(max(u32)) {
				return {}, "invalid --uninstall-wait-pid value", false
			}
			out.uninstall_wait_pid = u32(v)
			i += 1
		case strings.has_prefix(a, "--uninstall-wait-pid="):
			raw := a[len("--uninstall-wait-pid="):]
			v, pok := strconv.parse_u64_of_base(raw, 10)
			if !pok || v > u64(max(u32)) {
				return {}, "invalid --uninstall-wait-pid value", false
			}
			out.uninstall_wait_pid = u32(v)

		// Inno Setup compatibility aliases (case-insensitive).
		case strings.equal_fold(a, "/VERYSILENT"), strings.equal_fold(a, "/SILENT"):
			out.silent = true
		case strings.equal_fold(a, "/SUPPRESSMSGBOXES"),
		     strings.equal_fold(a, "/NORESTART"),
		     strings.equal_fold(a, "/CURRENTUSER"):
			// Accepted for compatibility; Dagda installer is always per-user,
			// never restarts Windows, and suppresses message boxes in silent mode.
		case len(a) >= 5 && strings.equal_fold(a[:5], "/DIR="):
			out.dir = strip_matching_quotes(a[5:])
		case len(a) >= 5 && strings.equal_fold(a[:5], "/LOG="):
			out.log_path = strip_matching_quotes(a[5:])
		case:
			return {}, "unknown argument", false
		}
	}
	return out, "", true
}
