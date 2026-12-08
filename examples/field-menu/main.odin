// field-menu is the example for an editable field's own context menu, merged
// with the spelling menu and opened where the pointer or the caret is (#276,
// docs/object-context-menus.md, docs/spelling.md).
//
// Both fields are spell-checked, which makes them document fields: a
// right-click gives one text focus and the caret before its menu opens, and
// no menu opens during an IME composition. They have the same Context_Menu: Cut, Copy,
// Paste, Bold (a checked item), Format (a submenu with Upper Case and Lower
// Case) and Look Up (always disabled).
//
//	right-click a misspelled word     suggestions, Ignore, Add to Dictionary,
//	                                  a separator, then the field's items
//	right-click any other word        the field's items; the caret moves to
//	                                  the click unless it lands in the selection
//	Shift+F10 or the Menu key         the same menus, below the caret
//
// Upper Case and Lower Case change the word the menu was opened on, which
// the app reads with sdlhost.current_context_menu_text.
//
// The app prints one line per event, for tests/e2e_field_menu.py:
//
//	READY title=<x>,<y> body=<x>,<y>      points inside each field's first word
//	MENU item=<role> origin=<origin> field=<id> offset=<n> word=<start>,<end> misspelled=<bool> pointer=<bool>
//	MENU item=<role> origin=<origin> none (no field menu)
//	COMMIT field=<id> text=<quoted>
//	SELECTION id=<id> anchor=<n> caret=<n>
//	COMPOSITION id=<id> composing=<bool>
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"
import "dagda:dagda/spelldict"

TITLE_ID :: dagda.Object_Id(1)
BODY_ID :: dagda.Object_Id(2)
HINT_ID :: dagda.Object_Id(3)

CUT_ID :: dagda.Object_Id(100)
COPY_ID :: dagda.Object_Id(101)
PASTE_ID :: dagda.Object_Id(102)
BOLD_ID :: dagda.Object_Id(103)
FORMAT_ID :: dagda.Object_Id(104)
LOOKUP_ID :: dagda.Object_Id(105)
UPPER_ID :: dagda.Object_Id(110)
LOWER_ID :: dagda.Object_Id(111)

TITLE_TEXT :: "Recieve the quarterly report"
BODY_TEXT :: "Report draft is ready.\nPlease review the plan."

SIZE :: dagda.Size{width = 640, height = 480}
TITLE_BOUNDS :: dagda.Rect{20, 60, 600, 44}
BODY_BOUNDS :: dagda.Rect{20, 124, 600, 120}

TEXT_MAX :: 1024

Field :: struct {
	buf:  [TEXT_MAX]u8,
	text: string,
}

Menu_App :: struct {
	title:      Field,
	body:       Field,
	bold:       bool,
	elements:   [3]dagda.Canvas_Element,
	editable:   [2]dagda.Object_Id,
	multiline:  [1]dagda.Object_Id,
	spelled:    [2]dagda.Object_Id,
	items:      [6]sdlhost.Menu_Item,
	format:     [2]sdlhost.Menu_Item,
	contexts:   [2]sdlhost.Context_Menu,
	submenus:   [1]sdlhost.Submenu,
	checks:     [1]dagda.Menu_Check,
}

field_set :: proc(f: ^Field, text: string) -> bool {
	if len(text) > TEXT_MAX {
		return false
	}
	tmp: [TEXT_MAX]u8
	n := copy(tmp[:], text)
	copy(f.buf[:], tmp[:n])
	f.text = string(f.buf[:n])
	return true
}

field_of :: proc(app: ^Menu_App, id: dagda.Object_Id) -> ^Field {
	switch id {
	case TITLE_ID: return &app.title
	case BODY_ID:  return &app.body
	}
	return nil
}

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	app := (^Menu_App)(user_data)
	app.checks = {{id = BOLD_ID, checked = app.bold}}
	app.elements = {
		{info = {id = HINT_ID, role = "menu.hint"}, kind = .Label, text = "Right-click a word, or Shift+F10 at the caret", bounds = {20, 16, 600, 32}},
		{info = {id = TITLE_ID, role = "menu.title_field"}, kind = .Label, text = app.title.text, bounds = TITLE_BOUNDS},
		{info = {id = BODY_ID, role = "menu.body_field"}, kind = .Label, text = app.body.text, bounds = BODY_BOUNDS},
	}
	return {size = SIZE, elements = app.elements[:]}
}

