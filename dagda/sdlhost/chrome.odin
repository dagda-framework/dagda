package sdlhost

import "dagda:dagda"
import sdl "vendor:sdl3"

// Chrome is every colour the host's own controls paint with (#238): the menu
// bar, menus and submenus, dropdown and colour picker triggers and popups,
// and toggle buttons. host_chrome resolves it at paint time, most specific
// first: App.palette's chrome_* and accent fields, then the palette fields
// they derive from, then the built-in set for the system's light or dark
// appearance. With no palette and a dark (or headless) appearance it is the
// legacy dark set exactly, so existing captures are unchanged.
//
// Colours an app chooses as data (colour picker swatches and values) are
// never themed; only the outlines and marks around them are.
Chrome :: struct {
	bar, bar_border:                      sdl.Color,
	title_open, title_text, title_open_text: sdl.Color,
	popup, popup_border:                  sdl.Color,
	text, highlight, highlight_text:      sdl.Color,
	shortcut, highlight_shortcut:         sdl.Color,
	inert_text:                           sdl.Color, // menu items and options that cannot be chosen
	context_outline:                      sdl.Color,

	// Dropdown and colour picker triggers, and the picker's OK/Cancel.
	control, control_hover, control_pressed: sdl.Color,
	control_border, control_open_border:     sdl.Color,
	control_text, chevron:                   sdl.Color,
	inert_control, inert_border:             sdl.Color, // a disabled button or trigger without disabled_* colours (#243)
	selected_mark:                           sdl.Color,

	// Colour picker popup.
	swatch_border, swatch_selected, swatch_highlight: sdl.Color,
	field_bg, field_focus, no_value:                  sdl.Color,

	// Toggle buttons: Off, On, Mixed.
	toggle: [dagda.Toggle_State]Chrome_Toggle,

	// Scrollbars (#340).
	scrollbar_track, scrollbar_thumb, scrollbar_thumb_active: sdl.Color,
}

Chrome_Toggle :: struct {
	fill, hover, pressed, border, text, bar: sdl.Color,
}

// CHROME_DARK is the host's original dark chrome, unchanged.
CHROME_DARK :: Chrome{
	bar                 = MENU_BAR_BG,
	bar_border          = MENU_BAR_BORDER,
	title_open          = MENU_TITLE_OPEN_BG,
	title_text          = MENU_TITLE_TEXT,
	title_open_text     = MENU_TITLE_TEXT,
	popup               = MENU_POPUP_BG,
	popup_border        = MENU_POPUP_BORDER,
	text                = MENU_ITEM_ENABLED_TEXT,
	highlight           = MENU_ITEM_HIGHLIGHT_BG,
	highlight_text      = MENU_ITEM_ENABLED_TEXT,
	shortcut            = MENU_ITEM_SHORTCUT_TEXT,
	highlight_shortcut  = MENU_ITEM_HIGHLIGHT_SHORTCUT_TEXT,
	inert_text          = MENU_ITEM_DISABLED_TEXT,
	context_outline     = MENU_CONTEXT_OUTLINE,
	control             = {42, 49, 64, 255},
	control_hover       = {52, 60, 78, 255},
	control_pressed     = {52, 60, 78, 255},
	control_border      = {86, 98, 122, 255},
	control_open_border = {118, 176, 255, 255},
	control_text        = {236, 240, 248, 255},
	chevron             = DROPDOWN_CHEVRON_COLOR,
	inert_control       = {40, 44, 54, 255},
	inert_border        = {70, 78, 94, 255},
	selected_mark       = DROPDOWN_SELECTED_MARK,
	swatch_border       = COLOR_SWATCH_BORDER,
	swatch_selected     = COLOR_SWATCH_SELECTED,
	swatch_highlight    = COLOR_SWATCH_HIGHLIGHT,
	field_bg            = COLOR_FIELD_BG,
	field_focus         = COLOR_FIELD_FOCUS,
	no_value            = {120, 128, 146, 255},
	toggle = {
		.Off   = {fill = {42, 49, 64, 255}, hover = {52, 60, 78, 255}, pressed = {34, 40, 54, 255}, border = {86, 98, 122, 255}, text = {224, 230, 240, 255}, bar = {146, 224, 255, 255}},
		.On    = {fill = {38, 118, 168, 255}, hover = {48, 134, 186, 255}, pressed = {30, 96, 138, 255}, border = {126, 212, 255, 255}, text = {248, 252, 255, 255}, bar = {146, 224, 255, 255}},
		.Mixed = {fill = {78, 66, 118, 255}, hover = {92, 78, 136, 255}, pressed = {64, 54, 98, 255}, border = {196, 170, 255, 255}, text = {246, 242, 255, 255}, bar = {222, 200, 255, 255}},
	},
	scrollbar_track        = {24, 28, 36, 200},
	scrollbar_thumb        = {102, 118, 148, 225},
	scrollbar_thumb_active = {148, 176, 224, 255},
}

