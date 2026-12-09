#+test
package sdlhost

import "core:fmt"
import "core:math"
import "core:os"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Chrome_Font (#307): host-drawn menus at the app's control text size.

@(test)
test_chrome_font_unset_keeps_every_original_metric :: proc(t: ^testing.T) {
	h: Host
	m := menu_metrics(&h)
	testing.expect_value(t, m.font_px, MENU_FONT_PX)
	testing.expect_value(t, m.face, Run_Face{})
	testing.expect_value(t, m.bar_h, MENU_BAR_HEIGHT)
	testing.expect_value(t, m.title_pad_x, MENU_TITLE_PAD_X)
	testing.expect_value(t, m.title_min_w, MENU_TITLE_MIN_W)
	testing.expect_value(t, m.title_gap, MENU_TITLE_GAP)
	testing.expect_value(t, m.title_y, MENU_TITLE_Y)
	testing.expect_value(t, m.title_h, MENU_TITLE_H)
	testing.expect_value(t, m.item_h, MENU_ITEM_HEIGHT)
	testing.expect_value(t, m.popup_pad_y, MENU_POPUP_PAD_Y)
	testing.expect_value(t, m.popup_min_w, MENU_POPUP_MIN_W)
	testing.expect_value(t, m.item_pad_x, MENU_ITEM_PAD_X)
	testing.expect_value(t, m.shortcut_gap, MENU_SHORTCUT_GAP)
	testing.expect_value(t, m.check_gutter, MENU_CHECK_GUTTER)
	testing.expect_value(t, m.check_x, MENU_CHECK_X)
	testing.expect_value(t, m.check_w, MENU_CHECK_W)
	testing.expect_value(t, m.check_h, MENU_CHECK_H)
	testing.expect_value(t, m.arrow_col, MENU_SUBMENU_ARROW_COL)
	testing.expect_value(t, m.arrow_w, MENU_SUBMENU_ARROW_W)
	testing.expect_value(t, m.arrow_h, MENU_SUBMENU_ARROW_H)
	testing.expect_value(t, m.overlap, MENU_SUBMENU_OVERLAP)
	testing.expect_value(t, m.sep_h, SPELL_MENU_SEPARATOR_H)

	// A text scale alone does not resize an app that never set a size.
	h.appearance.initialized = true
	h.appearance.current.text_scale = 1.5
	testing.expect_value(t, chrome_font_px(&h), MENU_FONT_PX)

	lm := popup_list_metrics(&h)
	testing.expect_value(t, lm.font_px, CONTROL_POPUP_FONT_PX)
	testing.expect_value(t, lm.row_h, CONTROL_POPUP_ROW_H)
	testing.expect_value(t, lm.pad_x, CONTROL_POPUP_PAD_X)
	testing.expect_value(t, lm.pad_y, CONTROL_POPUP_PAD_Y)
	pm := palette_metrics(&h)
	testing.expect_value(t, pm.font_px, PALETTE_FONT_PX)
	testing.expect_value(t, pm.row_h, PALETTE_ROW_H)
	testing.expect_value(t, pm.field_h, PALETTE_FIELD_H)
	testing.expect_value(t, pm.pad, PALETTE_PAD)
	testing.expect_value(t, pm.width, PALETTE_W)
	tm := tooltip_metrics(&h)
	testing.expect_value(t, tm.font_px, MENU_FONT_PX)
	testing.expect_value(t, tm.pad_x, TOOLTIP_PAD_X)
	testing.expect_value(t, tm.pad_y, TOOLTIP_PAD_Y)
	testing.expect_value(t, tm.gap, TOOLTIP_GAP)
}

@(test)
test_chrome_font_size_scales_metrics_and_follows_text_scale :: proc(t: ^testing.T) {
	h: Host
	h.app.chrome_font = {size = 13}
	m := menu_metrics(&h)
	testing.expect_value(t, m.font_px, f32(13))
	testing.expect_value(t, m.item_h, f32(26))      // 30 * 13/15
	testing.expect_value(t, m.item_pad_x, f32(14))  // 16 * 13/15
	testing.expect_value(t, m.title_h, f32(24))     // 28 * 13/15
	testing.expect_value(t, m.bar_h, MENU_BAR_HEIGHT) // never shrinks
	testing.expect_value(t, m.title_y, f32(4))      // centred in the bar
	testing.expect(t, m.item_h >= m.font_px * 1.5, "rows leave room above and below the text")

	// The user's text scale multiplies the app's size.
	h.appearance.initialized = true
	h.appearance.current.text_scale = 1.5
	testing.expect_value(t, chrome_font_px(&h), f32(19.5))
	big := menu_metrics(&h)
	testing.expect_value(t, big.item_h, f32(39))
	testing.expect_value(t, big.bar_h, f32(42)) // grows for larger text
	testing.expect(t, big.title_y + big.title_h <= big.bar_h)

	// Nonsense sizes keep the original chrome.
	h.appearance.current.text_scale = 1
	for bad in ([?]f32{0, -3, math.inf_f32(1), math.nan_f32()}) {
		h.app.chrome_font.size = bad
		testing.expect_value(t, chrome_font_px(&h), MENU_FONT_PX)
	}
	h.app.chrome_font.size = 1000
	testing.expect_value(t, chrome_font_px(&h), CHROME_FONT_MAX_PX)
}

@(private = "file")
Chrome_Font_App :: struct {
	elements: [1]dagda.Canvas_Element,
	styles:   [1]dagda.Label_Style_Entry,
	items:    [3]Menu_Item,
	menus:    [2]Menu,
}

CHROME_TEST_TEXT :: "Hamburg"

@(private = "file")
chrome_font_test_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	app := (^Chrome_Font_App)(user_data)
	// A 13-point control label, drawn like a toolbar button's text.
	app.elements = {
		{info = {id = 10, role = "toolbar.label"}, kind = .Label, text = CHROME_TEST_TEXT, bounds = {x = 300, y = 200, width = 140, height = 40}},
	}
	return {size = {width = 480, height = 300}, elements = app.elements[:]}
}

