// dagda-bench: the Dagda app of the gui-bench suite (github.com/zortax/gui-bench).
//
//	dagda-bench [--scenario app|list] [--rows N] [host flags...]
//
// `app` is the analytics workbench of the suite's spec (apps/shared/dashboard.rs)
// with N orders and N messages, all real elements; `list` is the same order
// rows in Dagda's virtual list. Every host flag works too (--snap, --tree,
// --socket, --driver, --size, --control-stdin...), so the app can be checked
// headlessly and driven through the local driver like any Dagda app.
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "dagda:dagda/sdlhost"
import sdl "vendor:sdl3"

NAME   :: "dagda-bench"
APP_ID :: "gui-bench.dagda"
USAGE  :: "[--scenario app|list] [--rows N] [host flags...]"
DEFAULT_ROWS :: 100

Scenario :: enum {
	App,
	List,
}

parse_scenario :: proc(args: []string) -> (scenario: Scenario, count: int, ok: bool) {
	name := "app"
	count = DEFAULT_ROWS
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		option, value := arg, ""
		has_value := false
		if eq := strings.index_byte(arg, '='); eq >= 0 {
			option, value, has_value = arg[:eq], arg[eq + 1:], true
		}
		if option != "--scenario" && option != "--rows" {
			fmt.eprintf("%s: unknown argument `%s`\n", NAME, arg)
			return
		}
		if !has_value {
			if i + 1 >= len(args) {
				fmt.eprintf("%s: %s needs a value\n", NAME, option)
				return
			}
			i += 1
			value = args[i]
		}
		if option == "--scenario" {
			name = value
		} else {
			n, parsed := strconv.parse_int(value, 10)
			if !parsed || n < 0 {
				fmt.eprintf("%s: --rows takes a whole number, got `%s`\n", NAME, value)
				return
			}
			count = n
		}
	}
	switch name {
	case "app":  scenario = .App
	case "list": scenario = .List
	case:
		fmt.eprintf("%s: unknown scenario `%s`\n", NAME, name)
		return
	}
	return scenario, count, true
}

main :: proc() {
	opts, rest, host_ok := sdlhost.parse_cli_args_split(os.args[1:])
	scenario, count, ok := parse_scenario(rest)
	if !host_ok || !ok {
		fmt.eprintf("usage: %s %s\n", NAME, USAGE)
		os.exit(2)
	}
	fmt.eprintf("%s: %v {{ count: %d }}\n", NAME, scenario, count)

	// The window of every gui-bench app: its application ID, and no
	// client-side decorations on Wayland, so the content starts at the top
	// of the window (the suite's apps open undecorated windows).
	sdl.SetHint(sdl.HINT_APP_ID, APP_ID)
	if len(os.get_env("SDL_VIDEO_WAYLAND_ALLOW_LIBDECOR", context.temp_allocator)) == 0 {
		sdl.SetHint(sdl.HINT_VIDEO_WAYLAND_ALLOW_LIBDECOR, "0")
	}
	// Under a Wayland compositor (fakeland), use Wayland even where SDL
	// would otherwise try X11 first. SDL_VIDEODRIVER, when set, wins.
	if len(os.get_env("SDL_VIDEODRIVER", context.temp_allocator)) == 0 && len(os.get_env("WAYLAND_DISPLAY", context.temp_allocator)) > 0 {
		sdl.SetHint(sdl.HINT_VIDEO_DRIVER, "wayland")
	}

	code: int
	switch scenario {
	case .App:  code = run_dashboard(count, "gui-bench app", opts)
	case .List: code = run_list(count, "gui-bench list", opts)
	}
	os.exit(code)
}
