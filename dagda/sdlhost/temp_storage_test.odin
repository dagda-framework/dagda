#+test
package sdlhost

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(test)
test_temp_generation_outlives_next_rebuild :: proc(t: ^testing.T) {
	g: Temp_Generations
	defer temp_generations_destroy(&g)

	first := strings.clone("first generation", temp_generation_begin(&g))
	second := strings.clone("second generation", temp_generation_begin(&g))
	// The rebuild after the one that made `first` may still read it.
	testing.expect_value(t, first, "first generation")
	testing.expect_value(t, second, "second generation")

	_ = temp_generation_begin(&g)
	// The third rebuild reused the first arena; the second is untouched.
	testing.expect_value(t, second, "second generation")
	testing.expect_value(t, g.arenas[g.current].arena.total_used, uint(0))
	testing.expect_value(t, g.count, u64(3))
}

@(test)
test_temp_generations_stay_bounded :: proc(t: ^testing.T) {
	g: Temp_Generations
	defer temp_generations_destroy(&g)
	p: Temp_Pass
	defer temp_pass_destroy(&p)

	settled_gen, settled_pass: uint
	for i in 0 ..< 200 {
		a := temp_generation_begin(&g)
		for _ in 0 ..< 64 {
			_ = make([]u8, 1500, a)
		}
		pa := temp_pass_allocator(&p)
		for _ in 0 ..< 32 {
			_ = make([]u8, 2500, pa)
		}
		temp_pass_end(&p)
		if i == 10 {
			settled_gen = temp_generations_capacity(&g)
			settled_pass = temp_arena_capacity(&p.arena)
		}
	}
	testing.expect(t, settled_gen > 0)
	testing.expect_value(t, temp_generations_capacity(&g), settled_gen)
	testing.expect_value(t, temp_arena_capacity(&p.arena), settled_pass)
	testing.expect_value(t, p.resets, u64(200))
}

@(private = "file")
TS_LABELS :: 48

@(private = "file")
TS_App :: struct {
	elements: [TS_LABELS]dagda.Canvas_Element,
	builds:   int,
}

// The builder formats every label with the temp allocator, as apps do with
// fmt.tprintf: the text must stay valid until the next rebuild.
@(private = "file")
ts_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^TS_App)(data)
	a.builds += 1
	for i in 0 ..< TS_LABELS {
		a.elements[i] = {
			info = {id = dagda.Object_Id(100 + i), role = "ts.label"},
			kind = .Label,
			text = fmt.tprintf("Row %d of build %d", i, a.builds),
			bounds = {8, f32(8 + 14 * i), 300, 14},
		}
	}
	return {size = {320, 700}, elements = a.elements[:]}
}

@(private = "file")
ts_expect_labels :: proc(t: ^testing.T, h: ^Host, build: int) -> bool {
	for i in 0 ..< TS_LABELS {
		el, found := dagda.find(h.frame, dagda.Object_Id(100 + i))
		if !testing.expect(t, found) { return false }
		want := fmt.tprintf("Row %d of build %d", i, build)
		if !testing.expectf(t, el.text == want, "label %d: %q, want %q", i, el.text, want) { return false }
	}
	return true
}

@(test)
test_rebuild_temp_text_survives_paint_only_passes :: proc(t: ^testing.T) {
	// SDL state is process-wide: other tests init and quit it, and the
	// read-only inspect test counts every present.
	sync.mutex_guard(&sdl_test_mu)
	a: TS_App
	surf := sdl.CreateSurface(320, 700, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	defer sdl.DestroySurface(surf)
	h: Host
	h.renderer = sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, h.renderer != nil) { return }
	defer sdl.DestroyRenderer(h.renderer)
	h.viewport = {320, 700}
	h.app = App{title = "temp-storage-test", width = 320, height = 700, user_data = &a, canvas = ts_canvas}
	if !testing.expect(t, font_init_ex(&h.font, false)) { return }
	defer font_destroy(&h.font)

	// As the run loop does: everything outside a rebuild is pass memory.
	// Declared before the host's resources so it outlives their teardown;
	// the caller's temp allocator is back before the pass is destroyed.
	pass: Temp_Pass
	defer temp_pass_destroy(&pass)
	caller_temp := context.temp_allocator
	defer context.temp_allocator = caller_temp
	host_init_window_resources(&h, true, driven_clock = true, video_driver = "dummy")
	defer host_destroy_window_resources(&h)
	context.temp_allocator = temp_pass_allocator(&pass)

	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	temp_pass_end(&pass)
	first: [dynamic]u8
	defer delete(first)
	for i in 0 ..< 30 {
		// Paint-only passes: their temp memory is freed every pass and must
		// not take the frame's label text with it.
		_ = fmt.tprintf("pass scratch %d %s", i, strings.repeat("x", 400, context.temp_allocator))
		if !testing.expect(t, host_render(&h)) { return }
		if i == 0 {
			append(&first, ..ts_surface_bytes(surf))
		} else if !testing.expect(t, string(ts_surface_bytes(surf)) == string(first[:]), "a paint-only pass drew different pixels") {
			return
		}
		if !ts_expect_labels(t, &h, 1) { return }
		temp_pass_end(&pass)
	}

	settled: uint
	for build in 2 ..= 120 {
		if !testing.expect(t, host_rebuild_frame(&h)) { return }
		if !testing.expect(t, host_render(&h)) { return }
		temp_pass_end(&pass)
		if !testing.expect(t, host_render(&h)) { return }
		if !ts_expect_labels(t, &h, build) { return }
		temp_pass_end(&pass)
		if build == 10 {
			settled = temp_generations_capacity(&h.temp_generations)
		}
	}
	testing.expect(t, settled > 0)
	testing.expect_value(t, temp_generations_capacity(&h.temp_generations), settled)
}

@(private = "file")
ts_surface_bytes :: proc(surf: ^sdl.Surface) -> []u8 {
	return ([^]u8)(surf.pixels)[:int(surf.pitch) * int(surf.h)]
}
