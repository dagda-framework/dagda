package sdlhost

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Input scripts (issue #147, docs/scripts.md).
//
//	app --script steps.json [--trace run.jsonl]
//
// The app runs normally while the host plays the script's steps, one per
// pass of its event loop, then exits: 0 when every step passed, 1 at the
// first failed step, 2 when the script cannot be read. Input steps are pushed
// into SDL's queue like --control-stdin input, so the app sees local input
// (.Local); invoke and driver steps take the driver socket's own path
// (server_dispatch_line), so it sees .Driver. Every step is bracketed in the
// trace (trace.odin) by a "step" record and a "step_result" record; the
// input, requests and callbacks it caused are the records between them.

SCRIPT_WAIT_DEFAULT_MS :: 3000
// A driver step with "timeout_ms" (#520) re-sends its read-only request at
// most this often until the reply matches.
SCRIPT_POLL_INTERVAL_MS :: 50

Script_Verb :: enum u8 {
	Click,
	Right_Click,
	Move,
	Key,
	Text,
	Preedit,
	Invoke,
	Driver,
	Wait,
	Expect,
	Calls,
	Snap,
	Tree,
}

@(private = "file")
SCRIPT_VERB_NAMES := [Script_Verb]string {
	.Click       = "click",
	.Right_Click = "right_click",
	.Move        = "move",
	.Key         = "key",
	.Text        = "text",
	.Preedit     = "preedit",
	.Invoke      = "invoke",
	.Driver      = "driver",
	.Wait        = "wait",
	.Expect      = "expect",
	.Calls       = "calls",
	.Snap        = "snap",
	.Tree        = "tree",
}

Script_Step :: struct {
	verb:       Script_Verb,
	arg:        json.Value, // the verb's value; borrowed from Script_Run.root
	name:       string,     // optional label
	timeout_ms: u64,        // wait, and a polled driver step
	// driver: "timeout_ms" was given, so the request is re-sent until its
	// reply matches or the timeout passes (#520). Read-only requests only.
	poll:       bool,
	action:     string,     // invoke only; default "activate"
	reply:      json.Value, // driver/invoke: expected reply subset; nil means {"ok":true}
	// "window": N (#296): the window the step acts on and reads. Without it,
	// the active window. Under run the one window is 1.
	window:     u64,
	has_window: bool,
}

Script_Run :: struct {
	path:          string,
	root:          json.Value,
	steps:         [dynamic]Script_Step,
	tracer:        ^Tracer, // always set while running; its file may be nil
	// The step being played: 0 before the first, k is steps[k-1].
	current:       int,
	step_line:     int, // trace line of the current step's "step" record
	waiting:       bool,
	wait_start:    u64,
	last_poll:     u64, // a polled driver step's last attempt
	serial_before: u64,
	done:          bool,
	failed:        bool,
	detail:        strings.Builder, // resolved target, reply: for step_result
	error:         strings.Builder,
	srv:           ^driver.Server,
	// A portable test (.dtest, #166): its source (kept for sources' strings)
	// and where each step came from.
	source:        string,
	sources:       [dynamic]Portable_Source,
	// Set by run_multi (#296): window_host resolves the window a step targets
	// (its "window", or the active window), and driver_line answers a driver
	// step through the window router, defaulting to that window.
	multi_ctx:     rawptr,
	window_host:   proc(ctx: rawptr, has_window: bool, window_id: u64) -> (^Host, bool),
	driver_line:   proc(ctx: rawptr, has_window: bool, window_id: u64, line: string) -> (reply: string, failed: bool),
	// The step being played, for script_driver.
	step_window:   u64,
	step_has_window: bool,
}

// script_load reads and validates path. Errors are printed; ok=false means
// the run must not start.
script_load :: proc(run: ^Script_Run, path: string) -> bool {
	run.path = path
	data, rerr := os.read_entire_file(path, context.allocator)
	if rerr != nil {
		fmt.eprintf("script %s: cannot read: %v\n", path, rerr)
		return false
	}
	defer delete(data)
	if strings.has_suffix(path, ".dtest") {
		run.source = strings.clone(string(data))
		compiled := strings.builder_make(context.temp_allocator)
		if line, err := portable_compile(run.source, &compiled, &run.sources); len(err) > 0 {
			fmt.eprintf("test %s:%d: %s\n", path, line, err)
			return false
		}
		delete(data) // the source is kept as run.source; the deferred delete frees the compiled text
		data = transmute([]u8)strings.clone(strings.to_string(compiled))
	}
	_, bad, lossless := json_lossless_integers(string(data))
	if !lossless {
		fmt.eprintf("script %s: the number %s is outside the range of object IDs and integers (-9223372036854775808..18446744073709551615)\n", path, bad)
		return false
	}
	value, parsed := json_parse(string(data))
	if !parsed {
		_, perr := json.parse(data, .JSON, true, context.temp_allocator)
		fmt.eprintf("script %s: not JSON: %v\n", path, perr)
		return false
	}
	run.root = value
	list: json.Array
	#partial switch v in value {
	case json.Array:
		list = v
	case json.Object:
		if steps, ok := v["steps"].(json.Array); ok {
			list = steps
		}
	}
	if list == nil {
		fmt.eprintf("script %s: expected an array of steps or {{\"steps\": [...]}}\n", path)
		return false
	}
	for raw, i in list {
		step, err := script_parse_step(raw)
		if len(err) > 0 {
			fmt.eprintf("script %s: step %d: %s\n", path, i + 1, err)
			return false
		}
		append(&run.steps, step)
	}
	strings.builder_init(&run.detail)
	strings.builder_init(&run.error)
	return true
}

