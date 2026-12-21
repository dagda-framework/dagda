// custom-titlebar demonstrates Dagda's opt-in custom title bar mode (#448)
// with two switchable top strips:
//
//   --mode chat      Workspace name, search field inside the drag strip, and
//                    window buttons (Awen-style; default).
//   --mode document  Document title, App.menus drawn inside the strip on
//                    Windows/Linux (system menu bar on macOS), and window
//                    buttons (Write-style).
//   --hide-traffic-lights
//                    macOS: hide system traffic lights instead of leaving
//                    room for them via current_window_state().title_bar_insets.
//
// Both modes share the same window behaviour: dragging the strip moves the
// window, double-clicking maximizes/restores, resize borders work when
// restored, interactive controls inside the strip stay clickable/typeable,
// and window buttons reach the same handler from both clicks and driver invoke.
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

Strip_Mode :: enum {
	Chat,
	Document,
}

ID_STRIP_BG   :: dagda.Object_Id(1)
ID_TITLE      :: dagda.Object_Id(2)
ID_SEARCH     :: dagda.Object_Id(3)
ID_MENU_SLOT  :: dagda.Object_Id(4)
ID_BTN_MIN    :: dagda.Object_Id(10)
ID_BTN_MAX    :: dagda.Object_Id(11)
ID_BTN_CLOSE  :: dagda.Object_Id(12)
ID_BODY_BG    :: dagda.Object_Id(20)
ID_TOGGLE_BTN :: dagda.Object_Id(21)
ID_STATUS     :: dagda.Object_Id(22)
ID_HINT       :: dagda.Object_Id(23)
ID_FULLSCREEN :: dagda.Object_Id(24)

ID_MENU_NEW   :: dagda.Object_Id(100)
ID_MENU_SAVE  :: dagda.Object_Id(101)
ID_MENU_UNDO  :: dagda.Object_Id(102)
ID_MENU_ZOOM  :: dagda.Object_Id(103)

STRIP_HEIGHT :: f32(40)
WIN_BTN_W    :: f32(46)

State :: struct {
	mode:                Strip_Mode,
	hide_traffic_lights: bool,
	fixed_size:          bool,
	fullscreen:          bool,
	handle:              sdlhost.Rebuild_Handle,
	menus_hidden:        bool,
	search_text:         string,
	last_command:        string,

	elements:       [13]dagda.Canvas_Element,
	graphics:       [4]sdlhost.Graphic,
	label_styles:   [4]dagda.Label_Style_Entry,
	field_styles:   [1]dagda.Field_Style,
	placeholders:   [1]sdlhost.Text_Placeholder,
	editable_ids:   [1]dagda.Object_Id,
	title_bar_els:  [6]dagda.Title_Bar_Element,
	palette:        dagda.Palette,

	file_items:     [2]sdlhost.Menu_Item,
	edit_items:     [1]sdlhost.Menu_Item,
	view_items:     [1]sdlhost.Menu_Item,
	menus:          [3]sdlhost.Menu,

	status_buf:     [256]u8,
	hint_buf:       [256]u8,
}

