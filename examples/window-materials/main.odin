// Native window materials (#439): Mica, Mica Alt, Acrylic, macOS vibrancy, and
// Linux Wayland/X11 compositor blur with live material switching, per-region
// sidebar backdrop, light/dark themes, and automatic opaque fallback under
// reduce_transparency and headless --snap runs.
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/controls"
import "dagda:dagda/sdlhost"

CANVAS :: dagda.Size{900, 560}
SIDEBAR_W :: f32(236)

ID_SIDEBAR_BG    :: dagda.Object_Id(10)
ID_SIDEBAR_TITLE :: dagda.Object_Id(11)
ID_SIDEBAR_SUB   :: dagda.Object_Id(12)
ID_NAV_OVERVIEW  :: dagda.Object_Id(20)
ID_NAV_SIDEBAR   :: dagda.Object_Id(21)
ID_NAV_FALLBACK  :: dagda.Object_Id(22)
ID_SIDEBAR_NOTE  :: dagda.Object_Id(25)

ID_HEADER_TITLE  :: dagda.Object_Id(30)
ID_HEADER_SUB    :: dagda.Object_Id(31)
ID_BTN_THEME     :: dagda.Object_Id(32)

ID_MAT_MICA      :: dagda.Object_Id(40)
ID_MAT_MICA_ALT  :: dagda.Object_Id(41)
ID_MAT_ACRYLIC   :: dagda.Object_Id(42)
ID_MAT_SIDEBAR   :: dagda.Object_Id(43)
ID_MAT_POPOVER   :: dagda.Object_Id(44)
ID_MAT_HUD       :: dagda.Object_Id(45)
ID_MAT_NONE      :: dagda.Object_Id(46)

ID_STATUS_CARD   :: dagda.Object_Id(50)
ID_STATUS_HEAD   :: dagda.Object_Id(51)
ID_STATUS_LINE1  :: dagda.Object_Id(52)
ID_STATUS_LINE2  :: dagda.Object_Id(53)
ID_STATUS_LINE3  :: dagda.Object_Id(54)

ID_TOK_SHEET_BG  :: dagda.Object_Id(60)
ID_TOK_SHEET_T   :: dagda.Object_Id(61)
ID_TOK_SHEET_V   :: dagda.Object_Id(62)
ID_TOK_SURF_BG   :: dagda.Object_Id(63)
ID_TOK_SURF_T    :: dagda.Object_Id(64)
ID_TOK_SURF_V    :: dagda.Object_Id(65)
ID_TOK_RAISE_BG  :: dagda.Object_Id(66)
ID_TOK_RAISE_T   :: dagda.Object_Id(67)
ID_TOK_RAISE_V   :: dagda.Object_Id(68)

ID_MAP_CARD      :: dagda.Object_Id(70)
ID_MAP_HEAD      :: dagda.Object_Id(71)
ID_MAP_WIN       :: dagda.Object_Id(72)
ID_MAP_MAC       :: dagda.Object_Id(73)
ID_MAP_LINUX     :: dagda.Object_Id(74)
ID_MAP_FALLBACK  :: dagda.Object_Id(75)

Material_Option :: struct {
	id:    dagda.Object_Id,
	role:  string,
	label: string,
	mat:   dagda.Window_Material,
}

MATERIAL_OPTIONS :: [7]Material_Option{
	{ID_MAT_MICA,     "material.opt.mica",     "Mica",     .Mica},
	{ID_MAT_MICA_ALT, "material.opt.mica_alt", "Mica Alt", .Mica_Alt},
	{ID_MAT_ACRYLIC,  "material.opt.acrylic",  "Acrylic",  .Acrylic},
	{ID_MAT_SIDEBAR,  "material.opt.sidebar",  "Sidebar",  .Sidebar},
	{ID_MAT_POPOVER,  "material.opt.popover",  "Popover",  .Popover},
	{ID_MAT_HUD,      "material.opt.hud",      "HUD",      .Hud},
	{ID_MAT_NONE,     "material.opt.none",     "Opaque",   .None},
}

