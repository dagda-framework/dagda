// deck-menus is the fixture for checked menu items (#126) and submenus
// (#134).
//
// The Design menu offers two mutually exclusive themes, Light and Dark, and
// an ordinary command. The Slide menu has Layout ▸ (Title Slide, Title and
// Content, Section Header), whose current choice is checked, and Arrange ▸
// (Bring to Front, a disabled Send to Back, and Align ▸ Left / Center), three
// levels deep; Center has a shortcut. The app owns the current theme and
// layout and publishes them through App.menu_checks, so the labels never
// change. The window also has an editable title, so a test can type after a
// menu command and see that the field kept the keyboard. The app prints one
// line per activation or commit:
//
//	ACTION light origin=local
//	ACTION dark origin=driver
//	ACTION apply origin=local
//	ACTION layout-section origin=local
//	ACTION align-center origin=local
//	COMMIT text=DeckX
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

TITLE_ID :: dagda.Object_Id(1)
STATUS_ID :: dagda.Object_Id(2)
LIGHT_ID :: dagda.Object_Id(10)
DARK_ID :: dagda.Object_Id(11)
APPLY_ID :: dagda.Object_Id(12)
LAYOUT_ID :: dagda.Object_Id(20)
ARRANGE_ID :: dagda.Object_Id(21)
DELETE_ID :: dagda.Object_Id(22)
TITLE_LAYOUT_ID :: dagda.Object_Id(30)
CONTENT_LAYOUT_ID :: dagda.Object_Id(31)
SECTION_LAYOUT_ID :: dagda.Object_Id(32)
FRONT_ID :: dagda.Object_Id(40)
BACK_ID :: dagda.Object_Id(41)
ALIGN_ID :: dagda.Object_Id(42)
ALIGN_LEFT_ID :: dagda.Object_Id(50)
ALIGN_CENTER_ID :: dagda.Object_Id(51)

Layout :: enum {
	Title,
	Content,
	Section,
}

Theme :: enum {
	Light,
	Dark,
}

Deck_App :: struct {
	theme:       Theme,
	layout:      Layout,
	slide:       [3]sdlhost.Menu_Item,
	layouts:     [3]sdlhost.Menu_Item,
	arrange:     [3]sdlhost.Menu_Item,
	align:       [2]sdlhost.Menu_Item,
	submenus:    [3]sdlhost.Submenu,
	shortcuts:   [1]sdlhost.Menu_Shortcut,
	applied:     int,
	title:       string,
	title_buf:   [128]u8,
	status:      [96]u8,
	elements:    [2]dagda.Canvas_Element,
	editable:    [1]dagda.Object_Id,
	design:      [3]sdlhost.Menu_Item,
	menus:       [2]sdlhost.Menu,
	checks:      [5]dagda.Menu_Check,
}

SIZE :: dagda.Size{width = 640, height = 360}

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	app := (^Deck_App)(user_data)
	// The current choice moves with the theme; the labels never change.
	app.checks = {
		{id = LIGHT_ID, checked = app.theme == .Light},
		{id = DARK_ID, checked = app.theme == .Dark},
		{id = TITLE_LAYOUT_ID, checked = app.layout == .Title},
		{id = CONTENT_LAYOUT_ID, checked = app.layout == .Content},
		{id = SECTION_LAYOUT_ID, checked = app.layout == .Section},
	}
	status := fmt.bprintf(app.status[:], "theme=%s applied=%d layout=%v", app.theme == .Light ? "light" : "dark", app.applied, app.layout)
	app.elements = {
		{info = {id = TITLE_ID, role = "deck.title"}, kind = .Label, text = app.title, bounds = {40, 80, 560, 56}},
		{info = {id = STATUS_ID, role = "deck.status"}, kind = .Label, text = status, bounds = {40, 260, 560, 40}},
	}
	return {size = SIZE, elements = app.elements[:]}
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	app := (^Deck_App)(user_data)
	if action != .Activate {
		return false
	}
	name: string
	switch id {
	case LIGHT_ID:
		app.theme = .Light
		name = "light"
	case DARK_ID:
		app.theme = .Dark
		name = "dark"
	case APPLY_ID:
		app.applied += 1
		name = "apply"
	case TITLE_LAYOUT_ID:
		app.layout = .Title
		name = "layout-title"
	case CONTENT_LAYOUT_ID:
		app.layout = .Content
		name = "layout-content"
	case SECTION_LAYOUT_ID:
		app.layout = .Section
		name = "layout-section"
	case FRONT_ID:
		name = "front"
	case ALIGN_LEFT_ID:
		name = "align-left"
	case ALIGN_CENTER_ID:
		name = "align-center"
	case DELETE_ID:
		name = "delete"
	case:
		return false
	}
	origin := sdlhost.current_action_origin() == .Driver ? "driver" : "local"
	fmt.printf("ACTION %s origin=%s\n", name, origin)
	return true
}

