// keymap is the fixture for named actions, key contexts and user keymaps
// (#178, docs/keymaps.md).
//
// An outline of four slides (a #179 Group scope with key context "outline")
// and a notes field (key context "editor") share one window. Up and Down
// move the outline selection while a slide has focus, and move the caret
// while the notes field has focus. The Outline menu's Move Up and Move Down
// rows, the Help menu's Keyboard Shortcuts row and the toolbar's Next button
// perform the same actions as the keys and show the binding active for the
// current focus. File > Save keeps the standard primary+S shortcut, now the
// dagda.save action. Primary+K Primary+S is a two-key sequence.
//
// --user-keymap PATH loads a user keymap and reloads it whenever the file
// changes; a broken file keeps the last good bindings. Each load prints
// "KEYMAP ok LAYER" or "KEYMAP error LAYER BINDING MESSAGE"; each action
// prints "ACTION NAME SOURCE ORIGIN". Drivers list and perform the same
// actions:
//
//	dagda-client SOCKET raw '{"op":"actions"}'
//	dagda-client SOCKET raw '{"op":"perform","action":"outline.move_down"}'
//
// Prints READY once started.
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

OUTLINE_ID :: dagda.Object_Id(10)
SLIDE_FIRST_ID :: dagda.Object_Id(11) // slides are 11..14
NOTES_ID :: dagda.Object_Id(20)
BODY_ID :: dagda.Object_Id(22)
NEXT_ID :: dagda.Object_Id(21)
STATUS_ID :: dagda.Object_Id(30)
MENU_UP_ID :: dagda.Object_Id(101)
MENU_DOWN_ID :: dagda.Object_Id(102)
MENU_SAVE_ID :: dagda.Object_Id(103)
MENU_KEYS_ID :: dagda.Object_Id(104)
MENU_GO_ID :: dagda.Object_Id(105)
CTX_UP_ID :: dagda.Object_Id(106)   // context-menu rows have their own IDs,
CTX_DOWN_ID :: dagda.Object_Id(107) // mapped to the same actions (#252)

SLIDES :: [4]string{"Intro", "Plan", "Budget", "Close"}

APP_KEYMAP :: `{"bindings": [
	{"keys": "up", "action": "outline.move_up", "context": "outline"},
	{"keys": "down", "action": "outline.move_down", "context": "outline"},
	{"keys": "primary-k primary-s", "action": "app.show_keymap"},
	{"keys": "tab", "action": "deck.cycle_next", "context": "outline"},
	{"keys": "shift-tab", "action": "deck.cycle_prev", "context": "outline"},
	{"keys": "ctrl-enter", "action": "editor.next_field", "context": "editor"},
	{"keys": "ctrl-1", "action": "slide.go", "arg": "1"}
]}`

Keymap_App :: struct {
	selected:   int,
	notes:      string,
	notes_buf:  [256]u8,
	body:       string,
	body_buf:   [256]u8,
	saved:      int,
	shown:      int,
	last:       string,
	last_buf:   [128]u8,
	status:     string,
	status_buf: [256]u8,
	slide_ids:  [4]dagda.Object_Id,
	editable:   [2]dagda.Object_Id,
	scopes:     [1]dagda.Focus_Scope,
	contexts:   [3]sdlhost.Key_Context,
	actions:    [8]dagda.Named_Action,
	controls:   [7]sdlhost.Action_Control,
	outline:    [2]sdlhost.Menu_Item,
	ctx:        [3]sdlhost.Menu_Item,
	ctx_menus:  [4]sdlhost.Context_Menu,
	file:       [1]sdlhost.Menu_Item,
	help:       [1]sdlhost.Menu_Item,
	menus:      [3]sdlhost.Menu,
	shortcuts:  [1]sdlhost.Menu_Shortcut,
	tooltips:   [1]dagda.Tooltip,
	elements:   [9]dagda.Canvas_Element,
}

