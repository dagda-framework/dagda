#+test
package sdlhost

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"

@(private = "file")
compile_ok :: proc(t: ^testing.T, src: string, want: string, loc := #caller_location) -> []Portable_Source {
	b := strings.builder_make(context.temp_allocator)
	sources := make([dynamic]Portable_Source, context.temp_allocator)
	line, err := portable_compile(src, &b, &sources)
	testing.expectf(t, len(err) == 0, "line %d: %s", line, err, loc = loc)
	got, gerr := json.parse_string(strings.to_string(b), .JSON, true, context.temp_allocator)
	exp, _ := json.parse_string(want, .JSON, true, context.temp_allocator)
	testing.expectf(t, gerr == .None && json_equal(got, exp), "compiled\n%s\nwant\n%s", strings.to_string(b), want, loc = loc)
	return sources[:]
}

@(private = "file")
json_equal :: proc(a, b: json.Value) -> bool {
	return json_subset(a, b) && json_subset(b, a)
}

@(private = "file")
compile_err :: proc(t: ^testing.T, src: string, want_line: int, want: string, loc := #caller_location) {
	b := strings.builder_make(context.temp_allocator)
	sources := make([dynamic]Portable_Source, context.temp_allocator)
	line, err := portable_compile(src, &b, &sources)
	testing.expectf(t, line == want_line && strings.contains(err, want), "got line %d %q, want line %d %q", line, err, want_line, want, loc = loc)
}

@(test)
test_portable_compiles_to_script_steps :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	src := `# a comment
test "add one"
  expect text "counter.value" == "0"
  tap "counter.increment"
  type "title" "Hi \"you\""
  key Enter
  key Right times 2
  invoke #2 -> refused Unsupported_Action
  wait shown "menu.title" with text "File" within 2 s
  expect tree missing #9
  expect revision "heading" == 1
  commit #1 rename rev 1 "Agent report" -> refused Stale_Revision
  capture "out/a.png"
`
	sources := compile_ok(t, src, `{"steps":[
		{"expect":{"role":"counter.value","text":"0"},"name":"expect text \"counter.value\" == \"0\""},
		{"click":{"role":"counter.increment"},"name":"tap \"counter.increment\""},
		{"click":{"role":"title"},"name":"type \"title\" \"Hi \\\"you\\\"\""},
		{"text":"Hi \"you\"","name":"type \"title\" \"Hi \\\"you\\\"\""},
		{"key":"enter","name":"key Enter"},
		{"key":"right","name":"key Right times 2"},
		{"key":"right","name":"key Right times 2"},
		{"invoke":{"id":2},"reply":{"ok":false,"error":"Unsupported_Action"},"name":"invoke #2 -> refused Unsupported_Action"},
		{"wait":{"role":"menu.title","text":"File","drawn":{}},"timeout_ms":2000,"name":"wait shown \"menu.title\" with text \"File\" within 2 s"},
		{"expect":{"id":9,"missing":true},"name":"expect tree missing #9"},
		{"driver":{"op":"edits","id":{"role":"heading"}},"reply":{"ok":true,"revision":1},"name":"expect revision \"heading\" == 1"},
		{"driver":{"op":"commit","id":1,"edit":"rename","base_revision":1,"argument":{"kind":"text","text":"Agent report"}},"reply":{"ok":false,"error":"Stale_Revision"},"name":"commit #1 rename rev 1 \"Agent report\" -> refused Stale_Revision"},
		{"snap":"out/a.png","name":"capture \"out/a.png\""}
	]}`)
	// One source per compiled step, so a failure names its line and test.
	want_lines := []int{3, 4, 5, 5, 6, 7, 7, 8, 9, 10, 11, 12, 13}
	testing.expect_value(t, len(sources), len(want_lines))
	for l, i in want_lines {
		if i < len(sources) {
			testing.expect_value(t, sources[i].line, l)
			testing.expect_value(t, sources[i].test, `test "add one"`)
		}
	}
}

