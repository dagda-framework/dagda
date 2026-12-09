// desktop-palette shows an app following the desktop colour palette
// (#308): it opts in with App.follow_desktop_palette, so its host-drawn
// menu follows system_appearance().desktop_palette, and it reports every
// appearance change on stdout as
//   APPEARANCE changed source=<source> window=#rrggbbaa changes=<n>
// Tests simulate a theme switch through the driver ("prefer" with a
// desktop_palette) or through a temporary Omarchy state root
// (DAGDA_OMARCHY_STATE_HOME), never the real desktop.
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

ID_TITLE   :: dagda.Object_Id(1)
ID_PALETTE :: dagda.Object_Id(2)
ID_CHANGES :: dagda.Object_Id(3)
M_PING     :: dagda.Object_Id(300)
M_PONG     :: dagda.Object_Id(301)

State :: struct {
	change_count: int,
	source_buf:   [160]u8,
	changes_buf:  [96]u8,
	elements:     [3]dagda.Canvas_Element,
	items:        [2]sdlhost.Menu_Item,
	menus:        [1]sdlhost.Menu,
}

say :: proc(format: string, args: ..any) {
	fmt.printf(format, ..args)
	fmt.println()
	_ = os.flush(os.stdout)
}

build_canvas :: proc(ud: rawptr) -> dagda.Canvas {
	st := (^State)(ud)
	ap := sdlhost.system_appearance()
	window := dagda.Color{}
	if palette, has := ap.desktop_palette.?; has {
		window = palette.window
	}
	source_line := fmt.bprintf(st.source_buf[:], "Source: %s  Window: #%02x%02x%02x%02x",
		dagda.palette_source_name(ap.palette_source), window.r, window.g, window.b, window.a)
	changes_line := fmt.bprintf(st.changes_buf[:], "Appearance changes: %d", st.change_count)
	st.elements = {
		{info = {id = ID_TITLE, role = "palette.title"}, kind = .Label, text = "Desktop Palette"},
		{info = {id = ID_PALETTE, role = "palette.source"}, kind = .Label, text = source_line},
		{info = {id = ID_CHANGES, role = "palette.changes"}, kind = .Label, text = changes_line},
	}
	canvas := dagda.Canvas{size = {480, 240}, elements = st.elements[:]}
	items := [?]dagda.Layout_Node{
		dagda.layout_element(0, width = dagda.layout_percent(100)),
		dagda.layout_element(1, width = dagda.layout_percent(100)),
		dagda.layout_element(2, width = dagda.layout_percent(100)),
	}
	root := dagda.layout_column(items[:], gap = 6, padding = dagda.layout_padding_all(14))
	_ = sdlhost.layout_canvas(&canvas, root)
	return canvas
}

handle_action :: proc(ud: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	_ = ud
	if action == .Activate {
		say("ACTIVATE %d", id)
		return true
	}
	return false
}

on_appearance :: proc(ud: rawptr, ap: dagda.System_Appearance) {
	st := (^State)(ud)
	st.change_count += 1
	window := dagda.Color{}
	if palette, has := ap.desktop_palette.?; has {
		window = palette.window
	}
	say("APPEARANCE changed source=%s window=#%02x%02x%02x%02x changes=%d",
		dagda.palette_source_name(ap.palette_source), window.r, window.g, window.b, window.a, st.change_count)
}

main :: proc() {
	st: State
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: desktop-palette [--socket <socket-path>] [--control-stdin] [--tree <json>] [--snap <png>]")
		os.exit(2)
	}
	st.items = {
		{{id = M_PING, role = "theme.ping"}, "Ping", true},
		{{id = M_PONG, role = "theme.pong"}, "Pong", true},
	}
	st.menus = {{text = "Theme", items = st.items[:]}}
	app := sdlhost.App{
		title                  = "Dagda — Desktop Palette",
		width                  = 480,
		height                 = 240,
		user_data              = &st,
		canvas                 = build_canvas,
		handle                 = handle_action,
		on_appearance          = on_appearance,
		menus                  = st.menus[:],
		follow_desktop_palette = true,
	}
	say("READY")
	if code := sdlhost.run(app, opts); code != 0 {
		os.exit(code)
	}
}