// CHROME_LIGHT matches the host's light appearance (window {244,246,250},
// white surfaces, {20,24,32} text).
CHROME_LIGHT :: Chrome{
	bar                 = {250, 251, 253, 255},
	bar_border          = {206, 212, 222, 255},
	title_open          = {214, 228, 252, 255},
	title_text          = {20, 24, 32, 255},
	title_open_text     = {16, 36, 84, 255},
	popup               = {255, 255, 255, 255},
	popup_border        = {178, 186, 200, 255},
	text                = {20, 24, 32, 255},
	highlight           = {214, 228, 252, 255},
	highlight_text      = {16, 36, 84, 255},
	shortcut            = {96, 104, 120, 255},
	highlight_shortcut  = {52, 70, 112, 255},
	inert_text          = {154, 160, 172, 255},
	context_outline     = {124, 92, 214, 255},
	control             = {255, 255, 255, 255},
	control_hover       = {238, 241, 246, 255},
	control_pressed     = {226, 231, 238, 255},
	control_border      = {178, 186, 200, 255},
	control_open_border = {37, 99, 235, 255},
	control_text        = {20, 24, 32, 255},
	chevron             = {64, 72, 88, 255},
	inert_control       = {242, 244, 247, 255},
	inert_border        = {214, 219, 227, 255},
	selected_mark       = {37, 99, 235, 255},
	swatch_border       = {150, 158, 172, 255},
	swatch_selected     = {37, 99, 235, 255},
	swatch_highlight    = {20, 24, 32, 255},
	field_bg            = {244, 246, 250, 255},
	field_focus         = {37, 99, 235, 255},
	no_value            = {154, 160, 172, 255},
	toggle = {
		.Off   = {fill = {255, 255, 255, 255}, hover = {238, 241, 246, 255}, pressed = {226, 231, 238, 255}, border = {178, 186, 200, 255}, text = {20, 24, 32, 255}, bar = {37, 99, 235, 255}},
		.On    = {fill = {214, 228, 252, 255}, hover = {200, 218, 250, 255}, pressed = {186, 207, 246, 255}, border = {37, 99, 235, 255}, text = {16, 36, 84, 255}, bar = {37, 99, 235, 255}},
		.Mixed = {fill = {234, 228, 251, 255}, hover = {224, 216, 248, 255}, pressed = {212, 202, 244, 255}, border = {124, 92, 214, 255}, text = {44, 28, 96, 255}, bar = {124, 92, 214, 255}},
	},
	scrollbar_track        = {234, 237, 242, 255},
	scrollbar_thumb        = {178, 186, 200, 255},
	scrollbar_thumb_active = {118, 130, 150, 255},
}

// chrome_for_appearance is the built-in set for the host's current system
// appearance: light (with darker outlines and text at high contrast) or the
// legacy dark set.
@(private = "package")
chrome_for_appearance :: proc(h: ^Host) -> Chrome {
	if h == nil || !h.appearance.initialized || h.appearance.current.color_scheme != .Light {
		return CHROME_DARK
	}
	c := CHROME_LIGHT
	if h.appearance.current.contrast == .High {
		ink := sdl.Color{0, 0, 0, 255}
		edge := sdl.Color{24, 28, 36, 255}
		c.bar_border, c.popup_border, c.control_border, c.swatch_border = edge, edge, edge, edge
		c.text, c.title_text, c.control_text, c.chevron = ink, ink, ink, ink
		c.shortcut, c.inert_text, c.no_value = {64, 70, 82, 255}, {96, 102, 114, 255}, {96, 102, 114, 255}
		c.highlight_text, c.title_open_text = ink, ink
		c.toggle[.Off].border, c.toggle[.Off].text = edge, ink
		c.toggle[.On].text, c.toggle[.Mixed].text = ink, ink
		c.scrollbar_track = {230, 233, 240, 255}
		c.scrollbar_thumb = {96, 102, 114, 255}
		c.scrollbar_thumb_active = edge
	}
	return c
}

// host_chrome resolves the chrome colours for this frame (see Chrome).
// An app that opts in with App.follow_desktop_palette gets the desktop
// palette (#308) laid under its explicit App.palette colours, so menu,
// dialog, colour picker and toggle colours follow the desktop while
// explicit app styles still win. Apps that do not opt in resolve exactly
// as before.
@(private = "package")
host_chrome :: proc(h: ^Host) -> Chrome {
	if h != nil && h.paint_memo.active && h.paint_memo.has_chrome {
		return h.paint_memo.chrome
	}
	c := host_chrome_uncached(h)
	if h != nil && h.paint_memo.active {
		h.paint_memo.chrome, h.paint_memo.has_chrome = c, true
	}
	return c
}

