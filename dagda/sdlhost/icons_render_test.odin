#+test
package sdlhost

import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/icons"
import sdl "vendor:sdl3"

// #442: Every single named bundled icon parses through NanoSVG, rasterizes to
// visible non-empty pixels at 1x (24x24) and 2x (48x48), and honours monochrome
// tint overrides with zero memory leaks.
@(test)
test_every_bundled_icon_parses_and_renders :: proc(t: ^testing.T) {
	accent := dagda.Color{36, 114, 232, 255}
	danger := dagda.Color{216, 48, 64, 255}

	rendered := 0
	for ic in icons.Icon {
		if ic == .None {
			continue
		}
		nm := icons.name(ic)
		src := Image_Source{
			id     = icons.image_id(ic),
			format = .SVG,
			bytes  = icons.svg_bytes(ic),
		}
		dec, ok := image_decode_svg(src, IMAGE_DEFAULT_MAX_PIXELS, context.allocator)
		testing.expectf(t, ok && dec.svg != nil && dec.svg.doc != nil, "icon %q failed to parse", nm)
		if !ok {
			continue
		}
		defer {
			delete(dec.pixels)
			image_svg_free(dec.svg)
		}

		// Verify 1x (24x24) accent-tinted raster has visible tinted pixels.
		px1, ok1 := svg_rasterize_doc(dec.svg.doc, 24, 24, accent, IMAGE_DEFAULT_MAX_PIXELS, context.allocator)
		testing.expectf(t, ok1 && len(px1) == 24 * 24 * 4, "icon %q 1x raster failed", nm)
		defer delete(px1)
		ink1 := 0
		for i := 0; i < len(px1); i += 4 {
			if px1[i + 3] > 32 {
				ink1 += 1
				testing.expectf(t, px1[i + 2] > px1[i + 0], "icon %q 1x accent tint lost blue channel: %v", nm, px1[i:i + 4])
			}
		}
		testing.expectf(t, ink1 > 10, "icon %q 1x rendered too few ink pixels (%d)", nm, ink1)

		// Verify 2x (48x48) danger-tinted raster scales up and tints red cleanly.
		px2, ok2 := svg_rasterize_doc(dec.svg.doc, 48, 48, danger, IMAGE_DEFAULT_MAX_PIXELS, context.allocator)
		testing.expectf(t, ok2 && len(px2) == 48 * 48 * 4, "icon %q 2x raster failed", nm)
		defer delete(px2)
		ink2 := 0
		for i := 0; i < len(px2); i += 4 {
			if px2[i + 3] > 32 {
				ink2 += 1
				testing.expectf(t, px2[i + 0] > px2[i + 2], "icon %q 2x danger tint lost red channel: %v", nm, px2[i:i + 4])
			}
		}
		testing.expectf(t, ink2 > ink1 * 2, "icon %q 2x ink (%d) did not scale vs 1x (%d)", nm, ink2, ink1)
		rendered += 1
	}
	testing.expect_value(t, rendered, icons.count())
}

