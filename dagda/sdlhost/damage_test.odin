#+test
package sdlhost

import "core:c"
import "core:fmt"
import "core:reflect"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(private = "file")
DM_App :: struct {
	elements: [4]dagda.Canvas_Element,
	editable: [1]dagda.Object_Id,
	dropdowns: [1]dagda.Dropdown,
	dd_opts:  [2]dagda.Dropdown_Option,
	graphics: [1]Graphic,
	images:   [1]Image_Source,
	pixels:   [16]u8,
	palette:  dagda.Palette,
	use_pal:  bool,
	counter:  int,
	counter_buf: [32]u8,
	field_text:  string,
}

@(private = "file")
dm_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^DM_App)(data)
	a.elements = {
		{info = {id = 1, role = "dm.field"}, kind = .Label, text = a.field_text, bounds = {16, 16, 180, 36}},
		{info = {id = 2, role = "dm.counter"}, kind = .Label, text = fmt.bprintf(a.counter_buf[:], "Count: %d", a.counter), bounds = {400, 300, 180, 36}},
		{info = {id = 3, role = "dm.dd"}, kind = .Button, text = "Pick", bounds = {16, 48, 96, 32}},
		{info = {id = 4, role = "dm.img"}, kind = .Image, bounds = {240, 200, 32, 32}},
	}
	a.dd_opts = {
		{info = {id = 10, role = "opt.a"}, text = "Alpha"},
		{info = {id = 11, role = "opt.b"}, text = "Beta"},
	}
	a.dropdowns = {{id = 3, kind = .List, options = a.dd_opts[:], selected = 10}}
	a.graphics = {{id = 4, image_id = 77}}
	for i := 0; i < len(a.pixels); i += 4 {
		a.pixels[i + 0] = 40
		a.pixels[i + 1] = 180
		a.pixels[i + 2] = 90
		a.pixels[i + 3] = 255
	}
	a.images = {{id = 77, format = .RGBA, width = 2, height = 2, bytes = a.pixels[:]}}
	return {size = {640, 400}, elements = a.elements[:]}
}

@(private = "file")
dm_make_host :: proc(t: ^testing.T, h: ^Host, a: ^DM_App, w, ht: c.int, disable := false) -> (surf: ^sdl.Surface, ok: bool) {
	a.field_text = "Hello"
	a.editable = {1}
	surf = sdl.CreateSurface(w, ht, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	r := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, r != nil) {
		sdl.DestroySurface(surf)
		return
	}
	h.renderer = r
	h.viewport = {f32(w), f32(ht)}
	h.app = App{
		title = "damage-test",
		width = i32(w),
		height = i32(ht),
		user_data = a,
		canvas = dm_canvas,
		text_edit = {enabled = true, target_id = 1},
		editable_text_targets = a.editable[:],
		dropdowns = a.dropdowns[:],
		graphics = a.graphics[:],
		images = a.images[:],
		palette = a.use_pal ? &a.palette : nil,
		disable_dirty_regions = disable,
	}
	if !testing.expect(t, font_init_ex(&h.font, false)) {
		sdl.DestroyRenderer(r)
		sdl.DestroySurface(surf)
		return
	}
	host_init_window_resources(h, true, driven_clock = true, video_driver = "dummy")
	h.damage.check_enabled = true
	h.damage.check_record_only = true
	appearance_init(h, true)
	if !testing.expect(t, host_rebuild_frame(h)) {
		host_destroy_window_resources(h)
		font_destroy(&h.font)
		sdl.DestroySurface(surf)
		return
	}
	return surf, true
}

@(private = "file")
dm_destroy_host :: proc(h: ^Host, surf: ^sdl.Surface) {
	host_destroy_window_resources(h)
	font_destroy(&h.font)
	if surf != nil {
		sdl.DestroySurface(surf)
	}
}

@(test)
test_damage_tile_merge_disjoint_and_exact :: proc(t: ^testing.T) {
	d: Damage_State
	defer damage_destroy(&d)

	// 5 x 4 tiles covering 300 x 220 pixels (edge tiles clipped to 44x64 and 64x28).
	out_w, out_h: c.int = 300, 220
	d.cols = (int(out_w) + DAMAGE_TILE_SIZE - 1) / DAMAGE_TILE_SIZE // 5
	d.rows = (int(out_h) + DAMAGE_TILE_SIZE - 1) / DAMAGE_TILE_SIZE // 4
	total := d.cols * d.rows
	resize(&d.prev_hashes, total)
	resize(&d.cur_hashes, total)
	for i in 0 ..< total {
		d.prev_hashes[i] = 100 + u64(i)
		d.cur_hashes[i] = 100 + u64(i)
	}

	// Mark two separate regions dirty:
	//   - top-left 2x1 block: (0,0) and (1,0) -> one merged 128x64 rect
	//   - bottom-right corner tile: (4,3) -> one clipped 44x28 rect
	d.cur_hashes[0 * 5 + 0] ~= 1
	d.cur_hashes[0 * 5 + 1] ~= 1
	d.cur_hashes[3 * 5 + 4] ~= 1

	dirty_tiles, repainted_px := damage_merge_dirty_rects(&d, out_w, out_h)
	testing.expect_value(t, dirty_tiles, 3)
	testing.expect_value(t, len(d.dirty_rects), 2)
	testing.expect_value(t, d.dirty_rects[0], sdl.Rect{0, 0, 128, 64})
	testing.expect_value(t, d.dirty_rects[1], sdl.Rect{256, 192, 44, 28})
	testing.expect_value(t, repainted_px, i64(128 * 64 + 44 * 28))
}

