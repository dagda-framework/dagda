#+build windows
package installer

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"
import win32 "core:sys/windows"

@(private = "file")
SYNCHRONIZE :: win32.DWORD(0x00100000)
@(private = "file")
ERROR_ACCESS_DENIED :: win32.DWORD(5)

@(private = "file")
Logger :: struct {
	file: ^os.File,
}

@(private = "file")
logger_open :: proc(path: string) -> Logger {
	if len(path) == 0 {
		return {}
	}
	parent := filepath.dir(path)
	if len(parent) > 0 {
		_ = os.make_directory_all(parent)
	}
	f, err := os.open(path, {.Write, .Create, .Trunc})
	if err != nil {
		return {}
	}
	return Logger{file = f}
}

@(private = "file")
logger_close :: proc(l: ^Logger) {
	if l.file != nil {
		os.close(l.file)
		l.file = nil
	}
}

@(private = "file")
logf :: proc(l: ^Logger, format: string, args: ..any) {
	if l.file == nil {
		return
	}
	line := fmt.tprintf(format, ..args)
	_, _ = os.write_string(l.file, line)
	_, _ = os.write_string(l.file, "\r\n")
}

@(private = "file")
wait_for_pid :: proc(pid: u32, timeout_ms: u32) -> bool {
	if pid == 0 {
		return true
	}
	h := win32.OpenProcess(SYNCHRONIZE, false, win32.DWORD(pid))
	if h == nil {
		// Process already exited (or inaccessible).
		return true
	}
	defer win32.CloseHandle(h)
	res := win32.WaitForSingleObject(h, win32.DWORD(timeout_ms))
	return res == win32.WAIT_OBJECT_0
}

@(private = "file")
remove_dir_tree :: proc(dir: string) {
	if len(dir) == 0 || !os.exists(dir) {
		return
	}
	_ = os.remove_all(dir)
}

// move_file_with_retry calls MoveFileExW(MOVEFILE_REPLACE_EXISTING) and retries
// when the destination is locked by a running process (ERROR_SHARING_VIOLATION
// or ERROR_ACCESS_DENIED).
@(private = "file")
move_file_with_retry :: proc(src, dst: string, timeout_ms: u32) -> (locked: bool, err_code: win32.DWORD, ok: bool) {
	src_w := win32.utf8_to_wstring(src, context.temp_allocator)
	dst_w := win32.utf8_to_wstring(dst, context.temp_allocator)
	deadline := time.tick_add(time.tick_now(), time.Duration(timeout_ms) * time.Millisecond)
	for {
		if win32.MoveFileExW(src_w, dst_w, win32.MOVEFILE_REPLACE_EXISTING) {
			return false, 0, true
		}
		err := win32.GetLastError()
		if err != win32.ERROR_SHARING_VIOLATION && err != ERROR_ACCESS_DENIED {
			return false, err, false
		}
		if time.tick_since(deadline) >= 0 {
			return true, err, false
		}
		time.sleep(250 * time.Millisecond)
	}
}

@(private = "file")
delete_file_with_retry :: proc(path: string, timeout_ms: u32) -> (locked: bool, ok: bool) {
	if !os.exists(path) {
		return false, true
	}
	w := win32.utf8_to_wstring(path, context.temp_allocator)
	deadline := time.tick_add(time.tick_now(), time.Duration(timeout_ms) * time.Millisecond)
	for {
		if win32.DeleteFileW(w) {
			return false, true
		}
		err := win32.GetLastError()
		if err == 2 || err == 3 { // ERROR_FILE_NOT_FOUND / ERROR_PATH_NOT_FOUND
			return false, true
		}
		if err != win32.ERROR_SHARING_VIOLATION && err != ERROR_ACCESS_DENIED {
			return false, false
		}
		if time.tick_since(deadline) >= 0 {
			return true, false
		}
		time.sleep(250 * time.Millisecond)
	}
}

@(private = "file")
to_win_rel :: proc(archive_path: string, allocator := context.temp_allocator) -> string {
	// replace_all returns archive_path itself when there is no '/', and the
	// caller deletes the result with allocator: always return a fresh copy.
	s, allocated := strings.replace_all(archive_path, "/", "\\", allocator)
	return allocated ? s : strings.clone(s, allocator)
}

