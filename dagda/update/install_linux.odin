#+build linux
package update

import "core:os"
import "core:strings"

// detect_install_path is the running AppImage: the AppImage runtime sets
// $APPIMAGE to its absolute path. A copy installed from the tarball (or run
// from a build tree) has no $APPIMAGE and cannot update itself.
@(private)
detect_install_path :: proc(allocator := context.allocator) -> (path: string, why: string, ok: bool) {
	p, found := os.lookup_env("APPIMAGE", allocator)
	if !found || len(p) == 0 || !os.is_absolute_path(p) {
		return "", "the app is not running as an AppImage; install the new version from its package", false
	}
	return p, "", true
}

// platform_install (Linux): copy the new AppImage beside the old one, make
// it executable, and rename it over the old one (atomic on one file system).
// The running AppImage keeps its mounted image until it exits.
@(private)
platform_install :: proc(u: ^Updater, artifact, target, version: string, relaunch: bool) -> Install_Result {
	if !os.is_file(target) {
		return {err = .Not_Installable, detail = "the install path is not a file"}
	}
	if !is_elf(artifact) {
		return {err = .Install_Failed, detail = "the update is not an executable AppImage"}
	}
	stage, ok := staging_dir(target)
	if !ok {
		return {err = .Not_Installable, detail = "cannot write beside the installed AppImage (check its folder's permissions)"}
	}
	defer os.remove_all(stage)
	staged := strings.concatenate({stage, "/", os.base(target)}, context.temp_allocator)
	if os.copy_file(staged, artifact) != nil {
		return {err = .Install_Failed, detail = "cannot copy the update beside the installed AppImage"}
	}
	if os.chmod(staged, {.Read_User, .Write_User, .Execute_User, .Read_Group, .Execute_Group, .Read_Other, .Execute_Other}) != nil {
		return {err = .Install_Failed, detail = "cannot make the update executable"}
	}
	if os.rename(staged, target) != nil {
		return {err = .Install_Failed, detail = "cannot move the update into place (check the folder's permissions)"}
	}
	if relaunch && !spawn_relaunch(target, relaunch_argv(u)) {
		return {err = .Install_Failed, detail = "installed, but cannot start the relaunch helper; restart the app"}
	}
	return {}
}

@(private)
is_elf :: proc(path: string) -> bool {
	f, err := os.open(path)
	if err != nil {
		return false
	}
	defer os.close(f)
	magic: [4]u8
	n, _ := os.read(f, magic[:])
	return n == 4 && magic == {0x7f, 'E', 'L', 'F'}
}
