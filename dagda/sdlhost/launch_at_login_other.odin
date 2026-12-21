#+build !linux
#+build !darwin
#+build !windows
package sdlhost

@(private = "package")
launch_at_login_platform :: proc(cfg: Launch_At_Login_Config) -> Launch_At_Login {
	_ = cfg
	return .Unavailable
}

@(private = "package")
set_launch_at_login_platform :: proc(cfg: Launch_At_Login_Config, enabled: bool, args: []string) -> bool {
	_ = cfg
	_ = enabled
	_ = args
	return false
}
