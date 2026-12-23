#+test
package sdlhost

import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

@(private = "file")
Mat_Test_App :: struct {
	elements: [3]dagda.Canvas_Element,
	graphics: [2]Graphic,
	regions:  [1]dagda.Material_Region,
	palette:  dagda.Palette,
	counter:  int,
	buf:      [32]u8,
}

@(private = "file")
mat_test_canvas :: proc(ud: rawptr) -> dagda.Canvas {
	a := (^Mat_Test_App)(ud)
	a.elements = {
		{info = {id = 1, role = "mat.sidebar"}, kind = .Rectangle, bounds = {0, 0, 180, 320}},
		{info = {id = 2, role = "mat.card"}, kind = .Rectangle, bounds = {200, 24, 240, 120}},
		{info = {id = 3, role = "mat.count"}, kind = .Label, text = fmt.bprintf(a.buf[:], "Count %d", a.counter), bounds = {216, 48, 200, 32}},
	}
	a.graphics = {
		{id = 1, fill = {30, 34, 42, 188}},
		{id = 2, fill = {38, 43, 53, 255}, corner_radius = 8},
	}
	a.regions = {
		{id = 1, material = .Sidebar},
	}
	return {size = {480, 320}, elements = a.elements[:]}
}

@(private = "file")
mat_test_init_host :: proc(t: ^testing.T, h: ^Host, a: ^Mat_Test_App, w, ht: c.int, mat: dagda.Window_Material) -> (surf: ^sdl.Surface, ok: bool) {
	surf = sdl.CreateSurface(w, ht, .RGBA32)
	if !testing.expect(t, surf != nil) { return nil, false }
	r := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, r != nil) {
		sdl.DestroySurface(surf)
		return nil, false
	}
	a.palette = {
		background = dagda.Color{22, 25, 32, 255},
		letterbox  = dagda.Color{22, 25, 32, 255},
		sheet      = dagda.Color{22, 25, 32, 255},
	}
	h.renderer = r
	h.viewport = {f32(w), f32(ht)}
	h.app = App{
		title            = "material-test",
		width            = i32(w),
		height           = i32(ht),
		user_data        = a,
		canvas           = mat_test_canvas,
		graphics         = a.graphics[:],
		palette          = &a.palette,
		window_material  = mat,
		material_regions = a.regions[:],
	}
	if !testing.expect(t, font_init_ex(&h.font, false)) {
		sdl.DestroyRenderer(r)
		sdl.DestroySurface(surf)
		return nil, false
	}
	host_init_window_resources(h, true, driven_clock = true, video_driver = "dummy")
	appearance_init(h, true)
	if !testing.expect(t, host_rebuild_frame(h)) {
		host_destroy_window_resources(h)
		font_destroy(&h.font)
		sdl.DestroySurface(surf)
		return nil, false
	}
	return surf, true
}

@(private = "file")
mat_test_destroy_host :: proc(h: ^Host, surf: ^sdl.Surface) {
	host_destroy_window_resources(h)
	font_destroy(&h.font)
	if surf != nil {
		sdl.DestroySurface(surf)
	}
}

