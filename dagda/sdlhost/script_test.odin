#+test
package sdlhost

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Issue #147: script loading, matching and callback tracing.

@(test)
test_script_json_subset :: proc(t: ^testing.T) {
	parse :: proc(s: string) -> json.Value {
		v, _ := json.parse_string(s, .JSON, true, context.temp_allocator)
		return v
	}
	defer free_all(context.temp_allocator)
	got := parse(`{"id":2,"text":"1","bounds":{"x":16,"y":64,"width":328.5},"drawn":null,"actions":["activate"]}`)
	yes := [?]string{`{}`, `{"id":2}`, `{"id":2.0,"text":"1"}`, `{"bounds":{"width":328.5}}`, `{"drawn":null}`, `{"actions":["activate"]}`}
	no := [?]string{`{"id":3}`, `{"text":1}`, `{"missing":1}`, `{"drawn":{}}`, `{"actions":[]}`, `{"bounds":{"x":"16"}}`}
	for w in yes {
		testing.expectf(t, json_subset(parse(w), got), "%s should match", w)
	}
	for w in no {
		testing.expectf(t, !json_subset(parse(w), got), "%s should not match", w)
	}
	// {} matches any object, so "drawn": {} means "is drawn".
	testing.expect(t, json_subset(parse(`{"drawn":{}}`), parse(`{"drawn":{"x":1}}`)))
}

@(test)
test_script_load_rejects_bad_steps :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "dagda-script-*", context.temp_allocator)
	if !testing.expect(t, err == nil) { return }
	defer free_all(context.temp_allocator)
	defer _ = os.remove_all(dir)
	cases := [?]struct{body: string, ok: bool}{
		{`[{"click":{"id":2}},{"key":"tab"},{"calls":[]}]`, true},
		{`{"steps":[{"wait":{"role":"x"},"timeout_ms":10,"name":"w"}]}`, true},
		{`{"steps":[{"tap":{"id":2}}]}`, false},             // unknown verb
		{`{"steps":[{"click":{"id":2},"key":"tab"}]}`, false}, // two verbs
		{`{"steps":[{"name":"only a name"}]}`, false},         // no verb
		{`{"steps":[{"key":{"name":"tab"}}]}`, false},         // wrong argument type
		{`{"steps":[{"calls":{}}]}`, false},
		{`{"steps":[{"wait":{},"timeout_ms":-1}]}`, false},
		{`{"steps":3}`, false},
		// A driver step with timeout_ms is polled (#520); without, sent once.
		{`{"steps":[{"driver":{"op":"dialog"},"timeout_ms":500},{"driver":{"op":"dialog"}},{"wait":{"role":"x"}}]}`, true},
		{`not json`, false},
	}
	for c, i in cases {
		path := fmt.tprintf("%s/s%d.json", dir, i)
		_ = os.write_entire_file(path, transmute([]u8)c.body)
		run: Script_Run
		ok := script_load(&run, path)
		testing.expectf(t, ok == c.ok, "%s: load ok=%v", c.body, ok)
		if ok && i == 1 {
			testing.expect_value(t, run.steps[0].timeout_ms, 10)
			testing.expect_value(t, run.steps[0].name, "w")
		}
		if ok && i == 9 {
			testing.expect(t, run.steps[0].poll && run.steps[0].timeout_ms == 500)
			testing.expect(t, !run.steps[1].poll)
			testing.expect(t, !run.steps[2].poll && run.steps[2].timeout_ms == SCRIPT_WAIT_DEFAULT_MS)
		}
		if ok && i == 0 {
			testing.expect_value(t, run.steps[0].action, "activate")
			testing.expect_value(t, run.steps[2].verb, Script_Verb.Calls)
		}
		script_destroy(&run)
	}
}

