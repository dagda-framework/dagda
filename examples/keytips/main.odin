package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

ID_STATUS :: dagda.Object_Id(1)
ID_FIELD :: dagda.Object_Id(10)
ID_BTN_BOLD :: dagda.Object_Id(20)
ID_BTN_ITALIC :: dagda.Object_Id(21)
ID_BTN_UNDERLINE :: dagda.Object_Id(22)

ID_ITEM_NEW :: dagda.Object_Id(100)
ID_ITEM_SAVE_AS :: dagda.Object_Id(101)
ID_ITEM_EXPORT :: dagda.Object_Id(102)
ID_ITEM_EXPORT_PDF :: dagda.Object_Id(103)
ID_ITEM_COPY :: dagda.Object_Id(200)
ID_ITEM_CUT_PASTE :: dagda.Object_Id(201)

App_State :: struct {
	status:           string,
	field_buf:        [128]u8,
	field_len:        int,
	elements:         [5]dagda.Canvas_Element,
	editable:         [1]dagda.Object_Id,
	file_items:       [3]sdlhost.Menu_Item,
	export_sub_items: [1]sdlhost.Menu_Item,
	edit_items:       [2]sdlhost.Menu_Item,
	menus:            [2]sdlhost.Menu,
	submenus:         [1]sdlhost.Submenu,
	actions:          [1]dagda.Named_Action,
	action_controls:  [1]sdlhost.Action_Control,
	key_tips:         [3]sdlhost.Key_Tip,
}

app_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^App_State)(user_data)
	vp, ok := sdlhost.current_viewport()
	size := ok ? vp : dagda.Size{560, 260}
	s.elements = {
		{info = {id = ID_STATUS, role = "app.status"}, kind = .Label, text = s.status, bounds = {x = 20, y = 48, width = 520, height = 28}},
		{info = {id = ID_FIELD, role = "doc.title"}, kind = .Label, text = string(s.field_buf[:s.field_len]), bounds = {x = 20, y = 88, width = 320, height = 36}},
		{info = {id = ID_BTN_BOLD, role = "toolbar.bold"}, kind = .Button, text = "Bold", bounds = {x = 20, y = 144, width = 96, height = 34}},
		{info = {id = ID_BTN_ITALIC, role = "toolbar.italic"}, kind = .Button, text = "Italic", bounds = {x = 128, y = 144, width = 96, height = 34}},
		{info = {id = ID_BTN_UNDERLINE, role = "toolbar.underline"}, kind = .Button, text = "Underline", bounds = {x = 236, y = 144, width = 120, height = 34}},
	}
	return {size = size, elements = s.elements[:]}
}

app_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	s := (^App_State)(user_data)
	if action != .Activate {
		return false
	}
	switch id {
	case ID_BTN_BOLD:
		s.status = "bold"
	case ID_BTN_ITALIC:
		s.status = "italic"
	case ID_ITEM_NEW:
		s.status = "new"
	case ID_ITEM_SAVE_AS:
		s.status = "save_as"
	case ID_ITEM_EXPORT_PDF:
		s.status = "export_pdf"
	case ID_ITEM_COPY:
		s.status = "copy"
	case ID_ITEM_CUT_PASTE:
		s.status = "cut_paste"
	case:
		return false
	}
	return true
}

app_on_action :: proc(user_data: rawptr, inv: sdlhost.Action_Invocation) -> bool {
	s := (^App_State)(user_data)
	if inv.name == "format.underline" {
		s.status = "format.underline"
		return true
	}
	return false
}

app_on_commit :: proc(user_data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	s := (^App_State)(user_data)
	if id != ID_FIELD {
		return false
	}
	n := min(len(text), len(s.field_buf))
	copy(s.field_buf[:n], text[:n])
	s.field_len = n
	return true
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: keytips [--socket <path>] [--control-stdin]")
		os.exit(2)
	}

	s: App_State
	s.status = "ready"
	init_text := "Draft"
	copy(s.field_buf[:len(init_text)], init_text)
	s.field_len = len(init_text)
	s.editable = {ID_FIELD}

	s.file_items = {
		{info = {id = ID_ITEM_NEW, role = "file.new"}, text = "&New", enabled = true},
		{info = {id = ID_ITEM_SAVE_AS, role = "file.save_as"}, text = "Save &As", enabled = true},
		{info = {id = ID_ITEM_EXPORT, role = "file.export"}, text = "&Export", enabled = true},
	}
	s.export_sub_items = {
		{info = {id = ID_ITEM_EXPORT_PDF, role = "file.export.pdf"}, text = "Export &PDF", enabled = true},
	}
	s.edit_items = {
		{info = {id = ID_ITEM_COPY, role = "edit.copy"}, text = "&Copy", enabled = true},
		{info = {id = ID_ITEM_CUT_PASTE, role = "edit.cut_paste"}, text = "Cut && &Paste", enabled = true},
	}
	s.menus = {
		{text = "&File", items = s.file_items[:]},
		{text = "&Edit", items = s.edit_items[:]},
	}
	s.submenus = {
		{item_id = ID_ITEM_EXPORT, items = s.export_sub_items[:]},
	}
	s.actions = {
		{name = "format.underline", label = "Underline"},
	}
	s.action_controls = {
		{id = ID_BTN_UNDERLINE, action = "format.underline"},
	}
	s.key_tips = {
		{id = ID_BTN_BOLD, keys = "HB"},
		{id = ID_BTN_ITALIC, keys = "HI"},
		{action = "format.underline", keys = "BF2"},
	}

	app := sdlhost.App{
		title                 = "Dagda — KeyTips & Mnemonics",
		width                 = 560,
		height                = 260,
		user_data             = &s,
		canvas                = app_canvas,
		handle                = app_handle,
		on_action             = app_on_action,
		text_edit             = {enabled = true, target_id = ID_FIELD, on_commit = app_on_commit},
		editable_text_targets = s.editable[:],
		menus                 = s.menus[:],
		submenus              = s.submenus[:],
		actions               = s.actions[:],
		action_controls       = s.action_controls[:],
		key_tips              = s.key_tips[:],
	}
	if code := sdlhost.run(app, opts); code != 0 {
		os.exit(code)
	}
}
