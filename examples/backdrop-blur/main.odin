package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

WIN_W :: 920
WIN_H :: 580

// Stable element IDs.
ID_BG_SHEET          :: dagda.Object_Id(1)
ID_BG_ORB_1          :: dagda.Object_Id(2)
ID_BG_ORB_2          :: dagda.Object_Id(3)
ID_BG_ORB_3          :: dagda.Object_Id(4)
ID_BG_STRIPE_BASE    :: dagda.Object_Id(10) // 10..17 (8 colourful background blocks)
ID_BG_CARD_TITLE     :: dagda.Object_Id(18)
ID_BG_CARD_BODY      :: dagda.Object_Id(19)

// Sidebar panel & controls
ID_SIDEBAR_PANEL     :: dagda.Object_Id(30)
ID_SIDEBAR_TITLE     :: dagda.Object_Id(31)
ID_SIDEBAR_SUB       :: dagda.Object_Id(32)
ID_SIDEBAR_STATUS    :: dagda.Object_Id(33)
ID_BTN_SHIFT_BG      :: dagda.Object_Id(34)
ID_BTN_TOGGLE_POP    :: dagda.Object_Id(35)
ID_BTN_CYCLE_RADIUS  :: dagda.Object_Id(36)
ID_BTN_TOGGLE_THEME  :: dagda.Object_Id(37)
ID_BTN_CHROME_POP    :: dagda.Object_Id(38)

// Floating frosted popover card (continuous corners)
ID_POPOVER_PANEL     :: dagda.Object_Id(50)
ID_POPOVER_TITLE     :: dagda.Object_Id(51)
ID_POPOVER_DESC      :: dagda.Object_Id(52)
ID_POPOVER_BADGE     :: dagda.Object_Id(53)
ID_POPOVER_META      :: dagda.Object_Id(54)

// Bottom frosted dock bar (circular corners)
ID_DOCK_PANEL        :: dagda.Object_Id(60)
ID_DOCK_TITLE        :: dagda.Object_Id(61)
ID_DOCK_DETAIL       :: dagda.Object_Id(62)

// Built-in Dagda Popover backed by Palette.chrome_popup_surface.backdrop_blur
ID_CHROME_POPOVER    :: dagda.Object_Id(70)
ID_CHROME_ITEM_1     :: dagda.Object_Id(71)
ID_CHROME_ITEM_2     :: dagda.Object_Id(72)
ID_CHROME_ITEM_3     :: dagda.Object_Id(73)

App_State :: struct {
	dark:              bool,
	bg_variant:        int, // 0, 1, 2
	show_popover:      bool,
	show_chrome_pop:   bool,
	radius_index:      int, // 0 -> 18, 1 -> 28, 2 -> 8, 3 -> 0 (off/fallback)

	elements:          [48]dagda.Canvas_Element,
	graphics:          [32]sdlhost.Graphic,
	label_styles:      [24]dagda.Label_Style_Entry,
	button_styles:     [12]dagda.Button_Style_Entry,
	bg_grad_stops:     [2]dagda.Gradient_Stop,
	sidebar_stops:     [2]dagda.Gradient_Stop,
	palette:           dagda.Palette,

	popovers:          [1]dagda.Popover,
	pop_content:       [3]dagda.Object_Id,
	pop_items:         [3]dagda.Object_Id,

	status_buf:        [64]u8,
	radius_buf:        [48]u8,
	meta_buf:          [64]u8,
	dock_buf:          [96]u8,
}

RADII :: [4]f32{18, 28, 8, 0}

scene_name :: proc(variant: int) -> string {
	switch variant % 3 {
	case 0: return "Coral & Teal"
	case 1: return "Emerald & Violet"
	case 2: return "Crimson & Sky"
	}
	return "Coral & Teal"
}