@(test)
test_damage_partial_caret_blink_and_perf_stats :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: DM_App
	h: Host
	surf, ok := dm_make_host(t, &h, &a, 640, 400)
	if !ok { return }
	defer dm_destroy_host(&h, surf)

	h.perf.enabled = true
	// Focus the editable field.
	h.text_edit.focused = true
	h.text_edit.active_id = 1
	h.caret_blink.hidden = false

	// Frame 1: first frame must be a full repaint.
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, true)
	testing.expect_value(t, h.damage.last.dirty_tiles, h.damage.last.total_tiles)
	testing.expect_value(t, h.damage.last.repainted_pixels, i64(640 * 400))
	testing.expect_value(t, h.damage.last_failure.failed, false)

	// Frame 2: identical state -> 0 dirty tiles, 0 repainted pixels, check passes.
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, false)
	testing.expect_value(t, h.damage.last.dirty_tiles, 0)
	testing.expect_value(t, h.damage.last.repainted_pixels, i64(0))
	testing.expect_value(t, h.damage.last_failure.failed, false)

	// Frame 3: caret blinks off -> only tiles overlapping dm.field (16,16,180,36) repaint.
	h.caret_blink.hidden = true
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, false)
	testing.expect(t, h.damage.last.dirty_tiles > 0 && h.damage.last.dirty_tiles <= 6)
	testing.expect(t, h.damage.last.repainted_pixels > 0 && h.damage.last.repainted_pixels < i64(640 * 400 / 5))
	testing.expect_value(t, h.damage.last_failure.failed, false)

	// Verify perf op reports the partial repaint counts.
	last_idx := (h.perf.head + h.perf.count - 1) % len(h.perf.frames)
	pf := h.perf.frames[last_idx]
	testing.expect_value(t, pf.damage_full, false)
	testing.expect_value(t, pf.dirty_tiles, h.damage.last.dirty_tiles)
	testing.expect_value(t, pf.total_tiles, h.damage.last.total_tiles)
	testing.expect_value(t, pf.repainted_pixels, h.damage.last.repainted_pixels)
	testing.expect_value(t, pf.total_pixels, i64(640 * 400))
}

@(test)
test_damage_threshold_triggers_full_repaint :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: DM_App
	h: Host
	surf, ok := dm_make_host(t, &h, &a, 640, 400)
	if !ok { return }
	defer dm_destroy_host(&h, surf)

	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, true)

	// Perturb > 50% of previous tile hashes to simulate >50% dirty area.
	n := len(h.damage.prev_hashes)
	for i in 0 ..< (n / 2) + 1 {
		h.damage.prev_hashes[i] ~= 0xDEAD_BEEF
	}
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, true)
	testing.expect_value(t, h.damage.last.dirty_tiles, n)

	// Perturb <= 50% of previous tile hashes -> stays partial.
	for i in 0 ..< (n / 2) {
		h.damage.prev_hashes[i] ~= 0xCAFE_BABE
	}
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, false)
	testing.expect_value(t, h.damage.last.dirty_tiles, n / 2)
	testing.expect_value(t, h.damage.last_failure.failed, false)
}

@(test)
test_damage_check_catches_missed_invalidation :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: DM_App
	h: Host
	surf, ok := dm_make_host(t, &h, &a, 640, 400)
	if !ok { return }
	defer dm_destroy_host(&h, surf)

	// Render frame 1 (full).
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last_failure.failed, false)

	// Corrupt a pixel inside dm.counter (400, 300, 180, 36) directly in the
	// persistent target without invalidating its tile, simulating a bug where
	// an element changed without invalidating its tile hash.
	testing.expect(t, sdl.SetRenderTarget(h.renderer, h.damage.target))
	_ = sdl.SetRenderClipRect(h.renderer, nil)
	_ = sdl.SetRenderDrawColor(h.renderer, 255, 0, 255, 255)
	dot := sdl.FRect{410, 310, 4, 4}
	_ = sdl.RenderFillRect(h.renderer, &dot)
	_ = sdl.SetRenderTarget(h.renderer, nil)

	// Next frame has 0 dirty tiles, so the corrupted pixel survives in the
	// partial frame. damage_verify_frame must catch it and name tile (6, 4)
	// and element_id 2 ("dm.counter").
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last_failure.failed, true)
	testing.expect_value(t, h.damage.last_failure.tile_x, 410 / DAMAGE_TILE_SIZE)
	testing.expect_value(t, h.damage.last_failure.tile_y, 310 / DAMAGE_TILE_SIZE)
	testing.expect_value(t, h.damage.last_failure.has_element, true)
	testing.expect_value(t, h.damage.last_failure.element_id, dagda.Object_Id(2))
	testing.expect_value(t, string(h.damage.last_failure.role_buf[:h.damage.last_failure.role_len]), "dm.counter")
}

@(test)
test_damage_full_repaint_on_palette_and_reset :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: DM_App
	h: Host
	surf, ok := dm_make_host(t, &h, &a, 640, 400)
	if !ok { return }
	defer dm_destroy_host(&h, surf)

	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, true)

	// Small element change -> partial repaint.
	a.counter += 1
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, false)
	testing.expect(t, h.damage.last.dirty_tiles > 0 && h.damage.last.dirty_tiles < h.damage.last.total_tiles)
	testing.expect_value(t, h.damage.last_failure.failed, false)

	// Palette change -> full repaint (global hash changes all tiles).
	a.palette.background = dagda.Color{40, 45, 55, 255}
	a.palette.sheet = dagda.Color{40, 45, 55, 255}
	h.app.palette = &a.palette
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, true)

	// RENDER_TARGETS_RESET -> invalidates all -> full repaint.
	ev_targets: sdl.Event
	ev_targets.type = .RENDER_TARGETS_RESET
	ev_ok, _ := host_dispatch_window_event_body(&h, &ev_targets, "dummy", nil)
	testing.expect(t, ev_ok)
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, true)

	// RENDER_DEVICE_RESET -> recreates target -> full repaint.
	ev_dev: sdl.Event
	ev_dev.type = .RENDER_DEVICE_RESET
	ev_ok, _ = host_dispatch_window_event_body(&h, &ev_dev, "dummy", nil)
	testing.expect(t, ev_ok)
	testing.expect(t, h.damage.target == nil)
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, true)
	testing.expect(t, h.damage.target != nil)
}

