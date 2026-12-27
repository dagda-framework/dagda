#+test
package sdlhost

import "core:encoding/json"
import "core:math"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// #238: host chrome (menu bar, menus and submenus, dropdown and colour picker
// triggers and popups, toggle buttons) paints with the theme: the legacy dark
// set, the light set for a light system appearance, and an app palette.
// Every check reads pixels from the real host render.

@(private = "file") CT_SIZE :: dagda.Object_Id(1)
@(private = "file") CT_FONT :: dagda.Object_Id(2)
@(private = "file") CT_PICK :: dagda.Object_Id(3)
@(private = "file") CT_OFF :: dagda.Object_Id(4)
@(private = "file") CT_ON :: dagda.Object_Id(5)
@(private = "file") CT_MIXED :: dagda.Object_Id(6)
@(private = "file") CT_PLAIN_DD :: dagda.Object_Id(7)
@(private = "file") CT_PLAIN_PICK :: dagda.Object_Id(8)
@(private = "file") CT_OPT :: dagda.Object_Id(100)
@(private = "file") CT_FONT_OPT :: dagda.Object_Id(110)
@(private = "file") CT_SW :: dagda.Object_Id(200)
@(private = "file") CT_ALIGN :: dagda.Object_Id(300)
@(private = "file") CT_BOLD :: dagda.Object_Id(301)
@(private = "file") CT_GONE :: dagda.Object_Id(302)
@(private = "file") CT_LEFT :: dagda.Object_Id(310)
@(private = "file") CT_CENTER :: dagda.Object_Id(311)

@(private = "file") CT_RED :: dagda.Color{255, 0, 0, 255}
@(private = "file") CT_BLUE :: dagda.Color{0, 0, 255, 255}
@(private = "file") CT_STYLE_FILL :: dagda.Color{200, 60, 40, 255}
@(private = "file") CT_STYLE_HOVER :: dagda.Color{220, 90, 60, 255}

// A custom palette that sets every chrome field (a sepia theme).
@(private = "file")
CT_CUSTOM :: dagda.Palette{
	button_fill           = dagda.Color{236, 224, 200, 255},
	button_hover          = dagda.Color{226, 210, 180, 255},
	button_pressed        = dagda.Color{214, 196, 160, 255},
	button_border         = dagda.Color{150, 120, 80, 255},
	button_text           = dagda.Color{60, 40, 20, 255},
	chrome_bar            = dagda.Color{240, 230, 210, 255},
	chrome_surface        = dagda.Color{250, 244, 230, 255},
	chrome_border         = dagda.Color{170, 140, 100, 255},
	chrome_text           = dagda.Color{50, 34, 18, 255},
	chrome_highlight      = dagda.Color{200, 160, 90, 255},
	chrome_highlight_text = dagda.Color{30, 20, 10, 255},
	accent                = dagda.Color{160, 80, 20, 255},
}

// A palette from before #238: no chrome fields, so chrome derives from the
// label, field and focus colours.
@(private = "file")
CT_DERIVED :: dagda.Palette{
	label_fill         = dagda.Color{232, 244, 236, 255},
	label_border       = dagda.Color{120, 160, 130, 255},
	label_text         = dagda.Color{16, 48, 28, 255},
	field_selection    = dagda.Color{170, 220, 186, 255},
	field_focus_border = dagda.Color{20, 140, 60, 255},
}

@(private = "file")
CT_App :: struct {
	elements:  [8]dagda.Canvas_Element,
	options:   [3]dagda.Dropdown_Option,
	font_opts: [2]dagda.Dropdown_Option,
	dropdowns: [3]dagda.Dropdown,
	swatches:  [2]dagda.Color_Swatch,
	pickers:   [2]dagda.Color_Picker,
	toggles:   [3]dagda.Toggle_Button,
	styles:    [2]dagda.Button_Style_Entry,
	format:    [3]Menu_Item,
	align:     [2]Menu_Item,
	menus:     [1]Menu,
	submenus:  [1]Submenu,
	palette:   dagda.Palette,
}

