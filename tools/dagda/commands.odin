package main

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "dagda:dagda/driver"

cmd_list :: proc(o: ^Options) -> int {
	if len(o.socket) > 0 {
		return emit_error(o, nil, bad_args("list reads the registry; --socket does not apply"))
	}
	records, _ := driver.registry_list()
	b: strings.Builder
	strings.builder_init(&b)
	h: strings.Builder
	strings.builder_init(&h)
	strings.write_string(&b, `{"apps":[`)
	n := 0
	for r in records {
		if !target_matches(o, r) {
			continue
		}
		if n > 0 {
			strings.write_byte(&b, ',')
		}
		n += 1
		fmt.sbprintf(&b, `{{"pid":%d,"app":`, r.pid)
		driver.write_json_string(&b, r.app)
		strings.write_string(&b, `,"title":`)
		driver.write_json_string(&b, r.title)
		strings.write_string(&b, `,"socket":`)
		driver.write_json_string(&b, r.socket)
		strings.write_string(&b, `,"exe":`)
		driver.write_json_string(&b, r.exe)
		fmt.sbprintf(&b, `,"started_ms":%d,"auth":%v,"windows":`, r.started_ms, r.auth)
		windows := list_windows(o, r)
		strings.write_string(&b, windows)
		strings.write_byte(&b, '}')
		fmt.sbprintf(&h, "%-8d %-16s %-30q %s%s\n", r.pid, r.app, r.title, r.socket, r.auth ? "  (auth)" : "")
	}
	strings.write_string(&b, "]}")
	if n == 0 {
		strings.write_string(&h, "no running apps registered (start one with --driver)\n")
	}
	return emit_ok(o, nil, strings.to_string(b), strings.to_string(h))
}

// list_windows asks a listed app for its windows (about), briefly; an app
// that needs a token, or does not answer, is reported with its title only.
list_windows :: proc(o: ^Options, r: driver.Registry_Record) -> string {
	fallback := fmt.tprintf(`[{{"title":%s}}]`, quote(r.title))
	if r.auth && len(o.token_file) == 0 {
		return fallback
	}
	c, ok := conn_open(r.socket, min(o.timeout_s, 2))
	if !ok {
		return fallback
	}
	defer conn_close(&c)
	if _, bad := authenticate(&c, o.token_file); bad {
		return fallback
	}
	reply, _, bad := request(&c, `{"op":"about"}`, false)
	if bad {
		return fallback
	}
	v, perr := json.parse_string(reply, parse_integers = true)
	if perr != nil {
		return fallback
	}
	obj, _ := v.(json.Object)
	windows, has := obj["windows"]
	if !has {
		return fallback
	}
	return value_string(windows)
}

quote :: proc(s: string) -> string {
	b: strings.Builder
	strings.builder_init(&b)
	driver.write_json_string(&b, s)
	return strings.to_string(b)
}

