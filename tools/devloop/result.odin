package devloop

// `--json` for `dagda new` and `dagda dev`: the same envelope as every other
// dagda command (tools/dagda, docs/cli.md), one object on stdout:
//   {"ok":true,"command":"new","app":null,"result":{...}}
//   {"ok":false,"command":"dev","app":null,"error":{"code","phase","message","may_have_applied","hint"}}
// Without --json, results are the human lines on stdout and errors go to
// stderr. Logs (dev's build and restart lines, compiler output, the app's
// own output under --json) always go to stderr, so stdout holds only the
// result.

import "core:fmt"
import "core:os"
import "core:strings"
import "dagda:dagda/driver"

Cli_Result :: struct {
	json:    bool,
	command: string, // "new" or "dev"
}

Cli_Error :: struct {
	code:    string, // Bad_Arguments, Project_Exists, No_Project, No_Dagda, No_Compiler, Already_Running, Io_Error
	phase:   string, // arguments, project, toolchain, io
	message: string,
	hint:    string,
}

// Takes --json out of the command's own arguments (before any `--`, after
// which arguments belong to the app).
strip_json :: proc(args: []string, allocator := context.allocator) -> (rest: []string, json: bool) {
	out := make([dynamic]string, 0, len(args), allocator)
	passthrough := false
	for a in args {
		if !passthrough && a == "--json" {
			json = true
			continue
		}
		if a == "--" {
			passthrough = true
		}
		append(&out, a)
	}
	return out[:], json
}

emit_ok :: proc(r: Cli_Result, result: string, human: string) -> int {
	if r.json {
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, `{"ok":true,"command":`)
		driver.write_json_string(&b, r.command)
		strings.write_string(&b, `,"app":null,"result":`)
		strings.write_string(&b, result)
		strings.write_string(&b, "}\n")
		_, _ = os.write_string(os.stdout, strings.to_string(b))
	} else if len(human) > 0 {
		_, _ = os.write_string(os.stdout, human)
	}
	return int(Exit_Code.Ok)
}

emit_error :: proc(r: Cli_Result, e: Cli_Error) -> int {
	if r.json {
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, `{"ok":false,"command":`)
		driver.write_json_string(&b, r.command)
		strings.write_string(&b, `,"app":null,"error":{"code":`)
		driver.write_json_string(&b, e.code)
		strings.write_string(&b, `,"phase":`)
		driver.write_json_string(&b, e.phase)
		strings.write_string(&b, `,"message":`)
		driver.write_json_string(&b, e.message)
		strings.write_string(&b, `,"may_have_applied":false`)
		if len(e.hint) > 0 {
			strings.write_string(&b, `,"hint":`)
			driver.write_json_string(&b, e.hint)
		}
		strings.write_string(&b, "}}\n")
		_, _ = os.write_string(os.stdout, strings.to_string(b))
	} else {
		fmt.eprintf("dagda %s: %s\n", r.command, e.message)
		if len(e.hint) > 0 {
			fmt.eprintf("  %s\n", e.hint)
		}
	}
	return e.code == "Bad_Arguments" ? int(Exit_Code.Bad_Arguments) : int(Exit_Code.Failed)
}

json_string :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	driver.write_json_string(&b, s)
	return strings.to_string(b)
}
