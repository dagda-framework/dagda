// Start hidden in the system tray + launch at login + single-instance reopen (#432).
//
// Starts with Tray_Config.start_hidden = true so no window is mapped until the
// user chooses Open from the tray menu or launches a second instance. If SDL
// cannot create a native tray on a desktop session (for example GNOME without
// a tray extension), sdlhost.run falls back to showing the window and
// tray_native_active() remains false so the app adapts its copy and logs it.
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

ID_CARD         :: dagda.Object_Id(1)
ID_HEADING      :: dagda.Object_Id(2)
ID_STATUS       :: dagda.Object_Id(3)
ID_HINT         :: dagda.Object_Id(4)
ID_BTN_LOGIN    :: dagda.Object_Id(5)
ID_BTN_HIDE     :: dagda.Object_Id(6)

ID_OPEN            :: dagda.Object_Id(100)
ID_LAUNCH_AT_LOGIN :: dagda.Object_Id(101)
ID_QUIT            :: dagda.Object_Id(102)

SIZE      :: dagda.Size{width = 560, height = 240}
ICON_SIZE :: 24

DEFAULT_APP_ID :: "dev.dagda.TrayStartHidden"
APP_NAME       :: "Tray Start Hidden"

Start_Hidden_App :: struct {
	login_cfg:      sdlhost.Launch_At_Login_Config,
	login_state:    sdlhost.Launch_At_Login,
	fallback_shown: bool,

	status_buf:   [160]u8,
	elements:     [6]dagda.Canvas_Element,
	graphics:     [1]sdlhost.Graphic,
	label_styles: [3]dagda.Label_Style_Entry,

	checks:     [1]dagda.Menu_Check,
	tray_items: [4]sdlhost.Menu_Item,
	tray:       sdlhost.Tray_Config,
	icon_rgba:  [ICON_SIZE * ICON_SIZE * 4]u8,
}

login_state_name :: proc(s: sdlhost.Launch_At_Login) -> string {
	switch s {
	case .Off:            return "off"
	case .On:             return "on"
	case .Needs_Approval: return "needs_approval"
	case .Unavailable:    return "unavailable"
	}
	return "unavailable"
}

origin_name :: proc(o: sdlhost.Action_Origin) -> string {
	switch o {
	case .None:   return "none"
	case .Local:  return "local"
	case .Driver: return "driver"
	}
	return "none"
}

build_icon_pixels :: proc(dst: []u8, bg, accent: dagda.Color) {
	for y in 0 ..< ICON_SIZE {
		for x in 0 ..< ICON_SIZE {
			idx := (y * ICON_SIZE + x) * 4
			in_box := x >= 2 && x < ICON_SIZE - 2 && y >= 2 && y < ICON_SIZE - 2
			corner := (x == 2 || x == ICON_SIZE - 3) && (y == 2 || y == ICON_SIZE - 3)
			if !in_box || corner {
				dst[idx + 0], dst[idx + 1], dst[idx + 2], dst[idx + 3] = 0, 0, 0, 0
				continue
			}
			col := bg
			if x >= 8 && x < ICON_SIZE - 8 && y >= 6 && y < ICON_SIZE - 6 {
				col = accent
			}
			dst[idx + 0] = col.r
			dst[idx + 1] = col.g
			dst[idx + 2] = col.b
			dst[idx + 3] = col.a
		}
	}
}

refresh_login_state :: proc(a: ^Start_Hidden_App) {
	a.login_state = sdlhost.launch_at_login(a.login_cfg)
	a.checks[0] = {
		id      = ID_LAUNCH_AT_LOGIN,
		checked = a.login_state == .On,
	}
	a.tray_items[1].enabled = a.login_state != .Unavailable
}

build_canvas :: proc(ud: rawptr) -> dagda.Canvas {
	a := (^Start_Hidden_App)(ud)
	refresh_login_state(a)

	tray_mode := sdlhost.tray_native_active() ? "native" : "unavailable"
	status := fmt.bprintf(
		a.status_buf[:],
		"Launch at login: %s | Tray: %s",
		login_state_name(a.login_state),
		tray_mode,
	)
	hint := sdlhost.tray_native_active() \
		? "Close this window to return to the system tray." \
		: "No tray detected; close this window to keep running in the background."
	if a.login_state == .Needs_Approval {
		hint = "Allow this app in System Settings -> Login Items."
	}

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
		{
			id = ID_HINT,
			style = {
				box       = .None,
				color     = dagda.Color{160, 174, 198, 255},
				font_size = 13,
				align     = .Left,
				valign    = .Middle,
			},
		},
	}

	toggle_label := a.login_state == .On ? "Disable Launch at Login" : "Enable Launch at Login"
	a.elements = {
		{info = {id = ID_CARD, role = "tray.card"}, kind = .Rectangle, bounds = {20, 20, 520, 200}},
		{info = {id = ID_HEADING, role = "tray.heading"}, kind = .Label, text = APP_NAME, bounds = {36, 34, 488, 32}},
		{info = {id = ID_STATUS, role = "tray.status"}, kind = .Label, text = status, bounds = {36, 72, 488, 26}},
		{info = {id = ID_HINT, role = "tray.hint"}, kind = .Label, text = hint, bounds = {36, 102, 488, 26}},
		{info = {id = ID_BTN_LOGIN, role = "tray.toggle_login"}, kind = .Button, text = toggle_label, bounds = {36, 152, 220, 40}, disabled = a.login_state == .Unavailable},
		{info = {id = ID_BTN_HIDE, role = "tray.hide"}, kind = .Button, text = "Hide to Tray", bounds = {272, 152, 140, 40}},
	}
	return {size = SIZE, elements = a.elements[:]}
}