@(test)
test_portable_errors_name_the_line :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	compile_err(t, "tap \"x\"\n", 1, "must follow a test")
	compile_err(t, "test \"a\"\n  press \"x\"\n", 2, `unknown step "press"`)
	compile_err(t, "test \"a\"\n\n  tap\n", 3, "expected a target")
	compile_err(t, "test \"a\"\n  expect text \"x\" = \"1\"\n", 2, "expected ==")
	compile_err(t, "test \"a\"\n  type \"x\n", 2, "not closed")
	compile_err(t, "test \"a\"\n  tap #x\n", 2, "not an object ID")
	compile_err(t, "test \"a\"\n  expect \"x\" within 2 s\n", 2, "only wait takes within")
	compile_err(t, "test \"a\"\n  tap \"x\" \"y\"\n", 2, "unexpected")
	compile_err(t, "# nothing\n", 1, "no steps")
}

// File dialogs (#520): expect/wait check {"op":"dialog"}; answer and cancel
// wait for a pending dialog (a polled driver step), then send dialog-answer.
@(test)
test_portable_file_dialog_steps :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	src := `test "files"
  expect dialog
  expect dialog save
  expect no dialog
  wait dialog open within 2 s
  wait no dialog
  answer dialog "/tmp/a.md" "/tmp/b.txt" filter 1
  answer dialog "out.txt" -> refused Too_Many_Paths
  answer dialog error "disk full"
  cancel dialog
`
	sources := compile_ok(t, src, `{"steps":[
		{"driver":{"op":"dialog"},"reply":{"ok":true,"pending":true},"name":"expect dialog"},
		{"driver":{"op":"dialog"},"reply":{"ok":true,"pending":true,"kind":"save"},"name":"expect dialog save"},
		{"driver":{"op":"dialog"},"reply":{"ok":true,"pending":false},"name":"expect no dialog"},
		{"driver":{"op":"dialog"},"reply":{"ok":true,"pending":true,"kind":"open"},"timeout_ms":2000,"name":"wait dialog open within 2 s"},
		{"driver":{"op":"dialog"},"reply":{"ok":true,"pending":false},"timeout_ms":3000,"name":"wait no dialog"},
		{"driver":{"op":"dialog"},"reply":{"ok":true,"pending":true},"timeout_ms":3000,"name":"answer dialog \"/tmp/a.md\" \"/tmp/b.txt\" filter 1"},
		{"driver":{"op":"dialog-answer","paths":["/tmp/a.md","/tmp/b.txt"],"filter":1},"reply":{"ok":true,"status":"ok"},"name":"answer dialog \"/tmp/a.md\" \"/tmp/b.txt\" filter 1"},
		{"driver":{"op":"dialog"},"reply":{"ok":true,"pending":true},"timeout_ms":3000,"name":"answer dialog \"out.txt\" -> refused Too_Many_Paths"},
		{"driver":{"op":"dialog-answer","paths":["out.txt"]},"reply":{"ok":false,"error":"Too_Many_Paths"},"name":"answer dialog \"out.txt\" -> refused Too_Many_Paths"},
		{"driver":{"op":"dialog"},"reply":{"ok":true,"pending":true},"timeout_ms":3000,"name":"answer dialog error \"disk full\""},
		{"driver":{"op":"dialog-answer","error":"disk full"},"reply":{"ok":true,"status":"error"},"name":"answer dialog error \"disk full\""},
		{"driver":{"op":"dialog"},"reply":{"ok":true,"pending":true},"timeout_ms":3000,"name":"cancel dialog"},
		{"driver":{"op":"dialog-answer","cancel":true},"reply":{"ok":true,"status":"cancelled"},"name":"cancel dialog"}
	]}`)
	want_lines := []int{2, 3, 4, 5, 6, 7, 7, 8, 8, 9, 9, 10, 10}
	testing.expect_value(t, len(sources), len(want_lines))
	for l, i in want_lines {
		if i < len(sources) {
			testing.expect_value(t, sources[i].line, l)
		}
	}

	compile_err(t, "test \"a\"\n  answer \"x\"\n", 2, "write answer dialog")
	compile_err(t, "test \"a\"\n  cancel\n", 2, "write cancel dialog")
	compile_err(t, "test \"a\"\n  answer dialog\n", 2, "answer dialog needs a \"path\"")
	compile_err(t, "test \"a\"\n  answer dialog filter 1\n", 2, "answer dialog needs a \"path\"")
	compile_err(t, "test \"a\"\n  answer dialog \"\"\n", 2, "a path cannot be empty")
	compile_err(t, "test \"a\"\n  answer dialog \"a\" filter\n", 2, "the filter's index, a number")
	compile_err(t, "test \"a\"\n  answer dialog error\n", 2, "the error message")
	compile_err(t, "test \"a\"\n  cancel dialog \"x\"\n", 2, "unexpected")
	compile_err(t, "test \"a\"\n  cancel dialog -> nope\n", 2, "after ->, write ok or refused")
	compile_err(t, "test \"a\"\n  expect dialog folder\n", 2, `a dialog is open or save, not "folder"`)
	compile_err(t, "test \"a\"\n  expect no\n", 2, "after 'no', write dialog")
	compile_err(t, "test \"a\"\n  expect dialog within 2 s\n", 2, "only wait takes within")
	compile_err(t, "test \"a\"\n  wait dialog within\n", 2, "the timeout, a number")
}