@(private = "file")
ct_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^CT_App)(user_data)
	a.elements = {
		{info = {id = CT_SIZE, role = "tb.size"}, kind = .Button, text = "14", bounds = {20, 20, 120, 32}},
		// Narrow and styled: 12-point text, 6-point inset.
		{info = {id = CT_FONT, role = "tb.font"}, kind = .Button, text = "Helvetica Neue", bounds = {160, 20, 70, 32}},
		{info = {id = CT_PICK, role = "tb.fill"}, kind = .Button, text = "Fill colour", bounds = {250, 20, 70, 32}},
		{info = {id = CT_OFF, role = "tb.italic"}, kind = .Button, text = "I", bounds = {20, 80, 80, 32}},
		{info = {id = CT_ON, role = "tb.bold"}, kind = .Button, text = "B", bounds = {110, 80, 80, 32}},
		{info = {id = CT_MIXED, role = "tb.under"}, kind = .Button, text = "U", bounds = {200, 80, 80, 32}},
		{info = {id = CT_PLAIN_DD, role = "tb.plain"}, kind = .Button, text = "Helvetica Neue", bounds = {340, 20, 70, 32}},
		{info = {id = CT_PLAIN_PICK, role = "tb.line"}, kind = .Button, text = "Line colour", bounds = {420, 20, 70, 32}},
	}
	return {size = {width = 640, height = 360}, elements = a.elements[:]}
}

@(private = "file")
ct_choose :: proc(user_data: rawptr, choice: Dropdown_Choice) -> Dropdown_Result {
	return .Accepted
}

@(private = "file")
ct_color :: proc(user_data: rawptr, ev: Color_Event) -> Color_Result {
	return .Accepted
}

@(private = "file")
ct_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	return true
}

@(private = "file")
Ct_Theme :: enum {
	Dark,
	Light,
	Custom,
	Derived,
}

@(private = "file")
ct_setup :: proc(t: ^testing.T, h: ^Host, a: ^CT_App, theme: Ct_Theme, renderer: ^sdl.Renderer) -> (ok: bool) {
	a.options = {{info = {id = CT_OPT, role = "size.12"}, text = "12"}, {info = {id = CT_OPT + 1, role = "size.14"}, text = "14"}, {info = {id = CT_OPT + 2, role = "size.18"}, text = "18"}}
	a.font_opts = {{info = {id = CT_FONT_OPT, role = "font.a"}, text = "Helvetica Neue"}, {info = {id = CT_FONT_OPT + 1, role = "font.b"}, text = "Georgia"}}
	a.dropdowns = {
		{id = CT_SIZE, kind = .List, options = a.options[:], selected = CT_OPT + 1},
		{id = CT_FONT, kind = .List, options = a.font_opts[:], selected = CT_FONT_OPT},
		{id = CT_PLAIN_DD, kind = .List, options = a.font_opts[:], selected = CT_FONT_OPT},
	}
	a.swatches = {{info = {id = CT_SW, role = "fill.red"}, color = CT_RED, name = "Red"}, {info = {id = CT_SW + 1, role = "fill.blue"}, color = CT_BLUE, name = "Blue"}}
	a.pickers = {
		{id = CT_PICK, kind = .Palette, swatches = a.swatches[:], value = CT_RED},
		{id = CT_PLAIN_PICK, kind = .Palette, swatches = a.swatches[:], value = CT_BLUE},
	}
	a.toggles = {{id = CT_OFF, state = .Off}, {id = CT_ON, state = .On}, {id = CT_MIXED, state = .Mixed}}
	a.styles = {
		{id = CT_FONT, style = {fill = CT_STYLE_FILL, hover = CT_STYLE_HOVER, corner_radius = 4, font_size = 12, inset = 6}},
		{id = CT_PICK, style = {font_size = 12, inset = 6}},
	}
	a.align = {{{id = CT_LEFT, role = "align.left"}, "Left", true}, {{id = CT_CENTER, role = "align.center"}, "Center", true}}
	a.format = {{{id = CT_ALIGN, role = "format.align"}, "Align", true}, {{id = CT_BOLD, role = "format.bold"}, "Bold", true}, {{id = CT_GONE, role = "format.gone"}, "Gone", false}}
	a.menus = {{text = "Format", items = a.format[:]}}
	a.submenus = {{item_id = CT_ALIGN, items = a.align[:]}}
	h^ = Host{
		app = App{
			title = "Chrome", width = 640, height = 400, user_data = a,
			canvas = ct_canvas, handle = ct_handle,
			dropdowns = a.dropdowns[:], on_dropdown = ct_choose,
			color_pickers = a.pickers[:], on_color = ct_color,
			toggle_buttons = a.toggles[:], button_styles = a.styles[:],
			menus = a.menus[:], submenus = a.submenus[:],
		},
		viewport = {width = 640, height = 400},
		renderer = renderer,
	}
	h.menu.highlighted = -1
	switch theme {
	case .Dark:
	case .Light:
		h.appearance.initialized = true
		h.appearance.current = dagda.appearance_default()
		h.appearance.current.color_scheme = .Light
	case .Custom:
		a.palette = CT_CUSTOM
		h.app.palette = &a.palette
	case .Derived:
		a.palette = CT_DERIVED
		h.app.palette = &a.palette
	}
	if !testing.expect(t, font_init(&h.font)) { return false }
	if !testing.expect(t, host_rebuild_frame(h)) { return false }
	return true
}

