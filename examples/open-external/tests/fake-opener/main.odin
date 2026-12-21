package main

import "core:encoding/json"
import "core:os"
import "core:strconv"
import "core:time"

// Test stand-in for the system opener (#433). sdlhost runs it, when
// DAGDA_TEST_OPENER names it, with argv [program, kind, target]. It appends
// argv[1:] as one JSON line to the file named by FAKE_OPENER_LOG and exits
// with FAKE_OPENER_EXIT (default 0), after sleeping FAKE_OPENER_SLEEP
// seconds (default 0).
main :: proc() {
	log_path := os.get_env("FAKE_OPENER_LOG", context.allocator)
	if log_path == "" {
		os.exit(3)
	}
	line, err := json.marshal(os.args[1:])
	if err != nil {
		os.exit(3)
	}
	f, ferr := os.open(log_path, {.Write, .Create, .Append})
	if ferr != nil {
		os.exit(3)
	}
	os.write(f, line)
	os.write_string(f, "\n")
	os.close(f)
	if secs, ok := strconv.parse_int(os.get_env("FAKE_OPENER_SLEEP", context.allocator)); ok {
		time.sleep(time.Duration(secs) * time.Second)
	}
	if os.get_env("FAKE_OPENER_EXIT", context.allocator) == "1" {
		os.exit(1)
	}
}