@(test)
test_material_headless_fallback_and_window_info_json :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: Mat_Test_App
	h: Host
	surf, ok := mat_test_init_host(t, &h, &a, 480, 320, .Mica)
	if !ok { return }
	defer mat_test_destroy_host(&h, surf)

	// Render once so material_sync resolves element-backed material_regions.
	testing.expect(t, host_render(&h))

	// Headless / dummy driver must report requested=mica, active=none, transparent=false.
	testing.expect_value(t, material_requested_of(&h), dagda.Window_Material.Mica)
	testing.expect_value(t, material_active_of(&h), dagda.Window_Material.None)
	testing.expect(t, !material_transparent_of(&h))
	testing.expect_value(t, len(h.material.resolved_regions), 1)
	testing.expect_value(t, h.material.resolved_regions[0].material, dagda.Window_Material.Sidebar)
	testing.expect_value(t, h.material.resolved_regions[0].bounds.width, f32(180))

	// Check window-info driver op registration and JSON fields.
	srv: driver.Server
	testing.expect_value(t, appearance_register_ops(&srv, &h), driver.Host_Op_Error.None)
	testing.expect_value(t, material_register_ops(&srv, &h), driver.Host_Op_Error.None)
	access, found := driver.op_access(&srv, "window-info")
	testing.expect(t, found)
	testing.expect_value(t, access, driver.Op_Access.Read)

	wi_reply, wi_applied := host_driver_window_info_op(&h, {}, {})
	defer delete(wi_reply)
	testing.expect(t, !wi_applied)
	testing.expect(t, strings.contains(wi_reply, `"ok":true`))
	testing.expect(t, strings.contains(wi_reply, `"material_requested":"mica"`))
	testing.expect(t, strings.contains(wi_reply, `"material_active":"none"`))
	testing.expect(t, strings.contains(wi_reply, `"transparent":false`))
	testing.expect(t, strings.contains(wi_reply, `"reduce_transparency":false`))
	testing.expect(t, strings.contains(wi_reply, `"material":"sidebar"`))

	// Check appearance driver op also reports reduce_transparency and material fields.
	ap_reply, ap_applied := host_driver_appearance_op(&h, {}, {})
	defer delete(ap_reply)
	testing.expect(t, !ap_applied)
	testing.expect(t, strings.contains(ap_reply, `"reduce_transparency":false`))
	testing.expect(t, strings.contains(ap_reply, `"material_requested":"mica"`))
	testing.expect(t, strings.contains(ap_reply, `"material_active":"none"`))
	testing.expect(t, strings.contains(ap_reply, `"transparent":false`))

	// Live set_window_material switches requested material immediately.
	prev_host := dispatch_host
	dispatch_host = &h
	defer dispatch_host = prev_host
	set_window_material(.Acrylic)
	testing.expect_value(t, window_material_requested(), dagda.Window_Material.Acrylic)
	testing.expect_value(t, window_material_active(), dagda.Window_Material.None)
	testing.expect(t, !window_is_transparent())

	wi2, _ := host_driver_window_info_op(&h, {}, {})
	defer delete(wi2)
	testing.expect(t, strings.contains(wi2, `"material_requested":"acrylic"`))
}

@(test)
test_material_reduce_transparency_env_and_prefer :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	// 1. Environment override DAGDA_REDUCE_TRANSPARENCY=1.
	prev_env, had_env := os.lookup_env("DAGDA_REDUCE_TRANSPARENCY", context.allocator)
	defer {
		if had_env {
			_ = os.set_env("DAGDA_REDUCE_TRANSPARENCY", prev_env)
			delete(prev_env)
		} else {
			_ = os.unset_env("DAGDA_REDUCE_TRANSPARENCY")
		}
	}
	_ = os.set_env("DAGDA_REDUCE_TRANSPARENCY", "1")
	ap_env := appearance_apply_env_overrides(dagda.appearance_default())
	testing.expect(t, ap_env.reduce_transparency, "DAGDA_REDUCE_TRANSPARENCY=1 should enable reduce_transparency")

	_ = os.set_env("DAGDA_REDUCE_TRANSPARENCY", "0")
	ap_env0 := appearance_apply_env_overrides(dagda.appearance_default())
	testing.expect(t, !ap_env0.reduce_transparency, "DAGDA_REDUCE_TRANSPARENCY=0 should disable reduce_transparency")

	// 2. Driver prefer op and --control-stdin toggle reduce_transparency live.
	a: Mat_Test_App
	h: Host
	surf, ok := mat_test_init_host(t, &h, &a, 480, 320, .Mica)
	if !ok { return }
	defer mat_test_destroy_host(&h, surf)

	srv: driver.Server
	testing.expect_value(t, appearance_register_ops(&srv, &h), driver.Host_Op_Error.None)
	testing.expect_value(t, material_register_ops(&srv, &h), driver.Host_Op_Error.None)

	// Simulate an active material to verify reduce_transparency clears it immediately.
	h.material.active = .Mica
	h.material.transparent = true

	rep_on, _ := driver.server_dispatch_line(&srv, h.frame, nil, nil, {}, false, `{"op":"prefer","reduce_transparency":true}`)
	defer delete(rep_on)
	testing.expect(t, strings.contains(rep_on, `"ok":true`))
	testing.expect(t, strings.contains(rep_on, `"reduce_transparency":true`))
	testing.expect(t, strings.contains(rep_on, `"material_active":"none"`))
	testing.expect(t, strings.contains(rep_on, `"transparent":false`))
	testing.expect(t, h.appearance.current.reduce_transparency)
	testing.expect_value(t, h.material.active, dagda.Window_Material.None)
	testing.expect(t, !h.material.transparent)

	wi_on, _ := driver.server_dispatch_line(&srv, h.frame, nil, nil, {}, false, `{"op":"window-info"}`)
	defer delete(wi_on)
	testing.expect(t, strings.contains(wi_on, `"reduce_transparency":true`))
	testing.expect(t, strings.contains(wi_on, `"material_active":"none"`))

	// Invalid type rejected cleanly.
	rep_bad, _ := driver.server_dispatch_line(&srv, h.frame, nil, nil, {}, false, `{"op":"prefer","reduce_transparency":"yes"}`)
	defer delete(rep_bad)
	testing.expect(t, strings.contains(rep_bad, `"Invalid_Preference"`))
	testing.expect(t, h.appearance.current.reduce_transparency)

	// Toggle back off via prefer.
	rep_off, _ := driver.server_dispatch_line(&srv, h.frame, nil, nil, {}, false, `{"op":"prefer","reduce_transparency":false}`)
	defer delete(rep_off)
	testing.expect(t, strings.contains(rep_off, `"reduce_transparency":false`))
	testing.expect(t, !h.appearance.current.reduce_transparency)

	// Control-stdin toggle.
	changed, ok_ctrl := appearance_apply_control_line(&h, "reduce_transparency=1")
	testing.expect(t, ok_ctrl && changed)
	testing.expect(t, h.appearance.current.reduce_transparency)
	changed2, ok_ctrl2 := appearance_apply_control_line(&h, "reset")
	testing.expect(t, ok_ctrl2 && changed2)
	testing.expect(t, !h.appearance.current.reduce_transparency)
}