@(private = "file")
ct_destroy :: proc(h: ^Host) {
	text_edit_destroy(&h.text_edit)
	dagda.frame_destroy(&h.driver_frame)
	dagda.frame_destroy(&h.frame)
	font_destroy_textures(&h.font)
	font_destroy(&h.font)
	delete(h.tooltips)
	delete(h.toggle_buttons)
	delete(h.button_styles)
	delete(h.label_styles)
	delete(h.styled_texts)
	delete(h.styled_text_spans)
	delete(h.styled_text_aligns)
	delete(h.dropdown_entries)
	delete(h.dropdown_options)
	delete(h.color_entries)
	delete(h.color_swatches)
	delete(h.driver_menu_checks)
	delete(h.driver_menu_tree)
	delete(h.menu_walk_levels)
	menu_submenu_index_destroy(&h.submenu_index)
	delete(h.rotations)
	delete(h.text_families)
}

@(private = "file")
ct_key :: proc(h: ^Host, key: sdl.Keycode) {
	for type in ([?]sdl.EventType{.KEY_DOWN, .KEY_UP}) {
		ev: sdl.Event
		ev.type = type
		ev.key.key = key
		if rebuild, _, _ := host_dispatch_key_event(h, &ev); rebuild {
			_ = host_rebuild_frame(h)
		}
	}
}

@(private = "file")
ct_move :: proc(h: ^Host, p: dagda.Point) {
	ev: sdl.Event
	ev.type = .MOUSE_MOTION
	ev.motion.x, ev.motion.y = p.x, p.y
	_ = host_dispatch_mouse_event(h, &ev)
}

@(private = "file")
ct_px :: proc(s: ^sdl.Surface, x, y: f32) -> sdl.Color {
	p := ([^]u8)(s.pixels)[i32(y) * s.pitch + i32(x) * 4:]
	return {p[0], p[1], p[2], p[3]}
}

@(private = "file")
ct_bounds :: proc(h: ^Host, id: dagda.Object_Id) -> dagda.Rect {
	el, _ := dagda.find(h.frame, id)
	return el.bounds
}

@(private = "file")
ct_lum :: proc(c: sdl.Color) -> int {
	return int(c.r) * 3 + int(c.g) * 6 + int(c.b)
}

