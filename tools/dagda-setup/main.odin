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
// In phase 1 (#426), both interactive and --silent runs execute silently.
// Phase 2 (#427) will unpack the UI runtime from Entry_Kind.UI_Runtime entries
// when run without --silent.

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
		if len(args.uninstall_from) == 0 {
			launched, launch_err := installer.relaunch_uninstaller_from_temp(args)
			if !launched {
				fmt.eprintln("dagda-setup:", launch_err)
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
		return res.exit_code
	}

	opts := installer.Apply_Options{
		install_dir_override = args.dir,
		allow_downgrade      = args.allow_downgrade,
		wait_pid             = args.wait_pid,
		relaunch             = args.relaunch,
		log_path             = args.log_path,
	}
	res := installer.apply_install(self_exe, opts)
	defer installer.result_destroy(&res)
	if !res.ok && len(res.error_message) > 0 {
		fmt.eprintln("dagda-setup:", res.error_message)
	}
	return res.exit_code
}

main :: proc() {
	os.exit(run())
}