@(test)
test_material_damage_check_partial_repaint_parity :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: Mat_Test_App
	h: Host
	surf, ok := mat_test_init_host(t, &h, &a, 480, 320, .Mica)
	if !ok { return }
	defer mat_test_destroy_host(&h, surf)

	h.damage.check_enabled = true
	h.damage.check_record_only = true

	// 1. Opaque fallback mode: initial full paint + partial repaint of counter.
	testing.expect(t, host_render(&h))
	testing.expect(t, !h.damage.last_failure.failed)

	a.counter = 1
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_render(&h))
	testing.expect(t, h.damage.last_was_partial, "counter change should use partial repaint")
	testing.expect(t, !h.damage.last_failure.failed, "opaque fallback partial repaint must match full reference pixel-for-pixel")

	// 2. Simulated live transparent backdrop + translucent sheet + sidebar material region.
	a.palette.sheet = dagda.Color{22, 25, 32, 180}
	a.palette.letterbox = dagda.Color{0, 0, 0, 0}
	h.material.transparent = true
	h.material.active = .Mica
	h.material.applied = true
	h.material.last_requested = .Mica
	h.material.last_dark = true
	h.material.last_reduce = false
	h.material.last_viewport = h.viewport
	damage_invalidate_all(&h.damage)

	// Full paint with transparent sheet + punched-out sidebar material region.
	testing.expect(t, host_render(&h))
	testing.expect(t, !h.damage.last_failure.failed)

	// Partial repaint inside the transparent window must match full reference pixel-for-pixel!
	a.counter = 2
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_render(&h))
	testing.expect(t, h.damage.last_was_partial, "transparent counter change should use partial repaint")
	testing.expect(t, !h.damage.last_failure.failed, "transparent window partial repaint must match full reference pixel-for-pixel")

	// Verify sidebar region pixel actually preserved translucent alpha (< 255).
	rgba := sdl.ConvertSurface(surf, .RGBA32)
	if testing.expect(t, rgba != nil) {
		defer sdl.DestroySurface(rgba)
		px := ([^]u8)(rgba.pixels)
		// (20, 20) is inside the sidebar (0..180, 0..320) painted with alpha 188 over cleared (0,0,0,0).
		off := 20 * int(rgba.pitch) + 20 * 4
		testing.expectf(t, px[off + 3] == 188, "expected sidebar alpha 188 over cleared material region, got %d", px[off + 3])
	}
}