cmd_with_app :: proc(o: ^Options) -> int {
	// Validate arguments before touching any app.
	switch o.command {
	case "invoke", "edit":
		if !has_selector(o) {
			return emit_error(o, nil, bad_args(fmt.tprintf("%s needs an element: --id, --role or --text", o.command)))
		}
	case "capture":
		if len(o.out) == 0 {
			return emit_error(o, nil, bad_args("capture needs --out FILE.png"))
		}
	case "input":
		if len(o.positional) == 0 {
			return emit_error(o, nil, bad_args("input needs a kind: click, double-click, right-click, move, wheel, key or text"))
		}
		switch o.positional[0] {
		case "click", "double-click", "right-click", "move":
			if has_selector(o) == (o.has_x || o.has_y) || (o.has_x != o.has_y) {
				return emit_error(o, nil, bad_args("pointer input needs an element (--id/--role/--text) or --x X --y Y, not both"))
			}
			if o.has_modifiers && o.positional[0] != "click" && o.positional[0] != "double-click" {
				return emit_error(o, nil, bad_args("--modifiers goes with input click, double-click or wheel"))
			}
		case "wheel":
			if has_selector(o) == (o.has_x || o.has_y) || (o.has_x != o.has_y) {
				return emit_error(o, nil, bad_args("wheel input needs an element (--id/--role/--text) or --x X --y Y, not both"))
			}
			if !o.has_dx && !o.has_dy {
				return emit_error(o, nil, bad_args("input wheel needs --dx DX and/or --dy DY"))
			}
		case "key", "text":
			if o.has_modifiers {
				return emit_error(o, nil, bad_args("--modifiers goes with input click, double-click or wheel; name key modifiers in the key, as in ctrl+a"))
			}
			if len(o.positional) != 2 {
				return emit_error(o, nil, bad_args(fmt.tprintf("input %s needs exactly one argument", o.positional[0])))
			}
		case:
			return emit_error(o, nil, bad_args(fmt.tprintf("unknown input kind %q", o.positional[0])))
		}
	case "clock":
		if len(o.positional) == 0 || len(o.positional) > 2 {
			return emit_error(o, nil, bad_args("clock needs: now, +<ms>, advance <ms>, or settle [max_ms]"))
		}
		sub := o.positional[0]
		if sub == "now" {
			if len(o.positional) != 1 {
				return emit_error(o, nil, bad_args("clock now takes no extra arguments"))
			}
		} else if sub == "settle" {
			if len(o.positional) == 2 {
				if _, ok_m := strconv.parse_u64(o.positional[1]); !ok_m {
					return emit_error(o, nil, bad_args("clock settle max_ms must be a non-negative integer"))
				}
			}
		} else if strings.has_prefix(sub, "+") {
			if len(o.positional) != 1 {
				return emit_error(o, nil, bad_args("clock +<ms> takes no extra arguments"))
			}
			if _, ok_ms := strconv.parse_u64(sub[1:]); !ok_ms {
				return emit_error(o, nil, bad_args("clock +<ms> needs a non-negative integer"))
			}
		} else if sub == "advance" {
			if len(o.positional) != 2 {
				return emit_error(o, nil, bad_args("clock advance needs <ms>"))
			}
			if _, ok_ms := strconv.parse_u64(o.positional[1]); !ok_ms {
				return emit_error(o, nil, bad_args("clock advance <ms> needs a non-negative integer"))
			}
		} else {
			return emit_error(o, nil, bad_args(fmt.tprintf("unknown clock command %q (expected now, +<ms>, advance <ms>, or settle)", sub)))
		}
	}
	if o.command == "edit" {
		kinds := int(o.has_set_text) + int(o.has_rect) + int(o.none)
		if kinds != 1 {
			return emit_error(o, nil, bad_args("edit needs exactly one of --set-text TEXT, --rect X Y W H, --none"))
		}
	}
	if o.command != "input" && o.command != "clock" && len(o.positional) > 0 {
		return emit_error(o, nil, bad_args(fmt.tprintf("unexpected argument %q", o.positional[0])))
	}

	wait := deadline_in(o.wait_s)
	t, c, err, failed := connect_target(o, wait)
	if failed {
		return emit_error(o, len(t.socket) > 0 ? &t : nil, err)
	}
	defer conn_close(&c)
	if err, failed := check_build(o, &t); failed {
		return emit_error(o, &t, err)
	}
	if t.stale.stale && !o.json {
		fmt.eprintf("dagda %s: warning: %s was built from older sources than %s (--allow-stale)\n", o.command, len(t.app) > 0 ? t.app : "the app", t.stale.source_dir)
	}

	switch o.command {
	case "inspect": return run_inspect(o, &t, &c, wait)
	case "capture": return run_capture(o, &t, &c, wait)
	case "invoke":  return run_invoke(o, &t, &c, wait)
	case "edit":    return run_edit(o, &t, &c, wait)
	case "input":   return run_input(o, &t, &c, wait)
	case "wait":    return run_wait(o, &t, &c, wait)
	case "clock":   return run_clock(o, &t, &c, wait)
	case "logs":    return run_logs(o, &t, &c, wait)
	case "perf":    return run_perf(o, &t, &c, wait)
	case "prefer":  return run_prefer(o, &t, &c, wait)
	}
	return EXIT_FAILED
}

elements_result :: proc(elements: []Element) -> (result: string, human: string) {
	b: strings.Builder
	strings.builder_init(&b)
	h: strings.Builder
	strings.builder_init(&h)
	strings.write_string(&b, `{"elements":[`)
	for el, i in elements {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		strings.write_string(&b, el.raw)
		element_human(&h, el)
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b), strings.to_string(h)
}

run_inspect :: proc(o: ^Options, t: ^Target, c: ^Conn, wait: Deadline) -> int {
	if !has_selector(o) {
		elements, e, bad := fetch_elements(c, o.tree)
		if bad {
			return emit_error(o, t, e)
		}
		result, human := elements_result(elements[:])
		return emit_ok(o, t, result, human)
	}
	matches, e, bad := resolve_elements(o, c, wait, false, o.tree)
	if bad {
		return emit_error(o, t, e)
	}
	result, human := elements_result(matches[:])
	return emit_ok(o, t, result, human)
}

