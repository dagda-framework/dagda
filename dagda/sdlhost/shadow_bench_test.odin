#+test
package sdlhost

import "core:fmt"
import "core:log"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Many shadowed cards per frame (#310 review): N rounded cards (12 pt
// radius, opaque white, shadow offset 0,4, blur 16, black at alpha 77) on a
// 1440 x 900 canvas drawn at 2x (2880 x 1800 output), with and without
// shadows, everything cached, for N = 10, 30 and 60 in two layouts:
//
//   dense:  160 x 100 pt cards, 8 columns, 16 / 8 pt gaps, so each shadow
//           falls on the cards before it;
//   spaced: 112 x 70 pt cards, 10 columns, 30 / 40 pt gaps, so no shadow
//           reaches an earlier card (smaller cards, so 60 fit).
//
// Logs the median and p95 frame (host_draw, flush and present), the median
// time inside the shadow code, and readbacks per frame. Runs only with
// -define:DAGDA_SHADOW_BENCH=true (use -o:speed). With DAGDA_GPU_RENDERER
// set (macOS: SDL_VIDEODRIVER=cocoa DAGDA_GPU_RENDERER=metal and
// -define:ODIN_TEST_INLINE=true) it also runs on that renderer in a hidden
// window. It asserts that batching changes no pixel on either renderer.

when #config(DAGDA_SHADOW_BENCH, false) {
	@(private = "file")
	BENCH_FRAMES :: 100
	@(private = "file")
	BENCH_WARMUP :: 15
	@(private = "file")
	BENCH_MAX :: 60
	@(private = "file")
	BW :: 2880
	@(private = "file")
	BH :: 1800

	@(private = "file")
	Bench_App :: struct {
		elements: [BENCH_MAX + 1]dagda.Canvas_Element,
		graphics: [BENCH_MAX + 1]Graphic,
		count:    int,
	}

	@(private = "file")
	bench_canvas :: proc(data: rawptr) -> dagda.Canvas {
		a := (^Bench_App)(data)
		return {size = {1440, 900}, elements = a.elements[:a.count + 1]}
	}

	@(private = "file")
	bench_init :: proc(a: ^Bench_App, n: int, with_shadow, spaced: bool) {
		a.count = n
		a.elements[0] = {info = {1, "bg"}, kind = .Rectangle, bounds = {0, 0, 1440, 900}}
		a.graphics[0] = {id = 1, fill = {232, 236, 242, 255}}
		for i in 0 ..< n {
			bounds := dagda.Rect{20 + f32(i % 8) * 176, 20 + f32(i / 8) * 108, 160, 100}
			if spaced {
				bounds = {40 + f32(i % 10) * 142, 40 + f32(i / 10) * 110, 112, 70}
			}
			id := dagda.Object_Id(100 + i)
			a.elements[i + 1] = {info = {id, "bench.card"}, kind = .Rectangle, bounds = bounds}
			a.graphics[i + 1] = {id = id, fill = {255, 255, 255, 255}, corner_radius = 12}
			if with_shadow {
				a.graphics[i + 1].shadow = {offset = {0, 4}, blur = 16, color = {0, 0, 0, 77}}
			}
		}
	}

	@(private = "file")
	Bench_Result :: struct {
		median, p95, shadow, readbacks: f64,
	}

	// bench_run draws n cards for BENCH_FRAMES frames; keep receives the
	// last frame's pixels (RGBA32).
	@(private = "file")
	bench_run :: proc(t: ^testing.T, renderer: ^sdl.Renderer, n: int, with_shadow, spaced: bool, keep: []u8) -> (res: Bench_Result, ok: bool) {
		a := new(Bench_App)
		defer free(a)
		bench_init(a, n, with_shadow, spaced)
		h: Host
		h.renderer = renderer
		h.viewport = {1440, 900}
		h.app = {title = "shadow-bench", width = 1440, height = 900, user_data = a, canvas = bench_canvas, graphics = a.graphics[:n + 1]}
		if !testing.expect(t, host_rebuild_frame(&h)) { return }
		defer {
			shadow_cache_destroy(&h.shadow_cache)
			delete(h.shadows)
			delete(h.gradients)
			delete(h.gradient_stops)
			delete(h.rotations)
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
		frames, shadows: [BENCH_FRAMES]f64
		rb0: u64
		for f in 0 ..< BENCH_WARMUP + BENCH_FRAMES {
			if f == BENCH_WARMUP {
				when !#config(DAGDA_SHADOW_BENCH_HEAD, false) { rb0 = h.shadow_cache.readbacks }
			}
			before := h.shadow_cache.paint_time
			start := time.tick_now()
			host_draw(&h)
			_ = sdl.FlushRenderer(renderer)
			if f == BENCH_WARMUP + BENCH_FRAMES - 1 {
				// The last frame's pixels, read before present (not timed).
				spent := time.tick_since(start)
				area := sdl.Rect{0, 0, BW, BH}
				read := sdl.RenderReadPixels(renderer, &area)
				if read != nil {
					conv := sdl.ConvertSurface(read, .RGBA32)
					if conv != nil {
						for y in 0 ..< BH {
							copy(keep[y * BW * 4:][:BW * 4], ([^]u8)(conv.pixels)[y * int(conv.pitch):][:BW * 4])
						}
						sdl.DestroySurface(conv)
					}
					sdl.DestroySurface(read)
				}
				p := time.tick_now()
				_ = sdl.RenderPresent(renderer)
				frames[f - BENCH_WARMUP] = time.duration_milliseconds(spent + time.tick_since(p))
			} else {
				_ = sdl.RenderPresent(renderer)
				if f >= BENCH_WARMUP {
					frames[f - BENCH_WARMUP] = time.duration_milliseconds(time.tick_since(start))
				}
			}
			if f >= BENCH_WARMUP {
				shadows[f - BENCH_WARMUP] = time.duration_milliseconds(h.shadow_cache.paint_time - before)
			}
		}
		when !#config(DAGDA_SHADOW_BENCH_HEAD, false) {
			res.readbacks = f64(h.shadow_cache.readbacks - rb0) / BENCH_FRAMES
		}
		slice.sort(frames[:])
		slice.sort(shadows[:])
		res.median = frames[BENCH_FRAMES / 2]
		res.p95 = frames[BENCH_FRAMES * 95 / 100]
		res.shadow = shadows[BENCH_FRAMES / 2]
		if with_shadow {
			testing.expect_value(t, h.shadow_cache.rasters, u64(n))
		}
		return res, true
	}

	@(private = "file")
	count_diffs :: proc(a, b: []u8) -> int {
		d := 0
		for i := 0; i < len(a); i += 4 {
			if a[i] != b[i] || a[i + 1] != b[i + 1] || a[i + 2] != b[i + 2] { d += 1 }
		}
		return d
	}

	@(private = "file")
	set_batching :: proc(on: bool) {
		when !#config(DAGDA_SHADOW_BENCH_HEAD, false) { shadow_batching = on }
	}

	@(private = "file")
	bench_renderer :: proc(t: ^testing.T, r: ^sdl.Renderer, name: string, report: ^strings.Builder, sw_ref: ^map[int][]u8) {
		buf := make([]u8, BW * BH * 4)
		defer delete(buf)
		unbatched := make([]u8, BW * BH * 4)
		defer delete(unbatched)
		for spaced in ([2]bool{false, true}) {
			for n in ([3]int{10, 30, 60}) {
				for sh in ([2]bool{false, true}) {
					set_batching(true)
					res, ok := bench_run(t, r, n, sh, spaced, buf)
					if !ok { return }
					fmt.sbprintf(report, "%-8s %-6s %3d  %-5v  frame %8.3f ms (p95 %8.3f)  shadow %8.3f ms  readbacks %6.2f",
						name, spaced ? "spaced" : "dense", n, sh, res.median, res.p95, res.shadow, res.readbacks)
					key := (int(spaced) * 100 + n) * 2 + int(sh)
					if sw_ref != nil {
						sw_ref[key] = slice.clone(buf)
					} else if ref, has := (^map[int][]u8)(context.user_ptr)[key]; has {
						fmt.sbprintf(report, "  vs software: %d px differ", count_diffs(buf, ref))
					}
					strings.write_byte(report, '\n')
					when !#config(DAGDA_SHADOW_BENCH_HEAD, false) {
						if sh {
							// Batching must not change a pixel.
							set_batching(false)
							_, _ = bench_run(t, r, n, sh, spaced, unbatched)
							set_batching(true)
							d := count_diffs(buf, unbatched)
							testing.expectf(t, d == 0, "%s %s %d: batching changes %d pixels", name, spaced ? "spaced" : "dense", n, d)
						}
					}
				}
			}
		}
	}

	@(test)
	test_shadow_many_cards_bench :: proc(t: ^testing.T) {
		sync.mutex_guard(&sdl_test_mu)
		report: strings.Builder
		strings.builder_init(&report)
		defer strings.builder_destroy(&report)
		strings.write_string(&report, "\n")
		sw_ref: map[int][]u8
		defer {
			for _, v in sw_ref { delete(v) }
			delete(sw_ref)
		}
		{
			surface := sdl.CreateSurface(BW, BH, .RGBA8888)
			if !testing.expect(t, surface != nil) { return }
			defer sdl.DestroySurface(surface)
			sw := sdl.CreateSoftwareRenderer(surface)
			if !testing.expect(t, sw != nil) { return }
			defer sdl.DestroyRenderer(sw)
			bench_renderer(t, sw, "software", &report, &sw_ref)
		}
		gpu := os.get_env("DAGDA_GPU_RENDERER", context.temp_allocator)
		if len(gpu) > 0 && sdl.Init({.VIDEO}) {
			defer sdl.Quit()
			window := sdl.CreateWindow("shadow-bench", BW, BH, {.HIDDEN})
			if window != nil {
				defer sdl.DestroyWindow(window)
				gr := sdl.CreateRenderer(window, strings.clone_to_cstring(gpu, context.temp_allocator))
				if gr != nil {
					defer sdl.DestroyRenderer(gr)
					_ = sdl.SetRenderVSync(gr, 0)
					context.user_ptr = &sw_ref
					bench_renderer(t, gr, gpu, &report, nil)
				}
			}
		}
		log.info(strings.to_string(report))
	}
}
