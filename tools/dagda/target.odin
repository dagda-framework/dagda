package main

import "core:encoding/json"
import "core:fmt"
import "core:math"
import vmem "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "dagda:dagda/driver"

// Target is the app a command acts on.
Target :: struct {
	pid:    int,
	app:    string,
	title:  string,
	socket: string,
	exe:    string,
	auth:   bool,
	about:  json.Object, // the about reply, when the app answered it
	stale:  Stale,       // set when the build is stale (stale.odin)
}

target_matches :: proc(o: ^Options, r: driver.Registry_Record) -> bool {
	if o.has_pid && r.pid != o.pid {
		return false
	}
	if len(o.app) > 0 && r.app != o.app {
		return false
	}
	if len(o.window) > 0 && !strings.contains(r.title, o.window) {
		return false
	}
	return true
}

write_record :: proc(b: ^strings.Builder, r: driver.Registry_Record) {
	fmt.sbprintf(b, `{{"pid":%d,"app":`, r.pid)
	driver.write_json_string(b, r.app)
	strings.write_string(b, `,"title":`)
	driver.write_json_string(b, r.title)
	strings.write_string(b, `,"socket":`)
	driver.write_json_string(b, r.socket)
	fmt.sbprintf(b, `,"started_ms":%d,"auth":%v}`, r.started_ms, r.auth)
}

records_json :: proc(records: []driver.Registry_Record) -> string {
	b: strings.Builder
	strings.builder_init(&b)
	strings.write_byte(&b, '[')
	for r, i in records {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		write_record(&b, r)
	}
	strings.write_byte(&b, ']')
	return strings.to_string(b)
}

absolute_path :: proc(p: string) -> string {
	when ODIN_OS == .Windows {
		if len(p) >= 3 && p[1] == ':' || strings.has_prefix(p, `\\`) {
			return p
		}
	} else {
		if strings.has_prefix(p, "/") {
			return p
		}
	}
	cwd, err := os.get_working_directory(context.allocator)
	if err != nil {
		return p
	}
	return fmt.aprintf("%s%c%s", cwd, os.Path_Separator, p)
}

// connect_target finds the one app the options name, connects, authenticates
// and asks who it is. With --wait it keeps looking until the deadline.
//
// Each attempt allocates in its own arena, reset when the next attempt
// starts, so a long --wait stays bounded. What the final attempt returns
// stays valid: that arena is never reset again (the process is short-lived).
// The arenas are package-level: what an attempt returns must outlive the
// proc that made it.
discover_arena: vmem.Arena
resolve_arena: vmem.Arena

connect_target :: proc(o: ^Options, wait: Deadline) -> (t: Target, c: Conn, err: Cli_Error, failed: bool) {
	process_allocator := context.allocator
	for {
		vmem.arena_free_all(&discover_arena)
		context.allocator = vmem.arena_allocator(&discover_arena)
		context.temp_allocator = context.allocator
		if is_cancelled() {
			return t, {}, {code = "Cancelled", phase = "discover", message = "cancelled while looking for the app"}, true
		}
		t = {}
		if len(o.socket) > 0 {
			t.socket = absolute_path(o.socket)
		} else {
			all, has_dir := driver.registry_list()
			matches := make([dynamic]driver.Registry_Record)
			for r in all {
				if target_matches(o, r) {
					append(&matches, r)
				}
			}
			if len(matches) == 0 {
				if !passed(wait) {
					if !pause(100) { continue }
					continue
				}
				e := Cli_Error{code = "No_App", phase = "discover"}
				if !has_dir {
					e.message = "no app is registered (no runtime directory yet)"
				} else if len(all) == 0 {
					e.message = "no app is registered"
				} else {
					e.message = "no registered app matches"
					e.candidates = records_json(all[:])
				}
				e.hint = "start the app with --driver (or --socket PATH), or pass --wait SECONDS while it starts; dagda list shows what is running"
				return t, {}, e, true
			}
			if len(matches) > 1 && !o.latest {
				return t, {}, {code = "Ambiguous_App", phase = "discover",
					message = fmt.tprintf("%d registered apps match", len(matches)),
					candidates = records_json(matches[:]),
					hint = "narrow with --pid, --app or --window, or pass --latest"}, true
			}
			r := matches[len(matches) - 1] // oldest first, so the last is the latest
			t.pid, t.app, t.title, t.socket, t.exe, t.auth = r.pid, r.app, r.title, r.socket, r.exe, r.auth
		}
		if t.auth && len(o.token_file) == 0 {
			return t, {}, app_error("Unauthorized"), true
		}
		// The connection outlives discovery: its buffer is not in the arena.
		conn, ok := conn_open(t.socket, o.timeout_s, process_allocator)
		if !ok {
			if !passed(wait) {
				_ = pause(100)
				continue
			}
			return t, {}, {code = "Connect_Failed", phase = "connect",
				message = fmt.tprintf("cannot connect to %s", t.socket),
				hint = "is the app still running? dagda list shows registered apps"}, true
		}
		c = conn
		if e, bad := authenticate(&c, o.token_file); bad {
			conn_close(&c)
			return t, {}, e, true
		}
		reply, e, bad := request(&c, `{"op":"about"}`, false)
		if bad {
			if e.code == "Unauthorized" || e.code == "Permission_Denied" || e.code == "Cancelled" {
				conn_close(&c)
				return t, {}, e, true
			}
			if e.code != "App_Error" {
				conn_close(&c)
				e.phase = "connect"
				return t, {}, e, true
			}
			// An app from before v0.6.0 has no about op: carry on with
			// what the registry or --socket said.
		} else if v, perr := json.parse_string(reply, parse_integers = true); perr == nil {
			if obj, is_obj := v.(json.Object); is_obj {
				t.about = obj
				if pid, has := obj["pid"].(json.Integer); has { t.pid = int(pid) }
				if s, has := obj["app"].(json.String); has { t.app = string(s) }
				if s, has := obj["title"].(json.String); has { t.title = string(s) }
				if s, has := obj["exe"].(json.String); has { t.exe = string(s) }
			}
		}
		if len(o.socket) > 0 {
			t.auth = len(o.token_file) > 0
		}
		return t, c, {}, false
	}
}