@(test)
test_script_cli_args :: proc(t: ^testing.T) {
	opts, ok := parse_cli_args({"--script", "s.json", "--trace", "t.jsonl", "--socket", "x"})
	testing.expect(t, ok && opts.script_path == "s.json" && opts.trace_path == "t.jsonl")
	opts, ok = parse_cli_args({"--trace", "t.jsonl", "--control-stdin"})
	testing.expect(t, ok && opts.trace_path == "t.jsonl", "a live session can be traced")
	_, ok = parse_cli_args({"--trace", "t.jsonl", "--snap", "a.png"})
	testing.expect(t, !ok, "a headless run has nothing to trace")
	_, ok = parse_cli_args({"--script", "s.json", "--snap", "a.png"})
	testing.expect(t, !ok, "a headless run takes no script")
	_, ok = parse_cli_args({"--script"})
	testing.expect(t, !ok)
}

@(private = "file")
ST_App :: struct {
	handled, undone: int,
}

@(private = "file")
st_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	(^ST_App)(user_data).handled += 1
	return true
}

@(private = "file")
st_undo :: proc(user_data: rawptr) -> bool {
	(^ST_App)(user_data).undone += 1
	return false
}

@(private = "file")
ST_REV: dagda.Revision

@(private = "file")
st_revision :: proc(_: rawptr, id: dagda.Object_Id) -> (dagda.Revision, bool) {
	return ST_REV, id == 7
}

@(private = "file")
st_commit :: proc(user_data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	ST_REV += 1
	return true
}

@(private = "file")
st_read_trace :: proc(path: string) -> []string {
	data, _ := os.read_entire_file(path, context.temp_allocator)
	return strings.split_lines(strings.trim_space(string(data)), context.temp_allocator)
}

// The traced callbacks forward to the app's own and record them in order with
// their origin, cause and the object's revision; unset callbacks stay unset.
@(test)
test_trace_callbacks_in_order :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	defer free_all(context.temp_allocator)
	dir, _ := os.make_directory_temp("", "dagda-trace-*", context.temp_allocator)
	defer _ = os.remove_all(dir)
	path := fmt.tprintf("%s/t.jsonl", dir)
	a: ST_App
	tr: Tracer
	if !testing.expect(t, tracer_open(&tr, path)) { return }
	app := App{user_data = &a, handle = st_handle, on_undo = st_undo,
		text_edit = {on_commit = st_commit}, edits = {revision_of = st_revision}}
	wrapped := tracer_wrap_app(&tr, app)
	tr.collect_calls = true // as in a --script run
	testing.expect(t, wrapped.on_redo == nil && wrapped.on_key == nil && wrapped.on_composition == nil)
	prev := tracer_active
	tracer_active = &tr
	ST_REV = 4

	tr.cause, tr.cause_driver = 1, false // as if a local input record were line 1
	testing.expect(t, wrapped.handle(&a, 7, .Activate))
	tr.cause, tr.cause_driver = 2, true // and a driver request line 2
	d := Action_Dispatch{handler = wrapped.handle, user_data = &a, origin = .Driver}
	testing.expect(t, action_dispatch_trampoline(&d, 8, .Activate))
	tr.cause = 0
	testing.expect(t, !wrapped.on_undo(&a))
	// No on_composition: the host's transitions are still recorded, in order.
	trace_composition(&tr, {active = true, field_id = 7})
	testing.expect(t, wrapped.text_edit.on_commit(&a, 7, "ab"))
	trace_composition(&tr, {})
	testing.expect_value(t, a.handled, 2)
	testing.expect_value(t, a.undone, 1)

	want, _ := json.parse_string(`[{"callback":"handle","id":7,"origin":"local","cause":1,"action_origin":"none","revision":4},{"callback":"handle","id":8,"origin":"driver","cause":2,"action_origin":"driver","revision":null},{"callback":"undo","origin":null,"cause":null},{"callback":"composition","phase":"start","id":7,"app_callback":false},{"callback":"commit","text":"ab","revision":5},{"callback":"composition","phase":"end"}]`)
	defer json.destroy_value(want)
	run: Script_Run
	run.tracer = &tr
	strings.builder_init(&run.error)
	defer strings.builder_destroy(&run.error)
	testing.expectf(t, script_calls_check_for_test(&run, want.(json.Array)), "%s", strings.to_string(run.error))
	testing.expect_value(t, len(tr.pending), 0) // a calls step consumes them
	tracer_active = prev
	tracer_close(&tr)

	lines := st_read_trace(path)
	testing.expect_value(t, len(lines), 6)
	for line, i in lines {
		v, err := json.parse_string(line, .JSON, true, context.temp_allocator)
		testing.expectf(t, err == .None, "line %d not JSON: %s", i + 1, line)
		n, _ := v.(json.Object)["line"].(json.Integer)
		testing.expect_value(t, int(n), i + 1)
	}
}