app_canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^State)(data)
	vp, ok := sdlhost.current_viewport()
	w := ok && vp.width > 0 ? vp.width : f32(840)
	h := ok && vp.height > 0 ? vp.height : f32(480)
	ws := sdlhost.current_window_state()

	// Menus are only shown in Document strip mode.
	s.menus_hidden = s.mode != .Document

	// Dim the title bar strip when the window is inactive.
	strip_fill := ws.active ? dagda.Color{28, 33, 44, 255} : dagda.Color{22, 26, 34, 255}
	title_col := ws.active ? dagda.Color{236, 240, 248, 255} : dagda.Color{146, 154, 170, 255}
	s.graphics[0] = {id = ID_STRIP_BG, fill = strip_fill}
	s.graphics[1] = {id = ID_BODY_BG, fill = {18, 22, 30, 255}}
	s.graphics[2] = {id = ID_MENU_SLOT, fill = {0, 0, 0, 0}}

	// Leave room on the left for macOS traffic lights when visible, and on the
	// right for window buttons when drawn by the app.
	lead := max(ws.title_bar_insets.left, f32(14))
	show_win_btns := !ws.system_window_buttons
	right_reserved := show_win_btns ? WIN_BTN_W * 3 : f32(14)

	n_el := 0
	n_tb := 0
	n_ls := 0

	// 1. Body background (below the strip).
	s.elements[n_el] = {
		info   = {id = ID_BODY_BG, role = "app.body"},
		kind   = .Rectangle,
		bounds = {0, STRIP_HEIGHT, w, max(h - STRIP_HEIGHT, 0)},
	}
	n_el += 1

	// 2. Title bar strip background — marked .Drag so dragging moves the window
	//    and double-clicking maximizes/restores it.
	s.elements[n_el] = {
		info   = {id = ID_STRIP_BG, role = "titlebar.drag"},
		kind   = .Rectangle,
		bounds = {0, 0, w, STRIP_HEIGHT},
	}
	n_el += 1
	s.title_bar_els[n_tb] = {id = ID_STRIP_BG, role = .Drag}
	n_tb += 1

	if s.mode == .Chat {
		// Chat style: workspace name + search field inside the drag strip.
		s.elements[n_el] = {
			info   = {id = ID_TITLE, role = "titlebar.workspace"},
			kind   = .Label,
			text   = "Awen — Engineering",
			bounds = {lead, 6, 170, 28},
		}
		n_el += 1
		s.label_styles[n_ls] = {
			id    = ID_TITLE,
			style = {box = .None, color = title_col, font_size = 14, align = .Left, valign = .Middle},
		}
		n_ls += 1

		search_w := clamp(w - lead - right_reserved - 210, 140, 340)
		search_x := max(lead + 184, (w - search_w) * 0.5)
		if search_x + search_w > w - right_reserved - 12 {
			search_x = max(lead + 184, w - right_reserved - 12 - search_w)
		}
		s.elements[n_el] = {
			info   = {id = ID_SEARCH, role = "titlebar.search"},
			kind   = .Label,
			text   = s.search_text,
			bounds = {search_x, 6, search_w, 28},
		}
		n_el += 1
	} else {
		// Document style: document title + drawn menu bar placed inside the strip.
		title_w := f32(170)
		s.elements[n_el] = {
			info   = {id = ID_TITLE, role = "titlebar.document"},
			kind   = .Label,
			text   = "Quarterly Report.md",
			bounds = {lead, 6, title_w, 28},
		}
		n_el += 1
		s.label_styles[n_ls] = {
			id    = ID_TITLE,
			style = {box = .None, color = title_col, font_size = 14, align = .Left, valign = .Middle},
		}
		n_ls += 1

		// Menu bar slot inside the strip (used by host when menus are drawn;
		// on macOS with menu_bar = .Platform, menus live in the system bar).
		menu_x := lead + title_w + 12
		menu_w := max(min(f32(260), w - menu_x - right_reserved - 12), 120)
		s.elements[n_el] = {
			info   = {id = ID_MENU_SLOT, role = "titlebar.menus"},
			kind   = .Rectangle,
			bounds = {menu_x, 4, menu_w, STRIP_HEIGHT - 8},
		}
		n_el += 1
		s.title_bar_els[n_tb] = {id = ID_MENU_SLOT, role = .Menu_Bar}
		n_tb += 1
	}

	// 3. Window buttons (minimize, maximize/restore, close) when the OS is not
	//    drawing its own traffic lights / system caption buttons.
	if show_win_btns {
		bx := w - WIN_BTN_W * 3
		s.elements[n_el] = {
			info   = {id = ID_BTN_MIN, role = "window.minimize"},
			kind   = .Button,
			bounds = {bx, 0, WIN_BTN_W, STRIP_HEIGHT},
		}
		n_el += 1
		s.title_bar_els[n_tb] = {id = ID_BTN_MIN, role = .Window_Minimize}
		n_tb += 1

		s.elements[n_el] = {
			info   = {id = ID_BTN_MAX, role = "window.maximize"},
			kind   = .Button,
			bounds = {bx + WIN_BTN_W, 0, WIN_BTN_W, STRIP_HEIGHT},
		}
		n_el += 1
		s.title_bar_els[n_tb] = {id = ID_BTN_MAX, role = .Window_Maximize}
		n_tb += 1

		s.elements[n_el] = {
			info   = {id = ID_BTN_CLOSE, role = "window.close"},
			kind   = .Button,
			bounds = {bx + WIN_BTN_W * 2, 0, WIN_BTN_W, STRIP_HEIGHT},
		}
		n_el += 1
		s.title_bar_els[n_tb] = {id = ID_BTN_CLOSE, role = .Window_Close}
		n_tb += 1
	}

	// Clear unused title_bar_els slots so stale entries are ignored.
	for i in n_tb ..< len(s.title_bar_els) {
		s.title_bar_els[i] = {}
	}

	// 4. Content area: mode switcher + live status readout.
	toggle_label := s.mode == .Chat ? "Switch to Document Strip" : "Switch to Chat Strip"
	s.elements[n_el] = {
		info   = {id = ID_TOGGLE_BTN, role = "mode.toggle"},
		kind   = .Button,
		text   = toggle_label,
		bounds = {24, STRIP_HEIGHT + 28, 240, 36},
	}
	n_el += 1

	// Fullscreen hides the strip's window behaviour; the same button leaves it.
	s.fullscreen = ws.fullscreen
	s.elements[n_el] = {
		info   = {id = ID_FULLSCREEN, role = "mode.fullscreen"},
		kind   = .Button,
		text   = ws.fullscreen ? "Leave Fullscreen" : "Fullscreen",
		bounds = {280, STRIP_HEIGHT + 28, 180, 36},
	}
	n_el += 1

	mode_name := s.mode == .Chat ? "chat" : "document"
	status := fmt.bprintf(
		s.status_buf[:],
		"mode=%s active=%v maximized=%v minimized=%v fullscreen=%v custom=%v inset_left=%.0f search=%q cmd=%s",
		mode_name,
		ws.active,
		ws.maximized,
		ws.minimized,
		ws.fullscreen,
		ws.custom_title_bar,
		ws.title_bar_insets.left,
		s.search_text,
		len(s.last_command) > 0 ? s.last_command : "none",
	)
	s.elements[n_el] = {
		info   = {id = ID_STATUS, role = "status.state"},
		kind   = .Label,
		text   = status,
		bounds = {24, STRIP_HEIGHT + 84, max(w - 48, 200), 32},
	}
	n_el += 1
	s.label_styles[n_ls] = {
		id    = ID_STATUS,
		style = {box = .None, color = {206, 214, 228, 255}, font_size = 13, align = .Left, valign = .Middle},
	}
	n_ls += 1

	hint := fmt.bprintf(
		s.hint_buf[:],
		"Drag the top strip to move, double-click to maximize/restore, hover maximize on Windows 11 for Snap Layouts.",
	)
	s.elements[n_el] = {
		info   = {id = ID_HINT, role = "status.hint"},
		kind   = .Label,
		text   = hint,
		bounds = {24, STRIP_HEIGHT + 124, max(w - 48, 200), 28},
	}
	n_el += 1
	s.label_styles[n_ls] = {
		id    = ID_HINT,
		style = {box = .None, color = {138, 148, 168, 255}, font_size = 13, align = .Left, valign = .Middle},
	}
	n_ls += 1
	for i in n_ls ..< len(s.label_styles) {
		s.label_styles[i] = {}
	}

	return dagda.Canvas{
		size     = {w, h},
		elements = s.elements[:n_el],
	}
}