// JSON values, written compactly with object keys sorted so output is stable.
write_value :: proc(b: ^strings.Builder, v: json.Value) {
	#partial switch x in v {
	case json.Integer:
		fmt.sbprintf(b, "%d", x)
	case json.Float:
		if x == math.floor(x) && abs(x) < 1e15 {
			fmt.sbprintf(b, "%d", i64(x))
		} else {
			fmt.sbprintf(b, "%v", x)
		}
	case json.Boolean:
		fmt.sbprintf(b, "%v", x)
	case json.String:
		driver.write_json_string(b, string(x))
	case json.Array:
		strings.write_byte(b, '[')
		for item, i in x {
			if i > 0 {
				strings.write_byte(b, ',')
			}
			write_value(b, item)
		}
		strings.write_byte(b, ']')
	case json.Object:
		keys := make([dynamic]string, 0, len(x))
		for k in x {
			append(&keys, k)
		}
		slice.sort(keys[:])
		strings.write_byte(b, '{')
		for k, i in keys {
			if i > 0 {
				strings.write_byte(b, ',')
			}
			driver.write_json_string(b, k)
			strings.write_byte(b, ':')
			write_value(b, x[k])
		}
		strings.write_byte(b, '}')
	case:
		strings.write_string(b, "null")
	}
}

value_string :: proc(v: json.Value) -> string {
	b: strings.Builder
	strings.builder_init(&b)
	write_value(&b, v)
	return strings.to_string(b)
}

// Elements. Each keeps the driver's own JSON text: object IDs are u64 and
// can exceed i64 (menu-bar titles count down from max(u64)), so the ID is
// read from the raw text, and output repeats the raw text unchanged.
Element :: struct {
	raw:        string,
	id:         u64,
	obj:        json.Object, // for role, text, bounds; never for the ID
	is_link:    bool,
	parent_id:  u64,
	parent_obj: json.Object, // owning element, for link drawn-clip checks
}