set_text :: proc(buf: []u8, s: string) -> string {
	n := min(len(s), len(buf))
	copy(buf, s[:n])
	return string(buf[:n])
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	app := (^Keymap_App)(data)
	slides := SLIDES
	app.status = fmt.bprintf(app.status_buf[:], "selected=%s saved=%d shown=%d last=%s",
		slides[app.selected], app.saved, app.shown, app.last)
	for i in 0 ..< 4 {
		app.elements[i] = {
			info   = {id = app.slide_ids[i], role = "outline.slide"},
			kind   = .Button,
			text   = slides[i],
			bounds = {20, 60 + f32(i) * 44, 180, 36},
		}
	}
	app.elements[4] = {info = {id = NOTES_ID, role = "editor.notes"}, kind = .Label, text = app.notes, bounds = {230, 60, 360, 36}}
	app.elements[5] = {info = {id = BODY_ID, role = "editor.body"}, kind = .Label, text = app.body, bounds = {230, 108, 360, 36}}
	app.elements[6] = {info = {id = NEXT_ID, role = "toolbar.next"}, kind = .Button, text = "Next", bounds = {230, 156, 100, 36}}
	app.elements[7] = {info = {id = STATUS_ID, role = "keymap.status"}, kind = .Label, text = app.status, bounds = {20, 250, 600, 30}}
	return {size = {640, 300}, elements = app.elements[:8]}
}

on_action :: proc(data: rawptr, inv: sdlhost.Action_Invocation) -> bool {
	app := (^Keymap_App)(data)
	switch inv.name {
	case "outline.move_up":
		app.selected = max(app.selected - 1, 0)
	case "outline.move_down":
		app.selected = min(app.selected + 1, 3)
	case "app.show_keymap":
		app.shown += 1
	case "deck.cycle_next":
		app.selected = (app.selected + 1) % 4
	case "deck.cycle_prev":
		app.selected = (app.selected + 3) % 4
	case "editor.next_field":
		// Focus the other editable field (Title <-> Body) on its live target.
		focus, ok := sdlhost.saved_text_focus()
		target := (ok && focus.id == NOTES_ID) ? BODY_ID : NOTES_ID
		_ = sdlhost.request_text_focus(target)
	case "slide.go":
		if inv.arg == "1" { app.selected = 0 }
	case:
		return false
	}
	app.last = fmt.bprintf(app.last_buf[:], "%s/%v/%v", inv.name, inv.source, inv.origin)
	fmt.printfln("ACTION %s %v %v", inv.name, inv.source, inv.origin)
	return true
}

handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	app := (^Keymap_App)(data)
	if action != .Activate {
		return false
	}
	if id == MENU_SAVE_ID {
		app.saved += 1
		fmt.println("SAVED")
		return true
	}
	// Clicking a slide selects it (and, inside the outline scope, focuses it).
	for sid, i in app.slide_ids {
		if sid == id {
			app.selected = i
			return true
		}
	}
	return false
}

commit :: proc(data: rawptr, id: dagda.Object_Id, proposed: string) -> bool {
	app := (^Keymap_App)(data)
	switch id {
	case NOTES_ID:
		if len(proposed) > len(app.notes_buf) { return false }
		app.notes = set_text(app.notes_buf[:], proposed)
	case BODY_ID:
		if len(proposed) > len(app.body_buf) { return false }
		app.body = set_text(app.body_buf[:], proposed)
	case:
		return false
	}
	return true
}

on_keymap_status :: proc(data: rawptr, st: sdlhost.Keymap_Status) {
	if st.ok {
		fmt.printfln("KEYMAP ok %v", st.layer)
	} else {
		fmt.printfln("KEYMAP error %v %d %s", st.layer, st.error.binding, st.error.message)
	}
}

