package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

ID_TITLE         :: dagda.Object_Id(1)
ID_SCHEME_ROW    :: dagda.Object_Id(2)
ID_MOTION_ROW    :: dagda.Object_Id(3)
ID_ACCENT_ROW    :: dagda.Object_Id(4)
ID_FONT_ROW      :: dagda.Object_Id(5)
ID_CHANGES_ROW   :: dagda.Object_Id(6)
ID_SAMPLE_BUTTON :: dagda.Object_Id(7)

State :: struct {
	announced:    bool,
	change_count: int,
	click_count:  int,
	scheme_buf:   [128]u8,
	motion_buf:   [64]u8,
	accent_buf:   [96]u8,
	font_buf:     [512]u8,
	changes_buf:  [96]u8,
	elements:     [7]dagda.Canvas_Element,
}

print_appearance_line :: proc(event: string, ap: dagda.System_Appearance) {
	rm := ap.reduced_motion ? 1 : 0
	fmt.printf("APPEARANCE event=%s scheme=%s contrast=%s reduced_motion=%d text_scale=%.2f pid=%d\n",
		event,
		dagda.color_scheme_name(ap.color_scheme),
		dagda.contrast_mode_name(ap.contrast),
		rm,
		ap.text_scale,
		os.get_pid())
	_ = os.flush(os.stdout)
}

build_canvas :: proc(ud: rawptr) -> dagda.Canvas {
	st := (^State)(ud)
	ap := sdlhost.system_appearance()
	font_info, has_font := sdlhost.loaded_font_info()
	font_path := has_font ? font_info.path : "(none)"

	if !st.announced {
		st.announced = true
		print_appearance_line("initial", ap)
		if has_font {
			fmt.printf("FONT path=%q face_index=%d family=%q style=%q postscript=%q\n",
				font_info.path,
				font_info.face_index,
				font_info.family,
				font_info.style,
				font_info.postscript)
			_ = os.flush(os.stdout)
		}
	}

	scheme_line := fmt.bprintf(st.scheme_buf[:],
		"Scheme: %s  |  Contrast: %s  |  Text scale: %.2f",
		dagda.color_scheme_name(ap.color_scheme),
		dagda.contrast_mode_name(ap.contrast),
		ap.text_scale)
	motion_line := fmt.bprintf(st.motion_buf[:], "Reduced motion: %v", sdlhost.reduced_motion())
	accent_line := fmt.bprintf(st.accent_buf[:],
		"Accent: #%02x%02x%02x%02x (os=%v)",
		ap.accent.r, ap.accent.g, ap.accent.b, ap.accent.a, ap.has_accent)
	font_line := fmt.bprintf(st.font_buf[:], "Font: %s", font_path)
	changes_line := fmt.bprintf(st.changes_buf[:],
		"Appearance changes: %d  |  Clicks: %d",
		st.change_count, st.click_count)

	vp, ok := sdlhost.current_viewport()
	size := ok ? vp : dagda.Size{560, 280}

	st.elements = {
		{info = {id = ID_TITLE, role = "appearance.title"}, kind = .Label, text = "System Appearance & Platform Font"},
		{info = {id = ID_SCHEME_ROW, role = "appearance.scheme"}, kind = .Label, text = scheme_line},
		{info = {id = ID_MOTION_ROW, role = "appearance.reduced_motion"}, kind = .Label, text = motion_line},
		{info = {id = ID_ACCENT_ROW, role = "appearance.accent"}, kind = .Label, text = accent_line},
		{info = {id = ID_FONT_ROW, role = "appearance.font"}, kind = .Label, text = font_line},
		{info = {id = ID_CHANGES_ROW, role = "appearance.changes"}, kind = .Label, text = changes_line},
		{info = {id = ID_SAMPLE_BUTTON, role = "appearance.action"}, kind = .Button, text = "Accent Action"},
	}

	canvas := dagda.Canvas{size = size, elements = st.elements[:]}
	items := [?]dagda.Layout_Node{
		dagda.layout_element(0, width = dagda.layout_percent(100)),
		dagda.layout_element(1, width = dagda.layout_percent(100)),
		dagda.layout_element(2, width = dagda.layout_percent(100)),
		dagda.layout_element(3, width = dagda.layout_percent(100)),
		dagda.layout_element(4, width = dagda.layout_percent(100)),
		dagda.layout_element(5, width = dagda.layout_percent(100)),
		dagda.layout_element(6, width = dagda.layout_percent(100), max_width = 180),
	}
	root := dagda.layout_column(items[:], gap = 8, padding = dagda.layout_padding_all(18))
	_ = sdlhost.layout_canvas(&canvas, root)
	return canvas
}

handle_action :: proc(ud: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if id == ID_SAMPLE_BUTTON && action == .Activate {
		st := (^State)(ud)
		st.click_count += 1
		return true
	}
	return false
}

on_appearance :: proc(ud: rawptr, ap: dagda.System_Appearance) {
	st := (^State)(ud)
	st.change_count += 1
	print_appearance_line("changed", ap)
}

main :: proc() {
	st: State
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: appearance [--socket <socket-path>] [--control-stdin] [--tree <json>] [--snap <png>]")
		os.exit(2)
	}
	app := sdlhost.App{
		title         = "Dagda — System Appearance",
		width         = 560,
		height        = 280,
		user_data     = &st,
		canvas        = build_canvas,
		handle        = handle_action,
		on_appearance = on_appearance,
	}
	if code := sdlhost.run(app, opts); code != 0 {
		os.exit(code)
	}
}