handle :: proc(ud: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate {
		return false
	}
	a := (^Start_Hidden_App)(ud)
	orig := origin_name(sdlhost.current_action_origin())
	switch id {
	case ID_OPEN:
		_ = sdlhost.show_window()
		fmt.printf("ACTION open origin=%s\n", orig)
		_ = os.flush(os.stdout)
		return true
	case ID_LAUNCH_AT_LOGIN, ID_BTN_LOGIN:
		currently_on := sdlhost.launch_at_login(a.login_cfg) == .On
		login_args := [1]string{"--hidden"}
		ok := sdlhost.set_launch_at_login(a.login_cfg, !currently_on, login_args[:])
		refresh_login_state(a)
		fmt.printf("ACTION launch_at_login ok=%v state=%s origin=%s\n", ok, login_state_name(a.login_state), orig)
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

on_second_instance :: proc(_: rawptr, args: []string) -> bool {
	fmt.printf("SECOND_INSTANCE args=%d\n", len(args))
	_ = os.flush(os.stdout)
	_ = sdlhost.show_window()
	return true
}

on_ready :: proc(ud: rawptr, _: sdlhost.Rebuild_Handle) {
	a := (^Start_Hidden_App)(ud)
	vis := sdlhost.window_visible()
	native := sdlhost.tray_native_active()
	if a.tray.start_hidden && vis && !native {
		a.fallback_shown = true
		fmt.println("FALLBACK tray unavailable; showing window")
	}
	fmt.printf("READY native=%v visible=%v login=%s\n", native, vis, login_state_name(a.login_state))
	_ = os.flush(os.stdout)
}

main :: proc() {
	opts, remaining, ok := sdlhost.parse_cli_args_split(os.args[1:], context.allocator)
	if !ok {
		fmt.eprintln("usage: tray-start-hidden [--hidden] [--app-id ID] [--socket PATH] [--control-stdin] [--snap PATH] [--tree PATH]")
		os.exit(2)
	}

	app_id := DEFAULT_APP_ID
	forward_args := make([dynamic]string, 0, len(remaining))
	for i := 0; i < len(remaining); i += 1 {
		arg := remaining[i]
		if arg == "--hidden" {
			// Accepted so login-item launch args work cleanly.
			continue
		}
		if arg == "--app-id" && i + 1 < len(remaining) {
			app_id = remaining[i + 1]
			i += 1
			continue
		}
		append(&forward_args, arg)
	}

	state: Start_Hidden_App
	state.login_cfg = {app_id = app_id, name = APP_NAME}
	build_icon_pixels(state.icon_rgba[:], {34, 118, 178, 255}, {240, 246, 255, 255})

	state.tray_items = {
		{info = {id = ID_OPEN, role = "tray.open"}, text = "&Open", enabled = true},
		{info = {id = ID_LAUNCH_AT_LOGIN, role = "tray.launch_at_login"}, text = "&Launch at login", enabled = true},
		sdlhost.TRAY_SEPARATOR,
		{info = {id = ID_QUIT, role = "tray.quit"}, text = "&Quit", enabled = true},
	}
	state.tray = {
		enabled              = true,
		close_to_tray        = true,
		start_hidden         = true,
		icon                 = {id = 1, format = .RGBA, width = ICON_SIZE, height = ICON_SIZE, bytes = state.icon_rgba[:]},
		tooltip              = APP_NAME,
		items                = state.tray_items[:],
		menu_checks          = state.checks[:],
		on_window_visibility = on_visibility,
	}
	refresh_login_state(&state)

	app := sdlhost.App{
		title        = APP_NAME,
		width        = i32(SIZE.width),
		height       = i32(SIZE.height),
		user_data    = &state,
		canvas       = build_canvas,
		handle       = handle,
		on_ready     = on_ready,
		graphics     = state.graphics[:],
		label_styles = state.label_styles[:],
		tray         = &state.tray,
		single_instance = {
			app_id          = app_id,
			launch_args     = forward_args[:],
			has_launch_args = true,
		},
		on_second_instance = on_second_instance,
	}
	code := sdlhost.run(app, opts)
	delete(forward_args)
	delete(remaining)
	os.exit(code)
}