// recase rewrites the word the menu was opened on.
recase :: proc(app: ^Menu_App, at: sdlhost.Context_Menu_Text, upper: bool) -> bool {
	f := field_of(app, at.field_id)
	if f == nil || !at.has_word || at.word_end > len(f.text) {
		return false
	}
	word := upper ? strings.to_upper(f.text[at.word_start:at.word_end], context.temp_allocator) : strings.to_lower(f.text[at.word_start:at.word_end], context.temp_allocator)
	text := strings.concatenate({f.text[:at.word_start], word, f.text[at.word_end:]}, context.temp_allocator)
	if !field_set(f, text) {
		return false
	}
	fmt.printf("COMMIT field=%d text=%q\n", u64(at.field_id), f.text)
	return true
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	app := (^Menu_App)(user_data)
	if action != .Activate {
		return false
	}
	role := ""
	for item in app.items {
		if item.info.id == id {
			role = item.info.role
		}
	}
	for item in app.format {
		if item.info.id == id {
			role = item.info.role
		}
	}
	if role == "" {
		return false
	}
	at, ok := sdlhost.current_context_menu_text()
	if ok {
		fmt.printf("MENU item=%s origin=%v field=%d offset=%d word=%d,%d misspelled=%v pointer=%v\n",
			role, sdlhost.current_action_origin(), u64(at.field_id), at.offset, at.word_start, at.word_end, at.misspelled, at.pointer)
	} else {
		fmt.printf("MENU item=%s origin=%v none\n", role, sdlhost.current_action_origin())
	}
	_ = os.flush(os.stdout)
	switch id {
	case CUT_ID:   return sdlhost.invoke_text_command(.Cut)
	case COPY_ID:  return sdlhost.invoke_text_command(.Copy)
	case PASTE_ID: return sdlhost.invoke_text_command(.Paste)
	case BOLD_ID:
		app.bold = !app.bold
		return true
	case UPPER_ID, LOWER_ID:
		return ok && recase(app, at, id == UPPER_ID)
	}
	return false
}

commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	app := (^Menu_App)(user_data)
	f := field_of(app, id)
	if f == nil || !field_set(f, new_text) {
		return false
	}
	fmt.printf("COMMIT field=%d text=%q\n", u64(id), f.text)
	_ = os.flush(os.stdout)
	return true
}

selection :: proc(user_data: rawptr, sel: sdlhost.Text_Selection) -> bool {
	if sel.active {
		fmt.printf("SELECTION id=%d anchor=%d caret=%d\n", u64(sel.id), sel.anchor, sel.caret)
	} else {
		fmt.println("SELECTION none")
	}
	_ = os.flush(os.stdout)
	return false
}

composition :: proc(user_data: rawptr, id: dagda.Object_Id, composing: bool) {
	fmt.printf("COMPOSITION id=%d composing=%v\n", u64(id), composing)
	_ = os.flush(os.stdout)
}

main :: proc() {
	app := new(Menu_App)
	_ = field_set(&app.title, TITLE_TEXT)
	_ = field_set(&app.body, BODY_TEXT)
	app.editable = {TITLE_ID, BODY_ID}
	app.multiline = {BODY_ID}
	app.spelled = {TITLE_ID, BODY_ID}
	app.items = {
		{info = {id = CUT_ID, role = "field.cut"}, text = "Cut", enabled = true},
		{info = {id = COPY_ID, role = "field.copy"}, text = "Copy", enabled = true},
		{info = {id = PASTE_ID, role = "field.paste"}, text = "Paste", enabled = true},
		{info = {id = BOLD_ID, role = "field.bold"}, text = "Bold", enabled = true},
		{info = {id = FORMAT_ID, role = "field.format"}, text = "Format", enabled = true},
		{info = {id = LOOKUP_ID, role = "field.lookup"}, text = "Look Up", enabled = false},
	}
	app.format = {
		{info = {id = UPPER_ID, role = "field.upper"}, text = "Upper Case", enabled = true},
		{info = {id = LOWER_ID, role = "field.lower"}, text = "Lower Case", enabled = true},
	}
	app.contexts = {{target_id = TITLE_ID, items = app.items[:]}, {target_id = BODY_ID, items = app.items[:]}}
	app.submenus = {{item_id = FORMAT_ID, items = app.format[:]}}

	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: field-menu [--size WxH] [--control-stdin] [--socket PATH] [--snap PNG]")
		os.exit(2)
	}
	fmt.printf("READY title=%d,%d body=%d,%d\n",
		int(TITLE_BOUNDS.x + 32), int(TITLE_BOUNDS.y + TITLE_BOUNDS.height / 2),
		int(BODY_BOUNDS.x + 32), int(BODY_BOUNDS.y + 16))
	_ = os.flush(os.stdout)
	os.exit(sdlhost.run({
		title                  = "Dagda — Field context menu",
		width                  = i32(SIZE.width),
		height                 = i32(SIZE.height),
		user_data              = app,
		canvas                 = canvas,
		handle                 = handle,
		text_edit              = {enabled = true, on_commit = commit},
		editable_text_targets  = app.editable[:],
		multiline_text_targets = app.multiline[:],
		on_text_selection      = selection,
		on_composition         = composition,
		context_menus          = app.contexts[:],
		submenus               = app.submenus[:],
		menu_checks            = app.checks[:],
		spell_check            = {
			targets  = app.spelled[:],
			language = spelldict.EN_US_LANGUAGE,
			fallback = spelldict.EN_US,
			// Three suggestions keep the combined menu inside the window:
			// context menus do not scroll.
			max_suggestions = 3,
		},
	}, opts))
}