run_wait :: proc(o: ^Options, t: ^Target, c: ^Conn, wait: Deadline) -> int {
	if !has_selector(o) && !o.has_text_is {
		return emit_ok(o, t, "{}", fmt.tprintf("%s (pid %d) is up", t.app, t.pid))
	}
	matches, e, bad := resolve_elements(o, c, wait, false)
	if bad {
		return emit_error(o, t, e)
	}
	h: strings.Builder
	strings.builder_init(&h)
	element_human(&h, matches[0])
	return emit_ok(o, t, fmt.tprintf(`{{"element":%s}}`, matches[0].raw), strings.to_string(h))
}

run_invoke :: proc(o: ^Options, t: ^Target, c: ^Conn, wait: Deadline) -> int {
	matches, e, bad := resolve_elements(o, c, wait, true)
	if bad {
		return emit_error(o, t, e)
	}
	id := matches[0].id
	action := len(o.action) > 0 ? o.action : "activate"
	line := fmt.tprintf(`{{"op":"invoke","id":%d,"action":%s}}`, id, quote(action))
	reply, re, rbad := request(c, line, true)
	if rbad {
		return emit_error(o, t, re)
	}
	return emit_ok(o, t, fmt.tprintf(`{{"id":%d,"action":%s,"reply":%s}}`, id, quote(action), reply), fmt.tprintf("invoked %s on %d", action, id))
}

run_capture :: proc(o: ^Options, t: ^Target, c: ^Conn, wait: Deadline) -> int {
	line := `{"op":"capture"}`
		if has_selector(o) {
		matches, e, bad := resolve_elements(o, c, wait, true)
		if bad {
			return emit_error(o, t, e)
		}
		line = fmt.tprintf(`{{"op":"capture","id":%d}}`, matches[0].id)
	}
	reply, e, bad := request(c, line, false)
	if bad {
		return emit_error(o, t, e)
	}
	marker :: `,"data":"`
	start := strings.index(reply, marker)
	if start < 0 || !strings.has_suffix(reply, `"}`) {
		return emit_error(o, t, {code = "App_Error", phase = "reply", message = "the capture reply has no image data"})
	}
	png, derr := base64.decode(reply[start + len(marker):len(reply) - 2])
	if derr != nil {
		return emit_error(o, t, {code = "App_Error", phase = "reply", message = "the capture data is not base64"})
	}
	if werr := os.write_entire_file(o.out, png); werr != nil {
		return emit_error(o, t, {code = "Write_Failed", phase = "output", message = fmt.tprintf("cannot write %s", o.out)})
	}
	// The reply's metadata (sizes, frame serial, element), without the data,
	// plus where the PNG went.
	result := fmt.tprintf(`%s,"out":%s}`, reply[:start], quote(o.out))
	result = strings.concatenate({`{`, result[len(`{"ok":true,`):]}) if strings.has_prefix(result, `{"ok":true,`) else result
	return emit_ok(o, t, result, fmt.tprintf("wrote %s (%d bytes)", o.out, len(png)))
}