app_handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate {
		return false
	}
	s := (^State)(data)
	switch id {
	case ID_TOGGLE_BTN:
		s.mode = s.mode == .Chat ? .Document : .Chat
		return true
	case ID_FULLSCREEN:
		_ = sdlhost.request_fullscreen(s.handle, !s.fullscreen)
		return true
	case ID_MENU_NEW:
		s.last_command = "file.new"
		return true
	case ID_MENU_SAVE:
		s.last_command = "file.save"
		return true
	case ID_MENU_UNDO:
		s.last_command = "edit.undo"
		return true
	case ID_MENU_ZOOM:
		s.last_command = "view.zoom"
		return true
	}
	return false
}

app_commit :: proc(data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	if id != ID_SEARCH {
		return false
	}
	s := (^State)(data)
	delete(s.search_text)
	s.search_text = strings.clone(text)
	return true
}

main :: proc() {
	s := State{
		mode = .Chat,
	}
	defer delete(s.search_text)

	host_args := make([dynamic]string)
	defer delete(host_args)
	for i := 1; i < len(os.args); i += 1 {
		arg := os.args[i]
		if arg == "--mode" && i + 1 < len(os.args) {
			i += 1
			if os.args[i] == "document" {
				s.mode = .Document
			} else if os.args[i] == "chat" {
				s.mode = .Chat
			} else {
				fmt.eprintf("unknown --mode %q (expected chat or document)\n", os.args[i])
				os.exit(2)
			}
		} else if arg == "--hide-traffic-lights" {
			s.hide_traffic_lights = true
		} else if arg == "--fixed-size" {
			s.fixed_size = true
		} else {
			append(&host_args, arg)
		}
	}

	opts, ok := sdlhost.parse_cli_args(host_args[:])
	if !ok {
		fmt.eprintln("usage: custom-titlebar [--mode chat|document] [--hide-traffic-lights] [--fixed-size] [--size WxH] [--socket <path>] [--snap <png>] [--tree <json>] [--control-stdin]")
		os.exit(2)
	}

	s.editable_ids = {ID_SEARCH}
	s.field_styles = {{id = ID_SEARCH, font_size = 13}}
	s.placeholders = {{id = ID_SEARCH, text = "Search workspace..."}}
	s.palette = {
		background       = dagda.Color{18, 22, 30, 255},
		sheet            = dagda.Color{18, 22, 30, 255},
		chrome_bar       = dagda.Color{28, 33, 44, 255},
		chrome_border    = dagda.Color{0, 0, 0, 0},
		chrome_text      = dagda.Color{230, 235, 245, 255},
		chrome_highlight = dagda.Color{54, 64, 84, 255},
		field_background = dagda.Color{38, 45, 60, 255},
		field_text       = dagda.Color{240, 244, 250, 255},
	}

	s.file_items = {
		{info = {id = ID_MENU_NEW, role = "menu.file.new"}, text = "&New", enabled = true},
		{info = {id = ID_MENU_SAVE, role = "menu.file.save"}, text = "&Save", enabled = true},
	}
	s.edit_items = {
		{info = {id = ID_MENU_UNDO, role = "menu.edit.undo"}, text = "&Undo", enabled = true},
	}
	s.view_items = {
		{info = {id = ID_MENU_ZOOM, role = "menu.view.zoom"}, text = "&Zoom In", enabled = true},
	}
	s.menus = {
		{text = "&File", items = s.file_items[:]},
		{text = "&Edit", items = s.edit_items[:]},
		{text = "&View", items = s.view_items[:]},
	}

	app := sdlhost.App{
		title                         = "Dagda — Custom Title Bar",
		width                         = 840,
		height                        = 480,
		user_data                     = &s,
		canvas                        = app_canvas,
		handle                        = app_handle,
		fixed_size                    = s.fixed_size,
		on_ready                      = proc(data: rawptr, handle: sdlhost.Rebuild_Handle) {
			(^State)(data).handle = handle
		},
		title_bar                     = .Custom,
		title_bar_hide_traffic_lights = s.hide_traffic_lights,
		title_bar_elements            = s.title_bar_els[:],
		graphics                      = s.graphics[:],
		label_styles                  = s.label_styles[:],
		field_styles                  = s.field_styles[:],
		text_placeholders             = s.placeholders[:],
		editable_text_targets         = s.editable_ids[:],
		text_edit = {
			enabled   = true,
			on_commit = app_commit,
		},
		menus        = s.menus[:],
		menus_hidden = &s.menus_hidden,
		menu_bar     = .Platform,
		chrome_font  = {size = 13},
		palette      = &s.palette,
	}

	if code := sdlhost.run(app, opts); code != 0 {
		os.exit(code)
	}
}