@(private = "file")
script_parse_step :: proc(raw: json.Value) -> (step: Script_Step, err: string) {
	obj, is_obj := raw.(json.Object)
	if !is_obj {
		return {}, "a step is a JSON object such as {\"click\": {\"role\": \"counter.increment\"}}"
	}
	found := false
	for key, value in obj {
		switch key {
		case "name":
			s, ok := json_source_string(value)
			if !ok {
				return {}, "\"name\" must be a string"
			}
			step.name = s
			continue
		case "timeout_ms":
			n, ok := json_number(value)
			if !ok || n < 0 {
				return {}, "\"timeout_ms\" must be a non-negative number"
			}
			step.timeout_ms = u64(n)
			step.poll = true
			continue
		case "action":
			s, ok := json_source_string(value)
			if !ok {
				return {}, "\"action\" must be a string"
			}
			step.action = s
			continue
		case "reply":
			step.reply = value
			continue
		case "window":
			n, ok := json_id(value)
			if !ok || n == 0 {
				return {}, "\"window\" must be a window ID (a positive integer)"
			}
			step.window, step.has_window = n, true
			continue
		}
		verb, known := script_verb(key)
		if !known {
			return {}, fmt.tprintf("unknown key %q", key)
		}
		if found {
			return {}, "a step has exactly one verb"
		}
		found = true
		step.verb = verb
		step.arg = value
	}
	if !found {
		return {}, "a step needs a verb: click, right_click, move, key, text, preedit, invoke, driver, wait, expect, calls, snap or tree"
	}
	switch step.verb {
	case .Key, .Text, .Preedit, .Snap, .Tree:
		// A number above max(i64) is a json.String inside the pass: refused.
		s, ok := json_source_string(step.arg)
		if !ok {
			return {}, fmt.tprintf("%q takes a string", SCRIPT_VERB_NAMES[step.verb])
		}
		step.arg = json.String(s) // borrows the parsed string
	case .Click, .Right_Click, .Move, .Invoke, .Wait, .Expect, .Driver:
		if _, ok := step.arg.(json.Object); !ok {
			return {}, fmt.tprintf("%q takes an object", SCRIPT_VERB_NAMES[step.verb])
		}
	case .Calls:
		if _, ok := step.arg.(json.Array); !ok {
			return {}, "\"calls\" takes an array of callback objects"
		}
	}
	if step.verb == .Wait && step.timeout_ms == 0 {
		step.timeout_ms = SCRIPT_WAIT_DEFAULT_MS
	}
	if step.verb != .Driver {
		step.poll = false
	}
	if len(step.action) == 0 {
		step.action = "activate"
	}
	return step, ""
}

@(private = "file")
script_verb :: proc(key: string) -> (Script_Verb, bool) {
	for name, verb in SCRIPT_VERB_NAMES {
		if name == key {
			return verb, true
		}
	}
	return .Click, false
}

