// command-palette shows the built-in command palette and shortcut sheet
// (#246, docs/command-palette.md) over a small slide deck.
//
// An outline of slides (a #179 Group scope, key context "outline") and a
// notes field (key context "editor") share one window. Primary+Shift+P opens
// the command palette from anywhere, even the notes field; Primary+/ (or ?
// while a slide has focus) opens the shortcut sheet. ":" + a number goes to a
// slide; ">" lists only the commands. Delete Slide is disabled, with its
// reason, while one slide is left. The app binds Primary+S to Publish over the
// standard Save, so the sheet marks both as a conflict, and Primary+K
// Primary+A is a two-key sequence.
//
// --user-keymap PATH loads a user keymap and reloads it whenever the file
// changes; an open sheet shows the change at once. Each action prints
// "ACTION NAME ARG SOURCE ORIGIN" (ARG "-" for none). Drivers read and drive
// both surfaces:
//
//	dagda-client SOCKET raw '{"op":"palette"}'
//	dagda-client SOCKET raw '{"op":"palette-set","surface":"commands","query":":3","run":true}'
//
// Prints READY once started.
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

OUTLINE_ID :: dagda.Object_Id(10)
SLIDE_FIRST_ID :: dagda.Object_Id(11) // slides are 11..18
NOTES_ID :: dagda.Object_Id(30)
STATUS_ID :: dagda.Object_Id(31)
MENU_NEXT_ID :: dagda.Object_Id(101)
MENU_PREV_ID :: dagda.Object_Id(102)
MENU_ADD_ID :: dagda.Object_Id(103)
MENU_SAVE_ID :: dagda.Object_Id(104)
MENU_PALETTE_ID :: dagda.Object_Id(105)
MENU_KEYS_ID :: dagda.Object_Id(106)

MAX_SLIDES :: 8
TITLES :: [MAX_SLIDES]string{"Intro", "Plan", "Budget", "Risks", "Team", "Timeline", "Demo", "Close"}

APP_KEYMAP :: `{"bindings": [
	{"keys": "up", "action": "slide.prev", "context": "outline"},
	{"keys": "down", "action": "slide.next", "context": "outline"},
	{"keys": "shift-slash", "action": "dagda.show_keymap", "context": "outline"},
	{"keys": "primary-k primary-a", "action": "slide.add"},
	{"keys": "primary-s", "action": "app.publish"}
]}`

Deck :: struct {
	count:      int,
	selected:   int,
	published:  int,
	saved:      int,
	notes:      string,
	notes_buf:  [256]u8,
	status:     string,
	status_buf: [256]u8,
	slide_ids:  [MAX_SLIDES]dagda.Object_Id,
	editable:   [1]dagda.Object_Id,
	scopes:     [1]dagda.Focus_Scope,
	contexts:   [2]sdlhost.Key_Context,
	actions:    [6]dagda.Named_Action,
	info:       [6]sdlhost.Palette_Action_Info,
	controls:   [5]sdlhost.Action_Control,
	slide_menu: [3]sdlhost.Menu_Item,
	file_menu:  [1]sdlhost.Menu_Item,
	help_menu:  [2]sdlhost.Menu_Item,
	menus:      [3]sdlhost.Menu,
	shortcuts:  [1]sdlhost.Menu_Shortcut,
	modes:      [2]sdlhost.Palette_Mode,
	rows:       [MAX_SLIDES]sdlhost.Palette_Row,
	row_labels: [MAX_SLIDES][48]u8,
	row_args:   [MAX_SLIDES][4]u8,
	elements:   [MAX_SLIDES + 2]dagda.Canvas_Element,
}

set_text :: proc(buf: []u8, s: string) -> string {
	n := min(len(s), len(buf))
	copy(buf, s[:n])
	return string(buf[:n])
}