// times accepts 1 to 1000 inclusive; outside that the line is refused and
// nothing is expanded.
@(test)
test_portable_key_times_bounds :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for n in ([?]int{1, 1000}) {
		b := strings.builder_make(context.temp_allocator)
		sources := make([dynamic]Portable_Source, context.temp_allocator)
		_, err := portable_compile(fmt.tprintf("test \"a\"\n  key Right times %d\n", n), &b, &sources)
		testing.expectf(t, len(err) == 0, "times %d: %s", n, err)
		testing.expect_value(t, len(sources), n)
		testing.expect_value(t, strings.count(strings.to_string(b), `{"key":"right"`), n)
	}
	for n in ([?]int{0, -1, 1001, 1000000}) {
		b := strings.builder_make(context.temp_allocator)
		sources := make([dynamic]Portable_Source, context.temp_allocator)
		line, err := portable_compile(fmt.tprintf("test \"a\"\n  key Right times %d\n", n), &b, &sources)
		testing.expectf(t, line == 2 && strings.contains(err, "times takes 1 to 1000"), "times %d: line %d %q", n, line, err)
		testing.expect_value(t, len(sources), 0)
		testing.expect(t, !strings.contains(strings.to_string(b), `"key"`))
	}
	compile_err(t, "test \"a\"\n  key Right times\n", 2, "how many times")
}

// Object IDs compare exactly: 2^53 and 2^53+1 are one f64. Geometry
// (floats) still compares by value.
@(test)
test_script_ids_compare_exactly :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect(t, !json_subset(json.Integer(9007199254740992), json.Integer(9007199254740993)))
	testing.expect(t, json_subset(json.Integer(9007199254740993), json.Integer(9007199254740993)))
	testing.expect(t, !json_subset(json.Integer(9223372036854775806), json.Integer(max(i64))))
	testing.expect(t, !json_subset(json.Integer(9007199254740993), json.Float(9007199254740992))) // the float is 2^53
	testing.expect(t, json_subset(json.Float(10.5), json.Float(10.5)))
	testing.expect(t, json_subset(json.Integer(10), json.Float(10)))
}

// A driver request's #id keeps its `with text` (resolved and checked at run
// time); a bare #id is sent as is; IDs above 2^63-1 are refused at the line.
@(test)
test_portable_request_id_forms :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	_ = compile_ok(t, "test \"a\"\n  preview #9007199254740993 with text \"Low\" rename rev 0 \"x\"\n  expect revision #9223372036854775807 == 2\n", `{"steps":[
		{"driver":{"op":"preview","id":{"id":9007199254740993,"text":"Low"},"edit":"rename","base_revision":0,"argument":{"kind":"text","text":"x"}},"name":"preview #9007199254740993 with text \"Low\" rename rev 0 \"x\""},
		{"driver":{"op":"edits","id":9223372036854775807},"reply":{"ok":true,"revision":2},"name":"expect revision #9223372036854775807 == 2"}
	]}`)
	_ = compile_ok(t, "test \"a\"\n  tap #18446744073709551615\n", `{"steps":[{"click":{"id":18446744073709551615},"name":"tap #18446744073709551615"}]}`)
	compile_err(t, "test \"a\"\n  invoke #18446744073709551616\n", 2, "above 18446744073709551615")
	compile_err(t, "test \"a\"\n  tap #0x10\n", 2, "not an object ID")
}

