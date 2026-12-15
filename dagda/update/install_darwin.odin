#+build darwin
package update

import "core:c"
import "core:os"
import "core:strings"

foreign import libc "system:System"

@(private)
RENAME_SWAP :: 0x00000002

@(private)
foreign libc {
	// Atomically exchanges two paths on the same volume (macOS 10.12+).
	renamex_np :: proc "c" (from, to: cstring, flags: c.uint) -> c.int ---
}

// detect_install_path finds the running .app bundle from the executable
// path (<Name>.app/Contents/MacOS/<exe>).
@(private)
detect_install_path :: proc(allocator := context.allocator) -> (path: string, why: string, ok: bool) {
	exe, err := os.get_executable_path(allocator)
	if err != nil {
		return "", "cannot find the running executable", false
	}
	return bundle_of_executable(exe)
}

// bundle_of_executable returns the .app bundle that holds exe.
bundle_of_executable :: proc(exe: string) -> (path: string, why: string, ok: bool) {
	macos_dir := os.dir(exe)
	contents := os.dir(macos_dir)
	bundle := os.dir(contents)
	if os.base(macos_dir) != "MacOS" || os.base(contents) != "Contents" || !strings.has_suffix(bundle, ".app") {
		return "", "the app is not running from an .app bundle", false
	}
	if strings.contains(bundle, "/AppTranslocation/") {
		return "", "macOS is running the app from a quarantine copy; move it to Applications and open it again", false
	}
	return bundle, "", true
}

// platform_install (macOS): unzip the new bundle beside the installed one,
// check its identifier, version and code signature, and swap the two
// directories in one atomic rename. The running process keeps its mapped
// executable and libraries; relaunch starts the new bundle's executable.
@(private)
platform_install :: proc(u: ^Updater, artifact, target, version: string, relaunch: bool) -> Install_Result {
	if !strings.has_suffix(target, ".app") || !os.is_dir(target) {
		return {err = .Not_Installable, detail = "the install path is not an .app bundle"}
	}
	stage, ok := staging_dir(target)
	if !ok {
		return {err = .Not_Installable, detail = "cannot write beside the installed app (check its folder's permissions)"}
	}
	defer os.remove_all(stage)
	if ok_ditto, out := run_quiet({"/usr/bin/ditto", "-x", "-k", artifact, stage}); !ok_ditto {
		return {err = .Install_Failed, detail = len(out) > 0 ? out : "cannot unpack the update"}
	}
	entries, rerr := os.read_directory_by_path(stage, -1, context.temp_allocator)
	if rerr != nil || len(entries) != 1 || !strings.has_suffix(entries[0].name, ".app") {
		return {err = .Install_Failed, detail = "the update does not hold exactly one .app bundle"}
	}
	new_app := strings.concatenate({stage, "/", entries[0].name}, context.temp_allocator)
	plist := strings.concatenate({new_app, "/Contents/Info.plist"}, context.temp_allocator)
	if ok_id, id := run_quiet({"/usr/bin/plutil", "-extract", "CFBundleIdentifier", "raw", "-o", "-", plist}); !ok_id || id != u.config.app_id {
		return {err = .Install_Failed, detail = "the update's bundle identifier differs from this app's"}
	}
	if ok_v, v := run_quiet({"/usr/bin/plutil", "-extract", "CFBundleShortVersionString", "raw", "-o", "-", plist}); !ok_v || v != version {
		return {err = .Install_Failed, detail = "the update's bundle version differs from the manifest"}
	}
	if ok_sig, out := run_quiet({"/usr/bin/codesign", "--verify", "--deep", "--strict", new_app}); !ok_sig {
		return {err = .Install_Failed, detail = len(out) > 0 ? out : "the update's code signature does not verify"}
	}
	exe_name := ""
	if ok_exe, name := run_quiet({"/usr/bin/plutil", "-extract", "CFBundleExecutable", "raw", "-o", "-", plist}); ok_exe {
		exe_name = name
	}
	if len(exe_name) == 0 || strings.contains_any(exe_name, "/\\") {
		return {err = .Install_Failed, detail = "the update's bundle names no executable"}
	}
	from := strings.clone_to_cstring(new_app, context.temp_allocator)
	to := strings.clone_to_cstring(target, context.temp_allocator)
	if renamex_np(from, to, RENAME_SWAP) != 0 {
		return {err = .Install_Failed, detail = "cannot swap the new bundle into place (check the folder's permissions)"}
	}
	// The old bundle now sits in the staging directory, removed by the defer.
	if relaunch {
		exe := strings.concatenate({target, "/Contents/MacOS/", exe_name}, context.temp_allocator)
		if !spawn_relaunch(exe, relaunch_argv(u)) {
			return {err = .Install_Failed, detail = "installed, but cannot start the relaunch helper; restart the app"}
		}
	}
	return {}
}