run_edit :: proc(o: ^Options, t: ^Target, c: ^Conn, wait: Deadline) -> int {
	matches, e, bad := resolve_elements(o, c, wait, true)
	if bad {
		return emit_error(o, t, e)
	}
	id := matches[0].id
	reply, re, rbad := request(c, fmt.tprintf(`{{"op":"edits","id":%d}}`, id), false)
	if rbad {
		return emit_error(o, t, re)
	}
	v, _ := json.parse_string(reply, parse_integers = true)
	obj, _ := v.(json.Object)
	revision, _ := obj["revision"].(json.Integer)
	edits, _ := obj["edits"].(json.Array)
	kind := o.has_set_text ? "text" : o.has_rect ? "rect" : "none"
	chosen := ""
	names: [dynamic]string
	for ed in edits {
		eo, _ := ed.(json.Object)
		name, _ := eo["name"].(json.String)
		arg, _ := eo["argument"].(json.String)
		if len(o.edit) > 0 {
			if string(name) == o.edit {
				if string(arg) != kind {
					return emit_error(o, t, {code = "No_Edit", phase = "resolve",
						message = fmt.tprintf("edit %q takes a %s argument, not %s", o.edit, string(arg), kind)})
				}
				chosen = o.edit
			}
		} else if string(arg) == kind {
			append(&names, string(name))
		}
	}
	if len(o.edit) == 0 {
		if len(names) == 1 {
			chosen = names[0]
		} else if len(names) > 1 {
			b: strings.Builder
			strings.builder_init(&b)
			strings.write_byte(&b, '[')
			for n, i in names {
				if i > 0 { strings.write_byte(&b, ',') }
				driver.write_json_string(&b, n)
			}
			strings.write_byte(&b, ']')
			return emit_error(o, t, {code = "Ambiguous_Edit", phase = "resolve",
				message = fmt.tprintf("element %d has %d edits that take %s", id, len(names), kind),
				candidates = strings.to_string(b), hint = "choose one with --edit NAME"})
		}
	}
	if len(chosen) == 0 {
		return emit_error(o, t, {code = "No_Edit", phase = "resolve",
			message = len(o.edit) > 0 ? fmt.tprintf("element %d has no edit %q", id, o.edit) : fmt.tprintf("element %d has no edit that takes %s", id, kind),
			hint = fmt.tprintf("its edits: %s", value_string(edits))})
	}
	rev := o.has_revision ? o.revision : i64(revision)
	arg: string
	switch kind {
	case "text": arg = fmt.tprintf(`{{"kind":"text","text":%s}}`, quote(o.set_text))
	case "rect": arg = fmt.tprintf(`{{"kind":"rect","rect":{{"x":%g,"y":%g,"width":%g,"height":%g}}}}`, o.rect[0], o.rect[1], o.rect[2], o.rect[3])
	case:        arg = `{"kind":"none"}`
	}
	op := o.preview ? "preview" : "commit"
	line := fmt.tprintf(`{{"op":"%s","id":%d,"edit":%s,"base_revision":%d,"argument":%s}}`, op, id, quote(chosen), rev, arg)
	result_reply, ce, cbad := request(c, line, !o.preview)
	if cbad {
		return emit_error(o, t, ce)
	}
	return emit_ok(o, t, fmt.tprintf(`{{"id":%d,"edit":%s,"revision":%d,"preview":%v,"reply":%s}}`, id, quote(chosen), rev, o.preview, result_reply),
		fmt.tprintf("%s %s on %d at revision %d", o.preview ? "previewed" : "committed", chosen, id, rev))
}