script_destroy :: proc(run: ^Script_Run) {
	delete(run.steps)
	delete(run.sources)
	delete(run.source)
	json.destroy_value(run.root)
	strings.builder_destroy(&run.detail)
	strings.builder_destroy(&run.error)
	run^ = {}
}

@(private = "file")
json_quote :: proc(s: string) -> string {
	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)
	driver.write_json_string(&b, s)
	return strings.to_string(b)
}

// --- JSON helpers -----------------------------------------------------------

@(private = "file")
json_number :: proc(v: json.Value) -> (f64, bool) {
	#partial switch n in v {
	case json.Integer:
		return f64(n), true
	case json.Float:
		return f64(n), true
	}
	return 0, false
}

// json_subset reports whether every key of want is in got with a matching
// value (recursively for objects; arrays match element by element and must
// have the same length; numbers compare by value).
json_subset :: proc(want, got: json.Value) -> bool {
	#partial switch w in want {
	case json.Object:
		g, ok := got.(json.Object)
		if !ok {
			return false
		}
		for k, wv in w {
			gv, has := g[k]
			if !has || !json_subset(wv, gv) {
				return false
			}
		}
		return true
	case json.Array:
		g, ok := got.(json.Array)
		if !ok || len(g) != len(w) {
			return false
		}
		for i in 0 ..< len(w) {
			if !json_subset(w[i], g[i]) {
				return false
			}
		}
		return true
	case json.Integer:
		// Integers (object IDs) compare exactly: through f64, IDs above 2^53
		// would collide with their neighbours.
		if g, is_int := got.(json.Integer); is_int {
			return g == w
		}
		b, ok := got.(json.Float)
		return ok && f64(b) == f64(w) && i64(f64(b)) == i64(w)
	case json.Float:
		b, ok := json_number(got) // geometry stays fractional
		return ok && f64(w) == b
	case json.String:
		g, ok := got.(json.String)
		return ok && string(g) == string(w)
	case json.Boolean:
		g, ok := got.(json.Boolean)
		return ok && g == w
	case json.Null:
		_, ok := got.(json.Null)
		return ok
	}
	return false
}

@(private = "file")
json_text :: proc(v: json.Value) -> string {
	b := strings.builder_make(context.temp_allocator)
	json_write_value(&b, v)
	return strings.to_string(b)
}

// --- Steps -------------------------------------------------------------------

@(private = "file")
Script_Tree :: struct {
	value:    json.Value,
	elements: json.Array,
}

@(private = "file")
script_tree :: proc(h: ^Host) -> (t: Script_Tree, ok: bool) {
	info, has := host_view_info(h)
	if !has {
		return {}, false
	}
	b: strings.Builder
	strings.builder_init(&b)
	defer strings.builder_destroy(&b)
	driver.write_tree(&b, host_driver_frame(h)^, info)
	value, parsed := json_parse(strings.to_string(b))
	if !parsed {
		return {}, false
	}
	obj, _ := value.(json.Object)
	els, _ := obj["elements"].(json.Array)
	return {value = value, elements = els}, true
}

// script_filter returns the elements matching sel: every key but "index" and
// "missing" is a subset of the element's tree object.
@(private = "file")
script_matches :: proc(tree: Script_Tree, sel: json.Object) -> [dynamic]json.Object {
	out := make([dynamic]json.Object, context.temp_allocator)
	for el in tree.elements {
		obj, _ := el.(json.Object)
		match := true
		for k, v in sel {
			if k == "index" || k == "missing" {
				continue
			}
			gv, has := obj[k]
			if !has || !json_subset(v, gv) {
				match = false
				break
			}
		}
		if match {
			append(&out, obj)
		}
	}
	return out
}

// script_pick resolves a target selector to one element.
@(private = "file")
script_pick :: proc(run: ^Script_Run, tree: Script_Tree, sel: json.Object) -> (el: json.Object, ok: bool) {
	matches := script_matches(tree, sel)
	index := 0
	if n, has := json_number(sel["index"]); has {
		index = int(n)
	}
	if index < 0 || index >= len(matches) {
		fmt.sbprintf(&run.error, "no element matches %s (%d matched)", json_text(sel), len(matches))
		return {}, false
	}
	return matches[index], true
}