// The built-in sets resolve per appearance, and a palette's chrome fields
// (or, without them, the label/field colours they derive from) win.
@(test)
test_chrome_resolves_per_theme :: proc(t: ^testing.T) {
	h: Host
	testing.expect_value(t, host_chrome(&h), CHROME_DARK)
	testing.expect_value(t, host_chrome(&h).bar, MENU_BAR_BG)
	h.appearance.initialized = true
	h.appearance.current = dagda.appearance_default()
	h.appearance.current.color_scheme = .Dark
	testing.expect_value(t, host_chrome(&h), CHROME_DARK)
	h.appearance.current.color_scheme = .Light
	testing.expect_value(t, host_chrome(&h), CHROME_LIGHT)
	h.appearance.current.contrast = .High
	hc := host_chrome(&h)
	testing.expect_value(t, hc.text, sdl.Color{0, 0, 0, 255})
	testing.expect(t, ct_lum(hc.popup_border) < ct_lum(CHROME_LIGHT.popup_border))

	// A palette that only themes the window leaves chrome to the appearance.
	only_bg := dagda.Palette{background = dagda.Color{1, 2, 3, 255}}
	h.appearance.current.contrast = .Normal
	h.app.palette = &only_bg
	testing.expect_value(t, host_chrome(&h), CHROME_LIGHT)

	custom := CT_CUSTOM
	h.app.palette = &custom
	c := host_chrome(&h)
	testing.expect_value(t, c.bar, sdl.Color{240, 230, 210, 255})
	testing.expect_value(t, c.popup, sdl.Color{250, 244, 230, 255})
	testing.expect_value(t, c.popup_border, sdl.Color{170, 140, 100, 255})
	testing.expect_value(t, c.text, sdl.Color{50, 34, 18, 255})
	testing.expect_value(t, c.highlight, sdl.Color{200, 160, 90, 255})
	testing.expect_value(t, c.highlight_text, sdl.Color{30, 20, 10, 255})
	testing.expect_value(t, c.selected_mark, sdl.Color{160, 80, 20, 255})
	testing.expect_value(t, c.control, sdl.Color{236, 224, 200, 255})
	testing.expect_value(t, c.toggle[.Off].fill, sdl.Color{236, 224, 200, 255})
	testing.expect_value(t, c.toggle[.On].fill, sdl.Color{200, 160, 90, 255})
	testing.expect_value(t, c.toggle[.On].bar, sdl.Color{160, 80, 20, 255})
	testing.expect(t, c.toggle[.Mixed].fill != c.toggle[.On].fill && c.toggle[.Mixed].fill != c.toggle[.Off].fill)

	derived := CT_DERIVED
	h.app.palette = &derived
	d := host_chrome(&h)
	testing.expect_value(t, d.popup, sdl.Color{232, 244, 236, 255})
	testing.expect_value(t, d.bar, sdl.Color{232, 244, 236, 255})
	testing.expect_value(t, d.popup_border, sdl.Color{120, 160, 130, 255})
	testing.expect_value(t, d.text, sdl.Color{16, 48, 28, 255})
	testing.expect_value(t, d.highlight, sdl.Color{170, 220, 186, 255})
	testing.expect_value(t, d.selected_mark, sdl.Color{20, 140, 60, 255})
}