// ink_rows is the first and last pixel row in rect (output pixels) holding
// any pixel brighter than the background by a clear margin, and the first
// and last such column.
@(private = "file")
ink_box :: proc(surface: ^sdl.Surface, x0, y0, x1, y1: i32) -> (top, bottom, left, right: i32, found: bool) {
	read :: proc(s: ^sdl.Surface, x, y: i32) -> int {
		r, g, b, a: u8
		_ = sdl.ReadSurfacePixel(s, x, y, &r, &g, &b, &a)
		return int(r) + int(g) + int(b)
	}
	bg := read(surface, x0, y0)
	top, left = y1, x1
	bottom, right = -1, -1
	for y in y0 ..< y1 {
		for x in x0 ..< x1 {
			if read(surface, x, y) > bg + 150 {
				top = min(top, y)
				bottom = max(bottom, y)
				left = min(left, x)
				right = max(right, x)
			}
		}
	}
	return top, bottom, left, right, bottom >= top
}

@(test)
test_chrome_font_13px_menu_text_matches_13px_label_two_scales :: proc(t: ^testing.T) {
	sync.mutex_lock(&sdl_test_mu)
	defer sync.mutex_unlock(&sdl_test_mu)

	viewport := dagda.Size{width = 480, height = 300}
	for scale in ([?]i32{1, 2}) {
		surface := sdl.CreateSurface(i32(viewport.width) * scale, i32(viewport.height) * scale, .RGBA8888)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		renderer := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, renderer != nil) { return }
		defer sdl.DestroyRenderer(renderer)

		state: Chrome_Font_App
		state.styles = {{id = 10, style = {font_size = 13, box = .None, align = .Left}}}
		state.items = {
			{info = {id = 100, role = "cmd.one"}, text = CHROME_TEST_TEXT, enabled = true},
			{info = {id = 101, role = "cmd.two"}, text = "Jumpy quilts", enabled = true},
			{info = {id = 102, role = "cmd.three"}, text = "Gypsy", enabled = true},
		}
		state.menus = {{text = "File", items = state.items[:]}, {text = "View", items = state.items[:1]}}

		h: Host
		h.app = App{
			title        = "Chrome Font",
			width        = i32(viewport.width),
			height       = i32(viewport.height),
			user_data    = &state,
			canvas       = chrome_font_test_canvas,
			menus        = state.menus[:],
			label_styles = state.styles[:],
			chrome_font  = {size = 13},
		}
		h.viewport = viewport
		h.renderer = renderer
		h.menu.highlighted = -1
		if !testing.expect(t, font_init(&h.font)) { return }
		defer {
			font_destroy_textures(&h.font)
			font_destroy(&h.font)
			delete(h.label_styles)
			dagda.frame_destroy(&h.driver_frame)
			dagda.frame_destroy(&h.frame)
		}
		if !testing.expect(t, host_rebuild_frame(&h)) { return }

		menu_open_bar(&h, 0, false)
		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))
		s := f32(scale)

		popup := menu_popup_rect(&h)
		row := menu_popup_item_rect(&h, popup, 0)
		testing.expect_value(t, row.height, f32(26))
		testing.expect_value(t, popup.height, 3 * f32(26) + 2 * menu_metrics(&h).popup_pad_y)

		// The menu item's ink, inside its row (one point in from each edge).
		mt, mb, ml, mr, m_found := ink_box(surface, i32((row.x + 1) * s), i32((row.y + 1) * s), i32((row.x + row.width - 1) * s), i32((row.y + row.height - 1) * s))
		// The label's ink, inside its box.
		lb := dagda.Rect{x = 300, y = 200, width = 140, height = 40}
		lt, lbot, ll, lr, l_found := ink_box(surface, i32(lb.x * s), i32(lb.y * s), i32((lb.x + lb.width) * s), i32((lb.y + lb.height) * s))
		if !testing.expect(t, m_found && l_found, "menu item and label text are both painted") { return }

		menu_h := mb - mt + 1
		label_h := lbot - lt + 1
		testing.expect(t, abs(menu_h - label_h) <= 1, fmt.tprintf("scale %d: 13 px menu text is %d px tall, the 13 px label %d px", scale, menu_h, label_h))
		testing.expect(t, abs((mr - ml) - (lr - ll)) <= 2, fmt.tprintf("scale %d: same text, same width: menu %d, label %d", scale, mr - ml, lr - ll))
		// Not clipped: the ink stays clear of the row's top and bottom edges.
		testing.expect(t, f32(mt) > row.y * s + 1 && f32(mb) < (row.y + row.height) * s - 2, fmt.tprintf("scale %d: item text %d..%d fits row %v..%v", scale, mt, mb, row.y * s, (row.y + row.height) * s))

		// Every row and the menu bar title keep their text inside.
		for i in 0 ..< 3 {
			r := menu_popup_item_rect(&h, popup, i)
			it, ib, _, _, ok := ink_box(surface, i32((r.x + 1) * s), i32((r.y + 1) * s), i32((r.x + r.width - 1) * s), i32((r.y + r.height - 1) * s))
			testing.expect(t, ok && f32(it) > r.y * s + 1 && f32(ib) < (r.y + r.height) * s - 2, fmt.tprintf("scale %d row %d clipped", scale, i))
		}
		title := menu_bar_title_rect(&h, 1) // "View", not highlighted
		tt, tb, _, _, t_ok := ink_box(surface, i32((title.x + 1) * s), i32((title.y + 1) * s), i32((title.x + title.width - 1) * s), i32((title.y + title.height - 1) * s))
		testing.expect(t, t_ok && f32(tt) > title.y * s && f32(tb) < (title.y + title.height) * s - 1, "menu bar title fits")

		// Keyboard-opened menus underline the access key at the text's size.
		_ = menu_close(&h)
		menu_open_bar(&h, 0, true, opened_by_keyboard = true)
		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))
		row = menu_popup_item_rect(&h, menu_popup_rect(&h), 0)
		_, ub, _, _, u_ok := ink_box(surface, i32((row.x + 1) * s), i32((row.y + 1) * s), i32((row.x + row.width - 1) * s), i32((row.y + row.height - 1) * s))
		testing.expect(t, u_ok && f32(ub) < (row.y + row.height) * s - 2, "underline stays inside the row")
	}
}