run_input :: proc(o: ^Options, t: ^Target, c: ^Conn, wait: Deadline) -> int {
	kind := o.positional[0]
	b: strings.Builder
	strings.builder_init(&b)
	fmt.sbprintf(&b, `{{"op":"input","kind":%s`, quote(kind))
	result: strings.Builder
	strings.builder_init(&result)
	fmt.sbprintf(&result, `{{"kind":%s`, quote(kind))
	switch kind {
	case "click", "double-click", "right-click", "move", "wheel":
		x, y := o.x, o.y
		if has_selector(o) {
			// Aim at what is painted, not the layout bounds: a scrolled or
			// clipped element's bounds can lie partly outside its clip, and
			// a click there lands on something else.
			matches, e, bad := resolve_elements(o, c, wait, true, tree = true)
			if bad {
				return emit_error(o, t, e)
			}
			el := matches[0]
			ok: bool
			x, y, ok = element_click_point(el)
			if !ok {
				return emit_error(o, t, {code = "Not_Visible", phase = "resolve",
					message = fmt.tprintf("element %d is not painted anywhere (clipped or scrolled out of view)", el.id),
					hint = "scroll it into view first, use dagda invoke for its action, or give --x/--y"})
			}
			// Confirm the element (or for an inline link, its parent label) is what a press there would hit.
			hit, he, hbad := request(c, fmt.tprintf(`{{"op":"hit-test","x":%g,"y":%g}}`, x, y), false)
			if hbad {
				return emit_error(o, t, he)
			}
			hit_id, hit_found, hit_ok := driver.extract_top_level_u64(hit, "id")
			want_hit_id := el.is_link ? el.parent_id : el.id
			if !hit_found || !hit_ok || hit_id != want_hit_id {
				what := "nothing"
				if hit_found && hit_ok {
					what = fmt.tprintf("element %d", hit_id)
				}
				return emit_error(o, t, {code = "Covered", phase = "resolve",
					message = fmt.tprintf("a press at (%g, %g), the middle of element %d's visible area, would hit %s", x, y, el.id, what),
					hint = "uncover it first, use dagda invoke for its action, or give --x/--y"})
			}
			fmt.sbprintf(&result, `,"id":%d`, el.id)
		}
		fmt.sbprintf(&b, `,"x":%g,"y":%g`, x, y)
		fmt.sbprintf(&result, `,"x":%g,"y":%g`, x, y)
		if kind == "wheel" {
			if o.has_dx {
				fmt.sbprintf(&b, `,"dx":%g`, o.dx)
				fmt.sbprintf(&result, `,"dx":%g`, o.dx)
			}
			if o.has_dy {
				fmt.sbprintf(&b, `,"dy":%g`, o.dy)
				fmt.sbprintf(&result, `,"dy":%g`, o.dy)
			}
			if o.flipped {
				strings.write_string(&b, `,"flipped":true`)
				strings.write_string(&result, `,"flipped":true`)
			}
		}
		if o.has_modifiers {
			// The app checks the names (Malformed_Request) before queuing.
			fmt.sbprintf(&b, `,"modifiers":%s`, quote(o.modifiers))
			fmt.sbprintf(&result, `,"modifiers":%s`, quote(o.modifiers))
		}
	case "key":
		fmt.sbprintf(&b, `,"key":%s`, quote(o.positional[1]))
		fmt.sbprintf(&result, `,"key":%s`, quote(o.positional[1]))
	case "text":
		fmt.sbprintf(&b, `,"text":%s`, quote(o.positional[1]))
		fmt.sbprintf(&result, `,"text":%s`, quote(o.positional[1]))
	}
	strings.write_byte(&b, '}')
	reply, e, bad := request(c, strings.to_string(b), true)
	if bad {
		return emit_error(o, t, e)
	}
	// From here the input is queued in the app: any failure to confirm that
	// it was handled leaves its outcome unknown.
	unconfirmed :: proc(message: string) -> Cli_Error {
		return {code = "Unconfirmed", phase = "reply", may_have_applied = true, message = message,
			hint = "inspect before retrying: the input may or may not have been handled"}
	}
	v, _ := json.parse_string(reply, parse_integers = true)
	obj, _ := v.(json.Object)
	seq, has_seq := obj["seq"].(json.Integer)
	if !has_seq || seq <= 0 {
		return emit_error(o, t, unconfirmed("the app accepted the input without a sequence number to confirm it by"))
	}
	if tracked, has_tracked := obj["tracked"].(json.Boolean); has_tracked && !tracked {
		return emit_error(o, t, unconfirmed("the app queued the input but could not queue its completion marker"))
	}
	// Wait until the app reports the input handled.
	deadline := deadline_in(o.timeout_s)
	for {
		about, ae, abad := request(c, `{"op":"about"}`, false)
		if abad {
			ae.may_have_applied = true
			ae.message = fmt.tprintf("the input was queued, then: %s", ae.message)
			return emit_error(o, t, ae)
		}
		av, _ := json.parse_string(about, parse_integers = true)
		ao, _ := av.(json.Object)
		done, has_done := ao["input_done"].(json.Integer)
		if !has_done {
			return emit_error(o, t, unconfirmed("the app does not report handled input (no input_done in about)"))
		}
		if done >= seq {
			break
		}
		if passed(deadline) {
			return emit_error(o, t, {code = "Timeout", phase = "reply", may_have_applied = true,
				message = fmt.tprintf("the app did not handle the input within %gs (--timeout)", o.timeout_s)})
		}
		if !pause(10) {
			return emit_error(o, t, {code = "Cancelled", phase = "reply", may_have_applied = true, message = "cancelled after the input was queued"})
		}
	}
	fmt.sbprintf(&result, `,"seq":%d}`, seq)
	return emit_ok(o, t, strings.to_string(result), fmt.tprintf("%s handled", kind))
}