// Integers above max(i64) (object IDs up to max(u64)) survive the JSON
// round trip as a tagged value: they match exactly and print as numbers.
@(test)
test_json_u64_lossless :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	text, _, ok := json_lossless_integers(`{"id":18446744073709551614,"x":-3,"n":[9223372036854775808,1.5]}`)
	testing.expect(t, ok)
	v, err := json.parse_string(text, .JSON, true, context.temp_allocator)
	testing.expect(t, err == .None)
	obj := v.(json.Object)
	id, has := json_id(obj["id"])
	testing.expect(t, has && id == max(u64) - 1)
	other, _, _ := json_lossless_integers(`18446744073709551615`)
	w, _ := json.parse_string(other, .JSON, true, context.temp_allocator)
	testing.expect(t, !json_subset(w, obj["id"])) // max(u64) is not max(u64)-1
	testing.expect(t, json_subset(json_id_value(max(u64) - 1), obj["id"]))
	wb := strings.builder_make(context.temp_allocator)
	json_write_value(&wb, v)
	testing.expect_value(t, strings.to_string(wb), `{"id":18446744073709551614,"n":[9223372036854775808,1.5],"x":-3}`)
	_, bad, refused := json_lossless_integers(`{"id":18446744073709551616}`)
	testing.expect(t, !refused && bad == "18446744073709551616")
	_, bad, refused = json_lossless_integers(`{"id":-9223372036854775809}`)
	testing.expect(t, !refused && bad == "-9223372036854775809")

	// The trace keeps them exact too.
	b := strings.builder_make(context.temp_allocator)
	trace_write_redacted(&b, `{"op":"invoke","id":18446744073709551614,"auth":{"token":"x"}}`)
	testing.expect_value(t, strings.to_string(b), `{"auth":"[redacted]","id":18446744073709551614,"op":"invoke"}`)
}

// Strings, including ones that begin with the tag's own bytes, survive the
// pass unchanged next to a full-width ID: they never become IDs, and IDs
// never become strings.
@(test)
test_json_u64_strings_round_trip :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	src := `{"\u0000u64:7":"\u0000u64:18446744073709551615","id":18446744073709551615,"nul":"\u0000\u0000x","plain":"u64:1"}`
	v, ok := json_parse(src, context.temp_allocator)
	testing.expect(t, ok)
	obj := v.(json.Object)
	id, is_id := json_id(obj["id"])
	testing.expect(t, is_id && id == max(u64))
	_, text_is_id := json_id(obj["\x00\x00u64:7"])
	testing.expect(t, !text_is_id) // a string that looks like the tag is still text
	testing.expect_value(t, json_str(string(obj["\x00\x00u64:7"].(json.String))), "\x00u64:18446744073709551615")
	testing.expect_value(t, json_str(string(obj["nul"].(json.String))), "\x00\x00x")
	testing.expect(t, !json_subset(obj["id"], obj["\x00\x00u64:7"]))
	b := strings.builder_make(context.temp_allocator)
	json_write_value(&b, v)
	testing.expect_value(t, strings.to_string(b), src)
	r := strings.builder_make(context.temp_allocator)
	trace_write_redacted(&r, src)
	testing.expect_value(t, strings.to_string(r), src)
}

// Typed string fields take only strings the script wrote: a number stays a
// number even above max(i64), where the pass makes it a tagged json.String.
@(test)
test_json_source_string_refuses_tagged_numbers :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	v, ok := json_parse(`[9223372036854775809, "plain", "\u0000u64:9", 7]`, context.temp_allocator)
	testing.expect(t, ok)
	a := v.(json.Array)
	_, is_str := json_source_string(a[0])
	testing.expect(t, !is_str)
	s1, ok1 := json_source_string(a[1])
	testing.expect(t, ok1 && s1 == "plain")
	s2, ok2 := json_source_string(a[2])
	testing.expect(t, ok2 && s2 == "\x00u64:9") // real text shaped like a tag
	_, ok3 := json_source_string(a[3])
	testing.expect(t, !ok3)
}