build_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^App_State)(data)
	a.graphics = {}
	a.label_styles = {}
	a.button_styles = {}
	a.popovers = {}
	radii := RADII
	radius := radii[a.radius_index % len(radii)]

	// Theme colours
	bg_top := a.dark ? dagda.Color{16, 20, 30, 255} : dagda.Color{232, 238, 248, 255}
	bg_bot := a.dark ? dagda.Color{24, 30, 46, 255} : dagda.Color{214, 224, 240, 255}
	text_main := a.dark ? dagda.Color{242, 246, 252, 255} : dagda.Color{20, 26, 38, 255}
	text_sub := a.dark ? dagda.Color{184, 196, 214, 255} : dagda.Color{66, 78, 98, 255}
	glass_tint := a.dark ? dagda.Color{26, 32, 46, 136} : dagda.Color{250, 252, 255, 148}
	glass_fb := a.dark ? dagda.Color{28, 34, 48, 238} : dagda.Color{246, 249, 255, 238}
	glass_rim := a.dark ? dagda.Color{255, 255, 255, 62} : dagda.Color{255, 255, 255, 190}
	glass_shadow := a.dark ? dagda.Shadow{offset = {0, 10}, blur = 22, color = {0, 0, 0, 125}} : dagda.Shadow{offset = {0, 8}, blur = 20, color = {20, 34, 62, 58}}

	btn_fill := a.dark ? dagda.Color{54, 68, 94, 215} : dagda.Color{255, 255, 255, 225}
	btn_hover := a.dark ? dagda.Color{70, 88, 122, 235} : dagda.Color{236, 242, 252, 245}
	btn_press := a.dark ? dagda.Color{44, 56, 78, 240} : dagda.Color{218, 228, 244, 245}
	btn_border := a.dark ? dagda.Color{132, 158, 200, 120} : dagda.Color{164, 180, 208, 180}

	a.bg_grad_stops = {
		{position = 0, color = bg_top},
		{position = 1, color = bg_bot},
	}
	a.sidebar_stops = {
		{position = 0, color = a.dark ? dagda.Color{255, 255, 255, 22} : dagda.Color{255, 255, 255, 42}},
		{position = 1, color = a.dark ? dagda.Color{255, 255, 255, 4} : dagda.Color{255, 255, 255, 8}},
	}

	// Colourful high-contrast background palette that changes behind the blurred panels.
	pal_stripes: [8]dagda.Color
	orb1, orb2, orb3: dagda.Color
	switch a.bg_variant % 3 {
	case 0:
		orb1 = {246, 92, 82, 255}
		orb2 = {28, 198, 196, 255}
		orb3 = {248, 186, 48, 255}
		pal_stripes = {
			{238, 78, 86, 255},
			{34, 196, 194, 255},
			{248, 182, 46, 255},
			{66, 124, 242, 255},
			{232, 86, 152, 255},
			{44, 192, 134, 255},
			{244, 124, 52, 255},
			{114, 96, 236, 255},
		}
	case 1:
		orb1 = {36, 204, 128, 255}
		orb2 = {144, 84, 246, 255}
		orb3 = {246, 206, 56, 255}
		pal_stripes = {
			{36, 198, 118, 255},
			{148, 82, 242, 255},
			{246, 202, 48, 255},
			{32, 174, 224, 255},
			{236, 112, 68, 255},
			{74, 212, 156, 255},
			{188, 76, 220, 255},
			{52, 140, 240, 255},
		}
	case 2:
		orb1 = {224, 48, 92, 255}
		orb2 = {54, 162, 248, 255}
		orb3 = {146, 222, 54, 255}
		pal_stripes = {
			{224, 48, 92, 255},
			{54, 162, 248, 255},
			{142, 216, 56, 255},
			{248, 142, 44, 255},
			{96, 86, 238, 255},
			{236, 72, 148, 255},
			{36, 198, 210, 255},
			{244, 204, 52, 255},
		}
	}

	// Update palette for chrome popovers too.
	a.palette = dagda.Palette{
		background = bg_top,
		sheet      = bg_top,
		label_text = text_main,
		chrome_popup_surface = dagda.Surface{
			backdrop_blur = dagda.Backdrop_Blur{
				radius   = radius,
				tint     = glass_tint,
				fallback = glass_fb,
			},
			shadow = glass_shadow,
		},
		chrome_border = glass_rim,
		chrome_text   = text_main,
	}

	ne := 0
	ng := 0
	nl := 0
	nb := 0

	add_el :: proc(a: ^App_State, ne: ^int, el: dagda.Canvas_Element) {
		a.elements[ne^] = el
		ne^ += 1
	}
	add_g :: proc(a: ^App_State, ng: ^int, g: sdlhost.Graphic) {
		a.graphics[ng^] = g
		ng^ += 1
	}
	add_ls :: proc(a: ^App_State, nl: ^int, ls: dagda.Label_Style_Entry) {
		a.label_styles[nl^] = ls
		nl^ += 1
	}
	add_bs :: proc(a: ^App_State, nb: ^int, bs: dagda.Button_Style_Entry) {
		a.button_styles[nb^] = bs
		nb^ += 1
	}

	// 1. Background canvas sheet + vibrant shapes behind sidebar, popover, and dock.
	add_el(a, &ne, {info = {id = ID_BG_SHEET, role = "bg.sheet"}, kind = .Rectangle, bounds = {0, 0, WIN_W, WIN_H}})
	add_g(a, &ng, {
		id = ID_BG_SHEET,
		surface = dagda.Surface{
			color    = bg_top,
			gradient = dagda.Gradient{kind = .Linear, angle_degrees = 155, stops = a.bg_grad_stops[:]},
		},
	})

	// Large colourful orbs partially passing behind the sidebar & popover.
	add_el(a, &ne, {info = {id = ID_BG_ORB_1, role = "bg.orb.1"}, kind = .Ellipse, bounds = {140, 86, 210, 210}})
	add_g(a, &ng, {id = ID_BG_ORB_1, fill = orb1})
	add_el(a, &ne, {info = {id = ID_BG_ORB_2, role = "bg.orb.2"}, kind = .Ellipse, bounds = {576, 86, 224, 224}})
	add_g(a, &ng, {id = ID_BG_ORB_2, fill = orb2})
	add_el(a, &ne, {info = {id = ID_BG_ORB_3, role = "bg.orb.3"}, kind = .Ellipse, bounds = {340, 326, 220, 220}})
	add_g(a, &ng, {id = ID_BG_ORB_3, fill = orb3})

	// High-contrast vertical stripes across the main canvas behind the popover & dock.
	for i in 0 ..< 8 {
		id := ID_BG_STRIPE_BASE + dagda.Object_Id(i)
		bx := f32(288 + i * 76)
		by := f32(94 + (i % 2) * 26)
		bh := f32(318)
		add_el(a, &ne, {info = {id = id, role = "bg.stripe"}, kind = .Rectangle, bounds = {bx, by, 54, bh}})
		add_g(a, &ng, {id = id, fill = pal_stripes[i], corner_radius = 12, corner_style = .Continuous})
	}

	plain_label :: proc(col: dagda.Color, sz: f32, valign: dagda.Label_V_Align = .Middle) -> dagda.Label_Style {
		return {
			box       = dagda.Label_Box.None,
			color     = col,
			font_size = sz,
			align     = dagda.Label_H_Align.Left,
			valign    = valign,
			inset     = f32(4),
		}
	}

	// Crisp background heading + caption sitting cleanly above the vibrant shapes.
	add_el(a, &ne, {info = {id = ID_BG_CARD_TITLE, role = "bg.heading"}, kind = .Label, text = "In-Window Backdrop Blur", bounds = {288, 20, 420, 32}})
	add_ls(a, &nl, {id = ID_BG_CARD_TITLE, style = plain_label(text_main, 24)})

	add_el(a, &ne, {info = {id = ID_BG_CARD_BODY, role = "bg.caption"}, kind = .Label, text = "Mutating the background behind a blurred surface dirties and re-blurs it automatically.", bounds = {288, 54, 610, 22}})
	add_ls(a, &nl, {id = ID_BG_CARD_BODY, style = plain_label(text_sub, 13)})

	// 2. Floating frosted sidebar (Surface.backdrop_blur + continuous corners + subtle highlight gradient + shadow).
	add_el(a, &ne, {info = {id = ID_SIDEBAR_PANEL, role = "blur.sidebar"}, kind = .Rectangle, bounds = {24, 24, 232, 532}})
	add_g(a, &ng, {
		id            = ID_SIDEBAR_PANEL,
		corner_radius = 20,
		corner_style  = .Continuous,
		stroke        = glass_rim,
		stroke_width  = 1,
		surface       = dagda.Surface{
			gradient      = dagda.Gradient{kind = .Linear, angle_degrees = 180, stops = a.sidebar_stops[:]},
			shadow        = glass_shadow,
			backdrop_blur = dagda.Backdrop_Blur{
				radius   = radius,
				tint     = glass_tint,
				fallback = glass_fb,
			},
		},
	})

	add_el(a, &ne, {info = {id = ID_SIDEBAR_TITLE, role = "sidebar.title"}, kind = .Label, text = "Backdrop Glass", bounds = {44, 46, 192, 28}})
	add_ls(a, &nl, {id = ID_SIDEBAR_TITLE, style = plain_label(text_main, 19)})

	add_el(a, &ne, {info = {id = ID_SIDEBAR_SUB, role = "sidebar.subtitle"}, kind = .Label, text = "Continuous corner sidebar", bounds = {44, 76, 192, 20}})
	add_ls(a, &nl, {id = ID_SIDEBAR_SUB, style = plain_label(text_sub, 12)})

	status_txt := fmt.bprintf(a.status_buf[:], "Scene: %s", scene_name(a.bg_variant))
	add_el(a, &ne, {info = {id = ID_SIDEBAR_STATUS, role = "blur.status"}, kind = .Label, text = status_txt, bounds = {44, 112, 192, 22}})
	add_ls(a, &nl, {id = ID_SIDEBAR_STATUS, style = plain_label(text_main, 13)})

	btn_style := dagda.Button_Style{
		fill          = btn_fill,
		hover         = btn_hover,
		pressed       = btn_press,
		border        = btn_border,
		text          = text_main,
		corner_radius = 10,
		corner_style  = .Continuous,
		font_size     = 13,
	}

	add_el(a, &ne, {info = {id = ID_BTN_SHIFT_BG, role = "blur.shift_bg"}, kind = .Button, text = "Shift Background", bounds = {44, 152, 192, 38}})
	add_bs(a, &nb, {id = ID_BTN_SHIFT_BG, style = btn_style})

	pop_btn_label := a.show_popover ? "Hide Glass Popover" : "Show Glass Popover"
	add_el(a, &ne, {info = {id = ID_BTN_TOGGLE_POP, role = "blur.toggle_popover"}, kind = .Button, text = pop_btn_label, bounds = {44, 202, 192, 38}})
	add_bs(a, &nb, {id = ID_BTN_TOGGLE_POP, style = btn_style})

	rad_txt := fmt.bprintf(a.radius_buf[:], "Blur Radius: %.0f pt", radius)
	add_el(a, &ne, {info = {id = ID_BTN_CYCLE_RADIUS, role = "blur.cycle_radius"}, kind = .Button, text = rad_txt, bounds = {44, 252, 192, 38}})
	add_bs(a, &nb, {id = ID_BTN_CYCLE_RADIUS, style = btn_style})

	theme_txt := a.dark ? "Switch to Light" : "Switch to Dark"
	add_el(a, &ne, {info = {id = ID_BTN_TOGGLE_THEME, role = "blur.toggle_theme"}, kind = .Button, text = theme_txt, bounds = {44, 302, 192, 38}})
	add_bs(a, &nb, {id = ID_BTN_TOGGLE_THEME, style = btn_style})

	add_el(a, &ne, {info = {id = ID_BTN_CHROME_POP, role = "blur.chrome_popover"}, kind = .Button, text = "Chrome Popover", bounds = {44, 352, 192, 38}})
	add_bs(a, &nb, {id = ID_BTN_CHROME_POP, style = btn_style})

	// 3. Floating frosted popover over the colourful stripes (Graphic.backdrop_blur + continuous corners).
	if a.show_popover {
		add_el(a, &ne, {info = {id = ID_POPOVER_PANEL, role = "blur.popover"}, kind = .Rectangle, bounds = {436, 128, 360, 224}})
		add_g(a, &ng, {
			id            = ID_POPOVER_PANEL,
			corner_radius = 22,
			corner_style  = .Continuous,
			stroke        = glass_rim,
			stroke_width  = 1,
			shadow        = glass_shadow,
			backdrop_blur = dagda.Backdrop_Blur{
				radius   = radius,
				tint     = glass_tint,
				fallback = glass_fb,
			},
		})

		add_el(a, &ne, {info = {id = ID_POPOVER_TITLE, role = "popover.title"}, kind = .Label, text = "Frosted Popover", bounds = {460, 152, 312, 28}})
		add_ls(a, &nl, {id = ID_POPOVER_TITLE, style = plain_label(text_main, 20)})

		add_el(a, &ne, {info = {id = ID_POPOVER_DESC, role = "popover.desc"}, kind = .Label, text = "Live GPU blur samples and softens the vibrant blocks behind this panel, clipped cleanly inside continuous corners.", bounds = {448, 192, 324, 72}})
		add_ls(a, &nl, {id = ID_POPOVER_DESC, style = plain_label(text_sub, 13, .Top)})

		meta_txt := fmt.bprintf(a.meta_buf[:], "Radius %.0f pt  |  Background #%d", radius, (a.bg_variant % 3) + 1)
		add_el(a, &ne, {info = {id = ID_POPOVER_META, role = "popover.meta"}, kind = .Label, text = meta_txt, bounds = {460, 298, 312, 24}})
		add_ls(a, &nl, {id = ID_POPOVER_META, style = plain_label(text_main, 13)})
	}

	// 4. Bottom frosted dock (Circular corners).
	add_el(a, &ne, {info = {id = ID_DOCK_PANEL, role = "blur.dock"}, kind = .Rectangle, bounds = {292, 448, 598, 106}})
	add_g(a, &ng, {
		id            = ID_DOCK_PANEL,
		corner_radius = 24,
		corner_style  = .Circular,
		stroke        = glass_rim,
		stroke_width  = 1,
		shadow        = glass_shadow,
		backdrop_blur = dagda.Backdrop_Blur{
			radius   = radius,
			tint     = glass_tint,
			fallback = glass_fb,
		},
	})
	add_el(a, &ne, {info = {id = ID_DOCK_TITLE, role = "dock.title"}, kind = .Label, text = "Circular-Corner Frosted Dock", bounds = {318, 468, 540, 26}})
	add_ls(a, &nl, {id = ID_DOCK_TITLE, style = plain_label(text_main, 16)})

	dock_txt := fmt.bprintf(a.dock_buf[:], "Mode: %s  |  Software/--snap uses deterministic tinted fallback; GPU blurs live.", a.dark ? "Dark" : "Light")
	add_el(a, &ne, {info = {id = ID_DOCK_DETAIL, role = "dock.detail"}, kind = .Label, text = dock_txt, bounds = {318, 502, 546, 26}})
	add_ls(a, &nl, {id = ID_DOCK_DETAIL, style = plain_label(text_sub, 12)})

	// 5. Optional built-in Dagda Popover using Palette.chrome_popup_surface.backdrop_blur.
	if a.show_chrome_pop {
		add_el(a, &ne, {info = {id = ID_CHROME_ITEM_1, role = "chrome.item.1"}, kind = .Label, text = "Coral & Teal", bounds = {12, 8, 168, 28}})
		add_el(a, &ne, {info = {id = ID_CHROME_ITEM_2, role = "chrome.item.2"}, kind = .Label, text = "Emerald & Violet", bounds = {12, 40, 168, 28}})
		add_el(a, &ne, {info = {id = ID_CHROME_ITEM_3, role = "chrome.item.3"}, kind = .Label, text = "Crimson & Sky", bounds = {12, 72, 168, 28}})
		add_ls(a, &nl, {id = ID_CHROME_ITEM_1, style = plain_label(text_main, 13)})
		add_ls(a, &nl, {id = ID_CHROME_ITEM_2, style = plain_label(text_main, 13)})
		add_ls(a, &nl, {id = ID_CHROME_ITEM_3, style = plain_label(text_main, 13)})
		a.pop_content = {ID_CHROME_ITEM_1, ID_CHROME_ITEM_2, ID_CHROME_ITEM_3}
		a.pop_items = {ID_CHROME_ITEM_1, ID_CHROME_ITEM_2, ID_CHROME_ITEM_3}
		a.popovers[0] = dagda.Popover{
			info      = {id = ID_CHROME_POPOVER, role = "blur.chrome_popover_panel"},
			anchor    = .Element,
			anchor_id = ID_BTN_CHROME_POP,
			side      = .Right,
			size      = {192, 108},
			content   = a.pop_content[:],
			items     = a.pop_items[:],
		}
	}

	return {size = {WIN_W, WIN_H}, elements = a.elements[:ne]}
}

