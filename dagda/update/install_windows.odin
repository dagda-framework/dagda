#+build windows
package update

import "core:os"
import "core:strings"

// The installer list a Dagda setup.exe writes beside the installed
// executable (dagda/installer). Its presence is how a copy installed by
// setup.exe differs from a portable unzipped one.
@(private)
INSTALLED_FILES_LIST :: ".dagda-installed-files"

@(private)
detect_install_path :: proc(allocator := context.allocator) -> (path: string, why: string, ok: bool) {
	exe, err := os.get_executable_path(allocator)
	if err != nil {
		return "", "cannot find the running executable", false
	}
	return exe, "", true
}

// platform_install (Windows): an installed copy cannot replace its own
// running executable, so the installer runs after this process exits. The
// update must be a Dagda setup.exe, started directly with --wait-pid; it
// starts whether or not relaunch is set, and only the final start of the app
// depends on it. A Dagda setup.exe also takes over an Inno Setup install of
// the same app (#428), so an app first installed with Inno updates the same
// way.
@(private)
platform_install :: proc(u: ^Updater, artifact, target, version: string, relaunch: bool) -> Install_Result {
	dir := os.dir(target)
	list := strings.concatenate({dir, "\\", INSTALLED_FILES_LIST}, context.temp_allocator)
	if !os.is_file(list) {
		return {err = .Not_Installable, detail = "this copy was not installed by its installer (a portable copy); download the new version"}
	}
	work_dir := ""
	if u.work_dir_owned {
		work_dir = u.work_dir
	}
	switch windows_artifact_kind(artifact) {
	case .Not_PE:
		return {err = .Install_Failed, detail = "the update is not a Windows installer"}
	case .Other_PE:
		return {err = .Install_Failed, detail = "the update is not a Dagda setup.exe (build it with dagda-package.py windows)"}
	case .Dagda_Setup:
	}
	return install_dagda_setup(artifact, target, work_dir, relaunch, relaunch_argv(u))
}

// install_dagda_setup starts a Dagda setup.exe with no shell in between:
// --silent installs without a window, --wait-pid waits for this process to
// exit, --relaunch starts the installed app (with relaunch_argv, quoted by
// --relaunch-args), and --cleanup-dir empties the
// download folder (a temporary one only; the next check removes the rest).
// The log goes to %TEMP%\<app>-update.log. It runs from the app's folder, so
// neither it nor the relaunched app holds the download folder open.
@(private)
install_dagda_setup :: proc(artifact, target, work_dir: string, relaunch: bool, relaunch_args: []string) -> Install_Result {
	argv := make([dynamic]string, context.temp_allocator)
	append(&argv, artifact, "--silent", "--wait-pid", i64_text(i64(os.get_pid()), context.temp_allocator))
	if relaunch {
		append(&argv, "--relaunch")
		if len(relaunch_args) > 0 {
			append(&argv, "--relaunch-args", windows_command_line(relaunch_args, context.temp_allocator))
		}
	}
	if len(work_dir) > 0 {
		append(&argv, "--cleanup-dir", work_dir)
	}
	if tmp, terr := os.temp_directory(context.temp_allocator); terr == nil {
		stem := os.stem(target)
		log := strings.concatenate({tmp, "\\", stem, "-update.log"}, context.temp_allocator)
		append(&argv, "--log", log)
	}
	_, err := os.process_start({command = argv[:], working_dir = os.dir(target)})
	if err != nil {
		return {err = .Install_Failed, detail = "cannot start the installer"}
	}
	return {keep_download_dir = true}
}