App_State :: struct {
	ui:              controls.Ui,
	regions:         [1]dagda.Material_Region,
	has_user_theme:  bool,
	user_dark:       bool,
	selected_nav:    int,
	requested_mat:   dagda.Window_Material,
	line1_buf:       [128]u8,
	line2_buf:       [128]u8,
	line3_buf:       [128]u8,
	tok_sheet_buf:   [64]u8,
	tok_surf_buf:    [64]u8,
	tok_raise_buf:   [64]u8,
	sidebar_note_buf:[96]u8,
}

effective_dark :: proc(a: ^App_State, ap: dagda.System_Appearance) -> bool {
	if a.has_user_theme {
		return a.user_dark
	}
	return ap.color_scheme != .Light
}

build_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^App_State)(user_data)
	ui := &a.ui
	ap := sdlhost.system_appearance()
	dark := effective_dark(a, ap)
	controls.set_theme(ui, dark ? .Dark : .Light, high_contrast = ap.contrast == .High)

	size := CANVAS
	if vp, ok := sdlhost.current_viewport(); ok && vp.width >= 640 && vp.height >= 420 {
		size = vp
	}

	req_mat := sdlhost.window_material_requested()
	act_mat := sdlhost.window_material_active()
	is_trans := sdlhost.window_is_transparent()
	reduce := ap.reduce_transparency

	// Keep the sidebar region synchronized with the active material request.
	a.regions[0] = {
		id       = ID_SIDEBAR_BG,
		material = req_mat == .None ? .None : .Sidebar,
	}

	controls.ui_begin(ui, size)

	// --- Left material sidebar ---
	controls.material_panel(ui, ID_SIDEBAR_BG, {0, 0, SIDEBAR_W, size.height}, .Surface, role = "materials.sidebar", radius = 0)
	controls.label(ui, {id = ID_SIDEBAR_TITLE, role = "sidebar.title"}, {20, 22, SIDEBAR_W - 40, 28}, "Window Materials", .Title)
	controls.label(ui, {id = ID_SIDEBAR_SUB, role = "sidebar.subtitle"}, {20, 52, SIDEBAR_W - 40, 20}, "Native OS Backdrop Demo", .Small)

	nav_items := [3]struct {
		id:   dagda.Object_Id,
		role: string,
		text: string,
	}{
		{ID_NAV_OVERVIEW, "nav.overview", "Overview"},
		{ID_NAV_SIDEBAR,  "nav.sidebar",  "Sidebar Vibrancy"},
		{ID_NAV_FALLBACK, "nav.fallback", "Opaque Fallback"},
	}
	for item, idx in nav_items {
		y := f32(96 + idx * 42)
		variant: controls.Button_Variant = (a.selected_nav == idx) ? .Primary : .Quiet
		controls.button(ui, {id = item.id, role = item.role}, {16, y, SIDEBAR_W - 32, 34}, item.text, variant = variant)
	}

	sidebar_note := fmt.bprintf(
		a.sidebar_note_buf[:],
		"Sidebar: %s (%s)",
		dagda.window_material_name(a.regions[0].material),
		is_trans ? "live alpha" : "opaque",
	)
	controls.label(ui, {id = ID_SIDEBAR_NOTE, role = "sidebar.note"}, {20, size.height - 42, SIDEBAR_W - 40, 24}, sidebar_note, .Small)

	// --- Right main workspace ---
	mx := SIDEBAR_W + 24
	mw := size.width - mx - 24

	controls.label(ui, {id = ID_HEADER_TITLE, role = "materials.heading"}, {mx, 22, mw - 140, 28}, "Native Window Materials", .Title)
	controls.label(ui, {id = ID_HEADER_SUB, role = "materials.subheading"}, {mx, 52, mw - 140, 20}, "Mica, Acrylic, macOS NSVisualEffectView, and Linux compositor blur", .Muted)
	controls.button(ui, {id = ID_BTN_THEME, role = "materials.theme_toggle"}, {mx + mw - 124, 24, 124, 34}, dark ? "Light Theme" : "Dark Theme", variant = .Standard)

	// Material selector row
	btn_gap := f32(8)
	btn_w := (mw - btn_gap * f32(len(MATERIAL_OPTIONS) - 1)) / f32(len(MATERIAL_OPTIONS))
	for opt, idx in MATERIAL_OPTIONS {
		bx := mx + f32(idx) * (btn_w + btn_gap)
		variant: controls.Button_Variant = (req_mat == opt.mat) ? .Primary : .Standard
		controls.button(ui, {id = opt.id, role = opt.role}, {bx, 90, btn_w, 34}, opt.label, variant = variant)
	}

	// Live status card
	controls.material_panel(ui, ID_STATUS_CARD, {mx, 140, mw, 118}, .Raised, role = "materials.status_card")
	controls.label(ui, {id = ID_STATUS_HEAD, role = "status.heading"}, {mx + 16, 150, mw - 32, 22}, "Live Material & Accessibility State", .Small)

	l1 := fmt.bprintf(a.line1_buf[:], "Requested: %s  |  Active: %s  |  Transparent: %v",
		dagda.window_material_name(req_mat), dagda.window_material_name(act_mat), is_trans)
	l2 := fmt.bprintf(a.line2_buf[:], "Theme: %s  |  Contrast: %s  |  Reduce transparency: %v",
		dark ? "dark" : "light", dagda.contrast_mode_name(ap.contrast), reduce)
	fallback_reason := "live OS material active"
	if act_mat == .None {
		if req_mat == .None {
			fallback_reason = "opaque mode requested"
		} else if reduce {
			fallback_reason = "reduce_transparency enabled -> readable opaque fallback"
		} else {
			fallback_reason = "headless / unsupported driver -> readable opaque fallback"
		}
	}
	l3 := fmt.bprintf(a.line3_buf[:], "Mode: %s", fallback_reason)
	controls.label(ui, {id = ID_STATUS_LINE1, role = "status.material"}, {mx + 16, 178, mw - 32, 22}, l1, .Body)
	controls.label(ui, {id = ID_STATUS_LINE2, role = "status.appearance"}, {mx + 16, 202, mw - 32, 22}, l2, .Body)
	controls.label(ui, {id = ID_STATUS_LINE3, role = "status.mode"}, {mx + 16, 226, mw - 32, 22}, l3, .Muted)

	// Resolved surface token preview cards
	sheet_col := controls.material_surface_color(ui, .Sheet)
	surf_col := controls.material_surface_color(ui, .Surface)
	raise_col := controls.material_surface_color(ui, .Raised)

	card_gap := f32(12)
	card_w := (mw - card_gap * 2) / 3
	card_y := f32(274)
	card_h := f32(94)

	controls.material_panel(ui, ID_TOK_SHEET_BG, {mx, card_y, card_w, card_h}, .Sheet, role = "token.sheet")
	controls.label(ui, {id = ID_TOK_SHEET_T, role = "token.sheet.title"}, {mx + 14, card_y + 16, card_w - 28, 22}, "Sheet Token", .Body)
	ts := fmt.bprintf(a.tok_sheet_buf[:], "#%02X%02X%02X  alpha %d", sheet_col.r, sheet_col.g, sheet_col.b, sheet_col.a)
	controls.label(ui, {id = ID_TOK_SHEET_V, role = "token.sheet.value"}, {mx + 14, card_y + 46, card_w - 28, 22}, ts, .Small)

	x2 := mx + card_w + card_gap
	controls.material_panel(ui, ID_TOK_SURF_BG, {x2, card_y, card_w, card_h}, .Surface, role = "token.surface")
	controls.label(ui, {id = ID_TOK_SURF_T, role = "token.surface.title"}, {x2 + 14, card_y + 16, card_w - 28, 22}, "Surface (Sidebar)", .Body)
	tsu := fmt.bprintf(a.tok_surf_buf[:], "#%02X%02X%02X  alpha %d", surf_col.r, surf_col.g, surf_col.b, surf_col.a)
	controls.label(ui, {id = ID_TOK_SURF_V, role = "token.surface.value"}, {x2 + 14, card_y + 46, card_w - 28, 22}, tsu, .Small)

	x3 := x2 + card_w + card_gap
	controls.material_panel(ui, ID_TOK_RAISE_BG, {x3, card_y, card_w, card_h}, .Raised, role = "token.raised")
	controls.label(ui, {id = ID_TOK_RAISE_T, role = "token.raised.title"}, {x3 + 14, card_y + 16, card_w - 28, 22}, "Raised (Popover)", .Body)
	tr := fmt.bprintf(a.tok_raise_buf[:], "#%02X%02X%02X  alpha %d", raise_col.r, raise_col.g, raise_col.b, raise_col.a)
	controls.label(ui, {id = ID_TOK_RAISE_V, role = "token.raised.value"}, {x3 + 14, card_y + 46, card_w - 28, 22}, tr, .Small)

	// Platform mapping reference card
	controls.panel(ui, ID_MAP_CARD, {mx, 384, mw, 152}, role = "materials.platform_card")
	controls.label(ui, {id = ID_MAP_HEAD, role = "platform.heading"}, {mx + 16, 396, mw - 32, 22}, "Cross-Platform Native Backends", .Small)
	controls.label(ui, {id = ID_MAP_WIN, role = "platform.windows"}, {mx + 16, 424, mw - 32, 22}, "Windows 11: DWMWA_SYSTEMBACKDROP_TYPE (Mica / Mica Alt / Acrylic)", .Body)
	controls.label(ui, {id = ID_MAP_MAC, role = "platform.macos"}, {mx + 16, 450, mw - 32, 22}, "macOS: NSVisualEffectView behind SDL contentView (window + regions)", .Body)
	controls.label(ui, {id = ID_MAP_LINUX, role = "platform.linux"}, {mx + 16, 476, mw - 32, 22}, "Linux: Transparent Wayland/X11 surface + KWin / X11 blur hint", .Body)
	controls.label(ui, {id = ID_MAP_FALLBACK, role = "platform.fallback"}, {mx + 16, 502, mw - 32, 22}, "Headless / Reduce Transparency: deterministic opaque fallback (>= 4.5:1)", .Muted)

	return controls.ui_end(ui)
}

