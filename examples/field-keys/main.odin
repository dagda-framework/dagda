// field-keys demonstrates field-scoped Escape, Enter and Shift+Enter (#289)
// together with sdlhost.blur_text_focus().
//
// Two workflows share one window:
//   - Find bar (single-line field in the "find" focus scope):
//       Primary+F opens the Find bar and focuses it.
//       Enter steps to the next match; Shift+Enter steps to the previous match;
//       the Find input keeps text focus across both.
//       Escape closes the Find bar.
//       The Close button in the same scope still activates on Enter when focused.
//   - Slide text box (multiline field with the "editor" key context):
//       Enter inserts a paragraph break as usual.
//       First Escape leaves text editing via sdlhost.blur_text_focus() and
//       selects the box as a canvas object.
//       Second Escape runs the global "selection.clear" binding to deselect it.
//
// Prints READY once started.
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

FIND_SCOPE_ID :: dagda.Object_Id(10)
FIND_INPUT_ID :: dagda.Object_Id(11)
FIND_CLOSE_ID :: dagda.Object_Id(12)
FIND_MATCH_ID :: dagda.Object_Id(13)
SLIDE_BOX_ID  :: dagda.Object_Id(20)
STATUS_ID     :: dagda.Object_Id(30)
MENU_FIND_ID  :: dagda.Object_Id(101)

APP_KEYMAP :: `{"bindings": [
	{"keys": "enter", "action": "find.next", "context": "find"},
	{"keys": "shift-enter", "action": "find.prev", "context": "find"},
	{"keys": "escape", "action": "find.close", "context": "find"},
	{"keys": "escape", "action": "editor.exit", "context": "editor"},
	{"keys": "escape", "action": "selection.clear"}
]}`

MATCH_COUNT :: 3

App_State :: struct {
	find_open:     bool,
	match_index:   int, // 1..MATCH_COUNT
	box_selected:  bool,
	find_text:     string,
	find_buf:      [128]u8,
	slide_text:    string,
	slide_buf:     [512]u8,
	status:        string,
	status_buf:    [160]u8,
	match_buf:     [32]u8,
	elements:      [dynamic]dagda.Canvas_Element,
	editable:      [2]dagda.Object_Id,
	multiline:     [1]dagda.Object_Id,
	find_members:  [2]dagda.Object_Id,
	scopes:        [1]dagda.Focus_Scope,
	contexts:      [2]sdlhost.Key_Context,
	actions:       [5]dagda.Named_Action,
	edit_items:    [1]sdlhost.Menu_Item,
	menus:         [1]sdlhost.Menu,
	shortcuts:     [1]sdlhost.Menu_Shortcut,
}

set_status :: proc(s: ^App_State, text: string) {
	n := min(len(text), len(s.status_buf))
	copy(s.status_buf[:n], text[:n])
	s.status = string(s.status_buf[:n])
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^App_State)(data)
	clear(&s.elements)
	if s.find_open {
		match_label := fmt.bprintf(s.match_buf[:], "Match %d/%d", s.match_index, MATCH_COUNT)
		append(&s.elements, dagda.Canvas_Element{
			info   = {id = FIND_INPUT_ID, role = "find.input"},
			kind   = .Label,
			text   = s.find_text,
			bounds = {20, 44, 240, 28},
		})
		append(&s.elements, dagda.Canvas_Element{
			info   = {id = FIND_MATCH_ID, role = "find.match"},
			kind   = .Label,
			text   = match_label,
			bounds = {270, 44, 110, 28},
		})
		append(&s.elements, dagda.Canvas_Element{
			info   = {id = FIND_CLOSE_ID, role = "find.close"},
			kind   = .Button,
			text   = "Close",
			bounds = {390, 44, 80, 28},
		})
	}
	append(&s.elements, dagda.Canvas_Element{
		info   = {id = SLIDE_BOX_ID, role = "editor.box"},
		kind   = .Label,
		text   = s.slide_text,
		bounds = {20, 96, 560, 140},
	})
	append(&s.elements, dagda.Canvas_Element{
		info   = {id = STATUS_ID, role = "app.status"},
		kind   = .Label,
		text   = s.status,
		bounds = {20, 252, 560, 28},
	})
	return {size = {600, 300}, elements = s.elements[:]}
}