// Each theme paints the real controls: the menu bar, toggles in each state
// (with hover), dropdown triggers (one styled), an open list, an open colour
// picker whose swatches keep the app's colours, and a menu with its submenu.
@(test)
test_chrome_paints_every_control_per_theme :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	for theme in Ct_Theme {
		surface := sdl.CreateSurface(640, 400, .RGBA32)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		r := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, r != nil) { return }
		defer sdl.DestroyRenderer(r)
		a: CT_App
		h: Host
		ok := ct_setup(t, &h, &a, theme, r)
		defer ct_destroy(&h)
		if !ok { return }
		ch := host_chrome(&h)
		switch theme {
		case .Dark:    testing.expect_value(t, ch, CHROME_DARK)
		case .Light:   testing.expect_value(t, ch, CHROME_LIGHT)
		case .Custom:  testing.expect_value(t, ch.popup, sdl.Color{250, 244, 230, 255})
		case .Derived: testing.expect_value(t, ch.popup, sdl.Color{232, 244, 236, 255})
		}
		// Light chrome reads dark on light; the dark set light on dark.
		if theme == .Dark {
			testing.expect(t, ct_lum(ch.text) > ct_lum(ch.popup) + 1000)
		} else {
			testing.expect(t, ct_lum(ch.text) + 1000 < ct_lum(ch.popup))
		}

		// Closed: bar, toggles, triggers, the picker's value bar.
		testing.expect(t, host_render(&h))
		testing.expectf(t, ct_px(surface, 636, 4) == ch.bar, "%v: menu bar %v, want %v", theme, ct_px(surface, 636, 4), ch.bar)
		fills: [3]sdl.Color
		for id, i in ([?]dagda.Object_Id{CT_OFF, CT_ON, CT_MIXED}) {
			b := ct_bounds(&h, id)
			state := dagda.Toggle_State(i)
			fills[i] = ct_px(surface, b.x + 4, b.y + 4)
			testing.expectf(t, fills[i] == ch.toggle[state].fill, "%v: %v toggle %v, want %v", theme, state, fills[i], ch.toggle[state].fill)
			testing.expectf(t, ct_px(surface, b.x, b.y + b.height * 0.5) == ch.toggle[state].border, "%v: %v toggle border", theme, state)
		}
		testing.expectf(t, fills[0] != fills[1] && fills[1] != fills[2] && fills[0] != fills[2], "%v: toggle states look alike: %v", theme, fills)
		on := ct_bounds(&h, CT_ON)
		testing.expect_value(t, ct_px(surface, on.x + 4, on.y + on.height - 3), ch.toggle[.On].bar)
		size := ct_bounds(&h, CT_SIZE)
		testing.expectf(t, ct_px(surface, size.x + 4, size.y + 4) == ch.control, "%v: dropdown trigger %v, want %v", theme, ct_px(surface, size.x + 4, size.y + 4), ch.control)
		testing.expect_value(t, ct_px(surface, size.x, size.y + size.height * 0.5), ch.control_border)
		font := ct_bounds(&h, CT_FONT)
		testing.expect_value(t, ct_px(surface, font.x + 8, font.y + 4), sdl.Color{200, 60, 40, 255})
		pick := ct_bounds(&h, CT_PICK)
		testing.expect_value(t, ct_px(surface, pick.x + 10, pick.y + pick.height - 7), sdl.Color{255, 0, 0, 255})

		// Hover: an On toggle and the styled trigger take their hover colours.
		ct_move(&h, {on.x + 4, on.y + 4})
		testing.expect(t, host_render(&h))
		testing.expect_value(t, ct_px(surface, on.x + 4, on.y + 4), ch.toggle[.On].hover)
		ct_move(&h, {font.x + 8, font.y + 4})
		testing.expect(t, host_render(&h))
		testing.expect_value(t, ct_px(surface, font.x + 8, font.y + 4), sdl.Color{220, 90, 60, 255})
		ct_move(&h, {600, 380})

		// An open list: surface, border, highlight, selection mark, open edge.
		h.focus = {has_focus = true, focused_id = CT_SIZE}
		ct_key(&h, sdl.K_SPACE)
		ct_key(&h, sdl.K_DOWN) // highlight 18; 14 stays selected
		testing.expect(t, host_render(&h))
		popup, rows := dropdown_popup_rect(&h)
		testing.expect_value(t, ct_px(surface, popup.x, popup.y + popup.height * 0.5), ch.popup_border)
		plain := dropdown_row_rect(&h, popup, rows, 0)
		testing.expectf(t, ct_px(surface, plain.x + plain.width - 6, plain.y + 3) == ch.popup, "%v: list surface", theme)
		hi := dropdown_row_rect(&h, popup, rows, 2)
		testing.expectf(t, ct_px(surface, hi.x + hi.width - 6, hi.y + 3) == ch.highlight, "%v: list highlight", theme)
		sel := dropdown_row_rect(&h, popup, rows, 1)
		testing.expect_value(t, ct_px(surface, sel.x + 5, sel.y + sel.height * 0.5), ch.selected_mark)
		testing.expect_value(t, ct_px(surface, size.x, size.y + size.height * 0.5), ch.control_open_border)
		ct_key(&h, sdl.K_ESCAPE)

		// An open colour picker: themed surface and outlines, the app's own
		// swatch colours, and the accent ring on the current value.
		h.focus = {has_focus = true, focused_id = CT_PICK}
		ct_key(&h, sdl.K_SPACE)
		testing.expect(t, host_render(&h))
		e: ^dagda.Color_Picker_Entry
		for &entry in h.color_entries {
			if entry.id == CT_PICK && entry.expanded {
				e = &entry
			}
		}
		if testing.expectf(t, e != nil, "%v: picker opened", theme) {
			cp := color_popup_rect(&h)
			testing.expect_value(t, ct_px(surface, cp.x + 2, cp.y + 2), ch.popup)
			testing.expect_value(t, ct_px(surface, cp.x, cp.y + cp.height * 0.5), ch.popup_border)
			red := color_item_rect(&h, e, cp, 0)
			blue := color_item_rect(&h, e, cp, 1)
			testing.expect_value(t, ct_px(surface, red.x + red.width * 0.5, red.y + red.height * 0.5), sdl.Color{255, 0, 0, 255})
			testing.expect_value(t, ct_px(surface, blue.x + blue.width * 0.5, blue.y + blue.height * 0.5), sdl.Color{0, 0, 255, 255})
			testing.expect_value(t, ct_px(surface, red.x, red.y + red.height * 0.5), ch.swatch_border)
			testing.expect_value(t, ct_px(surface, red.x - 2, red.y + red.height * 0.5), ch.swatch_selected)
		}
		ct_key(&h, sdl.K_ESCAPE)
		h.focus = {}

		// The menu bar menu and its submenu.
		menu_open_bar(&h, 0, true)
		ct_key(&h, sdl.K_RIGHT) // "Align" opens its submenu
		testing.expect(t, host_render(&h))
		testing.expectf(t, h.menu.depth == 1, "%v: submenu open (depth %d)", theme, h.menu.depth)
		title := menu_bar_title_rect(&h, 0)
		testing.expect_value(t, ct_px(surface, title.x + 2, title.y + 2), ch.title_open)
		top := menu_level_rect(&h, 0)
		bold := menu_level_item_rect(&h, 0, top, 1)
		testing.expectf(t, ct_px(surface, bold.x + bold.width - 4, bold.y + 2) == ch.popup, "%v: menu surface", theme)
		testing.expect_value(t, ct_px(surface, top.x, top.y + top.height * 0.5), ch.popup_border)
		sub := menu_level_rect(&h, 1)
		left := menu_level_item_rect(&h, 1, sub, 0)
		testing.expectf(t, ct_px(surface, left.x + left.width - 4, left.y + 2) == ch.highlight, "%v: submenu highlight %v want %v", theme, ct_px(surface, left.x + left.width - 4, left.y + 2), ch.highlight)
		center := menu_level_item_rect(&h, 1, sub, 1)
		testing.expect_value(t, ct_px(surface, center.x + center.width - 4, center.y + 2), ch.popup)
		ct_key(&h, sdl.K_ESCAPE)
		ct_key(&h, sdl.K_ESCAPE)
	}
}