run_clock :: proc(o: ^Options, t: ^Target, c: ^Conn, wait: Deadline) -> int {
	_ = wait
	sub := o.positional[0]
	line := ""
	mutating := false
	if sub == "now" {
		line = `{"op":"clock"}`
	} else if sub == "settle" {
		mutating = true
		if len(o.positional) == 2 {
			max_ms, _ := strconv.parse_u64(o.positional[1])
			line = fmt.tprintf(`{{"op":"clock-settle","max_ms":%d}}`, max_ms)
		} else {
			line = `{"op":"clock-settle"}`
		}
	} else if strings.has_prefix(sub, "+") {
		mutating = true
		ms, _ := strconv.parse_u64(sub[1:])
		line = fmt.tprintf(`{{"op":"clock-advance","ms":%d}}`, ms)
	} else {
		mutating = true
		ms, _ := strconv.parse_u64(o.positional[1])
		line = fmt.tprintf(`{{"op":"clock-advance","ms":%d}}`, ms)
	}
	reply, e, bad := request(c, line, mutating)
	if bad {
		return emit_error(o, t, e)
	}
	result := strings.has_prefix(reply, `{"ok":true,`) ? strings.concatenate({`{`, reply[len(`{"ok":true,`):]}) : reply
	v, _ := json.parse_string(reply, parse_integers = true)
	obj, _ := v.(json.Object)
	now_ms, _ := obj["now_ms"].(json.Integer)
	driven, _ := obj["driven"].(json.Boolean)
	human := fmt.tprintf("clock now_ms=%d driven=%v", now_ms, driven)
	return emit_ok(o, t, result, human)
}

run_logs :: proc(o: ^Options, t: ^Target, c: ^Conn, wait: Deadline) -> int {
	_ = wait
	b: strings.Builder
	strings.builder_init(&b)
	strings.write_string(&b, `{"op":"logs"`)
	if o.has_cursor {
		fmt.sbprintf(&b, `,"cursor":%d`, o.cursor)
	}
	if o.has_limit {
		fmt.sbprintf(&b, `,"limit":%d`, o.limit)
	}
	if len(o.level) > 0 {
		fmt.sbprintf(&b, `,"level":%s`, quote(o.level))
	}
	strings.write_byte(&b, '}')
	reply, e, bad := request(c, strings.to_string(b), false)
	if bad {
		return emit_error(o, t, e)
	}
	result := strings.has_prefix(reply, `{"ok":true,`) ? strings.concatenate({`{`, reply[len(`{"ok":true,`):]}) : reply
	return emit_ok(o, t, result, result)
}

run_perf :: proc(o: ^Options, t: ^Target, c: ^Conn, wait: Deadline) -> int {
	_ = wait
	b: strings.Builder
	strings.builder_init(&b)
	strings.write_string(&b, `{"op":"perf"`)
	if o.has_limit {
		fmt.sbprintf(&b, `,"limit":%d`, o.limit)
	}
	strings.write_byte(&b, '}')
	reply, e, bad := request(c, strings.to_string(b), false)
	if bad {
		return emit_error(o, t, e)
	}
	result := strings.has_prefix(reply, `{"ok":true,`) ? strings.concatenate({`{`, reply[len(`{"ok":true,`):]}) : reply
	return emit_ok(o, t, result, result)
}

run_prefer :: proc(o: ^Options, t: ^Target, c: ^Conn, wait: Deadline) -> int {
	_ = wait
	b: strings.Builder
	strings.builder_init(&b)
	strings.write_string(&b, `{"op":"prefer"`)
	any := false
	if o.pref_reset {
		strings.write_string(&b, `,"reset":true`)
		any = true
	}
	if len(o.pref_appearance) > 0 {
		fmt.sbprintf(&b, `,"appearance":%s`, quote(o.pref_appearance))
		any = true
	}
	if o.has_pref_scale {
		fmt.sbprintf(&b, `,"text_scale":%g`, o.pref_text_scale)
		any = true
	}
	if o.has_pref_reduced {
		fmt.sbprintf(&b, `,"reduced_motion":%v`, o.pref_reduced)
		any = true
	}
	if o.has_pref_contrast {
		fmt.sbprintf(&b, `,"high_contrast":%v`, o.pref_contrast)
		any = true
	}
	if o.has_pref_locale {
		fmt.sbprintf(&b, `,"locale":%s`, quote(o.pref_locale))
		any = true
	}
	strings.write_byte(&b, '}')
	if !any {
		return emit_error(o, t, bad_args("prefer needs at least one option: --appearance, --text-scale, --reduced-motion, --high-contrast, --locale, or --reset"))
	}
	reply, e, bad := request(c, strings.to_string(b), true)
	if bad {
		return emit_error(o, t, e)
	}
	result := strings.has_prefix(reply, `{"ok":true,`) ? strings.concatenate({`{`, reply[len(`{"ok":true,`):]}) : reply
	return emit_ok(o, t, result, result)
}