@(private = "file")
script_point :: proc(run: ^Script_Run, h: ^Host, sel: json.Object) -> (x, y: f32, id: u64, has_id: bool, ok: bool) {
	px, has_x := json_number(sel["x"])
	py, has_y := json_number(sel["y"])
	if has_x && has_y && len(sel) == 2 {
		return f32(px), f32(py), 0, false, true
	}
	tree, has_tree := script_tree(h)
	if !has_tree {
		fmt.sbprintf(&run.error, "the frame cannot be inspected")
		return
	}
	defer json.destroy_value(tree.value)
	el, found := script_pick(run, tree, sel)
	if !found {
		return
	}
	id, has_id = json_id(el["id"])
	drawn, is_drawn := el["drawn"].(json.Object)
	if !is_drawn {
		fmt.sbprintf(&run.error, "element %d (%s) is not drawn", id, json_text(el["role"]))
		return x, y, id, has_id, false
	}
	dx, _ := json_number(drawn["x"])
	dy, _ := json_number(drawn["y"])
	dw, _ := json_number(drawn["width"])
	dh, _ := json_number(drawn["height"])
	return f32(dx + dw / 2), f32(dy + dh / 2), id, has_id, true
}

// script_check evaluates an expect/wait condition: a selector that must
// match (or, with "missing": true, must not).
@(private = "file")
script_check :: proc(run: ^Script_Run, h: ^Host, cond: json.Object, report: bool) -> bool {
	tree, ok := script_tree(h)
	if !ok {
		if report {
			fmt.sbprintf(&run.error, "the frame cannot be inspected")
		}
		return false
	}
	defer json.destroy_value(tree.value)
	matches := script_matches(tree, cond)
	missing, _ := cond["missing"].(json.Boolean)
	index := 0
	if n, has := json_number(cond["index"]); has {
		index = int(n)
	}
	pass := missing ? len(matches) == 0 : index < len(matches)
	if pass || !report {
		return pass
	}
	if missing {
		nid, _ := json_id(matches[0]["id"])
		fmt.sbprintf(&run.error, "expected no element matching %s, found id %d", json_text(cond), nid)
		return false
	}
	// Name what differs on the elements the id/role part selects.
	sel := make(json.Object, context.temp_allocator)
	for k in ([?]string{"id", "role"}) {
		if v, has := cond[k]; has {
			sel[k] = v
		}
	}
	candidates := script_matches(tree, sel)
	fmt.sbprintf(&run.error, "expected %s", json_text(cond))
	if len(candidates) == 0 {
		fmt.sbprintf(&run.error, "; no element has %s", json_text(sel))
		return false
	}
	el := candidates[min(index, len(candidates) - 1)]
	for k, want in cond {
		if k == "index" || k == "missing" || k == "id" || k == "role" {
			continue
		}
		got, has := el[k]
		if !has {
			fmt.sbprintf(&run.error, "; %s is absent", k)
		} else if !json_subset(want, got) {
			fmt.sbprintf(&run.error, "; %s is %s", k, json_text(got))
		}
	}
	return false
}

@(private = "file")
script_calls_check :: proc(run: ^Script_Run, want: json.Array) -> bool {
	pending := &run.tracer.pending
	defer {
		for c in pending {
			delete(c)
		}
		clear(pending)
	}
	got := make([dynamic]json.Value, context.temp_allocator)
	for c in pending {
		v, _ := json_parse(c, context.temp_allocator)
		append(&got, v)
	}
	ok := len(got) == len(want)
	if ok {
		for i in 0 ..< len(want) {
			if !json_subset(want[i], got[i]) {
				ok = false
				break
			}
		}
	}
	if !ok {
		fmt.sbprintf(&run.error, "expected calls %s, got [", json_text(json.Value(want)))
		for c, i in pending {
			if i > 0 {
				strings.write_byte(&run.error, ',')
			}
			strings.write_string(&run.error, c)
		}
		strings.write_byte(&run.error, ']')
	}
	return ok
}

@(private = "package")
script_calls_check_for_test :: proc(run: ^Script_Run, want: json.Array) -> bool {
	return script_calls_check(run, want)
}

