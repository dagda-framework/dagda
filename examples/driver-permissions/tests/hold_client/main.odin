package main

import "core:fmt"
import "core:os"
import "core:strings"
import "dagda:dagda/driver"

// Persistent test helper for e2e_driver_permissions.py: authenticates on the
// driver socket via --token-file (never printing token bytes) and holds the
// connection open until stdin reaches EOF so connection-count transitions can
// be observed cross-platform (including Windows, where CPython lacks AF_UNIX).
main :: proc() {
	if len(os.args) != 4 || os.args[1] != "--token-file" {
		fmt.eprintln("usage: hold_client --token-file <path> <socket-path>")
		os.exit(2)
	}
	token_file, sock_path := os.args[2], os.args[3]

	tok_bytes, tok_err := os.read_entire_file_from_path(token_file, context.allocator)
	if tok_err != nil {
		fmt.eprintln("could not read token file")
		os.exit(1)
	}
	tok := strings.trim_space(string(tok_bytes))
	if len(tok) == 0 {
		for i in 0 ..< len(tok_bytes) { tok_bytes[i] = 0 }
		delete(tok_bytes)
		fmt.eprintln("empty token file")
		os.exit(1)
	}

	fd, ok := driver.connect_unix(sock_path)
	if !ok {
		for i in 0 ..< len(tok_bytes) { tok_bytes[i] = 0 }
		delete(tok_bytes)
		fmt.eprintln("connect failed")
		os.exit(1)
	}

	b: strings.Builder
	strings.builder_init(&b)
	strings.write_string(&b, "{\"op\":\"auth\",\"token\":")
	driver.write_json_string(&b, tok)
	strings.write_string(&b, "}\n")
	sent := driver.write_all(fd, strings.to_string(b))
	for i in 0 ..< len(b.buf) { b.buf[i] = 0 }
	strings.builder_destroy(&b)
	for i in 0 ..< len(tok_bytes) { tok_bytes[i] = 0 }
	delete(tok_bytes)

	if !sent {
		driver.close_socket(fd)
		fmt.eprintln("auth send failed")
		os.exit(1)
	}

	reader := driver.Line_Reader{fd = fd}
	reply, has_reply := driver.read_line(&reader)
	if !has_reply || !strings.contains(reply, "\"ok\":true") {
		if has_reply {
			fmt.println(reply)
			delete(reply)
		}
		driver.close_socket(fd)
		os.exit(1)
	}
	delete(reply)

	fmt.println("AUTHENTICATED")
	_ = os.flush(os.stdout)

	// Hold the authenticated socket open until parent closes stdin.
	buf: [16]u8
	for {
		n, rerr := os.read(os.stdin, buf[:])
		if n <= 0 || rerr != nil {
			break
		}
	}
	driver.close_socket(fd)
}