@(private = "file")
host_chrome_uncached :: proc(h: ^Host) -> Chrome {
	c := chrome_for_appearance(h)
	if h != nil && h.app.follow_desktop_palette {
		if palette, has := h.appearance.current.desktop_palette.?; has {
			chrome_apply_palette(&c, desktop_palette_as_chrome_palette(palette))
		}
	}
	if h != nil && h.app.palette != nil {
		chrome_apply_palette(&c, h.app.palette^)
	}
	return c
}

// desktop_palette_as_chrome_palette maps the semantic desktop palette
// (#308) onto the Palette fields host chrome derives from. Its text
// colour was contrast-fixed when the palette was built.
@(private = "package")
desktop_palette_as_chrome_palette :: proc(p: dagda.Desktop_Palette) -> dagda.Palette {
	fixed := dagda.desktop_palette_fix_contrast(p)
	// Text on the hover/highlight row is fixed against that row alone.
	highlight_text := dagda.desktop_palette_fix_contrast({
		window = fixed.hover, pane = fixed.hover, hover = fixed.hover, text = fixed.text,
	}).text
	return dagda.Palette{
		background     = fixed.window,
		letterbox      = fixed.window,
		sheet          = fixed.window,
		label_text     = fixed.text,
		label_fill     = fixed.pane,
		label_border   = fixed.border,
		button_fill    = fixed.pane,
		button_hover   = fixed.hover,
		button_pressed = fixed.selection,
		button_border  = fixed.border,
		button_text    = fixed.text,
		focus_ring     = fixed.accent,
		field_text         = fixed.text,
		field_background   = fixed.pane,
		field_selection    = fixed.selection,
		field_focus_border = fixed.accent,
		chrome_bar            = fixed.window,
		chrome_surface        = fixed.pane,
		chrome_border         = fixed.border,
		chrome_text           = fixed.text,
		chrome_highlight      = fixed.hover,
		chrome_highlight_text = highlight_text,
		accent                = fixed.accent,
	}
}

// chrome_mix blends a toward b by t (0 keeps a), alpha from a.
@(private = "package")
chrome_mix :: proc(a, b: sdl.Color, t: f32) -> sdl.Color {
	m :: proc(x, y: u8, t: f32) -> u8 {
		return u8(clamp(f32(x) + (f32(y) - f32(x)) * t + 0.5, 0, 255))
	}
	return {m(a.r, b.r, t), m(a.g, b.g, t), m(a.b, b.b, t), a.a}
}