main :: proc() {
	app := new(Keymap_App)
	app.notes = set_text(app.notes_buf[:], "Speaker notes")
	app.body = set_text(app.body_buf[:], "Body text")
	app.last = "-"
	for i in 0 ..< 4 {
		app.slide_ids[i] = SLIDE_FIRST_ID + dagda.Object_Id(i)
	}
	app.editable = {NOTES_ID, BODY_ID}
	app.scopes = {{id = OUTLINE_ID, role = "outline", kind = .Group, members = app.slide_ids[:]}}
	app.contexts = {{id = OUTLINE_ID, name = "outline"}, {id = NOTES_ID, name = "editor"}, {id = BODY_ID, name = "editor"}}
	app.actions = {
		{name = "outline.move_up", label = "Move Up"},
		{name = "outline.move_down", label = "Move Down"},
		{name = "app.show_keymap", label = "Keyboard Shortcuts"},
		{name = "app.unbound", label = "Unbound"},
		{name = "deck.cycle_next", label = "Next Slide Object"},
		{name = "deck.cycle_prev", label = "Previous Slide Object"},
		{name = "editor.next_field", label = "Next Placeholder"},
		{name = "slide.go", label = "Go to Slide"},
	}
	app.controls = {
		{id = MENU_UP_ID, action = "outline.move_up"},
		{id = MENU_DOWN_ID, action = "outline.move_down"},
		{id = MENU_KEYS_ID, action = "app.show_keymap"},
		{id = NEXT_ID, action = "outline.move_down"},
		{id = MENU_GO_ID, action = "slide.go", arg = "1"},
		{id = CTX_UP_ID, action = "outline.move_up"},
		{id = CTX_DOWN_ID, action = "outline.move_down"},
	}
	app.outline = {{{id = MENU_UP_ID, role = "outline.move_up"}, "Move Up", true}, {{id = MENU_DOWN_ID, role = "outline.move_down"}, "Move Down", true}}
	// The same mapped rows on each slide's context menu, plus a context-only
	// row whose action takes an argument: all show their active binding (#252).
	app.ctx = {{{id = CTX_UP_ID, role = "outline.move_up"}, "Move Up", true}, {{id = CTX_DOWN_ID, role = "outline.move_down"}, "Move Down", true}, {{id = MENU_GO_ID, role = "slide.go"}, "Go to First Slide", true}}
	for sid, i in app.slide_ids { app.ctx_menus[i] = {target_id = sid, items = app.ctx[:]} }
	app.file = {{{id = MENU_SAVE_ID, role = "file.save"}, "Save", true}}
	app.help = {{{id = MENU_KEYS_ID, role = "help.keys"}, "Keyboard Shortcuts", true}}
	app.menus = {{"File", app.file[:]}, {"Outline", app.outline[:]}, {"Help", app.help[:]}}
	app.shortcuts = {{MENU_SAVE_ID, .Save}}
	app.tooltips = {{id = NEXT_ID, text = "Next slide"}}

	// --user-keymap PATH is this example's own option; the rest go to the host.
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
		fmt.eprintln("usage: keymap [--user-keymap PATH] [--size WxH] [--control-stdin] [--socket PATH] [--snap PNG]")
		os.exit(2)
	}
	fmt.println("READY")
	os.exit(sdlhost.run({
		title                 = "Dagda — Keymap",
		width                 = 640,
		height                = 300,
		user_data             = app,
		canvas                = canvas,
		handle                = handle,
		text_edit             = {enabled = true, on_commit = commit},
		editable_text_targets = app.editable[:],
		focus_scopes          = app.scopes[:],
		menus                 = app.menus[:],
		context_menus         = app.ctx_menus[:],
		menu_shortcuts        = app.shortcuts[:],
		tooltips              = app.tooltips[:],
		actions               = app.actions[:],
		on_action             = on_action,
		action_controls       = app.controls[:],
		key_contexts          = app.contexts[:],
		keymap                = APP_KEYMAP,
		user_keymap_path      = user_keymap,
		on_keymap_status      = on_keymap_status,
	}, opts))
}
