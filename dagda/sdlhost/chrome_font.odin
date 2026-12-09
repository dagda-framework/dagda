package sdlhost

import "core:math"
import sdl "vendor:sdl3"

// Chrome_Font sets the text of everything the host draws itself (#307): the
// menu bar, menus, context menus (including a field's spelling menu) and
// submenus, tooltips, the command palette, and dropdown and spelling lists.
//
//   size    logical points before the user's text scale; the host draws at
//           size * System_Appearance.text_scale. Give it the size of your
//           own control text so menus match your toolbar. 0 (the default)
//           keeps the host's original 15 points at every text scale.
//   family  a family name as in App.font_families or installed fonts; empty
//           (the default) is the host's UI font, which on a live Linux
//           desktop is the desktop's interface font (System_Appearance
//           ui_font_family).
//
// Row heights, padding, title and check columns, the submenu arrow and the
// mnemonic underline scale with the size, and the menu bar grows (never
// shrinks below its 32 points) when the text needs more room. With
// neither field set, every metric is the original constant and the host
// draws exactly as before.
Chrome_Font :: struct {
	size:   f32,
	family: string,
}

CHROME_FONT_MIN_PX :: f32(6)
CHROME_FONT_MAX_PX :: f32(96)

// chrome_font_px is the chrome text size in logical points.
@(private = "package")
chrome_font_px :: proc(h: ^Host) -> f32 {
	if h == nil {
		return MENU_FONT_PX
	}
	size := h.app.chrome_font.size
	if !(size > 0) || math.is_inf(size) {
		return MENU_FONT_PX
	}
	scale := f32(1)
	if h.appearance.initialized && h.appearance.current.text_scale > 0 {
		scale = h.appearance.current.text_scale
	}
	return clamp(size * scale, CHROME_FONT_MIN_PX, CHROME_FONT_MAX_PX)
}

// chrome_font_face is the Run_Face the chrome draws with: the UI font, or
// Chrome_Font.family when it resolves.
@(private = "package")
chrome_font_face :: proc(h: ^Host) -> Run_Face {
	if h == nil || len(h.app.chrome_font.family) == 0 {
		return {}
	}
	return {family = font_family_index(&h.font, h.app.chrome_font.family)}
}

// chrome_scale is the ratio of the chrome text size to the original 15.
@(private = "package")
chrome_scale :: proc(h: ^Host) -> f32 {
	return chrome_font_px(h) / MENU_FONT_PX
}

// chrome_metric scales one original metric: unchanged at ratio 1, else
// rounded to whole points so edges stay crisp.
@(private = "package")
chrome_metric :: proc(v, k: f32) -> f32 {
	if k == 1 {
		return v
	}
	return math.round(v * k)
}

// Menu_Metrics is every size the menu bar, popups and submenus lay out and
// draw with, for the app's Chrome_Font.
@(private = "package")
Menu_Metrics :: struct {
	font_px:      f32,
	face:         Run_Face,
	bar_h:        f32,
	title_pad_x:  f32,
	title_min_w:  f32,
	title_gap:    f32,
	title_y:      f32,
	title_h:      f32,
	item_h:       f32,
	popup_pad_y:  f32,
	popup_min_w:  f32,
	item_pad_x:   f32,
	shortcut_gap: f32,
	check_gutter: f32,
	check_x:      f32,
	check_w:      f32,
	check_h:      f32,
	arrow_col:    f32,
	arrow_w:      f32,
	arrow_h:      f32,
	overlap:      f32,
	sep_h:        f32,
}

@(private = "package")
menu_metrics :: proc(h: ^Host) -> Menu_Metrics {
	px := chrome_font_px(h)
	k := px / MENU_FONT_PX
	m := Menu_Metrics{
		font_px      = px,
		face         = chrome_font_face(h),
		bar_h        = max(MENU_BAR_HEIGHT, chrome_metric(MENU_BAR_HEIGHT, k)),
		title_pad_x  = chrome_metric(MENU_TITLE_PAD_X, k),
		title_min_w  = chrome_metric(MENU_TITLE_MIN_W, k),
		title_gap    = chrome_metric(MENU_TITLE_GAP, k),
		title_y      = MENU_TITLE_Y,
		title_h      = chrome_metric(MENU_TITLE_H, k),
		item_h       = chrome_metric(MENU_ITEM_HEIGHT, k),
		popup_pad_y  = chrome_metric(MENU_POPUP_PAD_Y, k),
		popup_min_w  = chrome_metric(MENU_POPUP_MIN_W, k),
		item_pad_x   = chrome_metric(MENU_ITEM_PAD_X, k),
		shortcut_gap = chrome_metric(MENU_SHORTCUT_GAP, k),
		check_gutter = chrome_metric(MENU_CHECK_GUTTER, k),
		check_x      = chrome_metric(MENU_CHECK_X, k),
		check_w      = chrome_metric(MENU_CHECK_W, k),
		check_h      = chrome_metric(MENU_CHECK_H, k),
		arrow_col    = chrome_metric(MENU_SUBMENU_ARROW_COL, k),
		arrow_w      = chrome_metric(MENU_SUBMENU_ARROW_W, k),
		arrow_h      = chrome_metric(MENU_SUBMENU_ARROW_H, k),
		overlap      = chrome_metric(MENU_SUBMENU_OVERLAP, k),
		sep_h        = chrome_metric(SPELL_MENU_SEPARATOR_H, k),
	}
	if k != 1 {
		// Titles are centred in the bar.
		m.title_y = math.floor((m.bar_h - m.title_h) * 0.5)
	}
	return m
}

// menu_bar_height is the menu bar's height in logical points for the active
// host: 32, or more when App.chrome_font asks for text larger than 15
// points. A visible bar overlays the top of the viewport by this much.
menu_bar_height :: proc() -> f32 {
	h := dispatch_host != nil ? dispatch_host : callback_host
	if h == nil {
		return MENU_BAR_HEIGHT
	}
	return menu_metrics(h).bar_h
}

// font_draw_text_face draws text with its top at y in a run face; with the
// zero face it is exactly font_draw_text.
@(private = "package")
font_draw_text_face :: proc(
	font: ^Font,
	renderer: ^sdl.Renderer,
	text: string,
	x, y: f32,
	px_height: f32,
	face: Run_Face,
	color: sdl.Color,
	scale_x: f32 = 1.0,
	scale_y: f32 = 1.0,
) -> f32 {
	if !font.loaded || len(text) == 0 {
		return 0
	}
	baseline := y + font_ascender_face(font, px_height, face)
	return font_draw_text_baseline_face(font, renderer, text, x, baseline, px_height, face, color, scale_x, scale_y)
}

// Popup_List_Metrics sizes the dropdown and spelling lists.
@(private = "package")
Popup_List_Metrics :: struct {
	font_px: f32,
	face:    Run_Face,
	row_h:   f32,
	pad_x:   f32,
	pad_y:   f32,
	sep_h:   f32,
}

@(private = "package")
popup_list_metrics :: proc(h: ^Host) -> Popup_List_Metrics {
	px := h != nil && h.app.chrome_font.size > 0 ? chrome_font_px(h) : CONTROL_POPUP_FONT_PX
	k := px / CONTROL_POPUP_FONT_PX
	return {
		font_px = px,
		face    = chrome_font_face(h),
		row_h   = chrome_metric(CONTROL_POPUP_ROW_H, k),
		pad_x   = chrome_metric(CONTROL_POPUP_PAD_X, k),
		pad_y   = chrome_metric(CONTROL_POPUP_PAD_Y, k),
		sep_h   = chrome_metric(SPELL_MENU_SEPARATOR_H, k),
	}
}