// chrome_apply_palette lays the colours an app's palette sets over c. Only
// fields the app sets count: a nil field keeps the appearance default, so a
// palette that themes only the window background leaves menus alone.
@(private = "package")
chrome_apply_palette :: proc(c: ^Chrome, p: dagda.Palette) {
	first :: proc(options: ..Maybe(dagda.Color)) -> (sdl.Color, bool) {
		for o in options {
			if v, ok := o.?; ok {
				return to_sdl_color(v), true
			}
		}
		return {}, false
	}
	surface, has_surface := first(p.chrome_surface, p.label_fill)
	text, has_text := first(p.chrome_text, p.label_text)
	if has_surface {
		c.popup = surface
		c.bar = surface
		c.field_bg = chrome_mix(surface, c.text, 0.04)
	}
	if bar, ok := first(p.chrome_bar); ok {
		c.bar = bar
	}
	if field, ok := first(p.field_background); ok {
		c.field_bg = field
	}
	if has_text {
		c.text, c.title_text, c.highlight_text, c.title_open_text = text, text, text, text
		c.swatch_highlight = text
	}
	if has_surface || has_text {
		c.shortcut = chrome_mix(c.text, c.popup, 0.42)
		c.inert_text = chrome_mix(c.text, c.popup, 0.6)
		c.no_value = c.inert_text
	}
	// A border whose alpha is 0 is resolved as given; every chrome border
	// draw site skips it (chrome_border_drawn).
	if border, ok := first(p.chrome_border, p.label_border); ok {
		c.bar_border, c.popup_border, c.swatch_border = border, border, border
	}
	if hi, ok := first(p.chrome_highlight, p.field_selection); ok {
		c.highlight, c.title_open = hi, hi
	}
	if hi_text, ok := first(p.chrome_highlight_text); ok {
		c.highlight_text, c.title_open_text = hi_text, hi_text
	}
	if has_text || p.chrome_highlight_text != nil {
		c.highlight_shortcut = chrome_mix(c.highlight_text, c.highlight, 0.25)
	}
	if accent, ok := first(p.accent, p.field_focus_border, p.focus_ring); ok {
		c.control_open_border, c.selected_mark, c.swatch_selected, c.context_outline = accent, accent, accent, accent
		c.field_focus = accent
	}
	if focus, ok := first(p.focus_ring); ok {
		c.field_focus = focus
	}

	// Triggers and Off toggles: the palette's button colours.
	if fill, ok := first(p.button_fill); ok {
		c.control = fill
		c.control_hover, c.control_pressed = fill, fill
		c.inert_control = chrome_mix(fill, c.popup, 0.5)
	}
	if hover, ok := first(p.button_hover); ok {
		c.control_hover, c.control_pressed = hover, hover
	}
	if pressed, ok := first(p.button_pressed); ok {
		c.control_pressed = pressed
	}
	if border, ok := first(p.button_border); ok {
		c.control_border = border
		c.inert_border = chrome_mix(border, c.popup, 0.5)
	}
	if bt, ok := first(p.button_text); ok {
		c.control_text, c.chevron = bt, bt
	}
	toggles_changed := false
	if p.button_fill != nil || p.button_hover != nil || p.button_pressed != nil || p.button_border != nil || p.button_text != nil {
		toggles_changed = true
		c.toggle[.Off] = {
			fill = c.control, hover = c.control_hover, pressed = c.control_pressed,
			border = c.control_border, text = c.control_text, bar = c.toggle[.Off].bar,
		}
	}

	// On: the highlight with an accent edge and bar. Mixed: halfway between
	// Off and On, with the same accent (its half-width bar tells it apart).
	if p.chrome_highlight != nil || p.field_selection != nil || p.chrome_highlight_text != nil || has_text {
		toggles_changed = true
		on := c.toggle[.On]
		on.fill = c.highlight
		on.hover = chrome_mix(c.highlight, c.highlight_text, 0.08)
		on.pressed = chrome_mix(c.highlight, c.highlight_text, 0.16)
		on.text = c.highlight_text
		c.toggle[.On] = on
	}
	off, on := c.toggle[.Off], c.toggle[.On]
	if accent, ok := first(p.accent, p.field_focus_border, p.focus_ring); ok {
		c.toggle[.On].border, c.toggle[.On].bar = accent, accent
		c.toggle[.Mixed].border, c.toggle[.Mixed].bar = accent, accent
	}
	if toggles_changed {
		mixed := c.toggle[.Mixed]
		mixed.fill = chrome_mix(off.fill, on.fill, 0.5)
		mixed.hover = chrome_mix(off.hover, on.hover, 0.5)
		mixed.pressed = chrome_mix(off.pressed, on.pressed, 0.5)
		mixed.text = on.text
		c.toggle[.Mixed] = mixed
	}

	// Scrollbars (#340): explicit scrollbar_* fields win; otherwise derive from
	// the palette's sunken/surface, border, and accent colours when set.
	if trk, ok := first(p.scrollbar_track); ok {
		c.scrollbar_track = trk
	} else if fbg, ok := first(p.field_background); ok {
		c.scrollbar_track = fbg
	} else if has_surface {
		c.scrollbar_track = chrome_mix(surface, c.text, 0.06)
	}
	if thm, ok := first(p.scrollbar_thumb); ok {
		c.scrollbar_thumb = thm
	} else if bdr, ok := first(p.chrome_border, p.label_border, p.button_border); ok {
		c.scrollbar_thumb = chrome_mix(bdr, c.text, 0.25)
	} else if has_surface || has_text {
		c.scrollbar_thumb = chrome_mix(c.popup, c.text, 0.35)
	}
	if act, ok := first(p.scrollbar_thumb_active); ok {
		c.scrollbar_thumb_active = act
	} else if accent, ok := first(p.accent, p.field_focus_border, p.focus_ring); ok {
		c.scrollbar_thumb_active = accent
	} else if p.scrollbar_thumb != nil || p.chrome_border != nil || p.label_border != nil || p.button_border != nil || has_surface || has_text {
		c.scrollbar_thumb_active = chrome_mix(c.scrollbar_thumb, c.text, 0.30)
	}
}

// chrome_border_drawn reports whether a resolved chrome border colour
// (bar_border, popup_border, swatch_border) is drawn: a border whose alpha
// is 0 is not, the same rule as Button_Style.border. The renderer draws
// these outlines with blending off (SDL's default draw blend mode), so an
// alpha-0 colour would otherwise land as its opaque RGB; skipping it at the
// draw site keeps every other colour's pixels exactly as before.
chrome_border_drawn :: proc(c: sdl.Color) -> bool {
	return c.a != 0
}
