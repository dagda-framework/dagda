package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

App_State :: struct {
	deck_path: string,
	label:     string,
	elements:  [2]dagda.Canvas_Element,
}

app_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^App_State)(user_data)
	vp, ok := sdlhost.current_viewport()
	size := ok ? vp : dagda.Size{480, 240}
	s.elements[0] = {
		info   = {id = 1, role = "app.deck"},
		kind   = .Label,
		text   = s.deck_path,
		bounds = {},
	}
	s.elements[1] = {
		info   = {id = 2, role = "app.label"},
		kind   = .Label,
		text   = s.label,
		bounds = {},
	}
	canvas := dagda.Canvas{size = size, elements = s.elements[:]}
	items := [?]dagda.Layout_Node{
		dagda.layout_element(0, width = dagda.layout_percent(100)),
		dagda.layout_element(1, width = dagda.layout_percent(100)),
	}
	root := dagda.layout_column(items[:], gap = 8, padding = dagda.layout_padding_all(16), align = .Start, justify = .Center)
	_ = sdlhost.layout_canvas(&canvas, root)
	return canvas
}

main :: proc() {
	opts, app_argv, ok := sdlhost.parse_cli_args_split(os.args[1:])
	if !ok {
		fmt.eprintln("usage: app-args [host-flags...] [--label <text>] [deck-path]")
		os.exit(2)
	}

	state := App_State{
		deck_path = "none",
		label     = "default",
	}
	have_deck := false
	for i := 0; i < len(app_argv); i += 1 {
		arg := app_argv[i]
		if arg == "--label" {
			if i + 1 >= len(app_argv) {
				fmt.eprintln("app-args: --label requires a value")
				os.exit(2)
			}
			i += 1
			state.label = app_argv[i]
			continue
		}
		if have_deck {
			fmt.eprintf("app-args: unexpected extra argument %q\n", arg)
			os.exit(2)
		}
		state.deck_path = arg
		have_deck = true
	}

	app := sdlhost.App{
		title     = "Dagda — App Args",
		width     = 480,
		height    = 240,
		user_data = &state,
		canvas    = app_canvas,
	}
	if code := sdlhost.run(app, opts); code != 0 {
		os.exit(code)
	}
}
