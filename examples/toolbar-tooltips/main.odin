// toolbar-tooltips shows tooltips on toolbar hover and keyboard focus
// (issue #104).
//
// The Format menu binds Bold, Italic and Underline to the platform standard
// shortcuts (primary+B/I/U, #103). Each toolbar button names its command in
// App.tooltips, so its tooltip shows the chord from the active binding
// ("Ctrl+B" on Linux and Windows, "Cmd+B" on macOS). The Italic button has no
// text of its own: its accessible name comes from the tooltip. "Rebind"
// removes or restores the Bold binding to show a tooltip following it.
//
// Toolbar presses keep text focus, so a tooltip never disturbs the caret,
// selection or IME composition in the document field.
//
// stdout: READY, then "ACTIVATE <command> <origin>" per command.
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

DOC :: dagda.Object_Id(0)
TB_BOLD :: dagda.Object_Id(10)
TB_ITALIC :: dagda.Object_Id(11)
TB_UNDERLINE :: dagda.Object_Id(12)
TB_REBIND :: dagda.Object_Id(13)
HELP :: dagda.Object_Id(14)
STATUS :: dagda.Object_Id(20)
CMD_BOLD :: dagda.Object_Id(100)
CMD_ITALIC :: dagda.Object_Id(101)
CMD_UNDERLINE :: dagda.Object_Id(102)

TOOLBAR_BOTTOM :: f32(56)

State :: struct {
	text:      string,
	counts:    [3]int,
	bound:     bool,
	status:    string,
	elements:  [7]dagda.Canvas_Element,
	editable:  [1]dagda.Object_Id,
	items:     [3]sdlhost.Menu_Item,
	menus:     [1]sdlhost.Menu,
	shortcuts: [3]sdlhost.Menu_Shortcut,
	tips:      [5]dagda.Tooltip,
}

say :: proc(format: string, args: ..any) {
	fmt.printf(format, ..args)
	fmt.println()
	_ = os.flush(os.stdout)
}

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^State)(user_data)
	delete(s.status)
	s.status = fmt.aprintf("bold=%d italic=%d underline=%d binding=%s", s.counts[0], s.counts[1], s.counts[2], s.bound ? "on" : "off")
	s.elements = {
		{info = {id = TB_BOLD, role = "tb.bold"}, kind = .Button, text = "B", bounds = {x = 8, y = 8, width = 44, height = 40}},
		{info = {id = TB_ITALIC, role = "tb.italic"}, kind = .Button, text = "", bounds = {x = 60, y = 8, width = 44, height = 40}},
		{info = {id = TB_UNDERLINE, role = "tb.underline"}, kind = .Button, text = "U", bounds = {x = 112, y = 8, width = 44, height = 40}},
		{info = {id = TB_REBIND, role = "tb.rebind"}, kind = .Button, text = "Rebind", bounds = {x = 176, y = 8, width = 100, height = 40}},
		{info = {id = DOC, role = "doc.body"}, kind = .Label, text = s.text, bounds = {x = 8, y = 80, width = 704, height = 120}},
		{info = {id = STATUS, role = "doc.status"}, kind = .Label, text = s.status, bounds = {x = 8, y = 220, width = 704, height = 40}},
		{info = {id = HELP, role = "help"}, kind = .Button, text = "?", bounds = {x = 680, y = 380, width = 40, height = 40}},
	}
	// The binding table is refreshed here, in the builder.
	s.shortcuts[0].shortcut = s.bound ? .Bold : .None
	s.tips = {
		{id = TB_BOLD, text = "Bold", command = CMD_BOLD},
		{id = TB_ITALIC, text = "Italic", command = CMD_ITALIC},
		{id = TB_UNDERLINE, text = "Underline", command = CMD_UNDERLINE},
		{id = TB_REBIND, text = "Remove or restore the Bold shortcut"},
		{id = HELP, text = "Tooltips never take focus, the selection or a composition"},
	}
	return {size = {width = 720, height = 420}, elements = s.elements[:]}
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	s := (^State)(user_data)
	if action != .Activate { return false }
	name: string
	switch id {
	case TB_BOLD, CMD_BOLD:
		s.counts[0] += 1
		name = "bold"
	case TB_ITALIC, CMD_ITALIC:
		s.counts[1] += 1
		name = "italic"
	case TB_UNDERLINE, CMD_UNDERLINE:
		s.counts[2] += 1
		name = "underline"
	case TB_REBIND:
		s.bound = !s.bound
		name = "rebind"
	case HELP:
		name = "help"
	case:
		return false
	}
	say("ACTIVATE %s %v", name, sdlhost.current_action_origin())
	return true
}

commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	s := (^State)(user_data)
	delete(s.text)
	s.text = fmt.aprintf("%s", new_text)
	say("COMMIT %s", new_text)
	return true
}

keep_focus :: proc(user_data: rawptr, hit: sdlhost.Hover_Event) -> bool {
	return hit.has_target && hit.target_id != DOC && hit.point.y < TOOLBAR_BOTTOM + 40
}

on_ready :: proc(user_data: rawptr, h: sdlhost.Rebuild_Handle) {
	say("READY")
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: toolbar-tooltips [--size WxH] [--control-stdin] [--socket PATH]")
		os.exit(2)
	}
	s := State{text = fmt.aprintf("Sales grew 20%%"), bound = true}
	s.editable = {DOC}
	s.items = {
		{info = {id = CMD_BOLD, role = "cmd.bold"}, text = "Bold", enabled = true},
		{info = {id = CMD_ITALIC, role = "cmd.italic"}, text = "Italic", enabled = true},
		{info = {id = CMD_UNDERLINE, role = "cmd.underline"}, text = "Underline", enabled = true},
	}
	s.menus = {{text = "Format", items = s.items[:]}}
	s.shortcuts = {{item_id = CMD_BOLD, shortcut = .Bold}, {item_id = CMD_ITALIC, shortcut = .Italic}, {item_id = CMD_UNDERLINE, shortcut = .Underline}}
	code := sdlhost.run({
		title                    = "Toolbar Tooltips",
		width                    = 720,
		height                   = 452,
		user_data                = &s,
		canvas                   = canvas,
		handle                   = handle,
		on_ready                 = on_ready,
		text_edit                = {enabled = true, on_commit = commit},
		editable_text_targets    = s.editable[:],
		menus                    = s.menus[:],
		menu_shortcuts           = s.shortcuts[:],
		tooltips                 = s.tips[:],
		keep_text_focus_on_press = keep_focus,
	}, opts)
	delete(s.text)
	delete(s.status)
	os.exit(code)
}
