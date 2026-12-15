// System tray icon, tray menu (Open, Mute, Quit), unread badge, and opt-in
// close-to-tray example (#349).
//
// One handle proc serves the native system tray menu, the drawn window menu
// bar, the window buttons, and driver invoke. Closing the window hides it to
// the tray (unless --no-close-to-tray is passed), and Open in the tray menu
// reopens it.
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

ID_CARD       :: dagda.Object_Id(1)
ID_HEADING    :: dagda.Object_Id(2)
ID_STATUS     :: dagda.Object_Id(3)
ID_BTN_UNREAD :: dagda.Object_Id(4)
ID_BTN_MUTE   :: dagda.Object_Id(5)
ID_BTN_HIDE   :: dagda.Object_Id(6)

// Shared menu/tray command IDs: one App.handle serves both the drawn menu bar
// and the native system tray menu.
ID_OPEN :: dagda.Object_Id(100)
ID_MUTE :: dagda.Object_Id(101)
ID_QUIT :: dagda.Object_Id(102)

SIZE :: dagda.Size{width = 480, height = 240}
ICON_SIZE :: 24

Tray_App :: struct {
	unread_count:  int,
	muted:         bool,
	close_to_tray: bool,
	use_alt_icon:  bool,

	status_buf:  [128]u8,
	tooltip_buf: [128]u8,
	elements:    [6]dagda.Canvas_Element,
	graphics:    [1]sdlhost.Graphic,
	label_styles:[2]dagda.Label_Style_Entry,

	bar_items:  [2]sdlhost.Menu_Item,
	menus:      [1]sdlhost.Menu,
	checks:     [1]dagda.Menu_Check,
	tray_items: [4]sdlhost.Menu_Item,
	tray:       sdlhost.Tray_Config,

	icon_rgba:     [ICON_SIZE * ICON_SIZE * 4]u8,
	alt_icon_rgba: [ICON_SIZE * ICON_SIZE * 4]u8,
}

build_icon_pixels :: proc(dst: []u8, bg, accent: dagda.Color) {
	for y in 0 ..< ICON_SIZE {
		for x in 0 ..< ICON_SIZE {
			idx := (y * ICON_SIZE + x) * 4
			// Rounded 20x20 square centered in 24x24 with a simple envelope/bell mark.
			in_box := x >= 2 && x < ICON_SIZE - 2 && y >= 2 && y < ICON_SIZE - 2
			corner := (x == 2 || x == ICON_SIZE - 3) && (y == 2 || y == ICON_SIZE - 3)
			if !in_box || corner {
				dst[idx + 0], dst[idx + 1], dst[idx + 2], dst[idx + 3] = 0, 0, 0, 0
				continue
			}
			col := bg
			in_glyph := x >= 6 && x < ICON_SIZE - 6 && y >= 8 && y < ICON_SIZE - 7
			if in_glyph {
				border := x == 6 || x == ICON_SIZE - 7 || y == 8 || y == ICON_SIZE - 8
				flap := (y >= 8 && y <= 12) && (x - 6 == y - 8 || (ICON_SIZE - 7) - x == y - 8)
				if border || flap {
					col = accent
				}
			}
			dst[idx + 0] = col.r
			dst[idx + 1] = col.g
			dst[idx + 2] = col.b
			dst[idx + 3] = col.a
		}
	}
}

sync_tray_fields :: proc(a: ^Tray_App) {
	a.checks[0] = {id = ID_MUTE, checked = a.muted}
	a.tray.unread = a.unread_count > 0
	if a.muted {
		a.tray.tooltip = fmt.bprintf(a.tooltip_buf[:], "Dagda Tray — Muted (%d unread)", a.unread_count)
	} else if a.unread_count > 0 {
		a.tray.tooltip = fmt.bprintf(a.tooltip_buf[:], "Dagda Tray — %d unread", a.unread_count)
	} else {
		a.tray.tooltip = fmt.bprintf(a.tooltip_buf[:], "Dagda Tray — Caught up")
	}
}

build_canvas :: proc(ud: rawptr) -> dagda.Canvas {
	a := (^Tray_App)(ud)
	sync_tray_fields(a)

	status := fmt.bprintf(
		a.status_buf[:],
		"Unread: %d | Muted: %s | Close to tray: %s",
		a.unread_count,
		a.muted ? "yes" : "no",
		a.close_to_tray ? "on" : "off",
	)
	a.graphics[0] = {
		id            = ID_CARD,
		fill          = {34, 40, 52, 255},
		stroke        = {68, 78, 98, 255},
		stroke_width  = 1,
		corner_radius = 10,
	}
	a.label_styles = {
		{
			id = ID_HEADING,
			style = {
				box       = .None,
				color     = dagda.Color{240, 244, 252, 255},
				font_size = 20,
				align     = .Left,
				valign    = .Middle,
			},
		},
		{
			id = ID_STATUS,
			style = {
				box       = .None,
				color     = dagda.Color{194, 204, 222, 255},
				font_size = 14,
				align     = .Left,
				valign    = .Middle,
			},
		},
	}
	a.elements = {
		{info = {id = ID_CARD, role = "tray.card"}, kind = .Rectangle, bounds = {20, 48, 440, 172}},
		{info = {id = ID_HEADING, role = "tray.heading"}, kind = .Label, text = "System Tray Companion", bounds = {36, 62, 408, 32}},
		{info = {id = ID_STATUS, role = "tray.status"}, kind = .Label, text = status, bounds = {36, 102, 408, 28}},
		{info = {id = ID_BTN_UNREAD, role = "tray.toggle_unread"}, kind = .Button, text = a.unread_count > 0 ? "Mark Read" : "Add Unread", bounds = {36, 152, 130, 40}},
		{info = {id = ID_BTN_MUTE, role = "tray.toggle_mute"}, kind = .Button, text = a.muted ? "Unmute" : "Mute", bounds = {180, 152, 110, 40}},
		{info = {id = ID_BTN_HIDE, role = "tray.hide"}, kind = .Button, text = "Hide to Tray", bounds = {304, 152, 140, 40}},
	}
	return {size = SIZE, elements = a.elements[:]}
}