// host_driver_line answers one driver request line in process, on the
// socket's own path: the same routing, the .Driver origin, a rebuild when it
// applied.
host_driver_line :: proc(h: ^Host, srv: ^driver.Server, line: string) -> (reply: string, failed: bool) {
	prev_host := dispatch_host
	dispatch_host = h
	prev_driver_rebuild := driver_will_rebuild_on_applied
	driver_will_rebuild_on_applied = true
	defer {
		driver_will_rebuild_on_applied = prev_driver_rebuild
		dispatch_host = prev_host
	}
	driver_action := Action_Dispatch{handler = h.app.handle, user_data = h.app.user_data, origin = .Driver, host = h}
	driver_handler: dagda.Action_Handler = h.app.handle != nil || h.app.on_dropdown != nil || h.app.on_color != nil || h.app.on_action != nil ? action_dispatch_trampoline : nil
	applied: bool
	reply, applied = driver.server_dispatch_line(srv, host_driver_frame(h)^, driver_handler, &driver_action, h.app.edits, h.app.edits.handler != nil, line)
	if applied {
		if !host_rebuild_cb(h) {
			return reply, true
		}
		h.needs_redraw = true
	}
	h.has_focus_restore = false
	return reply, !host_sync_text_selection(h)
}

@(private = "file")
script_driver :: proc(run: ^Script_Run, h: ^Host, step: Script_Step, line: string) -> (ok: bool, fatal: bool) {
	reply: string
	failed: bool
	if run.driver_line != nil {
		reply, failed = run.driver_line(run.multi_ctx, run.step_has_window, run.step_window, line)
	} else {
		reply, failed = host_driver_line(h, run.srv, line)
	}
	defer delete(reply)
	strings.write_string(&run.detail, `,"reply":`)
	trace_write_redacted(&run.detail, reply)
	if failed {
		fmt.sbprintf(&run.error, "the frame could not be rebuilt")
		return false, true
	}
	got, parsed := json_parse(reply, context.temp_allocator)
	want := step.reply
	if want == nil {
		ok_obj := make(json.Object, context.temp_allocator)
		ok_obj["ok"] = json.Boolean(true)
		want = ok_obj
	}
	if !parsed || !json_subset(want, got) {
		fmt.sbprintf(&run.error, "expected reply %s, got %s", json_text(want), reply)
		return false, false
	}
	return true, false
}

@(private = "file")
script_input_kind :: proc(verb: Script_Verb) -> string {
	switch verb {
	case .Click, .Right_Click, .Move, .Key, .Text, .Preedit:
		return "local"
	case .Invoke, .Driver:
		return "driver"
	case .Wait, .Expect, .Calls:
		return "check"
	case .Snap, .Tree:
		return "checkpoint"
	}
	return ""
}

// script_driver_step sends a driver step's request, its "id" selector
// resolved to an ID now, and checks the reply.
@(private = "file")
script_driver_step :: proc(run: ^Script_Run, h: ^Host, step: Script_Step) -> (ok: bool, fatal: bool) {
	req, is_obj := step.arg.(json.Object)
	sel, by_selector := req["id"].(json.Object)
	if !is_obj || !by_selector {
		return script_driver(run, h, step, json_text(step.arg))
	}
	// "id": {selector} names the element as a target does; the request
	// goes out with the ID it resolves to now.
	tree, has_tree := script_tree(h)
	if !has_tree {
		fmt.sbprintf(&run.error, "the frame cannot be inspected")
		return false, false
	}
	el, found := script_pick(run, tree, sel)
	n, _ := json_id(el["id"])
	json.destroy_value(tree.value)
	if !found {
		return false, false
	}
	fmt.sbprintf(&run.detail, `,"id":%d`, n)
	resolved := make(json.Object, context.temp_allocator)
	for k, v in req {
		resolved[k] = v
	}
	resolved["id"] = json_id_value(n)
	return script_driver(run, h, step, json_text(json.Value(resolved)))
}