// sync_actions keeps Delete Slide's disabled state current. Named_Action
// keeps its three fields; the reason lives in the palette's info table.
sync_actions :: proc(d: ^Deck) {
	d.actions[3].disabled = d.count <= 1
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	d := (^Deck)(data)
	titles := TITLES
	sync_actions(d)
	d.scopes[0].members = d.slide_ids[:d.count]
	for i in 0 ..< d.count {
		d.elements[i] = {
			info   = {id = d.slide_ids[i], role = "outline.slide"},
			kind   = .Button,
			text   = titles[i],
			bounds = {20, 50 + f32(i) * 40, 180, 34},
		}
	}
	d.status = fmt.bprintf(d.status_buf[:], "slide=%d of %d published=%d saved=%d", d.selected + 1, d.count, d.published, d.saved)
	d.elements[d.count] = {info = {id = NOTES_ID, role = "editor.notes"}, kind = .Label, text = d.notes, bounds = {230, 50, 390, 36}}
	d.elements[d.count + 1] = {info = {id = STATUS_ID, role = "deck.status"}, kind = .Label, text = d.status, bounds = {230, 100, 390, 30}}
	return {size = {640, 420}, elements = d.elements[:d.count + 2]}
}

on_action :: proc(data: rawptr, inv: sdlhost.Action_Invocation) -> bool {
	d := (^Deck)(data)
	switch inv.name {
	case "slide.next":
		d.selected = min(d.selected + 1, d.count - 1)
	case "slide.prev":
		d.selected = max(d.selected - 1, 0)
	case "slide.go":
		n, ok := strconv.parse_int(inv.arg)
		if !ok || n < 1 || n > d.count {
			return false
		}
		d.selected = n - 1
	case "slide.add":
		if d.count < MAX_SLIDES {
			d.count += 1
		}
	case "slide.delete":
		d.count = max(d.count - 1, 1)
		d.selected = min(d.selected, d.count - 1)
	case "app.publish":
		d.published += 1
	case:
		return false
	}
	fmt.printfln("ACTION %s %s %v %v", inv.name, len(inv.arg) > 0 ? inv.arg : "-", inv.source, inv.origin)
	_ = os.flush(os.stdout)
	return true
}

// slide_rows is the ":" mode: the slides whose number or title matches.
slide_rows :: proc(data: rawptr, mode: sdlhost.Palette_Mode, query: string) -> []sdlhost.Palette_Row {
	d := (^Deck)(data)
	titles := TITLES
	q := strings.trim_space(query)
	n := 0
	for i in 0 ..< d.count {
		arg := fmt.bprintf(d.row_args[i][:], "%d", i + 1)
		if len(q) > 0 && !strings.has_prefix(arg, q) && !strings.contains(strings.to_lower(titles[i], context.temp_allocator), strings.to_lower(q, context.temp_allocator)) {
			continue
		}
		d.rows[n] = {
			label  = fmt.bprintf(d.row_labels[i][:], "%d  %s", i + 1, titles[i]),
			arg    = arg,
			detail = i == d.selected ? "current" : "",
		}
		n += 1
	}
	return d.rows[:n]
}

handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	d := (^Deck)(data)
	if action != .Activate {
		return false
	}
	if id == MENU_SAVE_ID {
		d.saved += 1
		fmt.println("SAVED")
		_ = os.flush(os.stdout)
		return true
	}
	for sid, i in d.slide_ids[:d.count] {
		if sid == id {
			d.selected = i
			return true
		}
	}
	return false
}

commit :: proc(data: rawptr, id: dagda.Object_Id, proposed: string) -> bool {
	d := (^Deck)(data)
	if id != NOTES_ID || len(proposed) > len(d.notes_buf) {
		return false
	}
	d.notes = set_text(d.notes_buf[:], proposed)
	return true
}

on_keymap_status :: proc(data: rawptr, st: sdlhost.Keymap_Status) {
	if st.ok {
		fmt.printfln("KEYMAP ok %v", st.layer)
	} else {
		fmt.printfln("KEYMAP error %v %d %s", st.layer, st.error.binding, st.error.message)
	}
	_ = os.flush(os.stdout)
}

