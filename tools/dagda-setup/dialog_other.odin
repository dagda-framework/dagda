#+build !windows
package main

// The stub only runs on Windows; these keep it building elsewhere for tests.

confirm :: proc(title, text: string) -> bool {
	_, _ = title, text
	return true
}

inform :: proc(title, text: string, is_error := false) {
	_, _, _ = title, text, is_error
}