handle_action :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate {
		return false
	}
	a := (^App_State)(data)
	switch id {
	case ID_BTN_SHIFT_BG:
		a.bg_variant = (a.bg_variant + 1) % 3
		return true
	case ID_BTN_TOGGLE_POP:
		a.show_popover = !a.show_popover
		return true
	case ID_BTN_CYCLE_RADIUS:
		a.radius_index = (a.radius_index + 1) % len(RADII)
		return true
	case ID_BTN_TOGGLE_THEME:
		a.dark = !a.dark
		return true
	case ID_BTN_CHROME_POP:
		a.show_chrome_pop = !a.show_chrome_pop
		return true
	}
	return false
}

handle_popover :: proc(data: rawptr, ev: sdlhost.Popover_Event) -> bool {
	a := (^App_State)(data)
	switch ev.kind {
	case .Dismiss:
		a.show_chrome_pop = false
		return true
	case .Accept:
		switch ev.item_id {
		case ID_CHROME_ITEM_1: a.bg_variant = 0
		case ID_CHROME_ITEM_2: a.bg_variant = 1
		case ID_CHROME_ITEM_3: a.bg_variant = 2
		}
		a.show_chrome_pop = false
		return true
	case .Highlight:
		return false
	}
	return false
}

main :: proc() {
	state := App_State{
		dark         = true,
		show_popover = true,
	}
	filtered := make([dynamic]string)
	defer delete(filtered)
	for arg in os.args[1:] {
		switch arg {
		case "--dark":
			state.dark = true
		case "--light":
			state.dark = false
		case "--chrome-popover":
			state.show_chrome_pop = true
		case:
			append(&filtered, arg)
		}
	}
	opts, ok := sdlhost.parse_cli_args(filtered[:])
	if !ok {
		fmt.eprintln("usage: backdrop-blur [--light|--dark] [--chrome-popover] [--snap PNG] [--socket PATH]")
		os.exit(2)
	}

	wrap_targets := [?]dagda.Object_Id{ID_POPOVER_DESC}

	app := sdlhost.App{
		title             = "Dagda Backdrop Blur",
		width             = WIN_W,
		height            = WIN_H,
		user_data         = &state,
		canvas            = build_canvas,
		handle            = handle_action,
		on_popover        = handle_popover,
		graphics          = state.graphics[:],
		label_styles      = state.label_styles[:],
		button_styles     = state.button_styles[:],
		wrap_text_targets = wrap_targets[:],
		palette           = &state.palette,
	}
	// Populate popovers slice dynamically when open; wire full slice of 1 when shown.
	app.popovers = state.popovers[:]
	// Note: when state.show_chrome_pop is false, state.popovers[0].anchor == .None so it is ignored.

	code := sdlhost.run(app, opts)
	if code != 0 {
		os.exit(code)
	}
}