// script_begin runs step k (1-based). It returns false when the step failed
// at once; a wait that is not yet true leaves run.waiting set.
@(private = "file")
script_begin :: proc(run: ^Script_Run, h: ^Host, k: int) -> (ok: bool, fatal: bool) {
	step := run.steps[k - 1]
	switch step.verb {
	case .Click, .Right_Click, .Move:
		sel := step.arg.(json.Object)
		x, y, id, has_id, found := script_point(run, h, sel)
		if !found {
			return false, false
		}
		if has_id {
			fmt.sbprintf(&run.detail, `,"id":%d`, id)
		}
		fmt.sbprintf(&run.detail, `,"point":{{"x":%.2f,"y":%.2f}}`, x, y)
		pushed: bool
		#partial switch step.verb {
		case .Click:       pushed = push_sdl_click(h.window, x, y)
		case .Right_Click: pushed = push_sdl_right_click(h.window, x, y)
		case .Move:        pushed = push_sdl_hover(h.window, x, y)
		}
		if !pushed {
			fmt.sbprintf(&run.error, "SDL refused the event: %s", sdl.GetError())
			return false, false
		}
	case .Key:
		name := string(step.arg.(json.String))
		// "primary+" is Command on macOS and Ctrl elsewhere, so one script
		// runs on every desktop host.
		if strings.has_prefix(name, "primary+") {
			name = fmt.tprintf("%s+%s", ODIN_OS == .Darwin ? "cmd" : "ctrl", name[len("primary+"):])
		}
		if !push_sdl_key(h.window, name) {
			fmt.sbprintf(&run.error, "unknown key %q", name)
			return false, false
		}
	case .Text, .Preedit:
		text := string(step.arg.(json.String))
		pushed := step.verb == .Text ? push_sdl_text_input(h, text) : push_sdl_preedit(h, text)
		if !pushed {
			fmt.sbprintf(&run.error, "SDL refused the text event")
			return false, false
		}
	case .Invoke:
		sel := step.arg.(json.Object)
		tree, has := script_tree(h)
		if !has {
			fmt.sbprintf(&run.error, "the frame cannot be inspected")
			return false, false
		}
		el, found := script_pick(run, tree, sel)
		n, _ := json_id(el["id"])
		json.destroy_value(tree.value)
		if !found {
			return false, false
		}
		fmt.sbprintf(&run.detail, `,"id":%d`, n)
		line := fmt.tprintf(`{{"op":"invoke","id":%d,"action":%s}}`, n, json_quote(step.action))
		return script_driver(run, h, step, line)
	case .Driver:
		if !step.poll {
			return script_driver_step(run, h, step)
		}
		// A polled request is sent again until it matches, so it must not
		// change the app.
		if run.srv != nil {
			if access, known, _ := driver.request_access(run.srv, json_text(step.arg)); known && access != .Read {
				fmt.sbprintf(&run.error, "a driver step with timeout_ms sends its request again until the reply matches, so it must be read-only; %s changes the app", json_text(step.arg.(json.Object)["op"]))
				return false, false
			}
		}
		run.last_poll = sdl.GetTicks()
		ok, fatal = script_driver_step(run, h, step)
		if !ok && !fatal {
			strings.builder_reset(&run.error)
			strings.builder_reset(&run.detail)
			run.waiting = true
			run.wait_start = run.last_poll
			return true, false
		}
		return ok, fatal
	case .Wait:
		if !script_check(run, h, step.arg.(json.Object), false) {
			run.waiting = true
			run.wait_start = sdl.GetTicks()
		}
	case .Expect:
		return script_check(run, h, step.arg.(json.Object), true), false
	case .Calls:
		return script_calls_check(run, step.arg.(json.Array)), false
	case .Snap, .Tree:
		path := string(step.arg.(json.String))
		info, has := host_view_info(h)
		if !has {
			fmt.sbprintf(&run.error, "the frame cannot be captured")
			return false, false
		}
		data: []u8
		captured: bool
		b: strings.Builder
		if step.verb == .Snap {
			data, captured = host_capture_png(h, {width = info.pixel_width, height = info.pixel_height})
		} else {
			strings.builder_init(&b)
			driver.write_tree(&b, host_driver_frame(h)^, info)
			strings.write_byte(&b, '\n')
			data, captured = b.buf[:], true
		}
		defer if step.verb == .Snap { delete(data) } else { strings.builder_destroy(&b) }
		// A checkpoint makes its own directory (relative to the app's cwd).
		if dir, _ := filepath.split(path); len(dir) > 0 {
			_ = os.make_directory_all(dir)
		}
		if !captured || os.write_entire_file(path, data) != nil {
			fmt.sbprintf(&run.error, "could not write %s", path)
			return false, false
		}
	}
	return true, false
}

