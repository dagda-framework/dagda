package main

import "core:encoding/base64"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "dagda:dagda/driver"

usage :: proc() {
	fmt.eprintln("usage: dagda-client [--token-file <path>] <socket-path> windows")
	fmt.eprintln("       dagda-client [--token-file <path>] <socket-path> tray")
	fmt.eprintln("       dagda-client [--token-file <path>] <socket-path> [--window <id>] inspect [role]")
	fmt.eprintln("       dagda-client [--token-file <path>] <socket-path> [--window <id>] hover [id | clear | <x> <y>]")
	fmt.eprintln("       dagda-client [--token-file <path>] <socket-path> invoke  <id> <action>")
	fmt.eprintln("       dagda-client [--token-file <path>] <socket-path> hit-test <x> <y>  (logical window coordinates, as in inspect bounds)")
	fmt.eprintln("       dagda-client [--token-file <path>] <socket-path> tree")
	fmt.eprintln("       dagda-client [--token-file <path>] <socket-path> capture [id] [--shadow] [--out file.png]")
	fmt.eprintln("       dagda-client [--token-file <path>] <socket-path> edits   <id>")
	fmt.eprintln("       dagda-client [--token-file <path>] <socket-path> preview <id> <edit> <base_revision> text <text>")
	fmt.eprintln("       dagda-client [--token-file <path>] <socket-path> preview <id> <edit> <base_revision> none")
	fmt.eprintln("       dagda-client [--token-file <path>] <socket-path> preview <id> <edit> <base_revision> rect <x> <y> <width> <height>")
	fmt.eprintln("       dagda-client [--token-file <path>] <socket-path> commit  <id> <edit> <base_revision> text <text>")
	fmt.eprintln("       dagda-client [--token-file <path>] <socket-path> commit  <id> <edit> <base_revision> rect <x> <y> <width> <height>")
	fmt.eprintln("       dagda-client [--token-file <path>] <socket-path> [--window <id>] clock now|+<ms>|settle [max_ms]")
	fmt.eprintln("       dagda-client [--token-file <path>] <socket-path> [--window <id>] logs [--cursor <n>] [--level <lvl>] [--limit <n>]")
	fmt.eprintln("       dagda-client [--token-file <path>] <socket-path> [--window <id>] perf [--limit <n>]")
	fmt.eprintln("       dagda-client [--token-file <path>] <socket-path> [--window <id>] appearance")
	fmt.eprintln("       dagda-client [--token-file <path>] <socket-path> [--window <id>] prefer [--appearance light|dark] [--text-scale <f>] [--reduced-motion on|off] [--high-contrast on|off] [--locale <tag>] [--reset]")
	fmt.eprintln("       dagda-client [--token-file <path>] <socket-path> [--window <id>] hints")
	fmt.eprintln("       dagda-client [--token-file <path>] <socket-path> [--window <id>] hint-type [--open] [--step back|cancel] [keys]")
	fmt.eprintln("       dagda-client [--token-file <path>] <socket-path> open-url <url>")
	fmt.eprintln("       dagda-client [--token-file <path>] <socket-path> [--window <id>] raw <json>")
	fmt.eprintln("       (or set DAGDA_TOKEN_FILE=<path> to authenticate before issuing the command)")
}

