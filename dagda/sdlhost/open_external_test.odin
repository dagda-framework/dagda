#+test
package sdlhost

import "core:os"
import "core:path/filepath"
import "core:testing"

@(test)
open_url_allowed_default_schemes :: proc(t: ^testing.T) {
	testing.expect(t, open_url_allowed("https://example.com/a?b=c;d='e'#f"))
	testing.expect(t, open_url_allowed("HTTP://example.com"))
	testing.expect(t, open_url_allowed("mailto:someone@example.com"))
	testing.expect(t, open_url_allowed("https://example.com/caf%C3%A9"))
	testing.expect(t, open_url_allowed("https://example.com/café"))

	testing.expect(t, !open_url_allowed(""))
	testing.expect(t, !open_url_allowed("https:"))
	testing.expect(t, !open_url_allowed("file:///etc/passwd"))
	testing.expect(t, !open_url_allowed("javascript:alert(1)"))
	testing.expect(t, !open_url_allowed("ms-msdt:/id PCWDiagnostic"))
	testing.expect(t, !open_url_allowed("search-ms:query=x"))
	testing.expect(t, !open_url_allowed("C:\\Windows\\notepad.exe"))
	testing.expect(t, !open_url_allowed("/usr/bin/env"))
	testing.expect(t, !open_url_allowed("https://exa mple.com"))
	testing.expect(t, !open_url_allowed("https://example.com/\n"))
	testing.expect(t, !open_url_allowed("https://example.com/\x00x"))
	testing.expect(t, !open_url_allowed("https://example.com/\x7f"))
	testing.expect(t, !open_url_allowed("https://example.com/\xff"))
}

@(test)
open_url_allowed_custom_schemes :: proc(t: ^testing.T) {
	schemes := []string{"zoommtg", "https"}
	testing.expect(t, open_url_allowed("zoommtg://zoom.us/join?confno=1", schemes))
	testing.expect(t, open_url_allowed("ZoomMtg://zoom.us/join", schemes))
	testing.expect(t, open_url_allowed("https://example.com", schemes))
	// A custom list replaces the default one.
	testing.expect(t, !open_url_allowed("mailto:someone@example.com", schemes))
	testing.expect(t, !open_url_allowed("http://example.com", schemes))
	// An empty list is the default list.
	testing.expect(t, open_url_allowed("https://example.com", []string{}))
}

@(test)
open_path_valid_checks :: proc(t: ^testing.T) {
	exe := os.args[0]
	abs, err := filepath.abs(exe, context.temp_allocator)
	testing.expect(t, err == nil)
	testing.expect(t, open_path_valid(abs))
	testing.expect(t, open_path_valid(filepath.dir(abs)))

	testing.expect(t, !open_path_valid(""))
	testing.expect(t, !open_path_valid("relative/file.txt"))
	missing, _ := filepath.join({filepath.dir(abs), "no such file ; here.txt"}, context.temp_allocator)
	testing.expect(t, !open_path_valid(missing))
	with_newline, _ := filepath.join({filepath.dir(abs), "a\nb"}, context.temp_allocator)
	testing.expect(t, !open_path_valid(with_newline))

	// Refused before any worker starts.
	testing.expect(t, !open_path(missing))
	testing.expect(t, !reveal_in_file_manager("relative"))
	testing.expect(t, !open_url("file:///etc/passwd"))
}

@(test)
file_uri_from_path_encodes :: proc(t: ^testing.T) {
	testing.expect_value(t, file_uri_from_path("/home/a/notes.txt", context.temp_allocator), "file:///home/a/notes.txt")
	testing.expect_value(t,
		file_uri_from_path("/tmp/Café ; it's \"q\" $(x)%.txt", context.temp_allocator),
		"file:///tmp/Caf%C3%A9%20%3B%20it%27s%20%22q%22%20%24%28x%29%25.txt")
	testing.expect_value(t, file_uri_from_path("/a-b_c.d~e/#?", context.temp_allocator), "file:///a-b_c.d~e/%23%3F")
}