@(test)
test_damage_opt_out_app_field :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: DM_App
	h: Host
	surf, ok := dm_make_host(t, &h, &a, 320, 200, disable = true)
	if !ok { return }
	defer dm_destroy_host(&h, surf)

	testing.expect(t, host_render(&h))
	testing.expect(t, h.damage.target == nil)
	testing.expect_value(t, h.damage.last.full_repaint, true)

	testing.expect(t, host_render(&h))
	testing.expect(t, h.damage.target == nil)
	testing.expect_value(t, h.damage.last.full_repaint, true)
}

@(test)
test_damage_animated_image_hook_invalidates_only_image_tiles :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: DM_App
	h: Host
	surf, ok := dm_make_host(t, &h, &a, 640, 400)
	if !ok { return }
	defer dm_destroy_host(&h, surf)

	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, true)

	// Simulate an animated image (#344) advancing its frame_revision on the cached image.
	found := false
	for &item in h.image_cache {
		if item.id == 77 {
			item.frame_revision += 1
			found = true
			break
		}
	}
	testing.expect(t, found)

	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, false)
	testing.expect(t, h.damage.last.dirty_tiles > 0 && h.damage.last.dirty_tiles <= 4)
	testing.expect_value(t, h.damage.last_failure.failed, false)
}

@(test)
test_damage_line_crossing_tile_boundary :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: DM_App
	h: Host
	surf, ok := dm_make_host(t, &h, &a, 640, 400)
	if !ok { return }
	defer dm_destroy_host(&h, surf)

	// Element 3 ("dm.dd") sits at {16, 48, 96, 32}, so its dropdown chevron
	// straddles the y = 64 tile boundary inside tile column 1 (x = 64..128).
	// Dirtying only tile (1, 0) forces a partial repaint clipped to {64, 0, 64, 64}
	// so the chevron crosses the dirty-rect bottom edge and uses line_scratch.
	testing.expect(t, host_render(&h))
	h.damage.prev_hashes[0 * h.damage.cols + 1] ~= 1
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, false)
	testing.expect_value(t, h.damage.last_failure.failed, false)
	first_scratch := h.damage.line_scratch
	testing.expect(t, first_scratch != nil)

	// Dirtying tile (1, 0) a second time must reuse the cached scratch texture.
	h.damage.prev_hashes[0 * h.damage.cols + 1] ~= 2
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, false)
	testing.expect_value(t, h.damage.last_failure.failed, false)
	testing.expect_value(t, h.damage.line_scratch, first_scratch)

	// Also verify opening the dropdown passes DAGDA_DAMAGE_CHECK cleanly.
	if e, has_dd := dropdown_find(&h, 3); testing.expect(t, has_dd) {
		dropdown_open(&h, e)
	}
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, false)
	testing.expect_value(t, h.damage.last_failure.failed, false)
	_ = control_popup_close(&h)
}

@(test)
test_damage_palette_every_field_invalidates :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	// Guard against new Palette fields being added without updating dh_palette
	// and this test.
	// The three title bar fields (#449) colour the OS title bar, outside the
	// window's pixels, so they are checked below to leave the hash alone.
	testing.expect_value(t, len(reflect.struct_field_names(dagda.Palette)), 37)

	Probe_App :: struct {
		elements: [2]dagda.Canvas_Element,
		toggles:  [1]dagda.Toggle_Button,
		items:    [1]Menu_Item,
		menus:    [1]Menu,
		palette:  dagda.Palette,
	}
	probe_canvas :: proc(data: rawptr) -> dagda.Canvas {
		p := (^Probe_App)(data)
		p.elements = {
			{info = {id = 1, role = "probe.toggle"}, kind = .Button, text = "Bold", bounds = {20, 60, 120, 40}},
			{info = {id = 2, role = "probe.other"}, kind = .Button, text = "Recolor", bounds = {480, 320, 140, 40}},
		}
		return {size = {640, 400}, elements = p.elements[:]}
	}

	p: Probe_App
	p.toggles = {{id = 1, state = .On}}
	p.items = {{info = {id = 50, role = "file.quit"}, text = "Quit", enabled = true}}
	p.menus = {{text = "File", items = p.items[:]}}

	surf := sdl.CreateSurface(640, 400, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	r := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, r != nil) {
		sdl.DestroySurface(surf)
		return
	}
	h: Host
	h.renderer = r
	h.viewport = {640, 400}
	h.app = App{
		title          = "palette-every-field",
		width          = 640,
		height         = 400,
		user_data      = &p,
		canvas         = probe_canvas,
		toggle_buttons = p.toggles[:],
		menus          = p.menus[:],
		palette        = &p.palette,
	}
	if !testing.expect(t, font_init_ex(&h.font, false)) {
		sdl.DestroyRenderer(r)
		sdl.DestroySurface(surf)
		return
	}
	host_init_window_resources(&h, true, driven_clock = true, video_driver = "dummy")
	h.damage.check_enabled = true
	h.damage.check_record_only = true
	appearance_init(&h, true)
	defer dm_destroy_host(&h, surf)
	if !testing.expect(t, host_rebuild_frame(&h)) { return }

	// Baseline render (full).
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, true)

	// Every single Palette field change must alter damage_global_hash AND
	// trigger a full repaint with zero DAGDA_DAMAGE_CHECK mismatches.
	c1 := dagda.Color{40, 200, 40, 255}
	sh1 := dagda.Shadow{color = {0, 0, 0, 140}, offset = {0, 4}, blur = 8}
	sf1 := dagda.Surface{color = {50, 60, 80, 255}}

	check_field :: proc(t: ^testing.T, h: ^Host, p: ^dagda.Palette, name: string, mutate: proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface), c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) {
		p^ = {}
		testing.expect(t, host_render(h))
		before := damage_global_hash(h, 640, 400, 1, 1)
		mutate(p, c, sh, sf)
		after := damage_global_hash(h, 640, 400, 1, 1)
		testing.expectf(t, after != before, "Palette.%s did not change damage_global_hash", name)
		testing.expect(t, host_render(h))
		testing.expectf(t, h.damage.last.full_repaint, "Palette.%s did not trigger full repaint", name)
		testing.expectf(t, !h.damage.last_failure.failed, "Palette.%s failed damage check", name)
	}

	check_field(t, &h, &p.palette, "background",               proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.background = c }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "letterbox",                proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.letterbox = c }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "sheet",                    proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.sheet = c }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "label_text",               proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.label_text = c }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "label_fill",               proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.label_fill = c }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "label_border",             proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.label_border = c }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "button_fill",              proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.button_fill = c }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "button_hover",             proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.button_hover = c }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "button_pressed",           proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.button_pressed = c }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "button_border",            proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.button_border = c }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "button_text",              proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.button_text = c }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "focus_ring",               proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.focus_ring = c }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "field_text",               proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.field_text = c }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "field_background",         proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.field_background = c }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "field_caret",              proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.field_caret = c }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "field_selection",          proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.field_selection = c }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "field_focus_border",       proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.field_focus_border = c }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "chrome_bar",               proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.chrome_bar = c }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "chrome_surface",           proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.chrome_surface = c }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "chrome_border",            proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.chrome_border = c }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "chrome_text",              proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.chrome_text = c }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "chrome_highlight",         proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.chrome_highlight = c }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "chrome_highlight_text",    proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.chrome_highlight_text = c }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "accent",                   proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.accent = c }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "button_disabled_fill",     proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.button_disabled_fill = c }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "button_disabled_border",   proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.button_disabled_border = c }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "button_disabled_text",     proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.button_disabled_text = c }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "popup_shadow",             proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.popup_shadow = sh }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "chrome_bar_surface",       proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.chrome_bar_surface = sf }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "chrome_popup_surface",     proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.chrome_popup_surface = sf }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "chrome_highlight_surface", proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.chrome_highlight_surface = sf }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "scrollbar_track",          proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.scrollbar_track = c }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "scrollbar_thumb",          proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.scrollbar_thumb = c }, c1, sh1, sf1)
	check_field(t, &h, &p.palette, "scrollbar_thumb_active",   proc(p: ^dagda.Palette, c: dagda.Color, sh: dagda.Shadow, sf: dagda.Surface) { p.scrollbar_thumb_active = c }, c1, sh1, sf1)

	// Title bar colours (#449) are applied to the OS title bar by
	// title_bar_color_sync, not painted, so they must not force a repaint.
	{
		p.palette = {}
		testing.expect(t, host_render(&h))
		before := damage_global_hash(&h, 640, 400, 1, 1)
		p.palette.title_bar = c1
		p.palette.title_bar_text = c1
		p.palette.title_bar_border = c1
		testing.expect_value(t, damage_global_hash(&h, 640, 400, 1, 1), before)
	}
}