main :: proc() {
	d := new(Deck)
	d.count = 4
	d.notes = set_text(d.notes_buf[:], "Speaker notes")
	for i in 0 ..< MAX_SLIDES {
		d.slide_ids[i] = SLIDE_FIRST_ID + dagda.Object_Id(i)
	}
	d.editable = {NOTES_ID}
	d.scopes = {{id = OUTLINE_ID, role = "outline", kind = .Group}}
	d.contexts = {{id = OUTLINE_ID, name = "outline"}, {id = NOTES_ID, name = "editor"}}
	d.actions = {
		{name = "slide.next", label = "Next Slide"},
		{name = "slide.prev", label = "Previous Slide"},
		{name = "slide.add", label = "Add Slide"},
		{name = "slide.delete", label = "Delete Slide"},
		{name = "slide.go", label = "Go to Slide"},
		{name = "app.publish", label = "Publish"},
	}
	d.info = {
		{name = "slide.next", category = "Slide"},
		{name = "slide.prev", category = "Slide"},
		{name = "slide.add", category = "Slide"},
		{name = "slide.delete", category = "Slide", reason = "A deck needs one slide"},
		{name = "slide.go", category = "Slide"},
		{name = "app.publish", category = "File"},
	}
	d.controls = {
		{id = MENU_NEXT_ID, action = "slide.next"},
		{id = MENU_PREV_ID, action = "slide.prev"},
		{id = MENU_ADD_ID, action = "slide.add"},
		{id = MENU_PALETTE_ID, action = "dagda.show_palette"},
		{id = MENU_KEYS_ID, action = "dagda.show_keymap"},
	}
	d.slide_menu = {
		{{id = MENU_NEXT_ID, role = "slide.next"}, "Next Slide", true},
		{{id = MENU_PREV_ID, role = "slide.prev"}, "Previous Slide", true},
		{{id = MENU_ADD_ID, role = "slide.add"}, "Add Slide", true},
	}
	d.file_menu = {{{id = MENU_SAVE_ID, role = "file.save"}, "Save", true}}
	d.help_menu = {
		{{id = MENU_PALETTE_ID, role = "help.palette"}, "Command Palette", true},
		{{id = MENU_KEYS_ID, role = "help.keys"}, "Keyboard Shortcuts", true},
	}
	d.menus = {{"File", d.file_menu[:]}, {"Slide", d.slide_menu[:]}, {"Help", d.help_menu[:]}}
	d.shortcuts = {{MENU_SAVE_ID, .Save}}
	d.modes = {
		{prefix = ":", label = "Go to slide: type its number or title", action = "slide.go"},
		{prefix = ">", label = "Commands", commands = true},
	}

	user_keymap := ""
	host_args := make([dynamic]string)
	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		if args[i] == "--user-keymap" && i + 1 < len(args) {
			user_keymap = args[i + 1]
			i += 1
			continue
		}
		append(&host_args, args[i])
	}
	opts, ok := sdlhost.parse_cli_args(host_args[:])
	if !ok {
		fmt.eprintln("usage: command-palette [--user-keymap PATH] [--size WxH] [--control-stdin] [--socket PATH] [--snap PNG]")
		os.exit(2)
	}
	fmt.println("READY")
	_ = os.flush(os.stdout)
	os.exit(sdlhost.run({
		title                 = "Dagda — Command Palette",
		width                 = 640,
		height                = 420,
		user_data             = d,
		canvas                = canvas,
		handle                = handle,
		text_edit             = {enabled = true, on_commit = commit},
		editable_text_targets = d.editable[:],
		focus_scopes          = d.scopes[:],
		menus                 = d.menus[:],
		menu_shortcuts        = d.shortcuts[:],
		actions               = d.actions[:],
		on_action             = on_action,
		action_controls       = d.controls[:],
		key_contexts          = d.contexts[:],
		keymap                = APP_KEYMAP,
		user_keymap_path      = user_keymap,
		on_keymap_status      = on_keymap_status,
		command_palette       = {enabled = true, modes = d.modes[:], rows = slide_rows, info = d.info[:]},
	}, opts))
}
