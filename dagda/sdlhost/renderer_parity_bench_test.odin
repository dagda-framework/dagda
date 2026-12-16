#+test
package sdlhost

import "core:log"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Renderer parity throughput benchmark (#319, #329).
//
// Full-frame 1200x800 repaint of 400 shapes (50x30) in five modes:
//   mode 0: 400 sharp opaque rectangles
//   mode 1: 400 rounded rectangles (r = 6)
//   mode 2: 400 rounded rectangles + translucent rounded overlay (1160x760, a = 128, r = 16)
//   mode 3: 400 rounded rectangles + translucent sharp scrim (1160x760, a = 128, r = 0)
//   mode 4: 400 rounded rectangles (r = 6), each immediately followed by a 2px line
//           crossing its rounded edge (overlap scene)
//
// Runs only with -define:DAGDA_RENDERER_BENCH=true (recommended with -o:speed
// and -define:ODIN_TEST_INLINE=true). Fails on frame-time regressions.

when #config(DAGDA_RENDERER_BENCH, false) {
	@(private = "file")
	RP_BW :: 1200
	@(private = "file")
	RP_BH :: 800
	@(private = "file")
	RP_BN :: 400
	@(private = "file")
	RP_MODES :: 5
	@(private = "file")
	RP_WARMUP :: 3
	@(private = "file")
	RP_FRAMES :: 20

	@(private = "file")
	RP_Bench_Scene :: struct {
		mode:     int,
		count:    int,
		elements: [RP_BN * 2 + 2]dagda.Canvas_Element,
		graphics: [RP_BN * 2 + 2]Graphic,
	}

	@(private = "file")
	rp_bench_build :: proc(user_data: rawptr) -> dagda.Canvas {
		s := (^RP_Bench_Scene)(user_data)
		n := 0
		s.elements[n] = {info = {id = 1, role = "bg"}, kind = .Rectangle, bounds = {0, 0, RP_BW, RP_BH}}
		s.graphics[n] = {id = 1, fill = {0xE8, 0xEC, 0xF2, 255}}
		n += 1
		if s.mode == 4 {
			for i in 0 ..< RP_BN {
				rect_id := dagda.Object_Id(100 + i * 2)
				line_id := dagda.Object_Id(100 + i * 2 + 1)
				x := f32(10 + (i % 20) * 58)
				y := f32(10 + (i / 20) * 38)
				s.elements[n] = {info = {id = rect_id, role = "b"}, kind = .Rectangle, bounds = {x, y, 50, 30}}
				s.graphics[n] = {id = rect_id, fill = {255, 255, 255, 255}, corner_radius = 6}
				n += 1
				// 2px line crossing the rounded rect's edge straight after it.
				s.elements[n] = {info = {id = line_id, role = "l"}, kind = .Line, bounds = {x - 4, y + 3, 18, 12}}
				s.graphics[n] = {id = line_id, start = {0, 0}, end = {1, 1}, stroke = {40, 80, 160, 255}, stroke_width = 2}
				n += 1
			}
		} else {
			for i in 0 ..< RP_BN {
				id := dagda.Object_Id(100 + i)
				x := f32(10 + (i % 20) * 58)
				y := f32(10 + (i / 20) * 38)
				s.elements[n] = {info = {id = id, role = "b"}, kind = .Rectangle, bounds = {x, y, 50, 30}}
				s.graphics[n] = {id = id, fill = {255, 255, 255, 255}, corner_radius = s.mode == 0 ? 0 : 6}
				n += 1
			}
			ov := dagda.Object_Id(5000)
			s.elements[n] = {info = {id = ov, role = "ov"}, kind = .Rectangle, bounds = {20, 20, RP_BW - 40, RP_BH - 40}}
			s.graphics[n] = {id = ov, fill = {0, 0, 0, s.mode == 2 || s.mode == 3 ? 128 : 0}, corner_radius = s.mode == 3 ? 0 : 16}
			n += 1
		}
		s.count = n
		return {size = {RP_BW, RP_BH}, elements = s.elements[:n]}
	}

	@(test)
	test_renderer_parity_bench :: proc(t: ^testing.T) {
		sync.mutex_guard(&sdl_test_mu)
		gpu := os.get_env("DAGDA_GPU_RENDERER", context.temp_allocator)
		if !sdl.Init({.VIDEO}) {
			testing.fail_now(t, "SDL_Init(VIDEO) failed")
		}
		defer sdl.Quit()

		window := sdl.CreateWindow("renderer-parity-bench", RP_BW, RP_BH, {.HIDDEN})
		if !testing.expectf(t, window != nil, "CreateWindow failed: %s", sdl.GetError()) {
			return
		}
		defer sdl.DestroyWindow(window)

		driver_name := len(gpu) > 0 ? gpu : "software"
		cname := strings.clone_to_cstring(driver_name, context.temp_allocator)
		gr := sdl.CreateRenderer(window, cname)
		if !testing.expectf(t, gr != nil, "CreateRenderer(%s) failed: %s", driver_name, sdl.GetError()) {
			return
		}
		defer sdl.DestroyRenderer(gr)

		rname := string(sdl.GetRendererName(gr))
		mean_ms: [RP_MODES]f64
		median_ms: [RP_MODES]f64

		for mode in 0 ..< RP_MODES {
			s := new(RP_Bench_Scene)
			defer free(s)
			s.mode = mode
			_ = rp_bench_build(s)
			h := Host{
				renderer = gr,
				viewport = {RP_BW, RP_BH},
				app = {
					user_data = s,
					canvas    = rp_bench_build,
					graphics  = s.graphics[:s.count],
				},
			}
			damage_init(&h.damage, true) // full repaint every frame
			defer {
				damage_destroy(&h.damage)
				gradient_cache_destroy(&h.gradient_cache)
				surface_cache_destroy(&h.surface_cache)
				shadow_cache_destroy(&h.shadow_cache)
				delete(h.rotations)
				delete(h.shadows)
				delete(h.gradients)
				delete(h.gradient_stops)
				delete(h.label_styles)
				delete(h.button_styles)
				delete(h.toggle_buttons)
				delete(h.driver_menu_checks)
				delete(h.driver_menu_tree)
				delete(h.driver_menu_labels)
				delete(h.driver_menu_access_keys)
				delete(h.menu_walk_levels)
				menu_submenu_index_destroy(&h.submenu_index)
				dagda.frame_destroy(&h.driver_frame)
				dagda.frame_destroy(&h.frame)
			}
			if !testing.expect(t, host_rebuild_frame(&h)) {
				return
			}
			for _ in 0 ..< RP_WARMUP {
				host_draw(&h)
				sdl.RenderPresent(gr)
			}

			samples: [RP_FRAMES]f64
			total_start := time.tick_now()
			for fi in 0 ..< RP_FRAMES {
				t0 := time.tick_now()
				host_draw(&h)
				sdl.RenderPresent(gr)
				samples[fi] = time.duration_milliseconds(time.tick_since(t0))
			}
			mean_ms[mode] = time.duration_milliseconds(time.tick_since(total_start)) / RP_FRAMES
			slice.sort(samples[:])
			median_ms[mode] = samples[RP_FRAMES / 2]

			log.infof(
				"BENCH renderer=%s mode=%d mean=%.2f ms median=%.2f ms",
				rname, mode, mean_ms[mode], median_ms[mode],
			)
		}

		// Timing regression gates (catching any per-shape GPU stall while
		// accommodating 60Hz/120Hz display sync and shared CI runners).
		if rname == "metal" {
			ceiling := max(mean_ms[0] * 3.0, 25.0)
			for mode in 1 ..< 4 {
				testing.expectf(t, mean_ms[mode] <= ceiling,
					"metal mode %d regressed: %.2f ms > ceiling %.2f ms (mode 0 = %.2f ms)",
					mode, mean_ms[mode], ceiling, mean_ms[0])
			}
			overlap_ceiling := max(mean_ms[0] * 4.0, 35.0)
			testing.expectf(t, mean_ms[4] <= overlap_ceiling,
				"metal mode 4 (overlap) regressed: %.2f ms > ceiling %.2f ms (mode 0 = %.2f ms)",
				mean_ms[4], overlap_ceiling, mean_ms[0])
		} else if rname == "opengl" {
			ceiling1 := max(mean_ms[0] * 12.0, 120.0)
			testing.expectf(t, mean_ms[1] <= ceiling1,
				"opengl mode 1 regressed: %.2f ms > ceiling %.2f ms (mode 0 = %.2f ms)",
				mean_ms[1], ceiling1, mean_ms[0])
			overlay_ceiling := mean_ms[1] * 2.5 + 25.0
			for mode in 2 ..< 4 {
				testing.expectf(t, mean_ms[mode] <= overlay_ceiling,
					"opengl mode %d regressed: %.2f ms > ceiling %.2f ms (mode 1 = %.2f ms)",
					mode, mean_ms[mode], overlay_ceiling, mean_ms[1])
			}
			overlap_ceiling := mean_ms[1] * 3.5 + 40.0
			testing.expectf(t, mean_ms[4] <= overlap_ceiling,
				"opengl mode 4 (overlap) regressed: %.2f ms > ceiling %.2f ms (mode 1 = %.2f ms)",
				mean_ms[4], overlap_ceiling, mean_ms[1])
		}
	}
}
