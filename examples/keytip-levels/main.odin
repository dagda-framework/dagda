package main

// KeyTip levels (#322): a small ribbon. Alt (Ctrl+F2 on macOS) shows a tip on
// each tab. Typing one opens the tab and then shows the tips of the commands
// on it. On Insert, Shapes is a group collapsed to one button: its tip opens
// the group's list and shows tips for the list's items. Escape steps back one
// level, and leaves from the first.
//
// App.on_key_tip_level (#325) tells the app when the level changes, so the
// Shapes list closes when Escape steps back from its level and when KeyTip
// mode ends from there (a click, another Alt, losing focus).

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

ID_STATUS :: dagda.Object_Id(1)
ID_TAB_HOME :: dagda.Object_Id(10)
ID_TAB_INSERT :: dagda.Object_Id(11)
ID_BOLD :: dagda.Object_Id(20)
ID_ITALIC :: dagda.Object_Id(21)
ID_PICTURE :: dagda.Object_Id(30)
ID_SHAPES :: dagda.Object_Id(31)
ID_SHAPE_RECT :: dagda.Object_Id(40)
ID_SHAPE_ELLIPSE :: dagda.Object_Id(41)
ID_ITEM_NEW :: dagda.Object_Id(100)

// Level 0 is the tabs. Any other number is the app's own: it only has to
// match between a tip's opens and the tips it shows.
LEVEL_HOME :: 1
LEVEL_INSERT :: 2
LEVEL_SHAPES :: 3

App_State :: struct {
	status:      string,
	tab:         dagda.Object_Id,
	shapes_open: bool,
	elements:    [dynamic]dagda.Canvas_Element,
	file_items:  [1]sdlhost.Menu_Item,
	menus:       [1]sdlhost.Menu,
	key_tips:    [8]sdlhost.Key_Tip,
}

button :: proc(id: dagda.Object_Id, role, text: string, x, y, w: f32) -> dagda.Canvas_Element {
	return {info = {id = id, role = role}, kind = .Button, text = text, bounds = {x = x, y = y, width = w, height = 32}}
}

app_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^App_State)(user_data)
	vp, ok := sdlhost.current_viewport()
	size := ok ? vp : dagda.Size{560, 300}
	clear(&s.elements)
	append(&s.elements,
		dagda.Canvas_Element{info = {id = ID_STATUS, role = "app.status"}, kind = .Label, text = s.status, bounds = {x = 20, y = 44, width = 520, height = 28}},
		button(ID_TAB_HOME, "tab.home", s.tab == ID_TAB_HOME ? "[Home]" : "Home", 20, 80, 96),
		button(ID_TAB_INSERT, "tab.insert", s.tab == ID_TAB_INSERT ? "[Insert]" : "Insert", 124, 80, 96),
	)
	// Only the shown tab's commands are in the frame, so only they can have
	// tips: a level's tips are resolved after its tab has been opened.
	if s.tab == ID_TAB_HOME {
		append(&s.elements,
			button(ID_BOLD, "home.bold", "Bold", 20, 124, 96),
			button(ID_ITALIC, "home.italic", "Italic", 124, 124, 96),
		)
	} else {
		append(&s.elements,
			button(ID_PICTURE, "insert.picture", "Picture", 20, 124, 96),
			button(ID_SHAPES, "insert.shapes", "Shapes", 124, 124, 96),
		)
		if s.shapes_open {
			append(&s.elements,
				button(ID_SHAPE_RECT, "shapes.rectangle", "Rectangle", 124, 162, 120),
				button(ID_SHAPE_ELLIPSE, "shapes.ellipse", "Ellipse", 124, 198, 120),
			)
		}
	}
	return {size = size, elements = s.elements[:]}
}

// app_key_tip_level closes the Shapes list when its level is left without
// choosing an item. Choosing one closes the list in app_handle already.
app_key_tip_level :: proc(user_data: rawptr, ev: sdlhost.Key_Tip_Level_Event) -> bool {
	s := (^App_State)(user_data)
	if ev.from != LEVEL_SHAPES || !s.shapes_open {
		return false
	}
	s.shapes_open = false
	s.status = ev.reason == .Stepped_Back ? "shapes closed by escape" : "shapes closed by leaving"
	return true
}

app_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	s := (^App_State)(user_data)
	if action != .Activate {
		return false
	}
	switch id {
	case ID_TAB_HOME, ID_TAB_INSERT:
		s.tab = id
		s.shapes_open = false
		s.status = id == ID_TAB_HOME ? "tab home" : "tab insert"
	case ID_BOLD:
		s.status = "bold"
	case ID_ITALIC:
		s.status = "italic"
	case ID_PICTURE:
		s.status = "picture"
	case ID_SHAPES:
		s.shapes_open = !s.shapes_open
		s.status = s.shapes_open ? "shapes open" : "shapes closed"
	case ID_SHAPE_RECT:
		s.shapes_open = false
		s.status = "rectangle"
	case ID_SHAPE_ELLIPSE:
		s.shapes_open = false
		s.status = "ellipse"
	case ID_ITEM_NEW:
		s.status = "new"
	case:
		return false
	}
	return true
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: keytip-levels [--socket <path>] [--control-stdin]")
		os.exit(2)
	}

	s: App_State
	s.status = "ready"
	s.tab = ID_TAB_HOME
	s.file_items = {
		{info = {id = ID_ITEM_NEW, role = "file.new"}, text = "&New", enabled = true},
	}
	s.menus = {
		{text = "&File", items = s.file_items[:]},
	}
	s.key_tips = {
		{id = ID_TAB_HOME, keys = "H", opens = LEVEL_HOME},
		{id = ID_TAB_INSERT, keys = "N", opens = LEVEL_INSERT},
		{id = ID_BOLD, keys = "B", level = LEVEL_HOME},
		{id = ID_ITALIC, keys = "I", level = LEVEL_HOME},
		{id = ID_PICTURE, keys = "P", level = LEVEL_INSERT},
		{id = ID_SHAPES, keys = "SH", level = LEVEL_INSERT, opens = LEVEL_SHAPES},
		{id = ID_SHAPE_RECT, keys = "R", level = LEVEL_SHAPES},
		{id = ID_SHAPE_ELLIPSE, keys = "E", level = LEVEL_SHAPES},
	}

	app := sdlhost.App{
		title            = "Dagda — KeyTip levels",
		width            = 560,
		height           = 300,
		user_data        = &s,
		canvas           = app_canvas,
		handle           = app_handle,
		menus            = s.menus[:],
		key_tips         = s.key_tips[:],
		on_key_tip_level = app_key_tip_level,
	}
	code := sdlhost.run(app, opts)
	delete(s.elements)
	if code != 0 {
		os.exit(code)
	}
}