@(test)
test_material_region_on_opaque_window_keeps_background_opaque :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: Mat_Test_App
	h: Host
	surf, ok := mat_test_init_host(t, &h, &a, 480, 320, .None)
	if !ok { return }
	defer mat_test_destroy_host(&h, surf)

	// Clear the sidebar graphic fill so the sidebar region reveals the raw
	// alpha-0 hole directly while the rest of the window must stay opaque.
	a.graphics[0].fill = {0, 0, 0, 0}

	h.damage.check_enabled = true
	h.damage.check_record_only = true

	// First render resolves the element-backed sidebar region.
	testing.expect(t, host_render(&h))

	// Simulate live macOS/Linux per-region material on an opaque window
	// (window_material == .None -> active stays .None, regions_active == true).
	h.material.active = .None
	h.material.regions_active = true
	h.material.transparent = true
	h.material.applied = true
	h.material.last_requested = .None
	h.material.last_dark = material_effective_dark(&h)
	h.material.last_reduce = false
	h.material.last_viewport = h.viewport
	damage_invalidate_all(&h.damage)

	// Full paint + partial repaint must both keep non-region pixels opaque and
	// clear only the sidebar region to alpha 0.
	testing.expect(t, host_render(&h))
	testing.expect(t, !h.damage.last_failure.failed)

	a.counter = 1
	testing.expect(t, host_rebuild_frame(&h))
	// Keep sidebar transparent after canvas rebuild so we inspect the raw clear.
	a.graphics[0].fill = {0, 0, 0, 0}
	testing.expect(t, host_render(&h))
	testing.expect(t, h.damage.last_was_partial, "counter change should use partial repaint")
	testing.expect(t, !h.damage.last_failure.failed, "partial repaint with region on opaque window must match full reference")

	rgba := sdl.ConvertSurface(surf, .RGBA32)
	if testing.expect(t, rgba != nil) {
		defer sdl.DestroySurface(rgba)
		px := ([^]u8)(rgba.pixels)
		// Inside sidebar (0..180, 0..320): cleared to alpha 0.
		off_side := 20 * int(rgba.pitch) + 20 * 4
		testing.expectf(t, px[off_side + 3] == 0, "expected sidebar region alpha 0, got %d", px[off_side + 3])
		// Window centre outside card (300, 220): must stay fully opaque sheet (22, 25, 32, 255).
		off_mid := 220 * int(rgba.pitch) + 300 * 4
		testing.expectf(t, px[off_mid] == 22 && px[off_mid + 1] == 25 && px[off_mid + 2] == 32 && px[off_mid + 3] == 255,
			"expected opaque window centre (22,25,32,255), got (%d,%d,%d,%d)",
			px[off_mid], px[off_mid + 1], px[off_mid + 2], px[off_mid + 3])
		// Bottom-right corner (470, 310): must stay fully opaque sheet.
		off_corner := 310 * int(rgba.pitch) + 470 * 4
		testing.expectf(t, px[off_corner + 3] == 255, "expected opaque window corner alpha 255, got %d", px[off_corner + 3])
	}

	// window-info must report window material_requested=none and material_active=none
	// (NOT promoting the sidebar region's material into window material_active).
	wi, _ := host_driver_window_info_op(&h, {}, {})
	defer delete(wi)
	testing.expect(t, strings.contains(wi, `"material_requested":"none"`))
	testing.expect(t, strings.contains(wi, `"material_active":"none"`))
	testing.expect(t, strings.contains(wi, `"transparent":true`))
	testing.expect(t, strings.contains(wi, `"material":"sidebar"`))
}