@(test)
test_damage_offscreen_label_opacity_and_rotation_lines :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	Off_App :: struct {
		elements:  [3]dagda.Canvas_Element,
		editable:  [3]dagda.Object_Id,
		dropdowns: [1]dagda.Dropdown,
		dd_opts:   [2]dagda.Dropdown_Option,
		opacities: [2]dagda.Element_Opacity,
		rotations: [1]dagda.Element_Rotation,
		spell_ids: [2]dagda.Object_Id,
		zoom_text: string,
		sp_text:   string,
		rot_text:  string,
	}
	off_canvas :: proc(data: rawptr) -> dagda.Canvas {
		a := (^Off_App)(data)
		a.elements = {
			{info = {id = 11, role = "tb.zoom"}, kind = .Label, text = a.zoom_text, bounds = {400, 300, 120, 40}},
			{info = {id = 12, role = "sp.fade"}, kind = .Label, text = a.sp_text, bounds = {360, 120, 200, 40}},
			{info = {id = 13, role = "sp.rot"},  kind = .Label, text = a.rot_text, bounds = {360, 200, 200, 40}},
		}
		a.dd_opts = {
			{info = {id = 200, role = "zoom.opt"}, text = "100%"},
			{info = {id = 201, role = "zoom.opt"}, text = "150%"},
		}
		a.dropdowns = {{id = 11, kind = .Editable, options = a.dd_opts[:], selected = 200}}
		return {size = {720, 452}, elements = a.elements[:]}
	}

	a := Off_App{
		editable  = {11, 12, 13},
		opacities = {{id = 11, opacity = 0.6}, {id = 12, opacity = 0.6}},
		rotations = {{id = 13, angle_degrees = 15}},
		spell_ids = {12, 13},
		zoom_text = "100%",
		sp_text   = "hello wrngword",
		rot_text  = "hello wrngword",
	}
	dict := "hello\nworld\n"

	surf := sdl.CreateSurface(720, 452, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	r := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, r != nil) {
		sdl.DestroySurface(surf)
		return
	}
	h: Host
	h.renderer = r
	h.viewport = {720, 452}
	h.app = App{
		title                 = "offscreen-lines",
		width                 = 720,
		height                = 452,
		user_data             = &a,
		canvas                = off_canvas,
		text_edit             = {enabled = true},
		editable_text_targets = a.editable[:],
		dropdowns             = a.dropdowns[:],
		opacities             = a.opacities[:],
		rotations             = a.rotations[:],
		spell_check           = {targets = a.spell_ids[:], provider = .Bundled, fallback = transmute([]u8)dict},
	}
	if !testing.expect(t, font_init(&h.font)) {
		sdl.DestroyRenderer(r)
		sdl.DestroySurface(surf)
		return
	}
	host_init_window_resources(&h, true, driven_clock = true, video_driver = "dummy")
	h.damage.check_enabled = true
	h.damage.check_record_only = true
	appearance_init(&h, true)
	defer dm_destroy_host(&h, surf)
	if !testing.expect(t, host_rebuild_frame(&h)) { return }

	// Frame 1: full repaint.
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, true)
	testing.expect_value(t, h.damage.last_failure.failed, false)

	// Frame 2: focus the opacity-0.6 editable dropdown at (400, 300) -> partial
	// repaint must preserve the dropdown chevron drawn into the offscreen target.
	h.text_edit.focused = true
	h.text_edit.active_id = 11
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, false)
	testing.expect(t, h.damage.last.dirty_tiles > 0)
	testing.expect_value(t, h.damage.last_failure.failed, false)

	// Frame 3: focus the opacity-0.6 spell-checked field -> partial repaint must
	// preserve the spelling squiggle drawn into the offscreen target.
	h.text_edit.active_id = 12
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, false)
	testing.expect(t, h.damage.last.dirty_tiles > 0)
	testing.expect_value(t, h.damage.last_failure.failed, false)

	// Frame 4: mutate text in the rotated spell-checked field -> partial repaint
	// must preserve the spelling squiggle drawn into the rotated offscreen target.
	a.rot_text = "world wrngword"
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, false)
	testing.expect(t, h.damage.last.dirty_tiles > 0)
	testing.expect_value(t, h.damage.last_failure.failed, false)
}