// Review (#238): the layout audit (--final-frame, dagda verify) measures a
// styled dropdown or colour picker trigger with the font, inset and chevron
// slot it is painted with, and the painted text starts where it says.
@(test)
test_chrome_audit_matches_painted_trigger_text :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(640, 400, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	r := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)
	a: CT_App
	h: Host
	ok := ct_setup(t, &h, &a, .Dark, r)
	defer ct_destroy(&h)
	if !ok { return }
	testing.expect(t, host_render(&h))

	b: strings.Builder
	strings.builder_init(&b)
	defer strings.builder_destroy(&b)
	if !testing.expect(t, write_audit(&h, &b, nil)) { return }
	v, err := json.parse(b.buf[:], parse_integers = true)
	if !testing.expectf(t, err == nil, "audit is not JSON: %v", err) { return }
	defer json.destroy_value(v)
	num :: proc(v: json.Value) -> f32 {
		#partial switch x in v {
		case json.Integer: return f32(x)
		case json.Float:   return f32(x)
		}
		return -1
	}
	fit_of :: proc(els: json.Array, id: dagda.Object_Id) -> json.Object {
		for v in els {
			o := v.(json.Object)
			if o["id"].(json.Integer) == i64(id) {
				return o["text_fit"].(json.Object)
			}
		}
		return nil
	}
	els := v.(json.Object)["elements"].(json.Array)
	for c in ([?]struct{id: dagda.Object_Id, px, inset: f32}{{CT_FONT, 12, 6}, {CT_PICK, 12, 6}, {CT_PLAIN_DD, 18, 10}, {CT_PLAIN_PICK, 18, 10}}) {
		fit := fit_of(els, c.id)
		if !testing.expectf(t, fit != nil, "%d audited", c.id) { continue }
		bounds := ct_bounds(&h, c.id)
		text := fit["text"].(json.Object)
		box := fit["box"].(json.Object)
		testing.expectf(t, num(fit["px"]) == c.px, "%d measured at %v, painted at %v", c.id, num(fit["px"]), c.px)
		testing.expectf(t, num(text["x"]) == bounds.x + c.inset, "%d text at %v, want %v", c.id, num(text["x"]), bounds.x + c.inset)
		// The chevron slot is not room for text.
		chevron := dropdown_chevron_zone(bounds)
		testing.expectf(t, num(box["x"]) + num(box["width"]) == chevron.x, "%d box ends at %v, chevron at %v", c.id, num(box["x"]) + num(box["width"]), chevron.x)
		middle := bounds.y + bounds.height * 0.5
		if c.id == CT_PICK || c.id == CT_PLAIN_PICK {
			middle -= 3 // leave room for the colour bar
			el, _ := dagda.find(h.frame, c.id)
			lay := button_text_layout(&h, el, bounds, frame_text_scale(h.frame, false), 1.5)
			baseline := (lay.text.y + font_ascender_face(&h.font, lay.px, {})) * 1.5
			testing.expect(t, abs(baseline - math.round(baseline)) < 0.001)
		}
		testing.expect(t, abs(num(text["y"]) + c.px * 0.5 - middle) <= 0.5)
		// Painted ink starts at the measured x (glyph side bearing aside)
		// and is no taller than the measured size.
		ch := host_chrome(&h)
		ink_x0, ink_y0, ink_y1 := f32(1e9), f32(1e9), f32(-1)
		for y := bounds.y + 2; y < bounds.y + bounds.height - 2; y += 1 {
			for x := bounds.x + 1; x < chevron.x; x += 1 {
				p := ct_px(surface, x, y)
				if ct_lum(p) > ct_lum(ch.control_hover) + 800 {
					ink_x0 = min(ink_x0, x)
					ink_y0 = min(ink_y0, y)
					ink_y1 = max(ink_y1, y)
				}
			}
		}
		testing.expectf(t, ink_x0 >= num(text["x"]) - 1 && ink_x0 <= num(text["x"]) + 3, "%d ink at x %v, audit says %v", c.id, ink_x0, num(text["x"]))
		testing.expectf(t, ink_y1 - ink_y0 <= c.px, "%d ink %v tall for %v-point text", c.id, ink_y1 - ink_y0, c.px)
		// Narrow triggers: the 70-point controls cannot show all their text.
		testing.expectf(t, num(fit["overflow"].(json.Object)["right"]) > 0, "%d overflow reported", c.id)
	}
}
