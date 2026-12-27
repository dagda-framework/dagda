package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "dagda:dagda/installer"

// Dagda Windows installer/uninstaller stub (setup.exe / uninstall.exe).
// Zero SDL dependencies: imports only core:* and dagda/installer so it runs
// on a clean Windows machine with nothing installed.
//
// setup.exe without --silent unpacks the installer window (UI_Runtime
// entries: dagda-setup-ui.exe with its own SDL3 and FreeType) to a temp
// folder, runs it with --payload <this exe>, and returns its exit code. With
// --silent, or when the payload has no window, it installs directly.
//
// uninstall.exe without --silent asks first and reports the result in native
// message boxes.

UI_EXE :: "dagda-setup-ui.exe"

run :: proc() -> int {
	args, err_msg, ok := installer.parse_stub_args(os.args[1:])
	if !ok {
		fmt.eprintln("dagda-setup:", err_msg)
		return installer.EXIT_BAD_ARGS
	}

	self_exe, exe_err := os.get_executable_path(context.allocator)
	if exe_err != nil {
		fmt.eprintln("dagda-setup: cannot determine executable path")
		return installer.EXIT_ERROR
	}
	defer delete(self_exe)

	is_uninstall := args.uninstall || strings.equal_fold(filepath.base(self_exe), "uninstall.exe")
	if is_uninstall {
		return run_uninstall(args, self_exe)
	}

	if !args.silent {
		if code, ran := run_window(args, self_exe); ran {
			return code
		}
	}

	opts := installer.Apply_Options{
		install_dir_override = args.dir,
		allow_downgrade      = args.allow_downgrade,
		wait_pid             = args.wait_pid,
		relaunch             = args.relaunch,
		log_path             = args.log_path,
		relaunch_args        = args.relaunch_args,
	}
	res := installer.apply_install(self_exe, opts)
	defer installer.result_destroy(&res)
	if !res.ok && len(res.error_message) > 0 {
		fmt.eprintln("dagda-setup:", res.error_message)
	}
	// dagda/update runs this from its download folder (#428). Empty it now;
	// the next update check removes the folder once this process has exited.
	if len(args.cleanup_dir) > 0 {
		_ = installer.finish_update_dir(args.cleanup_dir, self_exe)
	}
	return res.exit_code
}

// run_window unpacks and runs the installer window. ran is false when the
// payload carries no window or it cannot be started; the caller then
// installs silently, so a broken window never blocks an install.
run_window :: proc(args: installer.Stub_Args, self_exe: string) -> (code: int, ran: bool) {
	if installer.count_ui_runtime(self_exe) == 0 {
		return 0, false
	}
	tmp, terr := os.make_directory_temp("", "dagda-setup-*", context.allocator)
	if terr != nil {
		fmt.eprintln("dagda-setup: cannot create a temp folder for the installer window")
		return 0, false
	}
	defer {
		_ = os.remove_all(tmp)
		delete(tmp)
	}
	if _, msg, ok := installer.extract_ui_runtime(self_exe, tmp); !ok {
		fmt.eprintln("dagda-setup:", msg)
		return 0, false
	}
	ui_exe, _ := filepath.join({tmp, UI_EXE}, context.temp_allocator)
	if !os.exists(ui_exe) {
		return 0, false
	}

	cmd := make([dynamic]string, context.temp_allocator)
	append(&cmd, ui_exe, "--payload", self_exe)
	if len(args.dir) > 0 {
		append(&cmd, "--dir", args.dir)
	}
	if len(args.log_path) > 0 {
		append(&cmd, "--log", args.log_path)
	}
	if args.allow_downgrade {
		append(&cmd, "--allow-downgrade")
	}
	if args.wait_pid != 0 {
		append(&cmd, "--wait-pid", fmt.tprintf("%d", args.wait_pid))
	}
	p, perr := os.process_start({command = cmd[:], working_dir = tmp})
	if perr != nil {
		fmt.eprintln("dagda-setup: cannot start the installer window")
		return 0, false
	}
	state, werr := os.process_wait(p)
	if werr != nil {
		return installer.EXIT_ERROR, true
	}
	return state.exit_code, true
}

run_uninstall :: proc(args: installer.Stub_Args, self_exe: string) -> int {
	name := installed_app_name(len(args.uninstall_from) > 0 ? args.uninstall_from : filepath.dir(self_exe))
	defer delete(name)
	title := fmt.tprintf("Uninstall %s", name)

	if len(args.uninstall_from) == 0 {
		if !args.silent && !confirm(title, fmt.tprintf("Remove %s from this computer?\n\nYour own files and settings are kept.", name)) {
			return installer.EXIT_OK
		}
		launched, launch_err := installer.relaunch_uninstaller_from_temp(args)
		if !launched {
			fmt.eprintln("dagda-setup:", launch_err)
			if !args.silent {
				inform(title, fmt.tprintf("%s could not be removed: %s", name, launch_err), true)
			}
			return installer.EXIT_ERROR
		}
		return installer.EXIT_OK
	}

	// We are the temporary copy; wait for the original uninstall.exe (and
	// optional --wait-pid) before removing the app folder.
	wait_pid := args.uninstall_wait_pid
	if wait_pid == 0 {
		wait_pid = args.wait_pid
	}
	opts := installer.Apply_Options{
		wait_pid = wait_pid,
		log_path = args.log_path,
	}
	res := installer.apply_uninstall(args.uninstall_from, opts)
	defer installer.result_destroy(&res)
	if !res.ok && len(res.error_message) > 0 {
		fmt.eprintln("dagda-setup:", res.error_message)
	}
	if !args.silent {
		if res.ok {
			inform(title, fmt.tprintf("%s was removed.", name))
		} else if res.exit_code == installer.EXIT_APP_RUNNING {
			inform(title, fmt.tprintf("%s is still open. Close it, then uninstall again.", name), true)
		} else {
			inform(title, fmt.tprintf("%s could not be removed: %s", name, res.error_message), true)
		}
	}
	return res.exit_code
}

// installed_app_name reads the display name from .dagda-install.json in the
// install folder, falling back to "this app".
installed_app_name :: proc(install_dir: string) -> string {
	path, _ := filepath.join({install_dir, ".dagda-install.json"}, context.temp_allocator)
	if data, err := os.read_entire_file(path, context.temp_allocator); err == nil {
		if m, merr := installer.parse_install_manifest(data, context.allocator); merr == .None {
			defer installer.install_manifest_destroy(&m)
			if len(m.name) > 0 {
				return strings.clone(m.name)
			}
		}
	}
	return strings.clone("this app")
}

main :: proc() {
	os.exit(run())
}
