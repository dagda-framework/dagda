// chrome-font sizes the host's own menus to the app's control text (#307).
//
// The toolbar draws its labels at 13 points, as a compact desktop app's
// controls do, and App.chrome_font asks the host for 13-point menus to
// match: the menu bar, a menu with a shortcut and a submenu, and a context
// menu on the status line. The status line shows the desktop's interface
// font from System_Appearance (ui_font_family, ui_font_size), and updates
// when the desktop font changes. The app sets App.follow_desktop_font, so on
// a live desktop its text and menus are drawn in that font and switch with it.
//
//   --menu-size N      chrome text size in points (default 13; 0 keeps the
//                      host's original 15-point menus)
//   --menu-family F    draw the chrome in family F instead of the UI font
//   --no-desktop-font  keep the host's default face (only report the font)
//
// DAGDA_APPEARANCE_UI_FONT="Family 11" overrides the reported desktop font
// (for deterministic tests).
//
// stdout: READY, then ACTIVATE <id> for every command.
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

TOOL_TEXT :: dagda.Object_Id(1)
TOOL_MORE :: dagda.Object_Id(2)
STATUS :: dagda.Object_Id(3)
M_SAMPLE :: dagda.Object_Id(100)
M_SAVE :: dagda.Object_Id(101)
M_RECENT :: dagda.Object_Id(102)
M_COPY :: dagda.Object_Id(103)
M_FIRST :: dagda.Object_Id(110)
M_SECOND :: dagda.Object_Id(111)
C_RESET :: dagda.Object_Id(120)
C_INFO :: dagda.Object_Id(121)

// The same words on a toolbar label and a menu item, so a test can compare
// their text height pixel for pixel. The label sits right of where the File
// menu opens, so both are visible at once.
SAMPLE :: "Hamburg Jumpy"
CONTROL_TEXT_PT :: f32(13)

State :: struct {
	elements:   [3]dagda.Canvas_Element,
	styles:     [3]dagda.Label_Style_Entry,
	file:       [3]sdlhost.Menu_Item,
	edit:       [1]sdlhost.Menu_Item,
	recent:     [2]sdlhost.Menu_Item,
	ctx_items:  [2]sdlhost.Menu_Item,
	menus:      [2]sdlhost.Menu,
	submenus:   [1]sdlhost.Submenu,
	contexts:   [1]sdlhost.Context_Menu,
	shortcuts:  [1]sdlhost.Menu_Shortcut,
	status_buf: [192]u8,
}

say :: proc(format: string, args: ..any) {
	fmt.printf(format, ..args)
	fmt.println()
	_ = os.flush(os.stdout)
}

app_canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^State)(data)
	a := sdlhost.system_appearance()
	family := len(a.ui_font_family) > 0 ? a.ui_font_family : "(none reported)"
	status := fmt.bprintf(s.status_buf[:], "Desktop UI font: %s %.4g pt", family, a.ui_font_size)
	if a.ui_font_size <= 0 {
		status = fmt.bprintf(s.status_buf[:], "Desktop UI font: %s", family)
	}
	// The canvas is the window's size, so a 13-point label is 13 window
	// points, like the menu text.
	s.elements = {
		{info = {id = TOOL_MORE, role = "toolbar.more"}, kind = .Label, text = "Bold  Italic  Underline", bounds = {16, 44, 200, 28}},
		{info = {id = TOOL_TEXT, role = "toolbar.sample"}, kind = .Label, text = SAMPLE, bounds = {300, 44, 164, 28}},
		{info = {id = STATUS, role = "status.font"}, kind = .Label, text = status, bounds = {16, 250, 448, 28}},
	}
	return {size = {width = 480, height = 300}, elements = s.elements[:]}
}

app_action :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	say("ACTIVATE %d", id)
	return true
}

main :: proc() {
	s: State
	chrome := sdlhost.Chrome_Font{size = CONTROL_TEXT_PT}
	follow_desktop := true
	host_args: [dynamic]string
	defer delete(host_args)
	for i := 1; i < len(os.args); i += 1 {
		switch {
		case os.args[i] == "--menu-size" && i + 1 < len(os.args):
			i += 1
			v, ok := strconv.parse_f32(os.args[i])
			if !ok || v < 0 {
				os.exit(2)
			}
			chrome.size = v
		case os.args[i] == "--menu-family" && i + 1 < len(os.args):
			i += 1
			chrome.family = os.args[i]
		case os.args[i] == "--no-desktop-font":
			follow_desktop = false
		case:
			append(&host_args, os.args[i])
		}
	}
	opts, ok := sdlhost.parse_cli_args(host_args[:])
	if !ok {
		fmt.eprintln("usage: chrome-font [--menu-size N] [--menu-family F] [--no-desktop-font] [--size WxH] [--socket <path>] [--control-stdin]")
		os.exit(2)
	}

	control := dagda.Label_Style{font_size = CONTROL_TEXT_PT, box = .None, align = .Left}
	s.styles = {{id = TOOL_TEXT, style = control}, {id = TOOL_MORE, style = control}, {id = STATUS, style = control}}
	s.file = {
		{info = {id = M_SAMPLE, role = "file.sample"}, text = SAMPLE, enabled = true},
		{info = {id = M_SAVE, role = "file.save"}, text = "&Save", enabled = true},
		{info = {id = M_RECENT, role = "file.recent"}, text = "&Recent", enabled = true},
	}
	s.recent = {
		{info = {id = M_FIRST, role = "recent.first"}, text = "quarterly-report.deck", enabled = true},
		{info = {id = M_SECOND, role = "recent.second"}, text = "roadmap.deck", enabled = true},
	}
	s.edit = {{info = {id = M_COPY, role = "edit.copy"}, text = "&Copy", enabled = true}}
	s.menus = {{text = "&File", items = s.file[:]}, {text = "&Edit", items = s.edit[:]}}
	s.submenus = {{item_id = M_RECENT, items = s.recent[:]}}
	s.shortcuts = {{item_id = M_SAVE, shortcut = .Save}}
	s.ctx_items = {
		{info = {id = C_RESET, role = "status.reset"}, text = "Reset", enabled = true},
		{info = {id = C_INFO, role = "status.info"}, text = "Font Details", enabled = false},
	}
	s.contexts = {{target_id = STATUS, items = s.ctx_items[:]}}

	app := sdlhost.App{
		title          = "Dagda — Chrome Font",
		width          = 480,
		height         = 300,
		user_data      = &s,
		canvas         = app_canvas,
		handle         = app_action,
		menus          = s.menus[:],
		submenus       = s.submenus[:],
		menu_shortcuts = s.shortcuts[:],
		context_menus  = s.contexts[:],
		label_styles   = s.styles[:],
		chrome_font    = chrome,
		// Draw text and menus in the desktop's interface font (live runs;
		// headless runs keep the deterministic default face).
		follow_desktop_font = follow_desktop,
		// The status line reads system_appearance() on every build; the host
		// rebuilds after an appearance change, including a new desktop font.
		on_appearance  = proc(_: rawptr, _: dagda.System_Appearance) {},
	}
	say("READY")
	if code := sdlhost.run(app, opts); code != 0 {
		os.exit(code)
	}
}
