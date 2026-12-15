#+test
package sdlhost

import "core:log"
import "core:math"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(test)
test_sdlhost_layout_wrap_stack_rtl_and_wrapped_text :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO}), "SDL_Init(VIDEO)") {
		return
	}
	defer sdl.Quit()

	font: Font
	if !font_init(&font) {
		return
	}
	defer font_destroy(&font)

	App_State :: struct {
		elems:        [6]dagda.Canvas_Element,
		label_styles: [4]dagda.Label_Style_Entry,
		wrap_ids:     [1]dagda.Object_Id,
		rtl:          bool,
		measured_sz:  dagda.Size,
		measured_ok:  bool,
	}

	build :: proc(ud: rawptr) -> dagda.Canvas {
		s := (^App_State)(ud)
		vp, ok := current_viewport()
		size := ok ? vp : dagda.Size{360, 420}
		s.elems = {
			{info = {id = 1, role = "bubble.bg"}, kind = .Rectangle},
			{info = {id = 2, role = "bubble.body"}, kind = .Label, text = "Layout containers measure wrapped labels through the shared shaping and bidi text engine so message bubbles grow cleanly."},
			{info = {id = 3, role = "chip.a"}, kind = .Label, text = "+1 3"},
			{info = {id = 4, role = "chip.b"}, kind = .Label, text = "Ship 2"},
			{info = {id = 5, role = "chip.c"}, kind = .Label, text = "LGTM 4"},
			{info = {id = 6, role = "bubble.badge"}, kind = .Label, text = "PIN"},
		}
		s.label_styles = {
			{id = 2, style = {font_size = f32(15), align = .Left, valign = .Top}},
			{id = 3, style = {font_size = f32(13), inset = f32(8), align = .Center, valign = .Middle}},
			{id = 4, style = {font_size = f32(13), inset = f32(8), align = .Center, valign = .Middle}},
			{id = 5, style = {font_size = f32(13), inset = f32(8), align = .Center, valign = .Middle}},
		}
		s.wrap_ids = {2}
		cv := dagda.Canvas{size = size, elements = s.elems[:]}

		chip_nodes := [?]dagda.Layout_Node{
			dagda.layout_element(2, height = dagda.layout_fixed(26)),
			dagda.layout_element(3, height = dagda.layout_fixed(26)),
			dagda.layout_element(4, height = dagda.layout_fixed(26)),
		}
		inner_col := [?]dagda.Layout_Node{
			dagda.layout_element(1),
			dagda.layout_wrap(chip_nodes[:], gap = 8, cross_gap = f32(6)),
		}
		stack_children := [?]dagda.Layout_Node{
			dagda.layout_element(0, width = dagda.layout_percent(100), height = dagda.layout_percent(100)),
			dagda.layout_column(inner_col[:], gap = 8, padding = dagda.layout_padding_all(12), align = .Stretch),
			dagda.layout_element(5, width = dagda.layout_fixed(44), height = dagda.layout_fixed(20), align_self = .End, valign = .Start),
		}
		dir := s.rtl ? dagda.Layout_Direction.RTL : dagda.Layout_Direction.LTR
		bubble := dagda.layout_stack(stack_children[:], align = .Stretch, max_width = 240, direction = dir)
		s.measured_sz, s.measured_ok = layout_measure_canvas(cv, bubble, avail_width = size.width - 32)
		_ = layout_canvas_in_rect(&cv, bubble, {16, 16, min(s.measured_sz.width, size.width - 32), s.measured_sz.height})
		return cv
	}

	st: App_State
	h := Host{
		viewport = {360, 420},
		font     = font,
		app = {
			user_data         = &st,
			canvas            = build,
			label_styles      = st.label_styles[:],
			wrap_text_targets = st.wrap_ids[:],
		},
	}
	defer {
		dagda.frame_destroy(&h.frame)
		font = h.font
	}

	dispatch_host = &h
	dispatch_in_builder = true
	cv_ltr := build(&st)
	dispatch_in_builder = false
	dispatch_host = nil

	testing.expect(t, st.measured_ok)
	testing.expect(t, st.measured_sz.width <= 240.01)
	testing.expect(t, st.measured_sz.height > 100)

	// Background fills the bubble stack; body wraps inside padding; badge sits top-right in LTR.
	bg := cv_ltr.elements[0].bounds
	body := cv_ltr.elements[1].bounds
	chip_a := cv_ltr.elements[2].bounds
	chip_b := cv_ltr.elements[3].bounds
	badge_ltr := cv_ltr.elements[5].bounds
	testing.expect(t, body.y >= bg.y + 11.9)
	testing.expect(t, chip_a.y >= body.y + body.height + 7.9)
	testing.expect(t, chip_b.x > chip_a.x)
	testing.expect(t, math.abs((badge_ltr.x + badge_ltr.width) - (bg.x + bg.width)) < 0.1)

	// Re-run in RTL: chips mirror right-to-left and badge pins top-left.
	st.rtl = true
	dispatch_host = &h
	dispatch_in_builder = true
	cv_rtl := build(&st)
	dispatch_in_builder = false
	dispatch_host = nil

	chip_a_rtl := cv_rtl.elements[2].bounds
	chip_b_rtl := cv_rtl.elements[3].bounds
	badge_rtl := cv_rtl.elements[5].bounds
	testing.expect(t, chip_a_rtl.x > chip_b_rtl.x)
	testing.expect(t, math.abs(badge_rtl.x - cv_rtl.elements[0].bounds.x) < 0.1)
}

