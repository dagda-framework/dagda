#+build windows
package update

import "core:os"
import "core:strings"

// The installer list the packager's Inno Setup script writes beside the
// installed executable (scripts/dagda_package/windows.py). Its presence is
// how a copy installed by setup.exe differs from a portable unzipped one.
@(private)
INSTALLED_FILES_LIST :: ".dagda-installed-files"

// HELPER_SCRIPT runs after the app exits: it waits for the old process, runs
// the installer silently (Inno Setup reuses the previous install folder,
// found by the app's windows.app_id), removes the download folder and, when
// asked, starts the installed app. Every value arrives in an environment
// variable, so nothing is parsed as PowerShell code.
@(private)
HELPER_SCRIPT :: "$ErrorActionPreference='Continue'; " +
	"try { Wait-Process -Id ([int]$env:DAGDA_UPDATE_PID) -ErrorAction SilentlyContinue } catch {}; " +
	"$p = Start-Process -FilePath $env:DAGDA_UPDATE_INSTALLER -ArgumentList '/VERYSILENT','/SUPPRESSMSGBOXES','/NORESTART' -Wait -PassThru; " +
	"if ($env:DAGDA_UPDATE_DIR) { Remove-Item -LiteralPath $env:DAGDA_UPDATE_DIR -Recurse -Force -ErrorAction SilentlyContinue }; " +
	"if ($env:DAGDA_UPDATE_RELAUNCH -eq '1' -and $p.ExitCode -eq 0) { Start-Process -FilePath $env:DAGDA_UPDATE_EXE }"

@(private)
detect_install_path :: proc(allocator := context.allocator) -> (path: string, why: string, ok: bool) {
	exe, err := os.get_executable_path(allocator)
	if err != nil {
		return "", "cannot find the running executable", false
	}
	return exe, "", true
}

// platform_install (Windows): an installed copy cannot replace its own
// running executable, so the installer runs from a helper after this
// process exits. The helper starts whether or not relaunch is set; only the
// final start of the app depends on it.
@(private)
platform_install :: proc(u: ^Updater, artifact, target, version: string, relaunch: bool) -> Install_Result {
	dir := os.dir(target)
	list := strings.concatenate({dir, "\\", INSTALLED_FILES_LIST}, context.temp_allocator)
	if !os.is_file(list) {
		return {err = .Not_Installable, detail = "this copy was not installed by its installer (a portable copy); download the new version"}
	}
	if !is_pe(artifact) {
		return {err = .Install_Failed, detail = "the update is not a Windows installer"}
	}
	root, _ := os.lookup_env("SystemRoot", context.temp_allocator)
	if len(root) == 0 {
		root = "C:\\Windows"
	}
	ps := strings.concatenate({root, "\\System32\\WindowsPowerShell\\v1.0\\powershell.exe"}, context.temp_allocator)
	work_dir := ""
	if u.work_dir_owned {
		work_dir = u.work_dir
	}
	env := environ_with(context.temp_allocator, {
		strings.concatenate({"DAGDA_UPDATE_PID=", i64_text(i64(os.get_pid()), context.temp_allocator)}, context.temp_allocator),
		strings.concatenate({"DAGDA_UPDATE_INSTALLER=", artifact}, context.temp_allocator),
		strings.concatenate({"DAGDA_UPDATE_EXE=", target}, context.temp_allocator),
		strings.concatenate({"DAGDA_UPDATE_DIR=", work_dir}, context.temp_allocator),
		strings.concatenate({"DAGDA_UPDATE_RELAUNCH=", relaunch ? "1" : "0"}, context.temp_allocator),
	})
	argv := []string{ps, "-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-ExecutionPolicy", "Bypass", "-Command", HELPER_SCRIPT}
	if _, err := os.process_start({command = argv, env = env}); err != nil {
		return {err = .Install_Failed, detail = "cannot start the installer helper"}
	}
	return {keep_download_dir = true}
}

@(private)
is_pe :: proc(path: string) -> bool {
	f, err := os.open(path)
	if err != nil {
		return false
	}
	defer os.close(f)
	magic: [2]u8
	n, _ := os.read(f, magic[:])
	return n == 2 && magic == {'M', 'Z'}
}