// #442: Auto-resolved bundled icons render cleanly on buttons (normal, hover,
// disabled tinting) and in menu items' leading icon column.
@(test)
test_button_and_menu_icons_render_with_states :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO}), "SDL_Init(VIDEO)") { return }
	defer sdl.Quit()

	Icon_App :: struct {
		disabled:      bool,
		elements:      [2]dagda.Canvas_Element,
		button_styles: [1]dagda.Button_Style_Entry,
		items:         [2]Menu_Item,
		menu_icons:    [2]Menu_Icon,
		menus:         [1]Menu,
	}
	build :: proc(data: rawptr) -> dagda.Canvas {
		a := (^Icon_App)(data)
		a.elements = {
			{info = {id = 1, role = "bg"}, kind = .Rectangle, bounds = {0, 0, 280, 180}},
			{info = {id = 2, role = "btn.save"}, kind = .Button, text = "Save", bounds = {20, 46, 120, 36}, disabled = a.disabled},
		}
		a.button_styles = {
			{
				id = 2,
				style = {
					fill               = dagda.Color{245, 247, 250, 255},
					hover              = dagda.Color{235, 240, 248, 255},
					border             = dagda.Color{190, 200, 215, 255},
					text               = dagda.Color{24, 32, 48, 255},
					corner_radius      = f32(6),
					icon_image_id      = icons.image_id(.Save),
					icon_size          = 16,
					icon_tint          = dagda.Color{28, 108, 224, 255},
					icon_hover_tint    = dagda.Color{216, 48, 64, 255},
					icon_disabled_tint = dagda.Color{140, 148, 160, 140},
				},
			},
		}
		return {size = {280, 180}, elements = a.elements[:]}
	}

	surf := sdl.CreateSurface(280, 180, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	defer sdl.DestroySurface(surf)
	ren := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, ren != nil) { return }
	defer sdl.DestroyRenderer(ren)

	state := Icon_App{
		items = {
			{info = {id = 10, role = "menu.save"}, text = "Save", enabled = true},
			{info = {id = 11, role = "menu.trash"}, text = "Delete", enabled = false},
		},
		menu_icons = {
			{id = 10, icon = .Save},
			{id = 11, icon = .Trash},
		},
	}
	state.menus = {{text = "File", items = state.items[:]}}
	graphics := [?]Graphic{{id = 1, fill = {250, 251, 253, 255}}}

	h: Host
	h.renderer = ren
	h.viewport = {280, 180}
	h.app = {
		user_data     = &state,
		canvas        = build,
		graphics      = graphics[:],
		button_styles = state.button_styles[:],
		menus         = state.menus[:],
		menu_icons    = state.menu_icons[:],
	}
	defer {
		destroy_image_cache(&h)
		image_fill_cache_destroy(&h.image_fill_cache)
		font_destroy(&h.font)
		menu_submenu_index_destroy(&h.submenu_index)
		delete(h.button_styles)
		delete(h.driver_menu_checks)
		delete(h.driver_menu_tree)
		delete(h.driver_menu_labels)
		delete(h.driver_menu_access_keys)
		delete(h.menu_walk_levels)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	if !testing.expect(t, font_init(&h.font) && host_rebuild_frame(&h)) { return }

	count_dominant :: proc(s: ^sdl.Surface, x0, y0, x1, y1: i32, red_dominant: bool) -> int {
		n := 0
		for y in y0 ..< y1 {
			for x in x0 ..< x1 {
				r, g, b, a: u8
				_ = sdl.ReadSurfacePixel(s, x, y, &r, &g, &b, &a)
				if red_dominant {
					if int(r) - int(b) > 40 { n += 1 }
				} else {
					if int(b) - int(r) > 40 { n += 1 }
				}
			}
		}
		return n
	}

	// 1. Normal state: blue icon_tint paints blue-dominant pixels inside button 2.
	host_draw(&h)
	_ = sdl.RenderPresent(ren)
	testing.expect(t, count_dominant(surf, 24, 50, 90, 78, false) > 10, "normal button icon should tint blue")

	// 2. Hovered state: red icon_hover_tint paints red-dominant pixels inside button 2.
	h.has_hovered = true
	h.hovered_id = 2
	host_draw(&h)
	_ = sdl.RenderPresent(ren)
	testing.expect(t, count_dominant(surf, 24, 50, 90, 78, true) > 10, "hovered button icon should tint red")

	// 3. Disabled state: neither blue nor red tint dominates.
	h.has_hovered = false
	state.disabled = true
	testing.expect(t, host_rebuild_frame(&h))
	host_draw(&h)
	_ = sdl.RenderPresent(ren)
	testing.expect_value(t, count_dominant(surf, 24, 50, 90, 78, true), 0)
	testing.expect_value(t, count_dominant(surf, 24, 50, 90, 78, false), 0)

	// 4. Open menu: leading icon column paints non-background icon pixels on row 0.
	menu_open_bar(&h, 0, false)
	popup := menu_level_rect(&h, 0)
	testing.expect(t, popup.width > 0 && popup.height > 0)
	host_draw(&h)
	_ = sdl.RenderPresent(ren)
	// Leading gutter of row 0 contains icon ink distinct from popup background.
	ch := host_chrome(&h)
	icon_diffs := 0
	for y in i32(popup.y + 4) ..< i32(popup.y + 30) {
		for x in i32(popup.x + 6) ..< i32(popup.x + 28) {
			r, g, b, a: u8
			_ = sdl.ReadSurfacePixel(surf, x, y, &r, &g, &b, &a)
			if abs(int(r) - int(ch.popup.r)) + abs(int(g) - int(ch.popup.g)) + abs(int(b) - int(ch.popup.b)) > 30 {
				icon_diffs += 1
			}
		}
	}
	testing.expectf(t, icon_diffs > 12, "menu item icon missing in leading gutter (%d diffs)", icon_diffs)
}

