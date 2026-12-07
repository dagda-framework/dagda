// object-menu is the acceptance fixture for keyboard context menus on
// app-selected canvas objects (#265). A slide canvas holds a text box and a
// picture. Clicking an object selects it (the app draws a selection frame;
// there is no text caret), and focus stays on the canvas surface, which takes
// keyboard focus with Tab. With focus on the canvas, Shift+F10 or the Menu
// key opens the selected object's Context_Menu through
// App.context_menu_target. The notes field keeps its own menu.
//
// The toolbar can delete the picture (removing a menu target) and turn the
// keyboard object menus off (the app opting out). The app prints one line per
// observable event:
//
//	SELECTED id=30
//	ASK focused=1 has_focus=true answer=30
//	ACTION picture.front target=30 origin=local
//	DELETED id=30
//	COMPOSITION id=40 composing=true
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

CANVAS_ID :: dagda.Object_Id(1)
STATUS_ID :: dagda.Object_Id(2)
PICTURE_ID :: dagda.Object_Id(30)
TEXTBOX_ID :: dagda.Object_Id(31)
SELECTION_ID :: dagda.Object_Id(35)
NOTES_ID :: dagda.Object_Id(40)
DELETE_ID :: dagda.Object_Id(60)
KEY_MENUS_ID :: dagda.Object_Id(61)

PIC_CUT :: dagda.Object_Id(300)
PIC_LOCK :: dagda.Object_Id(301)
PIC_ARRANGE :: dagda.Object_Id(302)
PIC_FRONT :: dagda.Object_Id(303)
PIC_BACK :: dagda.Object_Id(304)
BOX_EDIT :: dagda.Object_Id(310)
NOTES_CLEAR :: dagda.Object_Id(400)

PICTURE_RECT :: dagda.Rect{x = 340, y = 110, width = 200, height = 140}
TEXTBOX_RECT :: dagda.Rect{x = 60, y = 80, width = 220, height = 60}

State :: struct {
	notes_buf:     [128]u8,
	notes:         string,
	has_picture:   bool,
	selected:      dagda.Object_Id,
	has_selection: bool,
	key_menus_off: bool,
	status_buf:    [160]u8,
	elements:      [8]dagda.Canvas_Element,
	editable:      [1]dagda.Object_Id,
	pic_items:     [3]sdlhost.Menu_Item,
	arrange_items: [2]sdlhost.Menu_Item,
	box_items:     [1]sdlhost.Menu_Item,
	notes_items:   [1]sdlhost.Menu_Item,
	contexts:      [3]sdlhost.Context_Menu,
	submenus:      [1]sdlhost.Submenu,
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^State)(data)
	status := fmt.bprintf(s.status_buf[:], "selected=%d picture=%d key_menus=%s", s.has_selection ? i64(s.selected) : -1, s.has_picture ? 1 : 0, s.key_menus_off ? "off" : "on")
	n := 0
	add :: proc(s: ^State, n: ^int, el: dagda.Canvas_Element) {
		s.elements[n^] = el
		n^ += 1
	}
	add(s, &n, {info = {id = DELETE_ID, role = "deck.delete-picture"}, kind = .Button, text = "Delete picture", bounds = {20, 8, 150, 28}})
	add(s, &n, {info = {id = KEY_MENUS_ID, role = "deck.key-menus"}, kind = .Button, text = s.key_menus_off ? "Key menus: off" : "Key menus: on", bounds = {180, 8, 170, 28}})
	add(s, &n, {info = {id = NOTES_ID, role = "deck.notes"}, kind = .Label, text = s.notes, bounds = {360, 8, 260, 28}})
	// The canvas surface: the one keyboard stop for the slide. Objects are
	// drawn over it and do not take focus.
	add(s, &n, {info = {id = CANVAS_ID, role = "deck.canvas"}, kind = .Button, text = "", bounds = {20, 48, 600, 260}})
	add(s, &n, {info = {id = TEXTBOX_ID, role = "deck.textbox"}, kind = .Label, text = "Write here", bounds = TEXTBOX_RECT})
	if s.has_picture {
		add(s, &n, {info = {id = PICTURE_ID, role = "deck.picture"}, kind = .Rectangle, bounds = PICTURE_RECT})
	}
	if s.has_selection {
		r := s.selected == PICTURE_ID ? PICTURE_RECT : TEXTBOX_RECT
		add(s, &n, {info = {id = SELECTION_ID, role = "deck.selection"}, kind = .Frame, bounds = {r.x - 4, r.y - 4, r.width + 8, r.height + 8}})
	}
	add(s, &n, {info = {id = STATUS_ID, role = "deck.status"}, kind = .Label, text = status, bounds = {20, 318, 600, 32}})
	return {size = {width = 640, height = 360}, elements = s.elements[:n]}
}