commit :: proc(user_data: rawptr, field: dagda.Object_Id, new_text: string) -> bool {
	app := (^Deck_App)(user_data)
	if field != TITLE_ID || len(new_text) > len(app.title_buf) {
		return false
	}
	n := copy(app.title_buf[:], new_text)
	app.title = string(app.title_buf[:n])
	fmt.printf("COMMIT text=%s\n", app.title)
	return true
}

main :: proc() {
	app := Deck_App{theme = .Dark}
	n := copy(app.title_buf[:], "Deck")
	app.title = string(app.title_buf[:n])
	app.editable = {TITLE_ID}
	app.design = {
		{info = {id = LIGHT_ID, role = "design.theme.light"}, text = "Light", enabled = true},
		{info = {id = DARK_ID, role = "design.theme.dark"}, text = "Dark", enabled = true},
		{info = {id = APPLY_ID, role = "design.apply"}, text = "Apply to All Slides", enabled = true},
	}
	app.slide = {
		{info = {id = LAYOUT_ID, role = "slide.layout"}, text = "Layout", enabled = true},
		{info = {id = ARRANGE_ID, role = "slide.arrange"}, text = "Arrange", enabled = true},
		{info = {id = DELETE_ID, role = "slide.delete"}, text = "Delete Slide", enabled = true},
	}
	app.layouts = {
		{info = {id = TITLE_LAYOUT_ID, role = "layout.title"}, text = "Title Slide", enabled = true},
		{info = {id = CONTENT_LAYOUT_ID, role = "layout.content"}, text = "Title and Content", enabled = true},
		{info = {id = SECTION_LAYOUT_ID, role = "layout.section"}, text = "Section Header", enabled = true},
	}
	app.arrange = {
		{info = {id = FRONT_ID, role = "arrange.front"}, text = "Bring to Front", enabled = true},
		{info = {id = BACK_ID, role = "arrange.back"}, text = "Send to Back", enabled = false},
		{info = {id = ALIGN_ID, role = "arrange.align"}, text = "Align", enabled = true},
	}
	app.align = {
		{info = {id = ALIGN_LEFT_ID, role = "align.left"}, text = "Left", enabled = true},
		{info = {id = ALIGN_CENTER_ID, role = "align.center"}, text = "Center", enabled = true},
	}
	app.menus = {{text = "Design", items = app.design[:]}, {text = "Slide", items = app.slide[:]}}
	app.submenus = {
		{item_id = LAYOUT_ID, items = app.layouts[:]},
		{item_id = ARRANGE_ID, items = app.arrange[:]},
		{item_id = ALIGN_ID, items = app.align[:]},
	}
	app.shortcuts = {{item_id = ALIGN_CENTER_ID, shortcut = .Bold}}

	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: deck-menus [--size WxH] [--control-stdin] [--socket PATH]")
		os.exit(2)
	}
	code := sdlhost.run({
		title                 = "Deck menus",
		width                 = i32(SIZE.width),
		height                = i32(SIZE.height),
		user_data             = &app,
		canvas                = canvas,
		handle                = handle,
		text_edit             = {enabled = true, on_commit = commit},
		editable_text_targets = app.editable[:],
		menus                 = app.menus[:],
		menu_checks           = app.checks[:],
		submenus              = app.submenus[:],
		menu_shortcuts        = app.shortcuts[:],
	}, opts)
	if code != 0 {
		os.exit(code)
	}
}
