#+test
package sdlhost

import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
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