@(private = "file")
env_plan_dirs :: proc(opts: Apply_Options, allocator := context.temp_allocator) -> Plan_Env {
	local_app, _ := os.lookup_env("LOCALAPPDATA", allocator)
	roaming_app, _ := os.lookup_env("APPDATA", allocator)
	return Plan_Env{
		local_app_data       = local_app,
		roaming_app_data     = roaming_app,
		install_dir_override = opts.install_dir_override,
		allow_downgrade      = opts.allow_downgrade,
	}
}

@(private = "file")
fail_result :: proc(code: int, state: State, msg: string, allocator := context.allocator) -> Result {
	return Result{
		ok            = false,
		exit_code     = code,
		state         = state,
		error_message = strings.clone(msg, allocator),
	}
}

@(private = "file")
start_detached_process :: proc(exe_path: string, args_line: string = "", working_dir: string = "") -> bool {
	cmd := len(args_line) > 0 \
		? fmt.tprintf("\"%s\" %s", exe_path, args_line) \
		: fmt.tprintf("\"%s\"", exe_path)
	cmd_w := win32.utf8_to_utf16(cmd, context.temp_allocator)
	cmd_buf := make([]u16, len(cmd_w) + 1, context.temp_allocator)
	copy(cmd_buf, cmd_w)
	si: win32.STARTUPINFOW
	si.cb = size_of(win32.STARTUPINFOW)
	pi: win32.PROCESS_INFORMATION
	cwd_w: cstring16 = nil
	if len(working_dir) > 0 {
		cwd_w = win32.utf8_to_wstring(working_dir, context.temp_allocator)
	}
	if !win32.CreateProcessW(nil, cstring16(raw_data(cmd_buf)), nil, nil, false, 0, nil, cwd_w, &si, &pi) {
		return false
	}
	win32.CloseHandle(pi.hThread)
	win32.CloseHandle(pi.hProcess)
	return true
}