@(test)
test_sdlhost_layout_fractional_text_scale_determinism :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	font: Font
	if !font_init(&font) {
		return
	}
	defer font_destroy(&font)

	scales := [?]f32{1.0, 1.25, 1.5, 1.75}
	prev_h: f32 = 0
	for s in scales {
		styles := [?]dagda.Label_Style_Entry{
			{id = 1, style = {font_size = 15 * s, inset = f32(8)}},
			{id = 2, style = {font_size = 15 * s, inset = f32(8)}},
		}
		elems_a := [?]dagda.Canvas_Element{
			{info = {id = 1, role = "chip.1"}, kind = .Label, text = "Alpha"},
			{info = {id = 2, role = "chip.2"}, kind = .Label, text = "Beta Gamma"},
		}
		elems_b := elems_a
		cv_a := dagda.Canvas{size = {180, 300}, elements = elems_a[:]}
		cv_b := dagda.Canvas{size = {180, 300}, elements = elems_b[:]}
		nodes := [?]dagda.Layout_Node{dagda.layout_element(0), dagda.layout_element(1)}
		root := dagda.layout_wrap(nodes[:], gap = 8, cross_gap = f32(6))

		sz_a, ok_a := layout_measure_canvas_with_font(cv_a, root, &font, 180, styles[:])
		sz_b, ok_b := layout_measure_canvas_with_font(cv_b, root, &font, 180, styles[:])
		testing.expect(t, ok_a && ok_b)
		testing.expect_value(t, sz_a, sz_b)
		testing.expect(t, sz_a.height >= prev_h)
		prev_h = sz_a.height

		testing.expect(t, layout_canvas_in_rect_with_font(&cv_a, root, {0, 0, 180, sz_a.height}, &font, styles[:]))
		testing.expect(t, layout_canvas_in_rect_with_font(&cv_b, root, {0, 0, 180, sz_b.height}, &font, styles[:]))
		testing.expect_value(t, elems_a[0].bounds, elems_b[0].bounds)
		testing.expect_value(t, elems_a[1].bounds, elems_b[1].bounds)
	}
}

