#+build !darwin
package sdlhost

// Non-macOS no-op stubs for Apple Event URL delivery (#350).
// On Windows and Linux, open-URL events arrive via command-line arguments
// at launch and through the per-user single-instance forwarding channel.

@(private = "package")
darwin_url_install :: proc(enabled: bool) {
	_ = enabled
}

@(private = "package")
darwin_url_set_wake :: proc(event_type: u32) {
	_ = event_type
}

@(private = "package")
darwin_url_uninstall :: proc() {}

@(private = "package")
darwin_url_has_pending :: proc() -> bool {
	return false
}

@(private = "package")
darwin_url_drain :: proc(out: ^[dynamic]string) -> bool {
	_ = out
	return false
}