// apply_install executes the full transactional install/upgrade flow on Windows:
//   1. Verify payload footer + SHA-256 and read install.json.
//   2. Inspect HKCU installed state and plan the install/upgrade.
//   3. Unpack archive App_File entries to <parent>\.<Name>.partial.
//   4. Wait for --wait-pid if requested.
//   5. Move replaced files and obsolete owned files to <parent>\.<Name>.backup,
//      then move new files from .partial into install_dir (retrying on lock).
//   6. Write HKCU registry entries, Start Menu shortcut, and SHChangeNotify.
//   7. Remove .backup and .partial. On any failure, restore .backup and remove
//      newly added files.
apply_install :: proc(exe_path: string, opts: Apply_Options, allocator := context.allocator) -> Result {
	log := logger_open(opts.log_path)
	defer logger_close(&log)
	logf(&log, "Dagda installer starting: %s", exe_path)

	f, ferr := os.open(exe_path)
	if ferr != nil {
		msg := fmt.tprintf("cannot open installer %s", exe_path)
		logf(&log, "ERROR: %s", msg)
		return fail_result(EXIT_PAYLOAD_INVALID, .Failed, msg, allocator)
	}
	defer os.close(f)

	footer, perr := find_footer_in_file(f)
	if perr != .None {
		msg := fmt.tprintf("payload footer error: %v", perr)
		logf(&log, "ERROR: %s", msg)
		return fail_result(EXIT_PAYLOAD_INVALID, .Failed, msg, allocator)
	}
	if herr := verify_archive_hash(f, footer); herr != .None {
		msg := fmt.tprintf("payload checksum verification failed: %v", herr)
		logf(&log, "ERROR: %s", msg)
		return fail_result(EXIT_PAYLOAD_INVALID, .Failed, msg, allocator)
	}

	ar: Archive_Reader
	if aerr := archive_reader_init_file(&ar, f, footer.archive_offset, footer.archive_length, allocator); aerr != .None {
		msg := fmt.tprintf("archive open failed: %v", aerr)
		logf(&log, "ERROR: %s", msg)
		return fail_result(EXIT_PAYLOAD_INVALID, .Failed, msg, allocator)
	}
	defer archive_reader_destroy(&ar)

	first, has_first, nerr := archive_next(&ar, context.temp_allocator)
	if nerr != .None || !has_first || first.kind != .Manifest {
		msg := "archive missing install.json manifest"
		logf(&log, "ERROR: %s", msg)
		return fail_result(EXIT_PAYLOAD_INVALID, .Failed, msg, allocator)
	}
	manifest_bytes, rerr := archive_read_all(&ar, 4 * 1024 * 1024, context.temp_allocator)
	if rerr != .None {
		msg := fmt.tprintf("cannot read install.json: %v", rerr)
		logf(&log, "ERROR: %s", msg)
		return fail_result(EXIT_PAYLOAD_INVALID, .Failed, msg, allocator)
	}
	manifest, merr := parse_install_manifest(manifest_bytes, allocator)
	if merr != .None {
		msg := fmt.tprintf("invalid install.json: %v", merr)
		logf(&log, "ERROR: %s", msg)
		return fail_result(EXIT_PAYLOAD_INVALID, .Failed, msg, allocator)
	}
	defer install_manifest_destroy(&manifest, allocator)

	installed := read_installed_state(manifest.app_id, allocator)
	defer installed_state_destroy(&installed, allocator)

	env := env_plan_dirs(opts, context.temp_allocator)
	plan := plan_install(manifest, installed, env, allocator)
	defer plan_destroy(&plan, allocator)

	logf(&log, "Plan: mode=%v version=%s (prev=%s) dir=%s", plan.mode, plan.new_version, plan.previous_version, plan.install_dir)
	if plan.inno_takeover {
		logf(&log, "Taking over the Inno Setup install in %s; its uninstaller is removed after the install succeeds", plan.install_dir)
	}
	if plan.machine_wide_copy {
		logf(&log, "NOTE: %s is installed for all users by Inno Setup in %s. Changing it needs administrator rights, so this installs a separate copy for the current user; remove the other copy from Settings > Apps.", manifest.name, installed.inno.machine_dir)
	}

	if plan.mode == .Downgrade_Refused {
		msg := fmt.tprintf("installed version %s is newer than %s", plan.previous_version, plan.new_version)
		logf(&log, "REFUSED: %s", msg)
		emit_progress(opts, Progress{state = .Already_Newer, message = msg})
		return fail_result(EXIT_DOWNGRADE_REFUSED, .Already_Newer, msg, allocator)
	}

	parent_dir := filepath.dir(plan.install_dir)
	base_name := filepath.base(plan.install_dir)
	partial_dir := win_join(parent_dir, fmt.tprintf(".%s.partial", base_name), allocator)
	defer delete(partial_dir, allocator)
	backup_dir := win_join(parent_dir, fmt.tprintf(".%s.backup", base_name), allocator)
	defer delete(backup_dir, allocator)

	remove_dir_tree(partial_dir)
	remove_dir_tree(backup_dir)
	if mkerr := os.make_directory_all(partial_dir); mkerr != nil {
		msg := fmt.tprintf("cannot create staging dir %s", partial_dir)
		logf(&log, "ERROR: %s", msg)
		return fail_result(EXIT_ERROR, .Failed, msg, allocator)
	}
	defer remove_dir_tree(partial_dir)

	// Step 1: Unpack App_File entries to .partial and verify sizes.
	total_bytes := u64(manifest.estimated_size_kb) * 1024
	bytes_done := u64(0)
	unpacked_rels := make([dynamic]string, 0, len(manifest.owned_files), allocator)
	defer {
		for s in unpacked_rels {
			delete(s, allocator)
		}
		delete(unpacked_rels)
	}

	copy_buf: [64 * 1024]u8
	for {
		entry, more, eerr := archive_next(&ar, context.temp_allocator)
		if eerr != .None {
			msg := fmt.tprintf("archive read error: %v", eerr)
			logf(&log, "ERROR: %s", msg)
			return fail_result(EXIT_PAYLOAD_INVALID, .Failed, msg, allocator)
		}
		if !more {
			break
		}
		if entry.kind != .App_File {
			if serr := archive_skip_data(&ar); serr != .None {
				msg := fmt.tprintf("archive skip error: %v", serr)
				logf(&log, "ERROR: %s", msg)
				return fail_result(EXIT_PAYLOAD_INVALID, .Failed, msg, allocator)
			}
			continue
		}
		rel_win := to_win_rel(entry.path, allocator)
		if !safe_relative_path(rel_win) {
			delete(rel_win, allocator)
			msg := fmt.tprintf("unsafe archive path: %s", entry.path)
			logf(&log, "ERROR: %s", msg)
			return fail_result(EXIT_PAYLOAD_INVALID, .Failed, msg, allocator)
		}
		dst_path := win_join(partial_dir, rel_win, context.temp_allocator)
		dst_parent := filepath.dir(dst_path)
		if len(dst_parent) > 0 {
			_ = os.make_directory_all(dst_parent)
		}
		out_f, oerr := os.open(dst_path, {.Write, .Create, .Trunc})
		if oerr != nil {
			delete(rel_win, allocator)
			msg := fmt.tprintf("cannot create %s", dst_path)
			logf(&log, "ERROR: %s", msg)
			return fail_result(EXIT_ERROR, .Failed, msg, allocator)
		}
		written := u64(0)
		for {
			n, derr := archive_read_data(&ar, copy_buf[:])
			if n > 0 {
				wn, werr := os.write(out_f, copy_buf[:n])
				if werr != nil || wn != n {
					os.close(out_f)
					delete(rel_win, allocator)
					msg := fmt.tprintf("write failed for %s", rel_win)
					logf(&log, "ERROR: %s", msg)
					return fail_result(EXIT_ERROR, .Failed, msg, allocator)
				}
				written += u64(n)
				bytes_done += u64(n)
				emit_progress(opts, Progress{
					state        = .Unpacking,
					bytes_done   = bytes_done,
					bytes_total  = max(total_bytes, bytes_done),
					files_done   = len(unpacked_rels),
					files_total  = len(manifest.owned_files),
					current_file = rel_win,
				})
			}
			if derr != .None {
				os.close(out_f)
				delete(rel_win, allocator)
				msg := fmt.tprintf("decompress failed for %s: %v", rel_win, derr)
				logf(&log, "ERROR: %s", msg)
				return fail_result(EXIT_PAYLOAD_INVALID, .Failed, msg, allocator)
			}
			if n == 0 {
				break
			}
		}
		os.close(out_f)
		if written != entry.size {
			delete(rel_win, allocator)
			msg := fmt.tprintf("size mismatch for %s: got %d, expected %d", entry.path, written, entry.size)
			logf(&log, "ERROR: %s", msg)
			return fail_result(EXIT_PAYLOAD_INVALID, .Failed, msg, allocator)
		}
		append(&unpacked_rels, rel_win)
	}
	logf(&log, "Unpacked %d files (%d bytes) to %s", len(unpacked_rels), bytes_done, partial_dir)

	// Step 2: Wait for --wait-pid if given.
	timeout_ms := opts.retry_timeout_ms > 0 ? opts.retry_timeout_ms : DEFAULT_RETRY_TIMEOUT_MS
	if opts.wait_pid != 0 {
		logf(&log, "Waiting for PID %d to exit...", opts.wait_pid)
		emit_progress(opts, Progress{state = .Waiting_For_App, message = "Waiting for application to close"})
		if !wait_for_pid(opts.wait_pid, timeout_ms) {
			msg := fmt.tprintf("process %d did not exit within %d ms", opts.wait_pid, timeout_ms)
			logf(&log, "ERROR: %s", msg)
			return fail_result(EXIT_APP_RUNNING, .Failed, msg, allocator)
		}
	}

	// Step 3 & 4: Move replaced files and obsolete files to .backup, move new files into install_dir.
	if mkerr := os.make_directory_all(plan.install_dir); mkerr != nil {
		msg := fmt.tprintf("cannot create install dir %s", plan.install_dir)
		logf(&log, "ERROR: %s", msg)
		return fail_result(EXIT_ERROR, .Failed, msg, allocator)
	}
	if mkerr := os.make_directory_all(backup_dir); mkerr != nil {
		msg := fmt.tprintf("cannot create backup dir %s", backup_dir)
		logf(&log, "ERROR: %s", msg)
		return fail_result(EXIT_ERROR, .Failed, msg, allocator)
	}

	backed_up := make([dynamic]string, 0, len(unpacked_rels), allocator)
	newly_added := make([dynamic]string, 0, len(unpacked_rels), allocator)
	defer {
		delete(backed_up)
		delete(newly_added)
	}

	rollback :: proc(install_dir, backup_dir: string, backed_up, newly_added: []string, opts: Apply_Options, log: ^Logger) {
		logf(log, "Rolling back installation...")
		emit_progress(opts, Progress{state = .Rolling_Back, message = "Rolling back changes"})
		for rel in newly_added {
			dst := win_join(install_dir, rel, context.temp_allocator)
			_ = os.remove(dst)
		}
		for rel in backed_up {
			bak := win_join(backup_dir, rel, context.temp_allocator)
			dst := win_join(install_dir, rel, context.temp_allocator)
			dst_parent := filepath.dir(dst)
			if len(dst_parent) > 0 {
				_ = os.make_directory_all(dst_parent)
			}
			_, _, _ = move_file_with_retry(bak, dst, 5000)
		}
		remove_dir_tree(backup_dir)
	}

	emit_progress(opts, Progress{state = .Installing, bytes_done = bytes_done, bytes_total = bytes_done, files_total = len(unpacked_rels)})
	for rel, idx in unpacked_rels {
		src := win_join(partial_dir, rel, context.temp_allocator)
		dst := win_join(plan.install_dir, rel, context.temp_allocator)
		dst_parent := filepath.dir(dst)
		if len(dst_parent) > 0 {
			_ = os.make_directory_all(dst_parent)
		}
		if os.exists(dst) {
			bak := win_join(backup_dir, rel, context.temp_allocator)
			bak_parent := filepath.dir(bak)
			if len(bak_parent) > 0 {
				_ = os.make_directory_all(bak_parent)
			}
			locked, ec, ok := move_file_with_retry(dst, bak, timeout_ms)
			if !ok {
				msg := locked \
					? fmt.tprintf("application is still running (locked file: %s)", rel) \
					: fmt.tprintf("failed to back up %s (win32 error %d)", rel, ec)
				logf(&log, "ERROR: %s", msg)
				rollback(plan.install_dir, backup_dir, backed_up[:], newly_added[:], opts, &log)
				return fail_result(locked ? EXIT_APP_RUNNING : EXIT_ERROR, .Failed, msg, allocator)
			}
			append(&backed_up, rel)
		} else {
			append(&newly_added, rel)
		}

		locked, ec, ok := move_file_with_retry(src, dst, timeout_ms)
		if !ok {
			msg := locked \
				? fmt.tprintf("application is still running (locked file: %s)", rel) \
				: fmt.tprintf("failed to install %s (win32 error %d)", rel, ec)
			logf(&log, "ERROR: %s", msg)
			rollback(plan.install_dir, backup_dir, backed_up[:], newly_added[:], opts, &log)
			return fail_result(locked ? EXIT_APP_RUNNING : EXIT_ERROR, .Failed, msg, allocator)
		}
		emit_progress(opts, Progress{
			state        = .Installing,
			bytes_done   = bytes_done,
			bytes_total  = bytes_done,
			files_done   = idx + 1,
			files_total  = len(unpacked_rels),
			current_file = rel,
		})
	}

	// Move obsolete owned files to .backup (deleted when .backup is cleaned up).
	for rel in plan.obsolete_files {
		dst := win_join(plan.install_dir, rel, context.temp_allocator)
		if !os.exists(dst) {
			continue
		}
		bak := win_join(backup_dir, rel, context.temp_allocator)
		bak_parent := filepath.dir(bak)
		if len(bak_parent) > 0 {
			_ = os.make_directory_all(bak_parent)
		}
		locked, ec, ok := move_file_with_retry(dst, bak, timeout_ms)
		if !ok {
			msg := locked \
				? fmt.tprintf("obsolete file is locked: %s", rel) \
				: fmt.tprintf("failed to remove obsolete file %s (win32 error %d)", rel, ec)
			logf(&log, "ERROR: %s", msg)
			rollback(plan.install_dir, backup_dir, backed_up[:], newly_added[:], opts, &log)
			return fail_result(locked ? EXIT_APP_RUNNING : EXIT_ERROR, .Failed, msg, allocator)
		}
		append(&backed_up, rel)
		logf(&log, "Removed file from the previous version: %s", rel)
	}

	// Step 5: Write registry and Start Menu shortcut.
	emit_progress(opts, Progress{state = .Updating_Registry, message = "Updating Windows registry"})
	if rerr_msg, rok := apply_reg_ops(plan.reg_ops); !rok {
		logf(&log, "ERROR: registry update failed: %s", rerr_msg)
		rollback(plan.install_dir, backup_dir, backed_up[:], newly_added[:], opts, &log)
		return fail_result(EXIT_ERROR, .Failed, rerr_msg, allocator)
	}
	if plan.notify_associations {
		notify_shell_associations()
	}

	emit_progress(opts, Progress{state = .Creating_Shortcut, message = "Creating Start Menu shortcut"})
	if serr_msg, sok := apply_shortcut(plan.shortcut); !sok {
		logf(&log, "ERROR: shortcut creation failed: %s", serr_msg)
		rollback(plan.install_dir, backup_dir, backed_up[:], newly_added[:], opts, &log)
		return fail_result(EXIT_ERROR, .Failed, serr_msg, allocator)
	}

	// Step 6: Clean up backup directory, then finish an Inno Setup takeover:
	// only now, with the new version in place, remove Inno's uninstaller and
	// its Apps & features entry. A failure here is logged, not fatal: the
	// app is installed and the Dagda entry is written.
	emit_progress(opts, Progress{state = .Cleaning_Up, message = "Cleaning up"})
	remove_dir_tree(backup_dir)
	for rel in plan.after_success_files {
		full := win_join(plan.install_dir, rel, context.temp_allocator)
		if _, ok := delete_file_with_retry(full, 2000); !ok {
			logf(&log, "WARNING: could not remove %s", full)
		} else {
			logf(&log, "Removed %s", rel)
		}
	}
	if len(plan.after_success_reg_ops) > 0 {
		if msg, ok := apply_reg_ops(plan.after_success_reg_ops); !ok {
			logf(&log, "WARNING: could not remove the Inno Setup uninstall entry: %s", msg)
		} else {
			logf(&log, "Removed the Inno Setup uninstall entry")
		}
	}

	installed_exe := win_join(plan.install_dir, manifest.executable, allocator)
	if opts.relaunch {
		logf(&log, "Relaunching %s", installed_exe)
		_ = start_detached_process(installed_exe, opts.relaunch_args, plan.install_dir)
	}

	logf(&log, "Install succeeded: %s", plan.install_dir)
	emit_progress(opts, Progress{state = .Done, bytes_done = bytes_done, bytes_total = bytes_done, files_done = len(unpacked_rels), files_total = len(unpacked_rels)})
	return Result{
		ok          = true,
		exit_code   = EXIT_OK,
		state       = .Done,
		install_dir = strings.clone(plan.install_dir, allocator),
		exe_path    = installed_exe,
	}
}