@(test)
test_material_rounded_region_mask_and_canvas_scale :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: Mat_Test_App
	h: Host
	surf, ok := mat_test_init_host(t, &h, &a, 480, 320, .Mica)
	if !ok { return }
	defer mat_test_destroy_host(&h, surf)

	h.damage.check_enabled = true
	h.damage.check_record_only = true

	// Configure card (id=2, bounds={200, 24, 240, 120}) as a rounded material
	// region with corner_radius=12 and transparent fill so we can inspect the
	// rounded alpha-0 mask directly against the surrounding sheet (alpha 180).
	a.palette.sheet = dagda.Color{22, 25, 32, 180}
	testing.expect(t, host_render(&h))

	a.regions[0] = {id = 2, material = .Popover, corner_radius = 12}
	a.graphics[1].fill = {0, 0, 0, 0}
	a.graphics[1].corner_radius = 12
	material_resolve_regions(&h)
	testing.expect_value(t, len(h.material.resolved_regions), 1)
	testing.expect_value(t, h.material.resolved_regions[0].corner_radius, f32(12))

	h.material.active = .Mica
	h.material.regions_active = true
	h.material.transparent = true
	h.material.applied = true
	h.material.last_requested = .Mica
	h.material.last_dark = material_effective_dark(&h)
	h.material.last_reduce = false
	h.material.last_viewport = h.viewport
	clear(&h.material.last_regions)
	for reg in h.material.resolved_regions {
		append(&h.material.last_regions, reg)
	}
	damage_invalidate_all(&h.damage)

	testing.expect(t, host_render(&h))
	testing.expect(t, !h.damage.last_failure.failed)

	// Partial repaint inside the rounded region (updating counter label) must
	// match full repaint pixel-for-pixel.
	a.counter = 1
	testing.expect(t, host_rebuild_frame(&h))
	a.regions[0] = {id = 2, material = .Popover, corner_radius = 12}
	a.graphics[1].fill = {0, 0, 0, 0}
	a.graphics[1].corner_radius = 12
	material_resolve_regions(&h)
	clear(&h.material.last_regions)
	for reg in h.material.resolved_regions {
		append(&h.material.last_regions, reg)
	}
	testing.expect(t, host_render(&h))
	testing.expect(t, h.damage.last_was_partial, "counter change should use partial repaint")
	testing.expect(t, !h.damage.last_failure.failed, "rounded material region partial repaint must match full reference")

	rgba := sdl.ConvertSurface(surf, .RGBA32)
	if testing.expect(t, rgba != nil) {
		defer sdl.DestroySurface(rgba)
		px := ([^]u8)(rgba.pixels)
		// Card top-left is (200, 24). Its outer (1, 1) pixel at (201, 25) is
		// outside the r=12 arc and must keep the surrounding sheet (alpha 180).
		off_corner := 25 * int(rgba.pitch) + 201 * 4
		testing.expectf(t, px[off_corner + 3] == 180, "expected outer rounded corner (1,1) to keep sheet alpha 180, got %d", px[off_corner + 3])
		// Card interior (320, 100) is inside the rounded contour (and below text) -> alpha 0.
		off_inner := 100 * int(rgba.pitch) + 320 * 4
		testing.expectf(t, px[off_inner + 3] == 0, "expected rounded region interior alpha 0, got %d", px[off_inner + 3])
	}

	// Verify ID-resolved corner_radius scales with canvas transform.scale (2x viewport).
	h.viewport = {960, 640}
	testing.expect(t, host_rebuild_frame(&h))
	a.regions[0] = {id = 2, material = .Popover, corner_radius = 12}
	material_resolve_regions(&h)
	testing.expect_value(t, len(h.material.resolved_regions), 1)
	testing.expect_value(t, h.material.resolved_regions[0].corner_radius, f32(24))
}

@(test)
test_material_scroll_clip_opaque_guard_and_palette_dark :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: Mat_Test_App
	h: Host
	surf, ok := mat_test_init_host(t, &h, &a, 480, 320, .None)
	if !ok { return }
	defer mat_test_destroy_host(&h, surf)

	// 1. Opaque window guard: calling set_window_material on a window with
	// window_transparent == false must keep active == .None and transparent == false.
	h.material.window_transparent = false
	prev_host := dispatch_host
	dispatch_host = &h
	defer dispatch_host = prev_host
	set_window_material(.Mica)
	testing.expect_value(t, window_material_requested(), dagda.Window_Material.Mica)
	testing.expect_value(t, window_material_active(), dagda.Window_Material.None)
	testing.expect(t, !window_is_transparent())

	// 2. Scroll-container clipping: an ID-resolved region inside a clipped element
	// is intersected with el.clip_window and dropped when scrolled completely out.
	h.frame.elements[0].has_clip = true
	h.frame.elements[0].clip_window = {20, 40, 100, 120}
	material_resolve_regions(&h)
	testing.expect_value(t, len(h.material.resolved_regions), 1)
	testing.expect_value(t, h.material.resolved_regions[0].bounds, dagda.Rect{20, 40, 100, 120})

	h.frame.elements[0].clip_window = {300, 40, 100, 120} // disjoint from sidebar (0..180)
	material_resolve_regions(&h)
	testing.expect_value(t, len(h.material.resolved_regions), 0)

	// 3. Palette-driven dark mode sync: light sheet overrides dark system appearance.
	a.palette.sheet = dagda.Color{244, 245, 247, 234}
	testing.expect(t, !material_effective_dark(&h), "light palette sheet should select light backdrop tint")
	a.palette.sheet = dagda.Color{22, 25, 31, 228}
	testing.expect(t, material_effective_dark(&h), "dark palette sheet should select dark backdrop tint")
}