// Software against a GPU renderer at 1x and 2x for laid-out Row, Column,
// Stack, Wrap, and RTL containers. Run on macOS with:
//   SDL_VIDEODRIVER=cocoa DAGDA_GPU_RENDERER=metal ./scripts/odin.sh test dagda/sdlhost \
//     -collection:dagda=. -define:ODIN_TEST_INLINE=true \
//     -define:ODIN_TEST_NAMES=sdlhost.test_layout_containers_gpu_parity
@(test)
test_layout_containers_gpu_parity :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	gpu := os.get_env("DAGDA_GPU_RENDERER", context.temp_allocator)
	if len(gpu) == 0 {
		log.infof("skipped: set DAGDA_GPU_RENDERER (and SDL_VIDEODRIVER) to compare a GPU renderer")
		return
	}
	if !sdl.Init({.VIDEO}) {
		log.warnf("skipped: SDL_Init(VIDEO) failed: %s", sdl.GetError())
		return
	}
	defer sdl.Quit()

	VP :: dagda.Size{400, 240}
	build_scene :: proc(elems: ^[8]dagda.Canvas_Element, gfx: ^[8]Graphic) -> dagda.Canvas {
		elems^ = {
			{info = {id = 1, role = "sidebar"}, kind = .Rectangle},
			{info = {id = 2, role = "main.bg"}, kind = .Rectangle},
			{info = {id = 3, role = "badge"}, kind = .Rectangle},
			{info = {id = 4, role = "chip.0"}, kind = .Rectangle},
			{info = {id = 5, role = "chip.1"}, kind = .Rectangle},
			{info = {id = 6, role = "chip.2"}, kind = .Rectangle},
			{info = {id = 7, role = "chip.3"}, kind = .Rectangle},
			{info = {id = 8, role = "rtl.bar"}, kind = .Rectangle},
		}
		gfx^ = {
			{id = 1, fill = {36, 48, 70, 255}},
			{id = 2, fill = {26, 32, 46, 255}},
			{id = 3, fill = {230, 170, 60, 255}},
			{id = 4, fill = {70, 120, 200, 255}},
			{id = 5, fill = {80, 165, 130, 255}},
			{id = 6, fill = {180, 95, 130, 255}},
			{id = 7, fill = {120, 110, 205, 255}},
			{id = 8, fill = {95, 145, 210, 255}},
		}
		cv := dagda.Canvas{size = VP, elements = elems[:]}
		chips := [?]dagda.Layout_Node{
			dagda.layout_element(3, width = dagda.layout_fixed(80), height = dagda.layout_fixed(28)),
			dagda.layout_element(4, width = dagda.layout_fixed(90), height = dagda.layout_fixed(28)),
			dagda.layout_element(5, width = dagda.layout_fixed(100), height = dagda.layout_fixed(28)),
			dagda.layout_element(6, width = dagda.layout_fixed(70), height = dagda.layout_fixed(28)),
		}
		col_kids := [?]dagda.Layout_Node{
			dagda.layout_wrap(chips[:], gap = 8, cross_gap = f32(8), direction = .RTL),
			dagda.layout_element(7, width = dagda.layout_fixed(120), height = dagda.layout_fixed(24), align_self = .End),
		}
		stack_kids := [?]dagda.Layout_Node{
			dagda.layout_element(1, width = dagda.layout_percent(100), height = dagda.layout_percent(100)),
			dagda.layout_column(col_kids[:], gap = 12, padding = dagda.layout_padding_all(12), align = .Stretch),
			dagda.layout_element(2, width = dagda.layout_fixed(24), height = dagda.layout_fixed(16), align_self = .End, valign = .Start),
		}
		split_kids := [?]dagda.Layout_Node{
			dagda.layout_element(0, width = dagda.layout_fixed(100), height = dagda.layout_percent(100)),
			dagda.layout_stack(stack_kids[:], align = .Stretch, grow = 1, shrink = 1, height = dagda.layout_percent(100)),
		}
		root := dagda.layout_row(split_kids[:], gap = 8, padding = dagda.layout_padding_all(8), align = .Stretch)
		_ = dagda.layout_compute(&cv, root)
		return cv
	}

	render_to :: proc(r: ^sdl.Renderer, cv: dagda.Canvas, gfx: []Graphic) -> bool {
		frame, ok := dagda.resolve_canvas(cv, VP)
		if !ok { return false }
		defer dagda.frame_destroy(&frame)
		h := Host{
			renderer = r,
			viewport = VP,
			frame    = frame,
			app      = {graphics = gfx},
		}
		host_draw(&h)
		return sdl.FlushRenderer(r)
	}

	px_rgb :: proc(s: ^sdl.Surface, x, y: i32) -> [3]u8 {
		r, g, b, a: u8
		_ = sdl.ReadSurfacePixel(s, x, y, &r, &g, &b, &a)
		return {r, g, b}
	}

	elems: [8]dagda.Canvas_Element
	gfx: [8]Graphic
	cv := build_scene(&elems, &gfx)

	for scale in 1 ..= 2 {
		w := i32(VP.width) * i32(scale)
		h_px := i32(VP.height) * i32(scale)
		surface := sdl.CreateSurface(w, h_px, .RGBA8888)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		sw := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, sw != nil) { return }
		ok_sw := render_to(sw, cv, gfx[:])
		sdl.DestroyRenderer(sw)
		if !testing.expect(t, ok_sw) { return }

		window := sdl.CreateWindow("layout-gpu", w, h_px, {.HIDDEN})
		if window == nil {
			log.warnf("skipped: CreateWindow: %s", sdl.GetError())
			return
		}
		defer sdl.DestroyWindow(window)
		cname := strings.clone_to_cstring(gpu, context.temp_allocator)
		gr := sdl.CreateRenderer(window, cname)
		if gr == nil {
			log.warnf("skipped: CreateRenderer(%s): %s", gpu, sdl.GetError())
			return
		}
		defer sdl.DestroyRenderer(gr)
		ow, oh: i32
		testing.expect(t, sdl.GetCurrentRenderOutputSize(gr, &ow, &oh))
		if !testing.expectf(t, ow == w && oh == h_px, "GPU output %dx%d, want %dx%d", ow, oh, w, h_px) { return }
		if !testing.expect(t, render_to(gr, cv, gfx[:])) { return }

		area := sdl.Rect{0, 0, w, h_px}
		read := sdl.RenderReadPixels(gr, &area)
		if !testing.expectf(t, read != nil, "RenderReadPixels: %s", sdl.GetError()) { return }
		defer sdl.DestroySurface(read)

		diffs := 0
		for y in 0 ..< h_px {
			for x in 0 ..< w {
				if px_rgb(read, x, y) != px_rgb(surface, x, y) {
					diffs += 1
				}
			}
		}
		testing.expectf(t, diffs == 0, "%dx %s vs software: %d differing pixels", scale, gpu, diffs)
	}
}