@(test)
test_damage_chrome_text_notes_bounded_and_audit_complete :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	Notes_App :: struct {
		elements:    [2]dagda.Canvas_Element,
		items:       [1]Menu_Item,
		menus:       [2]Menu,
		palette:     dagda.Palette,
		counter:     int,
		counter_buf: [32]u8,
		top_buf:     [32]u8,
	}
	notes_canvas :: proc(data: rawptr) -> dagda.Canvas {
		a := (^Notes_App)(data)
		a.elements = {
			{info = {id = 1, role = "top.counter"}, kind = .Label, text = fmt.bprintf(a.top_buf[:], "T:%d", a.counter), bounds = {10, 20, 120, 30}},
			{info = {id = 2, role = "bot.counter"}, kind = .Label, text = fmt.bprintf(a.counter_buf[:], "B:%d", a.counter), bounds = {400, 320, 160, 30}},
		}
		return {size = {640, 400}, elements = a.elements[:]}
	}

	a: Notes_App
	a.items = {{info = {id = 50, role = "file.quit"}, text = "Quit", enabled = true}}
	a.menus = {
		{text = "File", items = a.items[:]},
		{text = "Edit", items = a.items[:]},
	}
	a.palette.chrome_bar_surface = dagda.Surface{color = {38, 44, 58, 255}}

	surf := sdl.CreateSurface(640, 400, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	r := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, r != nil) {
		sdl.DestroySurface(surf)
		return
	}
	h: Host
	h.renderer = r
	h.viewport = {640, 400}
	h.app = App{
		title     = "notes-bounded",
		width     = 640,
		height    = 400,
		user_data = &a,
		canvas    = notes_canvas,
		menus     = a.menus[:],
		palette   = &a.palette,
	}
	// The vendored face keeps every label's ink pad, and so the partial
	// frames this test needs, the same whatever fonts the machine has.
	if !testing.expect(t, font_init_with_paths(&h.font, DM_TEST_FONT)) {
		sdl.DestroyRenderer(r)
		sdl.DestroySurface(surf)
		return
	}
	host_init_window_resources(&h, true, driven_clock = true, video_driver = "dummy")
	h.damage.check_enabled = true
	h.damage.check_record_only = true
	appearance_init(&h, true)
	defer dm_destroy_host(&h, surf)
	if !testing.expect(t, host_rebuild_frame(&h)) { return }

	// Frame 1 (full): captures baseline menu bar notes (File + Edit = 2).
	testing.expect(t, host_render(&h))
	base_notes := len(h.chrome_text_notes)
	testing.expect(t, base_notes >= 2)

	// Run 30 partial frames where both a top element (touching the menu bar
	// tiles) and a bottom element change; chrome_text_notes must stay bounded
	// and never accumulate across frames.
	for i in 1 ..= 30 {
		a.counter = i
		testing.expect(t, host_rebuild_frame(&h))
		testing.expect(t, host_render(&h))
		testing.expect_value(t, h.damage.last.full_repaint, false)
		testing.expect(t, len(h.chrome_text_notes) <= base_notes * 2)
		testing.expect_value(t, h.damage.last_failure.failed, false)
	}

	// Render a 0-dirty-tile partial frame (chrome_text_notes is cleared to 0).
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, false)
	testing.expect_value(t, h.damage.last.dirty_tiles, 0)
	testing.expect_value(t, len(h.chrome_text_notes), 0)

	// Save the stats before capture and audit; neither may overwrite h.damage.last.
	// Move back to a non-zero partial frame first so we verify non-trivial stats survive.
	a.counter = 99
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_render(&h))
	saved_stats := h.damage.last
	testing.expect_value(t, saved_stats.full_repaint, false)
	testing.expect(t, saved_stats.dirty_tiles > 0)

	png, cap_ok := host_capture_png(&h, {width = 640, height = 400})
	defer delete(png)
	testing.expect(t, cap_ok)
	testing.expect_value(t, h.damage.last, saved_stats)

	// Audit must still emit complete chrome_text notes for both menu titles and
	// preserve h.damage.last.
	ab: strings.Builder
	strings.builder_init(&ab)
	defer strings.builder_destroy(&ab)
	testing.expect(t, write_audit(&h, &ab))
	audit_json := strings.to_string(ab)
	testing.expect(t, strings.contains(audit_json, `"chrome_text":[`))
	testing.expect(t, strings.contains(audit_json, `"text":"File"`))
	testing.expect(t, strings.contains(audit_json, `"text":"Edit"`))
	testing.expect_value(t, h.damage.last, saved_stats)
}