// split_top_level_array_objects returns the raw objects inside a top-level
// (depth 1) array named key in raw (any valid JSON spacing).
split_top_level_array_objects :: proc(raw: string, key: string) -> [dynamic]string {
	out := make([dynamic]string)
	is_space :: proc(ch: u8) -> bool { return ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r' }
	// Find the array: a top-level (depth 1) key matching key.
	start := -1
	{
		depth := 0
		for i := 0; i < len(raw); i += 1 {
			ch := raw[i]
			if ch == '"' {
				end := i + 1
				for end < len(raw) && raw[end] != '"' {
					if raw[end] == '\\' {
						end += 1
					}
					end += 1
				}
				if depth == 1 && raw[i + 1:min(end, len(raw))] == key {
					k := end + 1
					for k < len(raw) && is_space(raw[k]) { k += 1 }
					if k < len(raw) && raw[k] == ':' {
						k += 1
						for k < len(raw) && is_space(raw[k]) { k += 1 }
						if k < len(raw) && raw[k] == '[' {
							start = k + 1
							break
						}
					}
				}
				i = end
				continue
			}
			switch ch {
			case '{', '[': depth += 1
			case '}', ']': depth -= 1
			}
		}
	}
	if start < 0 {
		return out
	}
	depth, obj_start := 0, -1
	in_str, esc := false, false
	for i := start; i < len(raw); i += 1 {
		ch := raw[i]
		if in_str {
			if esc {
				esc = false
			} else if ch == '\\' {
				esc = true
			} else if ch == '"' {
				in_str = false
			}
			continue
		}
		switch ch {
		case '"':
			in_str = true
		case '{', '[':
			if depth == 0 && ch == '{' {
				obj_start = i
			}
			depth += 1
		case '}', ']':
			if depth == 0 {
				return out
			}
			depth -= 1
			if depth == 0 && ch == '}' && obj_start >= 0 {
				append(&out, raw[obj_start:i + 1])
				obj_start = -1
			}
		}
	}
	return out
}

// split_elements returns the raw objects of the reply's top-level
// "elements" array (any valid JSON spacing).
split_elements :: proc(reply: string) -> [dynamic]string {
	return split_top_level_array_objects(reply, "elements")
}

// split_element_links returns the raw link objects of an element's top-level
// "links" array, preserving exact u64 IDs.
split_element_links :: proc(el_raw: string) -> [dynamic]string {
	return split_top_level_array_objects(el_raw, "links")
}

fetch_elements :: proc(c: ^Conn, tree: bool) -> (elements: [dynamic]Element, err: Cli_Error, failed: bool) {
	reply, e, bad := request(c, tree ? `{"op":"tree"}` : `{"op":"inspect"}`, false)
	if bad {
		return nil, e, true
	}
	elements = make([dynamic]Element)
	for raw in split_elements(reply) {
		id, found, ok := driver.extract_top_level_u64(raw, "id")
		v, perr := json.parse_string(raw, parse_integers = true)
		obj, is_obj := v.(json.Object)
		if !found || !ok || perr != nil || !is_obj {
			return nil, {code = "App_Error", phase = "reply", message = "the app's element list is not valid JSON"}, true
		}
		append(&elements, Element{raw = raw, id = id, obj = obj})
	}
	return elements, {}, false
}

element_matches :: proc(o: ^Options, el: Element) -> bool {
	if o.has_id && el.id != o.sel_id {
		return false
	}
	if len(o.sel_role) > 0 {
		role, _ := el.obj["role"].(json.String)
		if string(role) != o.sel_role {
			return false
		}
	}
	if o.has_text {
		text, _ := el.obj["text"].(json.String)
		if string(text) != o.sel_text {
			return false
		}
	}
	return true
}

element_summary :: proc(b: ^strings.Builder, el: Element) {
	fmt.sbprintf(b, `{{"id":%d,"role":`, el.id)
	role, _ := el.obj["role"].(json.String)
	driver.write_json_string(b, string(role))
	strings.write_string(b, `,"kind":`)
	kind, _ := el.obj["kind"].(json.String)
	driver.write_json_string(b, string(kind))
	strings.write_string(b, `,"text":`)
	text, _ := el.obj["text"].(json.String)
	driver.write_json_string(b, string(text))
	strings.write_byte(b, '}')
}

element_human :: proc(b: ^strings.Builder, el: Element) {
	role, _ := el.obj["role"].(json.String)
	kind, _ := el.obj["kind"].(json.String)
	text, _ := el.obj["text"].(json.String)
	fmt.sbprintf(b, "%-6d %-28s %-10s %q", el.id, len(role) > 0 ? string(role) : "-", string(kind), string(text))
	if acts, has := el.obj["actions"].(json.Array); has && len(acts) > 0 {
		strings.write_string(b, "  [")
		for a, i in acts {
			if i > 0 {
				strings.write_byte(b, ' ')
			}
			s, _ := a.(json.String)
			strings.write_string(b, string(s))
		}
		strings.write_byte(b, ']')
	}
	strings.write_byte(b, '\n')
}

// resolve_elements returns the elements the selector matches, waiting until
// the deadline for at least one (and, with need_one, exactly one; with
// text_is, one whose text is that).
resolve_elements :: proc(o: ^Options, c: ^Conn, wait: Deadline, need_one: bool, tree := false) -> (matches: [dynamic]Element, err: Cli_Error, failed: bool) {
	// One arena per attempt, as in connect_target.
	for {
		vmem.arena_free_all(&resolve_arena)
		context.allocator = vmem.arena_allocator(&resolve_arena)
		context.temp_allocator = context.allocator
		elements, e, bad := fetch_elements(c, tree)
		if bad {
			return nil, e, true
		}
		matches = make([dynamic]Element)
		check_candidate :: proc(o: ^Options, cand: Element, matches: ^[dynamic]Element) {
			if !element_matches(o, cand) {
				return
			}
			if o.has_text_is {
				text, _ := cand.obj["text"].(json.String)
				if string(text) != o.text_is {
					return
				}
			}
			append(matches, cand)
		}
		for el in elements {
			check_candidate(o, el, &matches)
			if _, has_links := el.obj["links"].(json.Array); has_links {
				for link_raw in split_element_links(el.raw) {
					lid, lfound, lok := driver.extract_top_level_u64(link_raw, "id")
					lv, lperr := json.parse_string(link_raw, parse_integers = true)
					lobj, lis_obj := lv.(json.Object)
					if !lfound || !lok || lperr != nil || !lis_obj {
						continue
					}
					check_candidate(o, Element{
						raw        = link_raw,
						id         = lid,
						obj        = lobj,
						is_link    = true,
						parent_id  = el.id,
						parent_obj = el.obj,
					}, &matches)
				}
			}
		}
		if len(matches) > 0 && (!need_one || len(matches) == 1) {
			return matches, {}, false
		}
		if len(matches) > 1 {
			b: strings.Builder
			strings.builder_init(&b)
			strings.write_byte(&b, '[')
			for m, i in matches {
				if i > 0 {
					strings.write_byte(&b, ',')
				}
				element_summary(&b, m)
			}
			strings.write_byte(&b, ']')
			return nil, {code = "Ambiguous_Element", phase = "resolve",
				message = fmt.tprintf("%d elements match", len(matches)),
				candidates = strings.to_string(b),
				hint = "narrow with --id, --role or --text"}, true
		}
		if passed(wait) {
			msg := "no element matches"
			if o.has_text_is {
				msg = fmt.tprintf("no matching element has text %q", o.text_is)
			}
			return nil, {code = "No_Element", phase = "resolve", message = msg,
				hint = "dagda inspect lists every element; pass --wait SECONDS if it is still to appear"}, true
		}
		if !pause(100) {
			return nil, {code = "Cancelled", phase = "resolve", message = "cancelled while waiting for the element"}, true
		}
	}
}

// json_rect extracts {x, y, width, height} from a JSON object; ok is false if
// empty or not a rect object.
json_rect :: proc(v: json.Value) -> (x, y, w, h: f64, ok: bool) {
	bounds, has := v.(json.Object)
	if !has {
		return 0, 0, 0, 0, false
	}
	num :: proc(o: json.Object, k: string) -> f64 {
		#partial switch n in o[k] {
		case json.Integer: return f64(n)
		case json.Float:   return f64(n)
		}
		return 0
	}
	w, h = num(bounds, "width"), num(bounds, "height")
	if w <= 0 || h <= 0 {
		return 0, 0, 0, 0, false
	}
	return num(bounds, "x"), num(bounds, "y"), w, h, true
}