// Driver requests and replies are traced with credentials redacted, and a
// line that is not JSON only by its length.
@(test)
test_trace_redacts_driver_credentials :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)
	trace_write_redacted(&b, `{"op":"invoke","id":2,"auth":{"token":"s3cr3t"},"Authorization":"Bearer abc","meta":[{"api_key":"k"}],"text":"visible"}`)
	out := strings.to_string(b)
	for secret in ([?]string{"s3cr3t", "Bearer", "\"k\""}) {
		testing.expectf(t, !strings.contains(out, secret), "%q leaked: %s", secret, out)
	}
	testing.expect(t, strings.contains(out, `"text":"visible"`) && strings.contains(out, `"op":"invoke"`), out)
	testing.expect(t, strings.count(out, "[redacted]") == 3, out)
	strings.builder_reset(&b)
	trace_write_redacted(&b, `{"op":"invoke","token":"abc"`)
	testing.expect_value(t, strings.to_string(b), `{"unparsed_bytes":28}`)
}

// Input is tagged with its source as it is queued and matched when handled;
// an event that was never tagged is the device's. Tags are bounded.
@(test)
test_trace_input_provenance_tags :: proc(t: ^testing.T) {
	tr: Tracer
	prev := trace_inject_source
	defer trace_inject_source = prev
	ev := proc(type: sdl.EventType, ts: u64) -> sdl.Event {
		e: sdl.Event
		e.type = type
		e.common.timestamp = ts
		return e
	}
	a, b, c := ev(.KEY_DOWN, 10), ev(.TEXT_INPUT, 11), ev(.KEY_DOWN, 12)
	trace_inject_source = .Script
	_ = trace_event_watch(&tr, &a)
	trace_inject_source = .Control_Stdin
	_ = trace_event_watch(&tr, &b)
	trace_inject_source = .Device
	motion := ev(.WINDOW_EXPOSED, 13)
	_ = trace_event_watch(&tr, &motion) // not input: not tagged
	testing.expect_value(t, tr.tag_count, 2)
	testing.expect_value(t, trace_take_source(&tr, &b), Trace_Source.Control_Stdin)
	testing.expect_value(t, trace_take_source(&tr, &c), Trace_Source.Device)
	testing.expect_value(t, trace_take_source(&tr, &a), Trace_Source.Script)
	testing.expect_value(t, tr.tag_count, 0)
	// Same type, other timestamp: not a match.
	_ = trace_event_watch(&tr, &a)
	testing.expect_value(t, trace_take_source(&tr, &c), Trace_Source.Device)
	tr.tag_count = 0
	trace_inject_source = .Script
	for i in 0 ..< TRACE_PENDING_INPUT + 5 {
		e := ev(.KEY_UP, u64(100 + i))
		_ = trace_event_watch(&tr, &e)
	}
	testing.expect_value(t, tr.tag_count, TRACE_PENDING_INPUT)
	oldest := ev(.KEY_UP, 100)
	testing.expect_value(t, trace_take_source(&tr, &oldest), Trace_Source.Device) // dropped
}