@(test)
test_damage_visible_images_not_evicted_on_partial_repaints :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	Img_App :: struct {
		elements:     [4]dagda.Canvas_Element,
		graphics:     [3]Graphic,
		images:       [3]Image_Source,
		pix_a:        [16]u8,
		pix_b:        [16]u8,
		pix_c:        [16]u8,
		c_offscreen:  bool,
		counter:      int,
		counter_buf:  [32]u8,
	}
	img_canvas :: proc(data: rawptr) -> dagda.Canvas {
		a := (^Img_App)(data)
		c_bounds := a.c_offscreen ? dagda.Rect{1200, 1200, 32, 32} : dagda.Rect{16, 200, 32, 32}
		a.elements = {
			{info = {id = 1, role = "img.a"},   kind = .Image, bounds = {16, 16, 32, 32}},
			{info = {id = 2, role = "img.b"},   kind = .Image, bounds = {560, 16, 32, 32}},
			{info = {id = 3, role = "img.c"},   kind = .Image, bounds = c_bounds},
			{info = {id = 4, role = "counter"}, kind = .Label, text = fmt.bprintf(a.counter_buf[:], "N=%d", a.counter), bounds = {400, 320, 140, 32}},
		}
		a.graphics = {
			{id = 1, image_id = 101},
			{id = 2, image_id = 102},
			{id = 3, image_id = 103},
		}
		return {size = {640, 400}, elements = a.elements[:]}
	}

	a: Img_App
	for i := 0; i < 16; i += 4 {
		a.pix_a[i], a.pix_a[i+1], a.pix_a[i+2], a.pix_a[i+3] = 200, 40, 40, 255
		a.pix_b[i], a.pix_b[i+1], a.pix_b[i+2], a.pix_b[i+3] = 40, 200, 40, 255
		a.pix_c[i], a.pix_c[i+1], a.pix_c[i+2], a.pix_c[i+3] = 40, 40, 200, 255
	}
	a.images = {
		{id = 101, format = .RGBA, width = 2, height = 2, bytes = a.pix_a[:], sampling = .Smooth},
		{id = 102, format = .RGBA, width = 2, height = 2, bytes = a.pix_b[:], sampling = .Smooth},
		{id = 103, format = .RGBA, width = 2, height = 2, bytes = a.pix_c[:], sampling = .Smooth},
	}

	surf := sdl.CreateSurface(640, 400, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	r := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, r != nil) {
		sdl.DestroySurface(surf)
		return
	}
	h: Host
	h.renderer = r
	h.viewport = {640, 400}
	h.app = App{
		title                 = "img-evict",
		width                 = 640,
		height                = 400,
		user_data             = &a,
		canvas                = img_canvas,
		graphics              = a.graphics[:],
		images                = a.images[:],
		image_cache_max_bytes = 1, // tiny cap: evicts anything with last_use < draw_tick
	}
	if !testing.expect(t, font_init_ex(&h.font, false)) {
		sdl.DestroyRenderer(r)
		sdl.DestroySurface(surf)
		return
	}
	host_init_window_resources(&h, true, driven_clock = true, video_driver = "dummy")
	h.damage.check_enabled = true
	h.damage.check_record_only = true
	appearance_init(&h, true)
	defer dm_destroy_host(&h, surf)
	if !testing.expect(t, host_rebuild_frame(&h)) { return }

	// Frame 1: all three images are visible and loaded into h.image_cache.
	testing.expect(t, host_render(&h))
	testing.expect_value(t, len(h.image_cache), 3)

	// Move image 103 offscreen; keep 101 and 102 visible in clean tiles while
	// only the bottom-right counter updates across partial frames.
	a.c_offscreen = true
	a.counter = 1
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, false)
	testing.expect_value(t, h.damage.last_failure.failed, false)

	// Enforce the 1-byte cap: visible images 101 and 102 must have been marked
	// used during tile hashing and survive; offscreen 103 must be evicted.
	image_cache_enforce_cap(&h)
	has_101, has_102, has_103 := false, false, false
	for item in h.image_cache {
		if item.id == 101 { has_101 = true; testing.expect_value(t, item.last_use, h.image_async.draw_tick) }
		if item.id == 102 { has_102 = true; testing.expect_value(t, item.last_use, h.image_async.draw_tick) }
		if item.id == 103 { has_103 = true }
	}
	testing.expect(t, has_101)
	testing.expect(t, has_102)
	testing.expect(t, !has_103)
}

@(test)
test_damage_app_opt_out_wins_over_env_zero :: proc(t: ^testing.T) {
	// App.disable_dirty_regions = true must win even when DAGDA_FULL_REPAINT=0.
	testing.expect_value(t, damage_resolve_disabled(true, false, true), true)
	testing.expect_value(t, damage_resolve_disabled(true, true, true), true)
	testing.expect_value(t, damage_resolve_disabled(true, false, false), true)
	// When app does not opt out, DAGDA_FULL_REPAINT=1 forces full repaint.
	testing.expect_value(t, damage_resolve_disabled(false, true, true), true)
	testing.expect_value(t, damage_resolve_disabled(false, false, true), false)
	testing.expect_value(t, damage_resolve_disabled(false, false, false), false)
}

@(test)
test_damage_software_defaults_to_full_repaint_unless_check :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: DM_App
	h: Host
	surf, ok := dm_make_host(t, &h, &a, 640, 400)
	if !ok { return }
	defer dm_destroy_host(&h, surf)

	// Without check mode, the software renderer defaults to direct full repaints
	// with no persistent render target.
	h.damage.check_enabled = false
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, true)
	testing.expect(t, h.damage.target == nil)

	a.counter += 1
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, true)
	testing.expect(t, h.damage.target == nil)

	// Enabling check mode activates dirty-tile partial repaints on software.
	h.damage.check_enabled = true
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, true)
	testing.expect(t, h.damage.target != nil)

	a.counter += 1
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, false)
	testing.expect_value(t, h.damage.last_failure.failed, false)
}

@(private = "file")
DM_TEST_FONT :: #directory + "/../../tests/fonts/dejavu/DejaVuSans.ttf"

