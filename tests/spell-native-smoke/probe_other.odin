#+build !darwin
package main

// Only macOS has an app-wide checker whose language could change.
language_probe_begin :: proc() -> bool { return true }
language_probe_unchanged :: proc() -> bool { return true }
language_probe_end :: proc() {}