handle :: proc(data: rawptr, id: dagda.Object_Id, _: dagda.Action) -> bool {
	s := (^App_State)(data)
	switch id {
	case MENU_FIND_ID:
		s.find_open = true
		if s.match_index <= 0 {
			s.match_index = 1
		}
		_ = sdlhost.request_text_focus(FIND_INPUT_ID)
		set_status(s, "find:open match=1/3")
		return true
	case FIND_CLOSE_ID:
		s.find_open = false
		_ = sdlhost.blur_text_focus()
		set_status(s, "find:closed-by-button")
		return true
	}
	return false
}

on_action :: proc(data: rawptr, inv: sdlhost.Action_Invocation) -> bool {
	s := (^App_State)(data)
	switch inv.name {
	case "find.next":
		s.match_index = (s.match_index % MATCH_COUNT) + 1
		set_status(s, fmt.bprintf(s.status_buf[:], "find:next match=%d/%d", s.match_index, MATCH_COUNT))
		return true
	case "find.prev":
		s.match_index = ((s.match_index - 2 + MATCH_COUNT) % MATCH_COUNT) + 1
		set_status(s, fmt.bprintf(s.status_buf[:], "find:prev match=%d/%d", s.match_index, MATCH_COUNT))
		return true
	case "find.close":
		s.find_open = false
		_ = sdlhost.blur_text_focus()
		set_status(s, "find:closed")
		return true
	case "editor.exit":
		s.box_selected = true
		_ = sdlhost.blur_text_focus()
		set_status(s, "editor:exited selected=true")
		return true
	case "selection.clear":
		if !s.box_selected {
			return false
		}
		s.box_selected = false
		set_status(s, "selection:cleared selected=false")
		return true
	}
	return false
}

commit :: proc(data: rawptr, id: dagda.Object_Id, proposed: string) -> bool {
	s := (^App_State)(data)
	switch id {
	case FIND_INPUT_ID:
		if len(proposed) > len(s.find_buf) { return false }
		copy(s.find_buf[:], proposed)
		s.find_text = string(s.find_buf[:len(proposed)])
		return true
	case SLIDE_BOX_ID:
		if len(proposed) > len(s.slide_buf) { return false }
		copy(s.slide_buf[:], proposed)
		s.slide_text = string(s.slide_buf[:len(proposed)])
		return true
	}
	return false
}

main :: proc() {
	s := new(App_State)
	s.find_open = true
	s.match_index = 1
	s.find_text = "slide"
	s.slide_text = "First line"
	set_status(s, "ready")

	s.editable = {FIND_INPUT_ID, SLIDE_BOX_ID}
	s.multiline = {SLIDE_BOX_ID}
	s.find_members = {FIND_INPUT_ID, FIND_CLOSE_ID}
	s.scopes = {{id = FIND_SCOPE_ID, role = "find", kind = .Group, members = s.find_members[:]}}
	s.contexts = {
		{id = FIND_SCOPE_ID, name = "find"},
		{id = SLIDE_BOX_ID, name = "editor"},
	}
	s.actions = {
		{name = "find.next", label = "Next Match"},
		{name = "find.prev", label = "Previous Match"},
		{name = "find.close", label = "Close Find"},
		{name = "editor.exit", label = "Exit Text Editing"},
		{name = "selection.clear", label = "Clear Selection"},
	}
	s.edit_items = {{{id = MENU_FIND_ID, role = "edit.find"}, "Find", true}}
	s.menus = {{"Edit", s.edit_items[:]}}
	s.shortcuts = {{MENU_FIND_ID, .Find}}

	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: field-keys [--size WxH] [--control-stdin] [--socket PATH] [--snap PNG]")
		os.exit(2)
	}
	fmt.println("READY")
	os.exit(sdlhost.run({
		title                  = "Dagda — Field Keys",
		width                  = 600,
		height                 = 300,
		user_data              = s,
		canvas                 = canvas,
		handle                 = handle,
		text_edit              = {enabled = true, on_commit = commit},
		editable_text_targets  = s.editable[:],
		multiline_text_targets = s.multiline[:],
		focus_scopes           = s.scopes[:],
		menus                  = s.menus[:],
		menu_shortcuts         = s.shortcuts[:],
		actions                = s.actions[:],
		on_action              = on_action,
		key_contexts           = s.contexts[:],
		keymap                 = APP_KEYMAP,
	}, opts))
}
