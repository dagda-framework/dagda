#+build windows
package main

import "core:c"
import "core:c/libc"

foreign import ucrt "system:libucrt.lib"

@(private = "file")
_O_BINARY :: c.int(0x8000)

@(private = "file")
@(default_calling_convention = "c")
foreign ucrt {
	_fileno  :: proc(stream: ^libc.FILE) -> c.int ---
	_setmode :: proc(fd: c.int, mode: c.int) -> c.int ---
}

// set_stdio_binary_mode switches CRT stdin/stdout to binary mode on Windows so
// LF/CRLF translation or Ctrl-Z (0x1A) can never corrupt binary IPC frames.
set_stdio_binary_mode :: proc() {
	if fd := _fileno(libc.stdin); fd >= 0 {
		_ = _setmode(fd, _O_BINARY)
	}
	if fd := _fileno(libc.stdout); fd >= 0 {
		_ = _setmode(fd, _O_BINARY)
	}
}