// context_menu_target names the selected object while keyboard menus are on.
// Focus on the notes field never reaches here: it has its own menu.
context_menu_target :: proc(data: rawptr, focused_id: dagda.Object_Id, has_focus: bool) -> (dagda.Object_Id, bool) {
	s := (^State)(data)
	ok := s.has_selection && !s.key_menus_off
	fmt.printf("ASK focused=%d has_focus=%v answer=%d\n", u64(focused_id), has_focus, ok ? i64(s.selected) : -1)
	_ = os.flush(os.stdout)
	return s.selected, ok
}

handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	s := (^State)(data)
	if action != .Activate {
		return false
	}
	origin := "none"
	#partial switch sdlhost.current_action_origin() {
	case .Local:
		origin = "local"
	case .Driver:
		origin = "driver"
	}
	name := ""
	target := PICTURE_ID
	switch id {
	case DELETE_ID:
		if !s.has_picture {
			return false
		}
		s.has_picture = false
		if s.selected == PICTURE_ID {
			s.has_selection = false
		}
		fmt.printf("DELETED id=%d\n", u64(PICTURE_ID))
		_ = os.flush(os.stdout)
		return true
	case KEY_MENUS_ID:
		s.key_menus_off = !s.key_menus_off
		return true
	case PIC_CUT:
		name = "picture.cut"
	case PIC_FRONT:
		name = "picture.front"
	case PIC_BACK:
		name = "picture.back"
	case BOX_EDIT:
		name, target = "textbox.edit", TEXTBOX_ID
	case NOTES_CLEAR:
		name, target = "notes.clear", NOTES_ID
	case:
		return false
	}
	fmt.printf("ACTION %s target=%d origin=%s\n", name, u64(target), origin)
	_ = os.flush(os.stdout)
	return true
}

// A press on an object selects it, a press on the empty canvas clears the
// selection. Neither moves keyboard focus.
pointer :: proc(data: rawptr, ev: sdlhost.Pointer_Event) -> bool {
	s := (^State)(data)
	if ev.phase != .Press || !ev.has_target {
		return false
	}
	switch ev.target_id {
	case PICTURE_ID, TEXTBOX_ID:
		if s.has_selection && s.selected == ev.target_id {
			return false
		}
		s.selected, s.has_selection = ev.target_id, true
		fmt.printf("SELECTED id=%d\n", u64(ev.target_id))
	case CANVAS_ID:
		if !s.has_selection {
			return false
		}
		s.has_selection = false
		fmt.println("SELECTED none")
	case:
		return false
	}
	_ = os.flush(os.stdout)
	return true
}

commit :: proc(data: rawptr, id: dagda.Object_Id, proposed: string) -> bool {
	s := (^State)(data)
	if id != NOTES_ID || len(proposed) > len(s.notes_buf) {
		return false
	}
	s.notes = string(s.notes_buf[:copy(s.notes_buf[:], proposed)])
	fmt.printf("COMMIT id=%d text=%s\n", u64(id), proposed)
	_ = os.flush(os.stdout)
	return true
}

composition :: proc(data: rawptr, field_id: dagda.Object_Id, composing: bool) {
	fmt.printf("COMPOSITION id=%d composing=%v\n", u64(field_id), composing)
	_ = os.flush(os.stdout)
}

main :: proc() {
	state: State
	state.notes = string(state.notes_buf[:copy(state.notes_buf[:], "Notes")])
	state.has_picture = true
	state.editable = {NOTES_ID}
	state.pic_items = {
		{info = {id = PIC_CUT, role = "picture.cut"}, text = "Cut", enabled = true},
		{info = {id = PIC_LOCK, role = "picture.lock"}, text = "Lock", enabled = false},
		{info = {id = PIC_ARRANGE, role = "picture.arrange"}, text = "Arrange", enabled = true},
	}
	state.arrange_items = {
		{info = {id = PIC_FRONT, role = "picture.front"}, text = "Bring to Front", enabled = true},
		{info = {id = PIC_BACK, role = "picture.back"}, text = "Send to Back", enabled = true},
	}
	state.box_items = {{info = {id = BOX_EDIT, role = "textbox.edit"}, text = "Edit Text", enabled = true}}
	state.notes_items = {{info = {id = NOTES_CLEAR, role = "notes.clear"}, text = "Clear Notes", enabled = true}}
	state.contexts = {
		{target_id = PICTURE_ID, items = state.pic_items[:]},
		{target_id = TEXTBOX_ID, items = state.box_items[:]},
		{target_id = NOTES_ID, items = state.notes_items[:]},
	}
	state.submenus = {{item_id = PIC_ARRANGE, items = state.arrange_items[:]}}

	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: object-menu [--size WxH] [--control-stdin] [--socket PATH]")
		os.exit(2)
	}
	sdlhost.run(sdlhost.App{
		title                 = "Dagda — Object context menus",
		width                 = 640,
		height                = 360,
		user_data             = &state,
		canvas                = canvas,
		handle                = handle,
		on_pointer            = pointer,
		on_composition        = composition,
		text_edit             = {enabled = true, on_commit = commit},
		editable_text_targets = state.editable[:],
		context_menus         = state.contexts[:],
		submenus              = state.submenus[:],
		context_menu_target   = context_menu_target,
	}, opts)
}
