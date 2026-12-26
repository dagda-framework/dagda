package installer

import "core:os"

// High-level engine API shared by the phase-1 stub (tools/dagda-setup) and
// the phase-2 Dagda installer window (#427). No SDL dependencies.

// Distinct exit codes returned by setup.exe / uninstall.exe.
EXIT_OK                :: 0
EXIT_ERROR             :: 1
EXIT_APP_RUNNING       :: 2 // target app stayed open past the retry timeout
EXIT_DOWNGRADE_REFUSED :: 3 // installed version is newer and --allow-downgrade was not set
EXIT_PAYLOAD_INVALID   :: 4 // missing/corrupt footer, bad SHA-256, or corrupt archive
EXIT_BAD_ARGS          :: 5

// Lifecycle states reported through Progress_Proc and Result.state.
State :: enum {
	Idle,
	Ready,
	Waiting_For_App,
	Unpacking,
	Installing,
	Updating_Registry,
	Creating_Shortcut,
	Cleaning_Up,
	Uninstalling,
	Rolling_Back,
	Done,
	Failed,
	Already_Newer,
}

Progress :: struct {
	state:        State,
	bytes_done:   u64,
	bytes_total:  u64,
	files_done:   int,
	files_total:  int,
	current_file: string,
	message:      string,
}

Progress_Proc :: #type proc(p: Progress, user_data: rawptr)

Apply_Options :: struct {
	install_dir_override: string,
	allow_downgrade:      bool,
	wait_pid:             u32,
	relaunch:             bool,
	log_path:             string,
	retry_timeout_ms:     u32, // 0 uses DEFAULT_RETRY_TIMEOUT_MS (30s)
	progress:             Progress_Proc,
	progress_data:        rawptr,
	// The relaunched app's command line after the executable, already quoted
	// for Windows (setup.exe --relaunch-args, from dagda/update).
	relaunch_args:        string,
}

DEFAULT_RETRY_TIMEOUT_MS :: u32(30_000)

Result :: struct {
	ok:            bool,
	exit_code:     int,
	state:         State,
	error_message: string,
	install_dir:   string,
	exe_path:      string,
}

result_destroy :: proc(r: ^Result, allocator := context.allocator) {
	delete(r.error_message, allocator)
	delete(r.install_dir, allocator)
	delete(r.exe_path, allocator)
	r^ = {}
}

Inspect_Error :: enum {
	None,
	Open_Failed,
	Payload_Invalid,
	Archive_Invalid,
	Manifest_Invalid,
}

// inspect_payload reads the footer and entry 0 (install.json) from a setup.exe
// without decompressing the rest of the archive. Works on all platforms.
inspect_payload :: proc(exe_path: string, allocator := context.allocator) -> (manifest: Install_Manifest, footer: Footer, err: Inspect_Error) {
	f, ferr := os.open(exe_path)
	if ferr != nil {
		return {}, {}, .Open_Failed
	}
	defer os.close(f)

	ft, perr := find_footer_in_file(f)
	if perr != .None {
		return {}, {}, .Payload_Invalid
	}
	ar: Archive_Reader
	if aerr := archive_reader_init_file(&ar, f, ft.archive_offset, ft.archive_length, allocator); aerr != .None {
		return {}, ft, .Archive_Invalid
	}
	defer archive_reader_destroy(&ar)

	entry, has_more, nerr := archive_next(&ar, context.temp_allocator)
	if nerr != .None || !has_more || entry.kind != .Manifest {
		return {}, ft, .Archive_Invalid
	}
	raw, rerr := archive_read_all(&ar, 4 * 1024 * 1024, context.temp_allocator)
	if rerr != .None {
		return {}, ft, .Archive_Invalid
	}
	m, merr := parse_install_manifest(raw, allocator)
	if merr != .None {
		return {}, ft, .Manifest_Invalid
	}
	return m, ft, .None
}

@(private)
emit_progress :: proc(opts: Apply_Options, p: Progress) {
	if opts.progress != nil {
		opts.progress(p, opts.progress_data)
	}
}
