#+build !windows
package installer

import "core:strings"

// On non-Windows hosts, planning and payload/archive inspection are available
// and unit-tested, while Windows-specific apply operations return an error.

apply_install :: proc(exe_path: string, opts: Apply_Options, allocator := context.allocator) -> Result {
	_, _ = exe_path, opts
	return Result{
		ok            = false,
		exit_code     = EXIT_ERROR,
		state         = .Failed,
		error_message = strings.clone("Windows installer apply is only supported on Windows", allocator),
	}
}

apply_uninstall :: proc(install_dir: string, opts: Apply_Options, allocator := context.allocator) -> Result {
	_, _ = install_dir, opts
	return Result{
		ok            = false,
		exit_code     = EXIT_ERROR,
		state         = .Failed,
		error_message = strings.clone("Windows uninstaller apply is only supported on Windows", allocator),
	}
}

relaunch_uninstaller_from_temp :: proc(args: Stub_Args) -> (launched: bool, err_msg: string) {
	_ = args
	return false, "Windows uninstaller is only supported on Windows"
}

// No HKCU off Windows: nothing is ever installed.
read_installed_state :: proc(app_id: string, allocator := context.allocator) -> Installed_State {
	_, _ = app_id, allocator
	return {}
}

installed_state_destroy :: proc(s: ^Installed_State, allocator := context.allocator) {
	_ = allocator
	s^ = {}
}

// Off Windows there is no Authenticode trust store to ask.
signature_trusted :: proc(path: string) -> bool {
	_ = path
	return false
}

finish_update_dir :: proc(dir, self_exe: string) -> bool {
	_, _ = dir, self_exe
	return false
}