// script_step_record writes the "step" record that opens step k.
@(private = "file")
script_step_record :: proc(run: ^Script_Run, k: int) {
	t := run.tracer
	step := run.steps[k - 1]
	b := trace_begin(t, "step")
	fmt.sbprintf(b, `,"step":%d,"verb":"%s","input":"%s"`, k, SCRIPT_VERB_NAMES[step.verb], script_input_kind(step.verb))
	h := trace_host(t)
	masked_focused := h != nil && h.text_edit.focused && host_is_masked_field(h, h.text_edit.active_id)
	redact_step := false
	if masked_focused {
		if step.verb == .Text || step.verb == .Preedit {
			redact_step = true
		} else if step.verb == .Key {
			if ks, is_s := step.arg.(json.String); is_s && !trace_key_name_is_safe_in_masked_field(string(ks)) {
				redact_step = true
			}
		}
	}
	arg_buf: strings.Builder
	defer strings.builder_destroy(&arg_buf)
	arg_redacted := false
	if !redact_step {
		raw_arg := json_text(step.arg)
		trace_write_redacted(&arg_buf, raw_arg, h)
		arg_redacted = strings.to_string(arg_buf) != raw_arg && strings.contains(strings.to_string(arg_buf), `"[redacted]"`)
	}
	if len(step.name) > 0 {
		strings.write_string(b, `,"name":`)
		if redact_step || arg_redacted {
			trace_quote(b, "[redacted]")
		} else {
			trace_quote(b, step.name)
		}
	}
	strings.write_string(b, `,"arg":`)
	if redact_step {
		trace_quote(b, "[redacted]")
	} else {
		strings.write_string(b, strings.to_string(arg_buf))
	}
	trace_end(t)
	run.step_line = t.line
}

// script_finish writes the "step_result" record that closes the current step.
@(private = "file")
script_finish :: proc(run: ^Script_Run, h: ^Host, ok: bool) {
	t := run.tracer
	k := run.current
	if k > 0 {
		b := trace_begin(t, "step_result")
		fmt.sbprintf(b, `,"step":%d,"verb":"%s","step_line":%d`, k, SCRIPT_VERB_NAMES[run.steps[k - 1].verb], run.step_line)
		strings.write_string(b, strings.to_string(run.detail))
		fmt.sbprintf(b, `,"frame_serial_before":%d,"ok":%v`, run.serial_before, ok)
		if !ok {
			strings.write_string(b, `,"error":`)
			trace_quote(b, strings.to_string(run.error))
		}
		trace_end(t)
	}
	strings.builder_reset(&run.detail)
}

@(private = "file")
script_fail :: proc(run: ^Script_Run, h: ^Host) {
	k := run.current
	step := run.steps[k - 1]
	script_finish(run, h, false)
	label := SCRIPT_VERB_NAMES[step.verb]
	if k - 1 < len(run.sources) {
		src := run.sources[k - 1]
		fmt.eprintf("test %s:%d failed (%s, step %d): %s\n  %s\n", run.path, src.line, src.test, k, src.text, strings.to_string(run.error))
	} else if len(step.name) > 0 {
		fmt.eprintf("script %s: step %d (%s %q) failed: %s\n", run.path, k, label, step.name, strings.to_string(run.error))
	} else {
		fmt.eprintf("script %s: step %d (%s) failed: %s\n", run.path, k, label, strings.to_string(run.error))
	}
	if png, captured := script_capture_failure(run, h); captured {
		fmt.eprintf("  capture %s\n", png)
	}
	if run.tracer.write_failed {
		fmt.eprintf("  trace %s is incomplete (%v)\n", run.tracer.path, run.tracer.write_error)
	} else if run.tracer.file != nil {
		fmt.eprintf("  trace %s line %d (the step starts at line %d)\n", run.tracer.path, run.tracer.line, run.step_line)
	}
	run.failed = true
	run.done = true
}

// script_capture_failure writes a PNG of the window as the failed step left
// it, NAME.failure.png in the app's working directory (NAME is the script's
// file name without its extension).
@(private = "file")
script_capture_failure :: proc(run: ^Script_Run, h: ^Host) -> (path: string, ok: bool) {
	info, has := host_view_info(h)
	if !has {
		return "", false
	}
	data, captured := host_capture_png(h, {width = info.pixel_width, height = info.pixel_height})
	if !captured {
		return "", false
	}
	defer delete(data)
	name := fmt.tprintf("%s.failure.png", filepath.stem(run.path))
	if os.write_entire_file(name, data) != nil {
		return "", false
	}
	// Print where it is, wherever the app was started from.
	if abs, err := filepath.abs(name, context.temp_allocator); err == nil {
		return abs, true
	}
	return name, true
}

