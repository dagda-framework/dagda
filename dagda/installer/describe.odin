package installer

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

// What the installer window shows before anything is written (#427).

Description :: struct {
	name:              string,
	version:           string,
	installed_version: string, // "" when the app is not installed
	publisher:         string, // "" unless the setup.exe signature is trusted
	mode:              Plan_Mode,
	install_dir:       string,
	ui_files:          int, // UI_Runtime entries in the payload
	// Inno Setup (#428), appended last: inno_takeover, a per-user Inno
	// install is upgraded in place; machine_wide_copy, a machine-wide one
	// stays and this installs per user beside it.
	inno_takeover:     bool,
	machine_wide_copy: bool,
}

description_destroy :: proc(d: ^Description, allocator := context.allocator) {
	delete(d.name, allocator)
	delete(d.version, allocator)
	delete(d.installed_version, allocator)
	delete(d.publisher, allocator)
	delete(d.install_dir, allocator)
	d^ = {}
}

// describe_install reads install.json from exe_path, the installed state from
// HKCU, and plans the install without changing anything. The manifest's
// publisher is reported only when Windows trusts the file's signature, so an
// unsigned or self-signed installer cannot claim a name.
describe_install :: proc(exe_path: string, opts: Apply_Options, allocator := context.allocator) -> (d: Description, err: Inspect_Error) {
	m, _, ierr := inspect_payload(exe_path, allocator)
	if ierr != .None {
		return {}, ierr
	}
	defer install_manifest_destroy(&m, allocator)

	installed := read_installed_state(m.app_id, allocator)
	defer installed_state_destroy(&installed, allocator)

	local_app, _ := os.lookup_env("LOCALAPPDATA", context.temp_allocator)
	roaming_app, _ := os.lookup_env("APPDATA", context.temp_allocator)
	env := Plan_Env{
		local_app_data       = local_app,
		roaming_app_data     = roaming_app,
		install_dir_override = opts.install_dir_override,
		allow_downgrade      = opts.allow_downgrade,
	}
	plan := plan_install(m, installed, env, allocator)
	defer plan_destroy(&plan, allocator)

	d.name = strings.clone(m.name, allocator)
	d.version = strings.clone(m.version, allocator)
	d.installed_version = strings.clone(plan.previous_version, allocator)
	d.publisher = strings.clone(signature_trusted(exe_path) ? m.publisher : "", allocator)
	d.mode = plan.mode
	d.install_dir = strings.clone(plan.install_dir, allocator)
	d.ui_files = count_ui_runtime(exe_path)
	d.inno_takeover = plan.inno_takeover
	d.machine_wide_copy = plan.machine_wide_copy
	return d, .None
}

// count_ui_runtime returns how many UI_Runtime entries the payload carries.
count_ui_runtime :: proc(exe_path: string) -> int {
	f, ferr := os.open(exe_path)
	if ferr != nil {
		return 0
	}
	defer os.close(f)
	ft, perr := find_footer_in_file(f)
	if perr != .None {
		return 0
	}
	ar: Archive_Reader
	if archive_reader_init_file(&ar, f, ft.archive_offset, ft.archive_length) != .None {
		return 0
	}
	defer archive_reader_destroy(&ar)
	n := 0
	for {
		e, more, nerr := archive_next(&ar, context.temp_allocator)
		if nerr != .None || !more {
			break
		}
		// Entries are ordered Manifest, UI_Runtime..., App_File...
		if e.kind == .App_File {
			break
		}
		if e.kind == .UI_Runtime {
			n += 1
		}
		if archive_skip_data(&ar) != .None {
			break
		}
	}
	return n
}

// extract_ui_runtime verifies the payload checksum and writes every UI_Runtime
// entry under dst_dir. It stops at the first App_File, so it decompresses only
// the manifest and the UI runtime.
extract_ui_runtime :: proc(exe_path, dst_dir: string) -> (count: int, err_msg: string, ok: bool) {
	f, ferr := os.open(exe_path)
	if ferr != nil {
		return 0, fmt.tprintf("cannot open %s", exe_path), false
	}
	defer os.close(f)
	ft, perr := find_footer_in_file(f)
	if perr != .None {
		return 0, fmt.tprintf("payload footer error: %v", perr), false
	}
	if herr := verify_archive_hash(f, ft); herr != .None {
		return 0, fmt.tprintf("payload checksum verification failed: %v", herr), false
	}
	ar: Archive_Reader
	if aerr := archive_reader_init_file(&ar, f, ft.archive_offset, ft.archive_length); aerr != .None {
		return 0, fmt.tprintf("archive open failed: %v", aerr), false
	}
	defer archive_reader_destroy(&ar)

	buf: [64 * 1024]u8
	for {
		e, more, nerr := archive_next(&ar, context.temp_allocator)
		if nerr != .None {
			return count, fmt.tprintf("archive read error: %v", nerr), false
		}
		if !more || e.kind == .App_File {
			break
		}
		if e.kind != .UI_Runtime {
			if archive_skip_data(&ar) != .None {
				return count, "archive skip error", false
			}
			continue
		}
		if !safe_archive_path(e.path) {
			return count, fmt.tprintf("unsafe archive path: %s", e.path), false
		}
		dst, _ := filepath.join({dst_dir, e.path}, context.temp_allocator)
		if parent := filepath.dir(dst); len(parent) > 0 {
			_ = os.make_directory_all(parent)
		}
		out, oerr := os.open(dst, {.Write, .Create, .Trunc})
		if oerr != nil {
			return count, fmt.tprintf("cannot create %s", dst), false
		}
		written := u64(0)
		for {
			n, derr := archive_read_data(&ar, buf[:])
			if n > 0 {
				wn, werr := os.write(out, buf[:n])
				if werr != nil || wn != n {
					os.close(out)
					return count, fmt.tprintf("write failed for %s", dst), false
				}
				written += u64(n)
			}
			if derr != .None {
				os.close(out)
				return count, fmt.tprintf("decompress failed for %s: %v", e.path, derr), false
			}
			if n == 0 {
				break
			}
		}
		os.close(out)
		if written != e.size {
			return count, fmt.tprintf("size mismatch for %s", e.path), false
		}
		count += 1
	}
	return count, "", true
}