@(test)
test_material_region_lookup_and_translucent_over_opaque_window :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: Mat_Test_App
	h: Host
	surf, ok := mat_test_init_host(t, &h, &a, 480, 320, .None)
	if !ok { return }
	defer mat_test_destroy_host(&h, surf)

	h.damage.check_enabled = true
	h.damage.check_record_only = true

	// Initial render resolves {id = 1, material = .Sidebar}.
	testing.expect(t, host_render(&h))
	testing.expect_value(t, len(h.material.resolved_regions), 1)
	testing.expect_value(t, h.material.resolved_regions[0].id, dagda.Object_Id(1))

	prev_host := dispatch_host
	dispatch_host = &h
	defer dispatch_host = prev_host

	// Before regions_active is live (headless / Windows / reduce_transparency):
	// window_material_regions_active() is false and lookup returns .None.
	testing.expect(t, !window_material_regions_active())
	testing.expect_value(t, window_material_for_region(1), dagda.Window_Material.None)
	testing.expect_value(t, window_material_for_region(2), dagda.Window_Material.None)
	testing.expect_value(t, window_material_for_region(0), dagda.Window_Material.None)

	// Simulate live macOS/Linux per-region material on an opaque window
	// (window_material == .None -> active == .None, regions_active == true).
	h.material.active = .None
	h.material.regions_active = true
	h.material.transparent = true
	h.material.applied = true
	h.material.last_requested = .None
	h.material.last_dark = material_effective_dark(&h)
	h.material.last_reduce = false
	h.material.last_viewport = h.viewport

	testing.expect_value(t, window_material_active(), dagda.Window_Material.None)
	testing.expect(t, window_material_regions_active())
	testing.expect_value(t, window_material_for_region(1), dagda.Window_Material.Sidebar)
	testing.expect_value(t, window_material_for_region(2), dagda.Window_Material.None)
	testing.expect_value(t, window_material_for_region(0), dagda.Window_Material.None)

	// Clearing the region to .None in App.material_regions takes effect immediately.
	a.regions[0].material = .None
	testing.expect_value(t, window_material_for_region(1), dagda.Window_Material.None)

	// Explicit-bounds region with id set also resolves via window_material_for_region.
	a.regions[0] = {id = 2, bounds = {200, 24, 240, 120}, material = .Popover}
	testing.expect_value(t, window_material_for_region(2), dagda.Window_Material.Popover)

	// Restore sidebar region and render with region-aware fill alphas:
	// sidebar (id=1) paints translucent alpha 232 over the cleared region hole;
	// non-region card (id=2) and window background stay opaque (alpha 255).
	a.regions[0] = {id = 1, material = .Sidebar}
	a.graphics[0].fill = window_material_for_region(1) != .None ? dagda.Color{30, 34, 42, 232} : dagda.Color{30, 34, 42, 255}
	a.graphics[1].fill = window_material_for_region(2) != .None ? dagda.Color{38, 43, 53, 238} : dagda.Color{38, 43, 53, 255}
	damage_invalidate_all(&h.damage)

	testing.expect(t, host_render(&h))
	testing.expect(t, !h.damage.last_failure.failed)

	rgba := sdl.ConvertSurface(surf, .RGBA32)
	if testing.expect(t, rgba != nil) {
		defer sdl.DestroySurface(rgba)
		px := ([^]u8)(rgba.pixels)
		// Sidebar interior (20, 20): translucent fill over alpha-0 hole -> alpha 232.
		off_side := 20 * int(rgba.pitch) + 20 * 4
		testing.expectf(t, px[off_side + 3] == 232, "expected translucent sidebar alpha 232, got %d", px[off_side + 3])
		// Non-region card interior (320, 100): stays opaque -> alpha 255.
		off_card := 100 * int(rgba.pitch) + 320 * 4
		testing.expectf(t, px[off_card + 3] == 255, "expected opaque non-region card alpha 255, got %d", px[off_card + 3])
		// Window background (300, 220): stays opaque -> alpha 255.
		off_bg := 220 * int(rgba.pitch) + 300 * 4
		testing.expectf(t, px[off_bg + 3] == 255, "expected opaque window background alpha 255, got %d", px[off_bg + 3])
	}
}

