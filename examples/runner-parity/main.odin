// runner-parity: one app, run by sdlhost.run or sdlhost.run_multi (#296).
//
//	runner-parity [host flags]                    # sdlhost.run
//	runner-parity --multi [host flags]            # sdlhost.run_multi, one window
//	runner-parity --multi --second [host flags]   # and a second window
//
// The first window is the same App under both runners, so the same input,
// driver requests, script and headless flags must give the same results
// (examples/runner-parity/tests/e2e_runner_parity.py compares them). The
// second window has the same element IDs and roles with its own state, so a
// request that reaches the wrong window shows.
//
// Each window: a name label (1), an editable field (10), an "Add one"
// button (2), a status label (3), and two named actions in the command
// palette (pane.add, pane.clear). Prints READY windows=N once started.
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

NAME_ID :: dagda.Object_Id(1)
ADD_ID :: dagda.Object_Id(2)
STATUS_ID :: dagda.Object_Id(3)
FIELD_ID :: dagda.Object_Id(10)

WIDTH :: 420
HEIGHT :: 200

Pane :: struct {
	name:       string,
	count:      int,
	field:      string,
	field_buf:  [256]u8,
	status_buf: [64]u8,
	elements:   [4]dagda.Canvas_Element,
	editable:   [1]dagda.Object_Id,
	actions:    [2]dagda.Named_Action,
	info:       [2]sdlhost.Palette_Action_Info,
	modes:      [1]sdlhost.Palette_Mode,
}

pane_canvas :: proc(data: rawptr) -> dagda.Canvas {
	p := (^Pane)(data)
	status := fmt.bprintf(p.status_buf[:], "%s count=%d chars=%d", p.name, p.count, len(p.field))
	p.elements = {
		{info = {id = NAME_ID, role = "pane.name"}, kind = .Label, text = p.name, bounds = {16, 12, 388, 28}},
		{info = {id = FIELD_ID, role = "pane.field"}, kind = .Label, text = p.field, bounds = {16, 48, 388, 36}},
		{info = {id = ADD_ID, role = "pane.add"}, kind = .Button, text = "Add one", bounds = {16, 96, 140, 34}},
		{info = {id = STATUS_ID, role = "pane.status"}, kind = .Label, text = status, bounds = {16, 144, 388, 28}},
	}
	return {size = {WIDTH, HEIGHT}, elements = p.elements[:]}
}

pane_handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	p := (^Pane)(data)
	if id == ADD_ID && action == .Activate {
		p.count += 1
		return true
	}
	return false
}

pane_action :: proc(data: rawptr, inv: sdlhost.Action_Invocation) -> bool {
	p := (^Pane)(data)
	switch inv.name {
	case "pane.add":
		p.count += 1
		return true
	case "pane.clear":
		p.field = ""
		return true
	}
	return false
}

pane_commit :: proc(data: rawptr, id: dagda.Object_Id, proposed: string) -> bool {
	p := (^Pane)(data)
	if id != FIELD_ID || len(proposed) > len(p.field_buf) {
		return false
	}
	n := copy(p.field_buf[:], proposed)
	p.field = string(p.field_buf[:n])
	return true
}

pane_app :: proc(p: ^Pane, title: string) -> sdlhost.App {
	p.editable = {FIELD_ID}
	p.actions = {
		{name = "pane.add", label = "Add One"},
		{name = "pane.clear", label = "Clear Field"},
	}
	p.info = {
		{name = "pane.add", category = "Pane"},
		{name = "pane.clear", category = "Pane"},
	}
	p.modes = {{prefix = ">", label = "Commands", commands = true}}
	return {
		title                 = title,
		width                 = WIDTH,
		height                = HEIGHT,
		user_data             = p,
		canvas                = pane_canvas,
		handle                = pane_handle,
		text_edit             = {enabled = true, on_commit = pane_commit},
		editable_text_targets = p.editable[:],
		actions               = p.actions[:],
		on_action             = pane_action,
		command_palette       = {enabled = true, modes = p.modes[:], info = p.info[:]},
	}
}

Parity :: struct {
	main:   Pane,
	second: Pane,
	open_second: bool,
}

main :: proc() {
	opts, rest, ok := sdlhost.parse_cli_args_split(os.args[1:])
	multi, second := false, false
	for a in rest {
		switch a {
		case "--multi":
			multi = true
		case "--second":
			second = true
		case:
			ok = false
		}
	}
	if !ok || (second && !multi) {
		fmt.eprintln("usage: runner-parity [--multi [--second]] [host flags]")
		os.exit(2)
	}
	st := new(Parity)
	st.main.name = "Main"
	st.second.name = "Second"
	st.open_second = second

	if !multi {
		fmt.println("READY windows=1")
		_ = os.flush(os.stdout)
		os.exit(sdlhost.run(pane_app(&st.main, "Parity"), opts))
	}
	os.exit(sdlhost.run_multi({
		user_data          = st,
		last_window_policy = .Quit,
		on_start           = proc(data: rawptr, session: ^sdlhost.Window_Session) -> bool {
			s := (^Parity)(data)
			if _, _, opened := sdlhost.open_window(session, pane_app(&s.main, "Parity")); !opened {
				return false
			}
			if s.open_second {
				if _, _, opened := sdlhost.open_window(session, pane_app(&s.second, "Parity Second")); !opened {
					return false
				}
			}
			fmt.printf("READY windows=%d\n", sdlhost.window_count(session))
			_ = os.flush(os.stdout)
			return true
		},
	}, opts))
}