// A fallback face with a huge bounding box (Linux CI loads one, about 8 em)
// pads only the text it draws. An ASCII label in the primary face keeps a
// bound near its box; text the primary face lacks, and text with combining
// marks, keep the larger pads. Paint culling agrees.
@(test)
test_damage_text_pad_uses_only_faces_that_draw_it :: proc(t: ^testing.T) {
	h: Host
	fallbacks := [?]string{DM_TEST_FONT}
	if !testing.expect(t, font_init_with_paths(&h.font, #directory + "/../../tests/fonts/adwaita/AdwaitaSans-Subset.ttf", fallbacks[:])) { return }
	defer font_destroy(&h.font)
	if !testing.expect_value(t, len(h.font.fallbacks), 1) { return }
	// Give the fallback the 8 em ink box of the face Linux CI loads. FreeType
	// rasterizes outlines without reading face.bbox, so only the pads change.
	fb := h.font.fallbacks[0].face
	em := FT_Pos(fb.units_per_EM)
	fb.bbox = {xMin = -8 * em, yMin = -8 * em, xMax = 8 * em, yMax = 8 * em}
	font_note_ink_extent(&h.font, fb)
	primary := h.font.primary_ink_em
	testing.expect(t, h.font.ink_extent_em.x >= 8 && h.font.ink_extent_em.y >= 8)
	testing.expect(t, primary.x < 3 && primary.y < 3)
	// The fallback, not the primary face, draws this one.
	testing.expect(t, FT_Get_Char_Index(h.font.face, 0x416) == 0)
	testing.expect(t, FT_Get_Char_Index(fb, 0x416) != 0)

	box := dagda.Rect{600, 500, 160, 30}
	window := sdl.Rect{0, 0, 1600, 1200}
	bound :: proc(h: ^Host, kind: dagda.Element_Kind, text: string, box: dagda.Rect, clip: sdl.Rect) -> sdl.Rect {
		return damage_element_bounds_px(h, {info = {id = 7}, kind = kind, text = text, bounds = box}, box, 1, 1, clip)
	}
	for kind in ([?]dagda.Element_Kind{.Label, .Button}) {
		px := f32(kind == .Label ? 24 : 18) // unstyled label and button text
		near_x, near_y := i32(primary.x * px) + 8, i32(primary.y * px) + 8
		far := i32(8 * px)
		ascii := bound(&h, kind, "Total: 42", box, window)
		testing.expectf(t, ascii.x >= 600 - near_x && ascii.x + ascii.w <= 760 + near_x, "%v ASCII x pad %v", kind, ascii)
		testing.expectf(t, ascii.y >= 500 - near_y && ascii.y + ascii.h <= 530 + near_y, "%v ASCII y pad %v", kind, ascii)
		// Vertically a fallback-drawn string takes every loaded face's
		// bound; horizontally only its glyphs' own ink (text_ink_overhang),
		// so the fallback's 8 em box pads no column.
		cyrillic := bound(&h, kind, "Total: Ж", box, window)
		testing.expectf(t, cyrillic.y <= 500 - far, "%v fallback y pad %v", kind, cyrillic)
		testing.expectf(t, cyrillic.x >= 600 - near_x && cyrillic.x + cyrillic.w <= 760 + near_x, "%v fallback x pad %v", kind, cyrillic)
		emoji := bound(&h, kind, "Total \u2764\ufe0f", box, window)
		testing.expectf(t, emoji.y <= 500 - far, "%v emoji y pad %v", kind, emoji)
		testing.expectf(t, emoji.x >= 600 - near_x && emoji.x + emoji.w <= 760 + near_x, "%v emoji x pad %v", kind, emoji)
	}
	// Combining marks still triple the label's vertical pad.
	plain := bound(&h, .Label, "A", box, window)
	marked := bound(&h, .Label, "A\u0301", box, window)
	testing.expectf(t, marked.y < plain.y && marked.y + marked.h > plain.y + plain.h, "marks %v plain %v", marked, plain)
	// Text far below the clip adds no ink band.
	below := bound(&h, .Label, "Total: Ж", {600, 4000, 160, 30}, window)
	testing.expectf(t, below.w <= 0 || below.h <= 0, "offscreen row %v", below)

	// Paint culling: a clip 100 px right of the box is beyond the ink of
	// both strings, whichever face draws them; the box's own columns are not.
	px := f32(24)
	clip := sdl.Rect{760 + 100, 510, 4, 4}
	ascii_el := dagda.Resolved_Element{info = {id = 7}, kind = .Label, text = "Total: 42", bounds = box}
	testing.expect(t, !text_band_visible(&h, ascii_el, box, px, 1, 1, clip))
	cyr_el := dagda.Resolved_Element{info = {id = 7}, kind = .Label, text = "Total: Ж", bounds = box}
	testing.expect(t, !text_band_visible(&h, cyr_el, box, px, 1, 1, clip))
	testing.expect(t, text_band_visible(&h, cyr_el, box, px, 1, 1, {758, 510, 4, 4}))
}

// paint_cull_far_outside only rejects what the full paths would reject: an
// element it calls far outside the clip has no damage rectangle there. The
// fallback face's 8 em ink box makes the label margin as wide as it gets.
@(test)
test_paint_cull_far_outside_is_conservative :: proc(t: ^testing.T) {
	h: Host
	fallbacks := [?]string{DM_TEST_FONT}
	if !testing.expect(t, font_init_with_paths(&h.font, #directory + "/../../tests/fonts/adwaita/AdwaitaSans-Subset.ttf", fallbacks[:])) { return }
	defer font_destroy(&h.font)
	if !testing.expect_value(t, len(h.font.fallbacks), 1) { return }
	fb := h.font.fallbacks[0].face
	em := FT_Pos(fb.units_per_EM)
	fb.bbox = {xMin = -8 * em, yMin = -8 * em, xMax = 8 * em, yMax = 8 * em}
	font_note_ink_extent(&h.font, fb)

	graphics := [?]Graphic{{id = 1, fill = {40, 40, 40, 255}, stroke = {200, 0, 0, 255}, stroke_width = 12}}
	h.app.graphics = graphics[:]
	clip := sdl.Rect{0, 400, 800, 300}
	Case :: struct { kind: dagda.Element_Kind, id: dagda.Object_Id, text: string }
	cases := [?]Case{
		{.Rectangle, 1, ""}, {.Ellipse, 1, ""}, {.Frame, 2, ""}, {.Handle, 3, ""}, {.Custom, 4, ""},
		{.Label, 5, "Total: 42"}, {.Label, 5, "Total: Ж"}, {.Label, 5, "Ж́"},{.Label, 5, "Á́́"}, {.Button, 6, "Go"},
	}
	for scale in ([?]f32{1, 2}) {
		c := paint_cull_begin(&h, scale, scale)
		for cs in cases {
			rejected, near_kept := 0, 0
			for y := f32(-4000); y <= 4000; y += 7 {
				box := dagda.Rect{100, y, 200, 30}
				el := dagda.Resolved_Element{info = {id = cs.id}, kind = cs.kind, text = cs.text, bounds = box}
				if paint_cull_far_outside(&c, el, box, clip) {
					rejected += 1
					paint := damage_element_bounds_px(&h, el, box, scale, scale, clip)
					testing.expectf(t, paint.w <= 0 || paint.h <= 0,
						"%v %q at y=%v scale %v: culled, but the damage pass paints %v", cs.kind, cs.text, y, scale, paint)
				} else if (y + 30) * scale > f32(clip.y) && y * scale < f32(clip.y + clip.h) {
					near_kept += 1
				}
			}
			// Elements on the clip are kept, and the fast path does reject
			// rows far away.
			testing.expectf(t, near_kept > 0, "%v %q: nothing kept on the clip", cs.kind, cs.text)
			testing.expectf(t, rejected > 0, "%v %q: no far row rejected", cs.kind, cs.text)
		}
	}

	// Shadows no longer turn the shortcut off (#506): the margins grow by
	// the farthest shadow, a button style's pressed offset and its font.
	shadows := [?]dagda.Element_Shadow{
		{id = 1, shadow = {offset = {0, 60}, blur = 40, spread = 6, color = {0, 0, 0, 120}}},
		{id = 6, shadow = {offset = {0, -30}, blur = 24, color = {0, 0, 0, 120}}},
	}
	h.frame.shadows = shadows[:]
	_, _ = append(&h.button_styles, dagda.Button_Style_Entry{id = 6, style = {pressed_offset = dagda.Point{0, 40}, font_size = 64}})
	defer delete(h.button_styles)
	h.table_facts_valid = false
	for scale in ([?]f32{1, 2}) {
		c := paint_cull_begin(&h, scale, scale)
		testing.expect(t, c.enabled, "shadows keep the fast rejection on")
		for cs in cases {
			rejected := 0
			for y := f32(-4000); y <= 4000; y += 7 {
				box := dagda.Rect{100, y, 200, 30}
				el := dagda.Resolved_Element{info = {id = cs.id}, kind = cs.kind, text = cs.text, bounds = box}
				if paint_cull_far_outside(&c, el, box, clip) {
					rejected += 1
					paint := damage_element_bounds_px(&h, el, box, scale, scale, clip)
					testing.expectf(t, paint.w <= 0 || paint.h <= 0,
						"with shadows: %v %q at y=%v scale %v: culled, but the damage pass paints %v", cs.kind, cs.text, y, scale, paint)
				}
			}
			testing.expectf(t, rejected > 0, "with shadows: %v %q: no far row rejected", cs.kind, cs.text)
		}
	}
	h.frame.shadows = nil

	// A graphic's own shadow, and a surface's, keep shapes in the fast
	// rejection too: their reach is in the margins (#506).
	shadowed := [?]Graphic{
		{id = 1, fill = {40, 40, 40, 255}, stroke = {200, 0, 0, 255}, stroke_width = 12,
		 shadow = {offset = {0, 80}, blur = 50, spread = 10, color = {0, 0, 0, 160}}},
		{id = 2, fill = {240, 240, 240, 255},
		 surface = dagda.Surface{color = {240, 240, 240, 255}, shadow = dagda.Shadow{offset = {0, -70}, blur = 36, spread = 4, color = {0, 0, 0, 120}}}},
	}
	h.app.graphics = shadowed[:]
	h.table_facts_valid = false
	for scale in ([?]f32{1, 2}) {
		c := paint_cull_begin(&h, scale, scale)
		testing.expect(t, c.enabled && c.shapes, "graphic shadows keep shapes in the fast rejection")
		for cs in cases {
			rejected := 0
			for y := f32(-4000); y <= 4000; y += 7 {
				box := dagda.Rect{100, y, 200, 30}
				el := dagda.Resolved_Element{info = {id = cs.id}, kind = cs.kind, text = cs.text, bounds = box}
				if paint_cull_far_outside(&c, el, box, clip) {
					rejected += 1
					paint := damage_element_bounds_px(&h, el, box, scale, scale, clip)
					testing.expectf(t, paint.w <= 0 || paint.h <= 0,
						"with graphic shadows: %v %q at y=%v scale %v: culled, but the damage pass paints %v", cs.kind, cs.text, y, scale, paint)
					// The frame here has no resolved shadow table, so check the
					// graphic's own shadow directly.
					if g, ok := host_graphic_of(&h, cs.id); ok {
						if sh, has := graphic_resolved_shadow(g); has {
							_, y0, _, y1, valid := dagda.shadow_extent({box.x * scale, box.y * scale, box.width * scale, box.height * scale}, 0, sh, scale, scale)
							testing.expectf(t, !valid || y1 <= int(clip.y) || y0 >= int(clip.y + clip.h),
								"with graphic shadows: %v at y=%v scale %v: culled, but its shadow reaches rows %v..%v", cs.kind, y, scale, y0, y1)
						}
					}
				}
			}
			testing.expectf(t, rejected > 0, "with graphic shadows: %v %q: no far row rejected", cs.kind, cs.text)
		}
	}
	h.app.graphics = graphics[:]
	h.table_facts_valid = false

	// A frame with rotations turns the shortcut off.
	rotations := [?]dagda.Element_Rotation{{id = 99, angle_degrees = 30}}
	h.frame.rotations = rotations[:]
	c := paint_cull_begin(&h, 1, 1)
	far := dagda.Resolved_Element{info = {id = 1}, kind = .Rectangle, bounds = {100, -4000, 200, 30}}
	testing.expect(t, !paint_cull_far_outside(&c, far, far.bounds, clip), "rotations disable the fast rejection")
	h.frame.rotations = nil
}