// element_rect_centre is the centre of one of the element's rectangles
// ("bounds", or "drawn" from tree); ok is false when it is absent, null or
// empty.
element_rect_centre :: proc(el: Element, key: string) -> (x, y: f64, ok: bool) {
	rx, ry, rw, rh, rok := json_rect(el.obj[key])
	if !rok {
		return 0, 0, false
	}
	return rx + rw / 2, ry + rh / 2, true
}

// element_click_point picks a painted point inside el for `dagda input`:
// top-level elements use the centre of "drawn"; inline links use the centre
// of their first per-line rect (or "bounds") clipped to their parent's
// "drawn" rect so a wrapped link never aims at non-link text between lines.
element_click_point :: proc(el: Element) -> (x, y: f64, ok: bool) {
	if !el.is_link {
		return element_rect_centre(el, "drawn")
	}
	dx, dy, dw, dh, has_drawn := json_rect(el.parent_obj["drawn"])
	if !has_drawn {
		return 0, 0, false
	}
	intersect_centre :: proc(rx, ry, rw, rh, dx, dy, dw, dh: f64) -> (cx, cy: f64, hit: bool) {
		x0 := max(rx, dx)
		y0 := max(ry, dy)
		x1 := min(rx + rw, dx + dw)
		y1 := min(ry + rh, dy + dh)
		if x1 <= x0 || y1 <= y0 {
			return 0, 0, false
		}
		return (x0 + x1) / 2, (y0 + y1) / 2, true
	}
	if rects, has_rects := el.obj["rects"].(json.Array); has_rects && len(rects) > 0 {
		for rv in rects {
			if rx, ry, rw, rh, rok := json_rect(rv); rok {
				if cx, cy, hit := intersect_centre(rx, ry, rw, rh, dx, dy, dw, dh); hit {
					return cx, cy, true
				}
			}
		}
		return 0, 0, false
	}
	if rx, ry, rw, rh, rok := json_rect(el.obj["bounds"]); rok {
		return intersect_centre(rx, ry, rw, rh, dx, dy, dw, dh)
	}
	return 0, 0, false
}