// script_step_host is the window step acts on: its "window", or the active
// one. Under run the one window is 1, and fallback is it.
@(private = "file")
script_step_host :: proc(run: ^Script_Run, fallback: ^Host, step: Script_Step) -> (^Host, bool) {
	if run.window_host != nil {
		return run.window_host(run.multi_ctx, step.has_window, step.window)
	}
	if fallback == nil || (step.has_window && step.window != 1) {
		return nil, false
	}
	return fallback, true
}

// script_tick advances the script by at most one step. The host calls it
// once per pass of its event loop, after events and driver requests, so the
// effects of an input step (events SDL delivers on the next pass) belong to
// that step until the next one begins.
script_tick :: proc(run: ^Script_Run, fallback: ^Host) -> (done: bool, exit_code: int) {
	// No free_all here: the loop frees its temp memory at the end of the
	// pass, after the code that runs after this step.
	if run.done {
		return true, run.failed ? 1 : 0
	}
	h := fallback
	if run.waiting {
		step := run.steps[run.current - 1]
		resolved, open := script_step_host(run, fallback, step)
		if !open {
			strings.builder_reset(&run.error)
			fmt.sbprintf(&run.error, "window %d is not open", step.window)
			script_fail(run, fallback)
			return true, 1
		}
		h = resolved
		if step.verb == .Driver {
			// A polled driver step (#520): send it again, not every pass.
			now := sdl.GetTicks()
			if now - run.last_poll < SCRIPT_POLL_INTERVAL_MS && now - run.wait_start < step.timeout_ms {
				return false, 0
			}
			run.last_poll = now
			strings.builder_reset(&run.error)
			strings.builder_reset(&run.detail)
			trace_inject_source = .Script
			ok, fatal := script_driver_step(run, h, step)
			trace_inject_source = .Device
			if ok {
				run.waiting = false
			} else if fatal || now - run.wait_start >= step.timeout_ms {
				if !fatal {
					last := strings.clone(strings.to_string(run.error), context.temp_allocator)
					strings.builder_reset(&run.error)
					fmt.sbprintf(&run.error, "timed out after %d ms: %s", step.timeout_ms, last)
				}
				script_fail(run, h)
				return true, 1
			} else {
				return false, 0
			}
		} else if script_check(run, h, step.arg.(json.Object), false) {
			run.waiting = false
		} else if sdl.GetTicks() - run.wait_start >= step.timeout_ms {
			strings.builder_reset(&run.error)
			fmt.sbprintf(&run.error, "timed out after %d ms: ", step.timeout_ms)
			_ = script_check(run, h, step.arg.(json.Object), true)
			script_fail(run, h)
			return true, 1
		} else {
			return false, 0
		}
	}
	// Let SDL deliver what the previous step queued before the next begins.
	if run.current > 0 && sdl.HasEvents(.FIRST, .LAST) {
		return false, 0
	}
	if run.current > 0 {
		// The step being closed reports its own window's state.
		if closing, open := script_step_host(run, fallback, run.steps[run.current - 1]); open {
			h = closing
		}
	}
	script_finish(run, h, true)
	if run.current >= len(run.steps) {
		run.done = true
		if len(run.sources) > 0 {
			tests := 0
			for src, i in run.sources {
				if i == 0 || src.test != run.sources[i - 1].test {
					tests += 1
				}
			}
			fmt.printf("test %s: %d tests (%d steps) passed\n", run.path, tests, len(run.steps))
		} else {
			fmt.printf("script %s: %d steps passed\n", run.path, len(run.steps))
		}
		_ = os.flush(os.stdout)
		return true, 0
	}
	run.current += 1
	strings.builder_reset(&run.error)
	step := run.steps[run.current - 1]
	resolved, open := script_step_host(run, fallback, step)
	run.serial_before = open ? resolved.frame_serial : 0
	script_step_record(run, run.current)
	if !open {
		fmt.sbprintf(&run.error, "window %d is not open", step.window)
		script_fail(run, fallback)
		return true, 1
	}
	h = resolved
	run.step_window, run.step_has_window = step.window, step.has_window
	trace_inject_source = .Script
	ok, _ := script_begin(run, h, run.current)
	trace_inject_source = .Device
	if !ok {
		script_fail(run, h)
		return true, 1
	}
	return false, 0
}
