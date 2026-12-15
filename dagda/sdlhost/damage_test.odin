#+test
package sdlhost

import "core:c"
import "core:fmt"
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
dm_make_host :: proc(t: ^testing.T, a: ^DM_App, w, ht: c.int, disable := false) -> (h: Host, surf: ^sdl.Surface, ok: bool) {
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
	host_init_window_resources(&h, true, driven_clock = true, video_driver = "dummy")
	h.damage.check_enabled = true
	h.damage.check_record_only = true
	appearance_init(&h, true)
	if !testing.expect(t, host_rebuild_frame(&h)) {
		host_destroy_window_resources(&h)
		font_destroy(&h.font)
		sdl.DestroySurface(surf)
		return
	}
	return h, surf, true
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
	h, surf, ok := dm_make_host(t, &a, 640, 400)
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
	h, surf, ok := dm_make_host(t, &a, 640, 400)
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
	h, surf, ok := dm_make_host(t, &a, 640, 400)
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
	h, surf, ok := dm_make_host(t, &a, 640, 400)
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
	h, surf, ok := dm_make_host(t, &a, 320, 200, disable = true)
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
	h, surf, ok := dm_make_host(t, &a, 640, 400)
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
	h, surf, ok := dm_make_host(t, &a, 640, 400)
	if !ok { return }
	defer dm_destroy_host(&h, surf)

	// Element 3 ("dm.dd") sits at {16, 48, 96, 32}, so its dropdown chevron
	// straddles the y = 64 tile boundary. Opening the dropdown forces a
	// partial repaint with a tile seam across the chevron.
	testing.expect(t, host_render(&h))
	if e, has_dd := dropdown_find(&h, 3); testing.expect(t, has_dd) {
		dropdown_open(&h, e)
	}
	testing.expect(t, host_render(&h))
	testing.expect_value(t, h.damage.last.full_repaint, false)
	testing.expect_value(t, h.damage.last_failure.failed, false)
}