@(test)
test_material_continuous_corner_style_clears_without_slivers :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: Mat_Test_App
	h: Host
	surf, ok := mat_test_init_host(t, &h, &a, 480, 320, .None)
	if !ok { return }
	defer mat_test_destroy_host(&h, surf)

	h.damage.check_enabled = true
	h.damage.check_record_only = true

	// Initial render populates frame so id=2 (card at {200, 24, 240, 120}) resolves.
	testing.expect(t, host_render(&h))

	// Configure card (id=2) with .Continuous corners (radius=20) on BOTH the
	// Material_Region and its Graphic with a translucent fill (alpha 200) over
	// an opaque sheet (alpha 255). With matching .Continuous corner clearing,
	// no pixel in the card's corner bounding box should ever be left at alpha 0.
	a.regions[0] = {id = 2, material = .Popover, corner_radius = 20, corner_style = .Continuous}
	a.graphics[1].fill = {38, 43, 53, 200}
	a.graphics[1].corner_radius = 20
	a.graphics[1].corner_style = .Continuous
	material_resolve_regions(&h)
	testing.expect_value(t, len(h.material.resolved_regions), 1)
	testing.expect_value(t, h.material.resolved_regions[0].corner_style, dagda.Corner_Style.Continuous)

	h.material.active = .None
	h.material.regions_active = true
	h.material.transparent = true
	h.material.applied = true
	h.material.last_requested = .None
	h.material.last_dark = material_effective_dark(&h)
	h.material.last_reduce = false
	h.material.last_viewport = h.viewport
	clear(&h.material.last_regions)
	for reg in h.material.resolved_regions {
		append(&h.material.last_regions, reg)
	}
	damage_invalidate_all(&h.damage)

	testing.expect(t, host_render(&h))
	testing.expect(t, !h.damage.last_failure.failed)

	rgba := sdl.ConvertSurface(surf, .RGBA32)
	if testing.expect(t, rgba != nil) {
		defer sdl.DestroySurface(rgba)
		px := ([^]u8)(rgba.pixels)
		zero_slivers := 0
		saw_outer_opaque := false
		saw_inner_translucent := false
		// Inspect the entire top-left corner quadrant [200..240, 24..64].
		for y in 24 ..< 64 {
			for x in 200 ..< 240 {
				a_px := px[y * int(rgba.pitch) + x * 4 + 3]
				if a_px == 0 {
					zero_slivers += 1
				} else if a_px == 255 {
					saw_outer_opaque = true
				} else if a_px == 200 {
					saw_inner_translucent = true
				}
			}
		}
		testing.expectf(t, zero_slivers == 0, "expected 0 alpha-0 corner slivers for .Continuous region, got %d", zero_slivers)
		testing.expect(t, saw_outer_opaque, "expected outer corner pixels to preserve opaque sheet alpha 255")
		testing.expect(t, saw_inner_translucent, "expected inner rounded corner pixels to have translucent alpha 200")
	}

	// Verify corner_style is reflected in the damage global hash (changing
	// .Continuous -> .Circular triggers full repaint, matching reference).
	hash_cont := damage_global_hash(&h, 480, 320, 1, 1)
	a.regions[0].corner_style = .Circular
	material_resolve_regions(&h)
	hash_circ := damage_global_hash(&h, 480, 320, 1, 1)
	testing.expect(t, hash_cont != hash_circ, "damage global hash must change when region corner_style changes")
}