run_client :: proc() -> int {
	args := os.args[1:]
	token_file := ""
	env_token_file := ""
	has_env_token_file := false
	defer if has_env_token_file { delete(env_token_file) }

	if len(args) >= 2 && args[0] == "--token-file" {
		if len(args[1]) == 0 {
			usage()
			return 2
		}
		token_file = args[1]
		args = args[2:]
	} else {
		env_token_file, has_env_token_file = os.lookup_env_alloc("DAGDA_TOKEN_FILE", context.allocator)
		if has_env_token_file && len(env_token_file) > 0 {
			token_file = env_token_file
		}
	}

	if len(args) < 2 {
		usage()
		return 2
	}
	path := args[0]
	rest := args[1:]
	has_window := false
	window_id: u64
	if len(rest) >= 2 && rest[0] == "--window" {
		wid, ok_w := strconv.parse_u64(rest[1])
		if !ok_w {
			usage()
			return 2
		}
		has_window = true
		window_id = wid
		rest = rest[2:]
	}
	if len(rest) < 1 {
		usage()
		return 2
	}
	// Shift args so existing switch cases index args[1] = cmd, args[2...] = params.
	args = make([]string, 1 + len(rest))
	defer delete(args)
	args[0] = path
	copy(args[1:], rest)
	cmd := args[1]

	b: strings.Builder
	strings.builder_init(&b)
	defer strings.builder_destroy(&b)
	out_path := ""

	switch cmd {
	case "windows":
		if len(args) != 2 || has_window {
			usage()
			return 2
		}
		strings.write_string(&b, "{\"op\":\"windows\"}")
	case "tray":
		if len(args) != 2 || has_window {
			usage()
			return 2
		}
		strings.write_string(&b, "{\"op\":\"tray\"}")
	case "raw":
		if len(args) != 3 {
			usage()
			return 2
		}
		if has_window {
			raw_wid, has_json_wid, ok_json_wid := driver.extract_optional_window_id(args[2])
			if has_json_wid {
				if !ok_json_wid {
					fmt.eprintln("dagda-client: invalid JSON \"window\" field combined with --window")
					return 2
				}
				if raw_wid != window_id {
					fmt.eprintf("dagda-client: conflicting --window %d and JSON \"window\":%d\n", window_id, raw_wid)
					return 2
				}
				strings.write_string(&b, args[2])
			} else {
				trimmed := strings.trim_space(args[2])
				if len(trimmed) < 2 || trimmed[0] != '{' || trimmed[len(trimmed)-1] != '}' {
					fmt.eprintln("dagda-client: --window requires a JSON object payload for raw")
					return 2
				}
				inner := strings.trim_space(trimmed[1:len(trimmed)-1])
				if len(inner) == 0 {
					fmt.sbprintf(&b, "{{\"window\":%d}}", window_id)
				} else {
					fmt.sbprintf(&b, "{{\"window\":%d,%s}}", window_id, inner)
				}
			}
		} else {
			strings.write_string(&b, args[2])
		}
	case "tree", "appearance":
		if len(args) != 2 {
			usage()
			return 2
		}
		fmt.sbprintf(&b, "{{\"op\":\"%s\"}}", cmd)
	case "capture":
		// dagda-client <sock> capture [id] [--shadow] [--out file.png]
		has_id := false
		with_shadow := false
		id: u64
		for i := 2; i < len(args); i += 1 {
			if args[i] == "--out" && i + 1 < len(args) && len(out_path) == 0 {
				i += 1
				out_path = args[i]
			} else if args[i] == "--shadow" && !with_shadow {
				with_shadow = true
			} else if v, ok_v := strconv.parse_u64(args[i]); ok_v && !has_id {
				id, has_id = v, true
			} else {
				usage()
				return 2
			}
		}
		if has_id && with_shadow {
			// Widen the crop to the element's drop shadow (#310).
			fmt.sbprintf(&b, "{{\"op\":\"capture\",\"id\":%d,\"shadow\":true}}", id)
		} else if with_shadow {
			usage()
			return 2
		} else if has_id {
			fmt.sbprintf(&b, "{{\"op\":\"capture\",\"id\":%d}}", id)
		} else {
			strings.write_string(&b, "{\"op\":\"capture\"}")
		}
	case "inspect":
		if len(args) == 2 {
			strings.write_string(&b, "{\"op\":\"inspect\"}")
		} else if len(args) == 3 {
			strings.write_string(&b, "{\"op\":\"inspect\",\"role\":")
			driver.write_json_string(&b, args[2])
			strings.write_byte(&b, '}')
		} else {
			usage()
			return 2
		}
	case "invoke":
		if len(args) != 4 {
			usage()
			return 2
		}
		id, ok_id := strconv.parse_u64(args[2])
		if !ok_id {
			usage()
			return 2
		}
		fmt.sbprintf(&b, "{{\"op\":\"invoke\",\"id\":%d,\"action\":", id)
		driver.write_json_string(&b, args[3])
		strings.write_byte(&b, '}')
	case "edits":
		if len(args) != 3 {
			usage()
			return 2
		}
		id, ok_id := strconv.parse_u64(args[2])
		if !ok_id {
			usage()
			return 2
		}
		fmt.sbprintf(&b, "{{\"op\":\"edits\",\"id\":%d}}", id)
	case "preview", "commit":
		// dagda-client <sock> preview|commit <id> <edit> <base_revision> text <text>
		// dagda-client <sock> preview|commit <id> <edit> <base_revision> rect <x> <y> <w> <h>
		if len(args) < 6 {
			usage()
			return 2
		}
		id, ok_id := strconv.parse_u64(args[2])
		rev, ok_rev := strconv.parse_u64(args[4])
		if !ok_id || !ok_rev {
			usage()
			return 2
		}
		fmt.sbprintf(&b, "{{\"op\":%q,\"id\":%d,\"edit\":", cmd, id)
		driver.write_json_string(&b, args[3])
		fmt.sbprintf(&b, ",\"base_revision\":%d,\"argument\":", rev)
		switch args[5] {
		case "none":
			if len(args) != 6 {
				usage()
				return 2
			}
			strings.write_string(&b, "{\"kind\":\"none\"}")
		case "text":
			if len(args) != 7 {
				usage()
				return 2
			}
			strings.write_string(&b, "{\"kind\":\"text\",\"text\":")
			driver.write_json_string(&b, args[6])
			strings.write_byte(&b, '}')
		case "rect":
			if len(args) != 10 {
				usage()
				return 2
			}
			nums: [4]f64
			for i in 0 ..< 4 {
				v, ok_num := strconv.parse_f64(args[6 + i])
				if !ok_num {
					usage()
					return 2
				}
				nums[i] = v
			}
			fmt.sbprintf(&b, "{{\"kind\":\"rect\",\"rect\":{{\"x\":%g,\"y\":%g,\"width\":%g,\"height\":%g}}}}", nums[0], nums[1], nums[2], nums[3])
		case:
			usage()
			return 2
		}
		strings.write_byte(&b, '}')
	case "hit-test":
		if len(args) != 4 {
			usage()
			return 2
		}
		x, ok_x := strconv.parse_f64(args[2])
		y, ok_y := strconv.parse_f64(args[3])
		// Coordinates must be finite f32 window coordinates,
		// matching the wire decoder's range.
		max_coord := f64(transmute(f32)u32(0x7F7FFFFF)) // exact f32 maximum, widened
		if !ok_x || !ok_y || x != x || y != y || x > max_coord || x < -max_coord || y > max_coord || y < -max_coord {
			usage()
			return 2
		}
		fmt.sbprintf(&b, "{{\"op\":\"hit-test\",\"x\":%g,\"y\":%g}}", x, y)
	case "hover":
		if len(args) == 2 {
			strings.write_string(&b, "{\"op\":\"hover\"}")
		} else if len(args) == 3 {
			if args[2] == "clear" || args[2] == "leave" {
				strings.write_string(&b, "{\"op\":\"hover-set\",\"clear\":true}")
			} else if id, ok_id := strconv.parse_u64(args[2]); ok_id {
				fmt.sbprintf(&b, "{{\"op\":\"hover-set\",\"id\":%d}}", id)
			} else {
				usage()
				return 2
			}
		} else if len(args) == 4 {
			x, ok_x := strconv.parse_f64(args[2])
			y, ok_y := strconv.parse_f64(args[3])
			max_coord := f64(transmute(f32)u32(0x7F7FFFFF))
			if !ok_x || !ok_y || x != x || y != y || x > max_coord || x < -max_coord || y > max_coord || y < -max_coord {
				usage()
				return 2
			}
			fmt.sbprintf(&b, "{{\"op\":\"hover-set\",\"x\":%g,\"y\":%g}}", x, y)
		} else {
			usage()
			return 2
		}
	case "clock":
		if len(args) < 3 || len(args) > 4 {
			usage()
			return 2
		}
		sub := args[2]
		if sub == "now" && len(args) == 3 {
			strings.write_string(&b, "{\"op\":\"clock\"}")
		} else if sub == "settle" {
			if len(args) == 3 {
				strings.write_string(&b, "{\"op\":\"clock-settle\"}")
			} else {
				max_ms, ok_m := strconv.parse_u64(args[3])
				if !ok_m {
					usage()
					return 2
				}
				fmt.sbprintf(&b, "{{\"op\":\"clock-settle\",\"max_ms\":%d}}", max_ms)
			}
		} else if strings.has_prefix(sub, "+") && len(args) == 3 {
			ms, ok_ms := strconv.parse_u64(sub[1:])
			if !ok_ms {
				usage()
				return 2
			}
			fmt.sbprintf(&b, "{{\"op\":\"clock-advance\",\"ms\":%d}}", ms)
		} else if sub == "advance" && len(args) == 4 {
			ms, ok_ms := strconv.parse_u64(args[3])
			if !ok_ms {
				usage()
				return 2
			}
			fmt.sbprintf(&b, "{{\"op\":\"clock-advance\",\"ms\":%d}}", ms)
		} else {
			usage()
			return 2
		}
	case "logs":
		strings.write_string(&b, "{\"op\":\"logs\"")
		for i := 2; i < len(args); i += 1 {
			if args[i] == "--cursor" && i + 1 < len(args) {
				i += 1
				cur, ok_c := strconv.parse_u64(args[i])
				if !ok_c { usage(); return 2 }
				fmt.sbprintf(&b, ",\"cursor\":%d", cur)
			} else if args[i] == "--limit" && i + 1 < len(args) {
				i += 1
				lim, ok_l := strconv.parse_u64(args[i])
				if !ok_l { usage(); return 2 }
				fmt.sbprintf(&b, ",\"limit\":%d", lim)
			} else if args[i] == "--level" && i + 1 < len(args) {
				i += 1
				strings.write_string(&b, ",\"level\":")
				driver.write_json_string(&b, args[i])
			} else {
				usage()
				return 2
			}
		}
		strings.write_byte(&b, '}')
	case "perf":
		strings.write_string(&b, "{\"op\":\"perf\"")
		for i := 2; i < len(args); i += 1 {
			if args[i] == "--limit" && i + 1 < len(args) {
				i += 1
				lim, ok_l := strconv.parse_u64(args[i])
				if !ok_l { usage(); return 2 }
				fmt.sbprintf(&b, ",\"limit\":%d", lim)
			} else {
				usage()
				return 2
			}
		}
		strings.write_byte(&b, '}')
	case "prefer":
		if len(args) < 3 {
			usage()
			return 2
		}
		strings.write_string(&b, "{\"op\":\"prefer\"")
		for i := 2; i < len(args); i += 1 {
			if args[i] == "--reset" {
				strings.write_string(&b, ",\"reset\":true")
			} else if (args[i] == "--appearance" || args[i] == "--scheme") && i + 1 < len(args) {
				i += 1
				strings.write_string(&b, ",\"appearance\":")
				driver.write_json_string(&b, args[i])
			} else if (args[i] == "--text-scale" || args[i] == "--text-size") && i + 1 < len(args) {
				i += 1
				ts, ok_t := strconv.parse_f64(args[i])
				if !ok_t || ts != ts { usage(); return 2 }
				fmt.sbprintf(&b, ",\"text_scale\":%g", ts)
			} else if args[i] == "--reduced-motion" && i + 1 < len(args) {
				i += 1
				v := strings.to_lower(args[i], context.temp_allocator)
				if v == "on" || v == "true" || v == "1" {
					strings.write_string(&b, ",\"reduced_motion\":true")
				} else if v == "off" || v == "false" || v == "0" {
					strings.write_string(&b, ",\"reduced_motion\":false")
				} else {
					usage(); return 2
				}
			} else if args[i] == "--high-contrast" && i + 1 < len(args) {
				i += 1
				v := strings.to_lower(args[i], context.temp_allocator)
				if v == "on" || v == "true" || v == "1" {
					strings.write_string(&b, ",\"high_contrast\":true")
				} else if v == "off" || v == "false" || v == "0" {
					strings.write_string(&b, ",\"high_contrast\":false")
				} else {
					usage(); return 2
				}
			} else if args[i] == "--locale" && i + 1 < len(args) {
				i += 1
				strings.write_string(&b, ",\"locale\":")
				driver.write_json_string(&b, args[i])
			} else {
				usage()
				return 2
			}
		}
		strings.write_byte(&b, '}')
	case "hints":
		if len(args) != 2 {
			usage()
			return 2
		}
		strings.write_string(&b, "{\"op\":\"hints\"}")
	case "hint-type":
		if len(args) < 3 {
			usage()
			return 2
		}
		strings.write_string(&b, "{\"op\":\"hint-type\"")
		has_keys := false
		for i := 2; i < len(args); i += 1 {
			if args[i] == "--open" {
				strings.write_string(&b, ",\"open\":true")
			} else if args[i] == "--step" && i + 1 < len(args) {
				i += 1
				strings.write_string(&b, ",\"step\":")
				driver.write_json_string(&b, args[i])
			} else if !has_keys && !strings.has_prefix(args[i], "--") {
				has_keys = true
				strings.write_string(&b, ",\"keys\":")
				driver.write_json_string(&b, args[i])
			} else {
				usage()
				return 2
			}
		}
		strings.write_byte(&b, '}')
	case "open-url":
		if len(args) != 3 || has_window {
			usage()
			return 2
		}
		strings.write_string(&b, "{\"op\":\"open-url\",\"url\":")
		driver.write_json_string(&b, args[2])
		strings.write_byte(&b, '}')
	case:
		usage()
		return 2
	}

	if has_window && cmd != "raw" && cmd != "windows" && cmd != "open-url" {
		built := strings.to_string(b)
		if len(built) >= 2 && built[0] == '{' {
			wb: strings.Builder
			strings.builder_init(&wb)
			fmt.sbprintf(&wb, "{{\"window\":%d,", window_id)
			strings.write_string(&wb, built[1:])
			strings.builder_destroy(&b)
			b = wb
		}
	}

	fd, ok := driver.connect_unix(path)
	if !ok {
		fmt.eprintf("could not connect to %s\n", path)
		return 1
	}
	defer driver.close_socket(fd)

	reader := driver.Line_Reader{fd = fd}
	if len(token_file) > 0 {
		tok_bytes, tok_err := os.read_entire_file_from_path(token_file, context.allocator)
		if tok_err != nil {
			fmt.eprintf("could not read token file %s\n", token_file)
			return 1
		}
		defer {
			for i in 0 ..< len(tok_bytes) { tok_bytes[i] = 0 }
			delete(tok_bytes)
		}
		tok := strings.trim_space(string(tok_bytes))
		if len(tok) == 0 {
			fmt.eprintln("token file is empty")
			return 1
		}
		auth_b: strings.Builder
		strings.builder_init(&auth_b)
		defer {
			for i in 0 ..< len(auth_b.buf) { auth_b.buf[i] = 0 }
			strings.builder_destroy(&auth_b)
		}
		strings.write_string(&auth_b, "{\"op\":\"auth\",\"token\":")
		driver.write_json_string(&auth_b, tok)
		strings.write_string(&auth_b, "}\n")
		if !driver.write_all(fd, strings.to_string(auth_b)) {
			fmt.eprintln("could not send auth request")
			return 1
		}
		auth_reply, has_auth := driver.read_line(&reader)
		if !has_auth {
			fmt.eprintln("no auth reply from host")
			return 1
		}
		defer delete(auth_reply)
		if !strings.contains(auth_reply, "\"ok\":true") {
			fmt.println(auth_reply)
			return 1
		}
	}

	request := strings.to_string(b)
	if !driver.write_all(fd, request) || !driver.write_all(fd, "\n") {
		fmt.eprintln("could not send request")
		return 1
	}

	reply, has_reply := driver.read_line(&reader)
	if !has_reply {
		fmt.eprintln("no reply from host")
		return 1
	}
	defer delete(reply)
	if len(out_path) > 0 && strings.has_prefix(reply, "{\"ok\":true") {
		return write_capture(reply, out_path)
	}
	fmt.println(reply)
	return strings.contains(reply, "\"ok\":true") ? 0 : 1
}

// write_capture decodes a capture reply's PNG into path and prints the reply
// with "data" replaced by "out":path.
write_capture :: proc(reply: string, path: string) -> int {
	marker :: ",\"data\":\""
	start := strings.index(reply, marker)
	if start < 0 || !strings.has_suffix(reply, "\"}") {
		fmt.eprintln("capture reply has no data")
		return 1
	}
	encoded := reply[start + len(marker):len(reply) - 2]
	png, err := base64.decode(encoded)
	if err != nil {
		fmt.eprintln("capture data is not base64")
		return 1
	}
	defer delete(png)
	if os.write_entire_file(path, png) != nil {
		fmt.eprintf("could not write %s\n", path)
		return 1
	}
	b: strings.Builder
	strings.builder_init(&b)
	defer strings.builder_destroy(&b)
	strings.write_string(&b, reply[:start])
	strings.write_string(&b, ",\"out\":")
	driver.write_json_string(&b, path)
	strings.write_byte(&b, '}')
	fmt.println(strings.to_string(b))
	return 0
}

main :: proc() {
	if code := run_client(); code != 0 {
		os.exit(code)
	}
}
