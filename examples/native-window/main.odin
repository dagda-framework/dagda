package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

view :: proc(_: rawptr) -> dagda.View { return {} }

ready :: proc(_: rawptr, handle: sdlhost.Rebuild_Handle) {
	w := sdlhost.native_window()
	fmt.printf("%v window=%t display=%t xid=%t\n", w.backend, w.window != nil, w.display != nil, w.xid != 0)
	sdlhost.request_close(handle)
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok { os.exit(2) }
	os.exit(sdlhost.run({title="Native window", width=180, height=100, view=view, on_ready=ready}, opts))
}