handle_action :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	a := (^App_State)(user_data)
	if action != .Activate {
		return false
	}
	switch id {
	case ID_BTN_THEME:
		ap := sdlhost.system_appearance()
		a.user_dark = !effective_dark(a, ap)
		a.has_user_theme = true
		return true
	case ID_NAV_OVERVIEW:
		a.selected_nav = 0
		return true
	case ID_NAV_SIDEBAR:
		a.selected_nav = 1
		return true
	case ID_NAV_FALLBACK:
		a.selected_nav = 2
		return true
	}
	for opt in MATERIAL_OPTIONS {
		if id == opt.id {
			a.requested_mat = opt.mat
			sdlhost.set_window_material(opt.mat)
			return true
		}
	}
	return false
}

handle_appearance :: proc(user_data: rawptr, ap: dagda.System_Appearance) {
	a := (^App_State)(user_data)
	// Follow external appearance/prefer switches when theme changes.
	a.has_user_theme = false
	_ = ap
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		os.exit(2)
	}

	state := new(App_State)
	defer free(state)
	state.requested_mat = .Mica
	if !controls.ui_init(&state.ui, .Dark) {
		os.exit(1)
	}
	defer controls.ui_destroy(&state.ui)

	app := sdlhost.App{
		title            = "Dagda Window Materials",
		width            = i32(CANVAS.width),
		height           = i32(CANVAS.height),
		user_data        = state,
		canvas           = build_canvas,
		handle           = handle_action,
		on_appearance    = handle_appearance,
		window_material  = .Mica,
		material_regions = state.regions[:],
	}
	controls.attach(&state.ui, &app)

	code := sdlhost.run(app, opts)
	if code != 0 {
		os.exit(code)
	}
}