// relaunch_uninstaller_from_temp copies uninstall.exe to a private temporary
// directory and launches it with --uninstall-from <install_dir> and
// --uninstall-wait-pid <current_pid>, so the running copy does not lock the
// app folder being removed.
relaunch_uninstaller_from_temp :: proc(args: Stub_Args) -> (launched: bool, err_msg: string) {
	self_exe, err := os.get_executable_path(context.temp_allocator)
	if err != nil {
		return false, "cannot find running uninstaller path"
	}
	install_dir := filepath.dir(self_exe)
	temp_root, _ := os.lookup_env("TEMP", context.temp_allocator)
	if len(temp_root) == 0 {
		temp_root, _ = os.lookup_env("LOCALAPPDATA", context.temp_allocator)
	}
	pid := os.get_pid()
	tmp_dir := fmt.tprintf("%s\\dagda-uninstall-%d-%d", strings.trim_right(temp_root, "\\/"), pid, time.now()._nsec & 0xFFFF_FFFF)
	if mkerr := os.make_directory_all(tmp_dir); mkerr != nil {
		return false, "cannot create temp directory for uninstaller"
	}
	tmp_exe := win_join(tmp_dir, "uninstall.exe", context.temp_allocator)
	src_w := win32.utf8_to_wstring(self_exe, context.temp_allocator)
	dst_w := win32.utf8_to_wstring(tmp_exe, context.temp_allocator)
	if !win32.CopyFileW(src_w, dst_w, false) {
		return false, "cannot copy uninstaller to temp directory"
	}

	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)
	fmt.sbprintf(&b, "--uninstall --uninstall-from \"%s\" --uninstall-wait-pid %d", install_dir, pid)
	if args.silent {
		strings.write_string(&b, " --silent")
	}
	if args.wait_pid != 0 {
		fmt.sbprintf(&b, " --wait-pid %d", args.wait_pid)
	}
	if len(args.log_path) > 0 {
		fmt.sbprintf(&b, " --log \"%s\"", args.log_path)
	}
	if !start_detached_process(tmp_exe, strings.to_string(b)) {
		return false, "cannot launch temporary uninstaller"
	}
	return true, ""
}

