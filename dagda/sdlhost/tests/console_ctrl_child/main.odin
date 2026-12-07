#+build windows
package main

import "core:fmt"
import "core:os"
import "core:time"
import win "core:sys/windows"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

// Isolated child for the console-handler regression. It acts
// as an embedding application: it installs its own console
// control handler BEFORE calling sdlhost.run, and after run
// returns it reports whether a delivered Ctrl+Break reaches
// that handler (APP_HANDLER_RECEIVED) or not
// (APP_HANDLER_NOT_RECEIVED, exit 3).

app_got_break: bool
view_elements: [1]dagda.Element

on_app_ctrl :: proc "system" (ctrl_type: win.DWORD) -> win.BOOL {
	if ctrl_type == win.CTRL_BREAK_EVENT {
		app_got_break = true
		return true
	}
	return false
}

view :: proc(user_data: rawptr) -> dagda.View {
	_ = user_data
	view_elements = {{info = {id = 1, role = "counter.value"}, kind = .Label, text = "0"}}
	return {elements = view_elements[:]}
}

main :: proc() {
	if !win.SetConsoleCtrlHandler(on_app_ctrl, true) {
		fmt.eprintln("could not install embedding app console handler")
		os.exit(2)
	}
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: console-ctrl-child [--size WxH] [--socket PATH] [--control-stdin]")
		os.exit(2)
	}
	app := sdlhost.App{
		title     = "Console Ctrl Child",
		width     = 360,
		height    = 180,
		user_data = nil,
		view      = view,
	}
	code := sdlhost.run(app, opts)
	fmt.printf("HOST_EXITED code=%d\n", code)
	_ = os.flush(os.stdout)
	for _ in 0 ..< 150 {
		if app_got_break {
			fmt.println("APP_HANDLER_RECEIVED")
			_ = os.flush(os.stdout)
			os.exit(0)
		}
		time.sleep(100 * time.Millisecond)
	}
	fmt.println("APP_HANDLER_NOT_RECEIVED")
	_ = os.flush(os.stdout)
	os.exit(3)
}
