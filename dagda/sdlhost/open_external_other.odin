#+build !darwin
#+build !windows
#+build !linux
package sdlhost

// No system opener on this target (#433): every request reports failure.

@(private = "package")
platform_open_url :: proc(url: string) -> bool { return false }

@(private = "package")
platform_open_path :: proc(path: string) -> bool { return false }

@(private = "package")
platform_reveal :: proc(path: string) -> bool { return false }
