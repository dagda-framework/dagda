#+build !darwin
#+build !linux
#+build !windows
package update

@(private)
detect_install_path :: proc(allocator := context.allocator) -> (path: string, why: string, ok: bool) {
	return "", "updates are not supported on this platform", false
}

@(private)
platform_install :: proc(u: ^Updater, artifact, target, version: string, relaunch: bool) -> Install_Result {
	return {err = .Not_Installable, detail = "updates are not supported on this platform"}
}