// apply_uninstall removes only owned files listed in .dagda-installed-files /
// .dagda-install.json, removes registry keys and Start Menu shortcut, removes
// empty directories, and schedules the temporary uninstaller for deletion on
// reboot via MoveFileExW(MOVEFILE_DELAY_UNTIL_REBOOT).
apply_uninstall :: proc(install_dir: string, opts: Apply_Options, allocator := context.allocator) -> Result {
	log := logger_open(opts.log_path)
	defer logger_close(&log)
	logf(&log, "Dagda uninstaller starting for: %s", install_dir)

	timeout_ms := opts.retry_timeout_ms > 0 ? opts.retry_timeout_ms : DEFAULT_RETRY_TIMEOUT_MS
	if opts.wait_pid != 0 {
		_ = wait_for_pid(opts.wait_pid, timeout_ms)
	}

	manifest_path := win_join(install_dir, INSTALLED_MANIFEST_FILE, context.temp_allocator)
	manifest_bytes, rerr := os.read_entire_file(manifest_path, context.temp_allocator)
	if rerr != nil {
		msg := fmt.tprintf("cannot read %s", manifest_path)
		logf(&log, "ERROR: %s", msg)
		return fail_result(EXIT_ERROR, .Failed, msg, allocator)
	}
	manifest, merr := parse_install_manifest(manifest_bytes, allocator)
	if merr != .None {
		msg := fmt.tprintf("invalid %s: %v", manifest_path, merr)
		logf(&log, "ERROR: %s", msg)
		return fail_result(EXIT_ERROR, .Failed, msg, allocator)
	}
	defer install_manifest_destroy(&manifest, allocator)

	owned_lines: []string
	owned_path := win_join(install_dir, OWNED_FILES_LIST, context.temp_allocator)
	if owned_bytes, oerr := os.read_entire_file(owned_path, context.temp_allocator); oerr == nil {
		owned_lines = parse_owned_files_text(string(owned_bytes), allocator)
	}
	defer {
		for l in owned_lines {
			delete(l, allocator)
		}
		delete(owned_lines, allocator)
	}

	env := env_plan_dirs(opts, context.temp_allocator)
	plan := plan_uninstall(manifest, install_dir, owned_lines, env, allocator)
	defer plan_destroy(&plan, allocator)

	emit_progress(opts, Progress{state = .Uninstalling, files_total = len(plan.remove_files)})

	// Remove owned files only.
	parent_dirs := make([dynamic]string, 0, 8, context.temp_allocator)
	for rel, idx in plan.remove_files {
		full := win_join(plan.install_dir, rel, context.temp_allocator)
		locked, ok := delete_file_with_retry(full, timeout_ms)
		if !ok {
			msg := locked \
				? fmt.tprintf("file is locked by a running process: %s", rel) \
				: fmt.tprintf("failed to delete %s", rel)
			logf(&log, "ERROR: %s", msg)
			return fail_result(locked ? EXIT_APP_RUNNING : EXIT_ERROR, .Failed, msg, allocator)
		}
		if sep := strings.last_index_byte(rel, '\\'); sep > 0 {
			sub := rel[:sep]
			found := false
			for p in parent_dirs {
				if strings.equal_fold(p, sub) {
					found = true
					break
				}
			}
			if !found {
				append(&parent_dirs, sub)
			}
		}
		emit_progress(opts, Progress{state = .Uninstalling, files_done = idx + 1, files_total = len(plan.remove_files), current_file = rel})
	}

	// Remove empty subdirectories (deepest first; RemoveDirectoryW only removes empty dirs).
	// Sort by length descending (simple selection pass).
	for i in 0 ..< len(parent_dirs) {
		best := i
		for j in i + 1 ..< len(parent_dirs) {
			if len(parent_dirs[j]) > len(parent_dirs[best]) {
				best = j
			}
		}
		if best != i {
			parent_dirs[i], parent_dirs[best] = parent_dirs[best], parent_dirs[i]
		}
	}
	for sub in parent_dirs {
		cur := sub
		for len(cur) > 0 {
			full := win_join(plan.install_dir, cur, context.temp_allocator)
			_ = win32.RemoveDirectoryW(win32.utf8_to_wstring(full, context.temp_allocator))
			if sep := strings.last_index_byte(cur, '\\'); sep > 0 {
				cur = cur[:sep]
			} else {
				break
			}
		}
	}
	// Remove install_dir itself ONLY if empty.
	_ = win32.RemoveDirectoryW(win32.utf8_to_wstring(plan.install_dir, context.temp_allocator))

	// Remove registry entries and shortcut.
	if rerr_msg, rok := apply_reg_ops(plan.reg_ops); !rok {
		logf(&log, "ERROR: registry cleanup failed: %s", rerr_msg)
		return fail_result(EXIT_ERROR, .Failed, rerr_msg, allocator)
	}
	if plan.notify_associations {
		notify_shell_associations()
	}
	_, _ = apply_shortcut(plan.shortcut)

	// Schedule this temporary uninstaller executable and its temp directory for
	// deletion on next reboot.
	if self_exe, serr := os.get_executable_path(context.temp_allocator); serr == nil {
		self_dir := filepath.dir(self_exe)
		_ = win32.MoveFileExW(win32.utf8_to_wstring(self_exe, context.temp_allocator), nil, win32.MOVEFILE_DELAY_UNTIL_REBOOT)
		if len(self_dir) > 0 {
			_ = win32.MoveFileExW(win32.utf8_to_wstring(self_dir, context.temp_allocator), nil, win32.MOVEFILE_DELAY_UNTIL_REBOOT)
		}
	}

	logf(&log, "Uninstall succeeded: %s", plan.install_dir)
	emit_progress(opts, Progress{state = .Done, files_done = len(plan.remove_files), files_total = len(plan.remove_files)})
	return Result{
		ok          = true,
		exit_code   = EXIT_OK,
		state       = .Done,
		install_dir = strings.clone(plan.install_dir, allocator),
	}
}

// finish_update_dir empties the update download folder setup.exe runs from
// (setup.exe --cleanup-dir, #428) and writes UPDATE_DONE_MARKER, so the next
// update check removes the folder and this setup.exe once it has exited. It
// acts only on the folder that holds self_exe, so the flag cannot point the
// installer at any other folder.
finish_update_dir :: proc(dir, self_exe: string) -> bool {
	clean_dir := strings.trim_right(dir, "\\/")
	if len(clean_dir) == 0 || !strings.equal_fold(clean_dir, strings.trim_right(filepath.dir(self_exe), "\\/")) {
		return false
	}
	entries, err := os.read_all_directory_by_path(clean_dir, context.temp_allocator)
	if err != nil {
		return false
	}
	for e in entries {
		if strings.equal_fold(e.fullpath, self_exe) {
			continue
		}
		_ = os.remove_all(e.fullpath)
	}
	marker := win_join(clean_dir, UPDATE_DONE_MARKER, context.temp_allocator)
	_ = os.write_entire_file(marker, transmute([]u8)string("done\n"))
	return true
}