// A plain --trace keeps nothing once a record is written; only a script,
// which reads them back in calls steps, collects callback records.
@(test)
test_trace_keeps_callbacks_only_for_scripts :: proc(t: ^testing.T) {
	a: ST_App
	tr: Tracer
	strings.builder_init(&tr.scratch)
	defer tracer_close(&tr)
	wrapped := tracer_wrap_app(&tr, App{user_data = &a, handle = st_handle})
	prev := tracer_active
	tracer_active = &tr
	defer tracer_active = prev
	for _ in 0 ..< 3 {
		_ = wrapped.handle(&a, 7, .Activate)
	}
	testing.expect_value(t, len(tr.pending), 0)
	testing.expect_value(t, tr.line, 3)
	tr.collect_calls = true
	_ = wrapped.handle(&a, 7, .Activate)
	testing.expect_value(t, len(tr.pending), 1)
}

// Provenance is per pushing thread: while the host thread marks its pushes
// as script input, an event another thread queues is still the device's.
@(test)
test_trace_provenance_is_per_thread :: proc(t: ^testing.T) {
	tr: Tracer
	prev := trace_inject_source
	trace_inject_source = .Script
	defer trace_inject_source = prev
	mine: sdl.Event
	mine.type, mine.common.timestamp = .KEY_DOWN, 1
	_ = trace_event_watch(&tr, &mine)
	Other :: struct { tr: ^Tracer, ev: sdl.Event }
	other := Other{tr = &tr}
	other.ev.type, other.ev.common.timestamp = .KEY_DOWN, 2
	th := thread.create_and_start_with_data(&other, proc(data: rawptr) {
		o := (^Other)(data)
		_ = trace_event_watch(o.tr, &o.ev)
	})
	thread.join(th)
	thread.destroy(th)
	testing.expect_value(t, trace_take_source(&tr, &other.ev), Trace_Source.Device)
	testing.expect_value(t, trace_take_source(&tr, &mine), Trace_Source.Script)
}

// A record that cannot be written marks the trace failed, stops writing, and
// is reported, rather than leaving a silently short file.
@(test)
test_trace_write_failure_is_reported :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		return
	}
	tr: Tracer
	if !testing.expect(t, tracer_open(&tr, "/dev/full")) { return }
	_ = trace_begin(&tr, "start")
	trace_end(&tr)
	testing.expect(t, trace_failed(&tr))
	testing.expect(t, tr.write_error != nil)
	_ = trace_begin(&tr, "exit")
	trace_end(&tr) // dropped, not retried
	testing.expect_value(t, tr.line, 2)
	tracer_close(&tr)
	testing.expect(t, trace_failed(&tr) == false) // tracer_close resets the tracer
}

// Assistive requests: one input record per request even when helpers nest,
// a refusal is recorded against it, and the cause ends with the request.
@(test)
test_trace_assistive_requests :: proc(t: ^testing.T) {
	h: Host
	tr: Tracer
	tr.h = &h
	strings.builder_init(&tr.scratch)
	defer tracer_close(&tr)
	prev := tracer_active
	tracer_active = &tr
	defer tracer_active = prev
	trace_assistive(&h, "a11y_text_replace", 7)
	outer := tr.cause
	trace_assistive(&h, "a11y_focus", 7) // nested helper: no new record
	testing.expect_value(t, tr.cause, outer)
	trace_assistive_done(&h)
	testing.expect_value(t, tr.cause, outer)
	trace_assistive_refused(&h, "composing")
	trace_assistive_done(&h)
	testing.expect_value(t, tr.cause, 0)
	testing.expect_value(t, tr.line, 2) // the request and its refusal
	trace_assistive_refused(&h, "late") // outside a request: ignored
	testing.expect_value(t, tr.line, 2)
	other: Host
	trace_assistive(&other, "a11y_activate", 1) // another host's tracer: ignored
	testing.expect_value(t, tr.line, 2)
}
