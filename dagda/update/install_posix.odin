#+build darwin, linux
package update

import "core:os"
import "core:strings"

// RELAUNCH_SCRIPT waits for the old process to exit, then replaces itself
// with the new version. Arguments: <pid> <executable> <args...>, passed as
// separate argv entries so nothing is parsed by the shell.
@(private)
RELAUNCH_SCRIPT :: `pid=$1; shift; while kill -0 "$pid" 2>/dev/null; do sleep 0.1; done; exec "$@"`

// spawn_relaunch starts the helper that relaunches exe with args once this
// process has exited. It inherits stdout and stderr, so the new version logs
// where the old one did.
@(private)
spawn_relaunch :: proc(exe: string, args: []string) -> bool {
	argv := make([dynamic]string, 0, 5 + len(args), context.temp_allocator)
	append(&argv, "/bin/sh", "-c", RELAUNCH_SCRIPT, "dagda-relaunch", i64_text(i64(os.get_pid()), context.temp_allocator), exe)
	append(&argv, ..args)
	_, err := os.process_start({command = argv[:], stdout = os.stdout, stderr = os.stderr})
	return err == nil
}

// run_quiet runs a tool to completion and reports whether it exited 0, with
// its first output line for a detail.
@(private)
run_quiet :: proc(argv: []string) -> (ok: bool, output: string) {
	state, out, errb, err := os.process_exec({command = argv}, context.temp_allocator)
	if err != nil {
		return false, "cannot run the tool"
	}
	text := strings.trim_space(string(out))
	if len(text) == 0 {
		text = strings.trim_space(string(errb))
	}
	return state.exited && state.exit_code == 0, text
}

// staging_dir makes a private directory beside target, on the same file
// system, so the final rename is atomic.
@(private)
staging_dir :: proc(target: string) -> (string, bool) {
	parent := os.dir(target)
	dir, err := os.make_directory_temp(parent, ".dagda-update-*", context.temp_allocator)
	if err != nil {
		return "", false
	}
	_ = os.chmod(dir, {.Read_User, .Write_User, .Execute_User})
	return dir, true
}