@(test)
test_chrome_font_family_draws_menus_in_that_family :: proc(t: ^testing.T) {
	sync.mutex_lock(&sdl_test_mu)
	defer sync.mutex_unlock(&sdl_test_mu)

	mono := ""
	for p in ([?]string{
		"/usr/share/fonts/liberation/LiberationMono-Regular.ttf",
		"/usr/share/fonts/truetype/liberation/LiberationMono-Regular.ttf",
		"/usr/share/fonts/liberation-mono/LiberationMono-Regular.ttf",
	}) {
		f: Font
		if font_init_with_paths(&f, p) {
			font_destroy(&f)
			mono = p
			break
		}
	}
	if len(mono) == 0 {
		// The paths above are Linux ones; CI installs Liberation there.
		// macOS and Windows runners set DAGDA_REQUIRE_FAMILY_FONTS for their
		// own platform families, not this one, so they skip.
		when ODIN_OS == .Linux {
			testing.expect(t, !env_flag("DAGDA_REQUIRE_FAMILY_FONTS"), "Liberation Mono is required")
		} else {
			fmt.println("skip: Liberation Mono is not installed here")
		}
		return
	}
	families := [?]Font_Family{{name = "Chrome Mono", regular = mono}}
	items := [?]Menu_Item{{info = {id = 100, role = "cmd.wide"}, text = "iiiiiiiiii", enabled = true}}
	menus := [?]Menu{{text = "File", items = items[:]}}

	width_with :: proc(t: ^testing.T, cf: Chrome_Font, menus: []Menu, families: []Font_Family) -> f32 {
		h: Host
		h.app = App{menus = menus, font_families = families, chrome_font = cf}
		h.font.registered = families
		h.viewport = {640, 360}
		if !testing.expect(t, font_init(&h.font)) { return 0 }
		defer font_destroy(&h.font)
		defer dagda.frame_destroy(&h.driver_frame)
		h.font.registered = families
		menu_open_bar(&h, 0, false)
		return menu_popup_rect(&h).width - menu_metrics(&h).popup_min_w
	}
	// Ten narrow letters: wider in a monospace family than in Liberation Sans.
	items[0].text = "iiiiiiiiiiiiiiiiiiiiiiiiiiiiii"
	sans := width_with(t, {}, menus[:], families[:])
	mono_w := width_with(t, {family = "Chrome Mono"}, menus[:], families[:])
	testing.expect(t, mono_w > sans + 20, fmt.tprintf("menu laid out in the family: mono %v, sans %v", mono_w, sans))
}

@(private = "file")
env_flag :: proc(name: string) -> bool {
	return os.get_env(name, context.temp_allocator) == "1"
}
