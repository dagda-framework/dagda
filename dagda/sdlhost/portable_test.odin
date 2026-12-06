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