@(test)
test_large_bundled_icon_settles_and_icon_only_style_keeps_face :: proc(t: ^testing.T) {
	// 1. Icon-only Button_Style keeps button_style_is_set == true (entry retained)
	//    while button_style_face_is_set == false (unstyled button/toggle keeps its face),
	//    AND actually renders the icon on a raw sdlhost button with default face.
	bs_only := dagda.Button_Style{icon_image_id = icons.image_id(.Save)}
	testing.expect(t, dagda.button_style_is_set(bs_only))
	testing.expect(t, !dagda.button_style_face_is_set(bs_only))

	// 2. Large bundled icon (>256 px, async worker path) settles cleanly in
	//    image_async_settle (the --snap headless path) and paints non-blank ink,
	//    while an icon-only Button_Style paints both the default native button face
	//    and the icon itself.
	sync.mutex_guard(&sdl_test_mu)
	surf := sdl.CreateSurface(360, 420, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	defer sdl.DestroySurface(surf)
	ren := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, ren != nil) { return }
	defer sdl.DestroyRenderer(ren)

	Hero_App :: struct {
		els:           [4]dagda.Canvas_Element,
		graphics:      [2]Graphic,
		button_styles: [1]dagda.Button_Style_Entry,
	}
	build :: proc(data: rawptr) -> dagda.Canvas {
		a := (^Hero_App)(data)
		a.els = {
			{info = {id = 1, role = "bg"}, kind = .Rectangle, bounds = {0, 0, 360, 420}},
			{info = {id = 2, role = "hero.icon"}, kind = .Image, bounds = {20, 20, 320, 320}},
			{info = {id = 3, role = "btn.plain"}, kind = .Button, text = "", bounds = {20, 360, 60, 40}},
			{info = {id = 4, role = "btn.icon_only"}, kind = .Button, text = "", bounds = {100, 360, 60, 40}},
		}
		a.button_styles = {
			{id = 4, style = {icon_image_id = icons.image_id(.Save)}},
		}
		return {size = {360, 420}, elements = a.els[:]}
	}
	state := Hero_App{
		graphics = {
			{id = 1, fill = {250, 250, 250, 255}},
			{id = 2, image_id = icons.image_id(.Star), image_fit = .Fit, image_tint = {20, 90, 220, 255}},
		},
	}

	h: Host
	h.renderer = ren
	h.viewport = {360, 420}
	h.app = {
		user_data     = &state,
		canvas        = build,
		graphics      = state.graphics[:],
		button_styles = state.button_styles[:],
	}
	defer host_destroy_window_resources(&h)
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, image_async_settle(&h))
	host_draw(&h)
	_ = sdl.RenderPresent(ren)

	blue_px := 0
	for y in i32(20) ..< i32(340) {
		for x in i32(20) ..< i32(340) {
			r, g, b, a: u8
			_ = sdl.ReadSurfacePixel(surf, x, y, &r, &g, &b, &a)
			if int(b) - int(r) > 60 {
				blue_px += 1
			}
		}
	}
	testing.expectf(t, blue_px > 500, "320x320 bundled icon should settle and paint in --snap (%d blue px)", blue_px)

	// Icon-only button (id=4) must keep the same default face fill as plain
	// button (id=3) at its corner while painting distinct icon ink in its center.
	pr, pg, pb, pa: u8
	ir, ig, ib, ia: u8
	_ = sdl.ReadSurfacePixel(surf, 24, 364, &pr, &pg, &pb, &pa)
	_ = sdl.ReadSurfacePixel(surf, 104, 364, &ir, &ig, &ib, &ia)
	testing.expect_value(t, ir, pr)
	testing.expect_value(t, ig, pg)
	testing.expect_value(t, ib, pb)

	icon_diffs := 0
	for y in i32(364) ..< i32(396) {
		for x in i32(0) ..< i32(52) {
			r0, g0, b0, a0: u8
			r1, g1, b1, a1: u8
			_ = sdl.ReadSurfacePixel(surf, 24 + x, y, &r0, &g0, &b0, &a0)
			_ = sdl.ReadSurfacePixel(surf, 104 + x, y, &r1, &g1, &b1, &a1)
			if abs(int(r1) - int(r0)) + abs(int(g1) - int(g0)) + abs(int(b1) - int(b0)) > 40 {
				icon_diffs += 1
			}
		}
	}
	testing.expectf(t, icon_diffs > 20, "icon-only Button_Style must paint its icon on the default button face (%d diffs)", icon_diffs)
}