origin_name :: proc(o: sdlhost.Action_Origin) -> string {
	switch o {
	case .None:   return "none"
	case .Local:  return "local"
	case .Driver: return "driver"
	}
	return "none"
}

handle :: proc(ud: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate {
		return false
	}
	a := (^Tray_App)(ud)
	orig := origin_name(sdlhost.current_action_origin())
	switch id {
	case ID_OPEN:
		_ = sdlhost.show_window()
		fmt.printf("ACTION open origin=%s\n", orig)
		_ = os.flush(os.stdout)
		return true
	case ID_MUTE, ID_BTN_MUTE:
		a.muted = !a.muted
		sync_tray_fields(a)
		fmt.printf("ACTION mute muted=%v origin=%s\n", a.muted, orig)
		_ = os.flush(os.stdout)
		return true
	case ID_BTN_UNREAD:
		a.unread_count = a.unread_count > 0 ? 0 : 2
		sync_tray_fields(a)
		fmt.printf("ACTION unread count=%d origin=%s\n", a.unread_count, orig)
		_ = os.flush(os.stdout)
		return true
	case ID_BTN_HIDE:
		_ = sdlhost.hide_window()
		fmt.printf("ACTION hide origin=%s\n", orig)
		_ = os.flush(os.stdout)
		return true
	case ID_QUIT:
		fmt.printf("ACTION quit origin=%s\n", orig)
		_ = os.flush(os.stdout)
		sdlhost.quit_app()
		return true
	}
	return false
}

on_visibility :: proc(_: rawptr, visible: bool) {
	fmt.printf("WINDOW visible=%v\n", visible)
	_ = os.flush(os.stdout)
}

on_ready :: proc(_: rawptr, _: sdlhost.Rebuild_Handle) {
	fmt.printf("READY native=%v\n", sdlhost.tray_native_active())
	_ = os.flush(os.stdout)
}

main :: proc() {
	close_to_tray := true
	use_alt_icon := false
	filtered := make([dynamic]string, 0, len(os.args))
	for arg in os.args[1:] {
		if arg == "--no-close-to-tray" {
			close_to_tray = false
		} else if arg == "--alt-icon" {
			use_alt_icon = true
		} else {
			append(&filtered, arg)
		}
	}

	opts, ok := sdlhost.parse_cli_args(filtered[:])
	delete(filtered)
	if !ok {
		fmt.eprintln("usage: tray [--no-close-to-tray] [--alt-icon] [--socket PATH] [--control-stdin] [--snap PATH] [--tree PATH]")
		os.exit(2)
	}

	state: Tray_App
	state.unread_count = 2
	state.close_to_tray = close_to_tray
	state.use_alt_icon = use_alt_icon
	build_icon_pixels(state.icon_rgba[:], {44, 96, 178, 255}, {238, 244, 255, 255})
	build_icon_pixels(state.alt_icon_rgba[:], {34, 148, 96, 255}, {255, 250, 224, 255})

	state.bar_items = {
		{info = {id = ID_MUTE, role = "tray.mute"}, text = "&Mute", enabled = true},
		{info = {id = ID_QUIT, role = "tray.quit"}, text = "&Quit", enabled = true},
	}
	state.menus = {
		{text = "&App", items = state.bar_items[:]},
	}
	state.tray_items = {
		{info = {id = ID_OPEN, role = "tray.open"}, text = "&Open", enabled = true},
		{info = {id = ID_MUTE, role = "tray.mute"}, text = "&Mute", enabled = true},
		sdlhost.TRAY_SEPARATOR,
		{info = {id = ID_QUIT, role = "tray.quit"}, text = "&Quit", enabled = true},
	}
	state.tray = {
		enabled       = true,
		close_to_tray = close_to_tray,
		icon          = {id = 1, format = .RGBA, width = ICON_SIZE, height = ICON_SIZE, bytes = state.icon_rgba[:]},
		items         = state.tray_items[:],
		on_window_visibility = on_visibility,
	}
	if use_alt_icon {
		state.tray.unread_icon = {id = 2, format = .RGBA, width = ICON_SIZE, height = ICON_SIZE, bytes = state.alt_icon_rgba[:]}
	}
	sync_tray_fields(&state)

	app := sdlhost.App{
		title        = "Dagda Tray",
		width        = i32(SIZE.width),
		height       = i32(SIZE.height),
		user_data    = &state,
		canvas       = build_canvas,
		handle       = handle,
		on_ready     = on_ready,
		graphics     = state.graphics[:],
		label_styles = state.label_styles[:],
		menus        = state.menus[:],
		menu_checks  = state.checks[:],
		tray         = &state.tray,
	}
	os.exit(sdlhost.run(app, opts))
}
