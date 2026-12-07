#+test
package sdlhost

import "core:encoding/json"
import "core:math"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

@(private = "file")
layout_test_pixel_rgb :: proc(surface: ^sdl.Surface, x, y: i32) -> [3]u8 {
	r, g, b, a: u8
	_ = sdl.ReadSurfacePixel(surface, x, y, &r, &g, &b, &a)
	return {r, g, b}
}

// Caller must hold sdl_test_mu and have SDL initialized.
// Teardown order (LIFO defers on every return path):
//   1. Destroy renderer-owned glyph textures and write mutated Font state back.
//   2. Destroy the software renderer while its backing surface is still alive.
//   3. Destroy the surface on failure (caller destroys it when ok == true).
@(private = "file")
layout_test_render_surface :: proc(
	t: ^testing.T,
	font: ^Font,
	viewport: dagda.Size,
	pixel_scale: i32,
	canvas: dagda.Canvas,
) -> (surface: ^sdl.Surface, frame: dagda.Frame, tree_json: string, ok: bool) {
	pw := i32(viewport.width) * pixel_scale
	ph := i32(viewport.height) * pixel_scale
	surf := sdl.CreateSurface(pw, ph, .RGBA32)
	if surf == nil {
		return nil, {}, "", false
	}
	keep_surface := false
	defer if !keep_surface {
		sdl.DestroySurface(surf)
	}

	renderer := sdl.CreateSoftwareRenderer(surf)
	if renderer == nil {
		return nil, {}, "", false
	}
	defer sdl.DestroyRenderer(renderer)

	resolved, r_ok := dagda.resolve_canvas(canvas, viewport)
	if !r_ok {
		return nil, {}, "", false
	}
	keep_frame := false
	defer if !keep_frame {
		dagda.frame_destroy(&resolved)
	}

	h := Host{
		renderer = renderer,
		viewport = viewport,
		frame    = resolved,
		font     = font^,
	}
	defer {
		font_destroy_textures(&h.font)
		font^ = h.font
	}
	host_draw(&h)
	_ = sdl.RenderPresent(renderer)

	// Verify host_tree JSON at this scale matches resolved bounds and pixels.
	scale_x, scale_y := host_render_scale(&h)
	testing.expectf(t, math.abs(scale_x - f32(pixel_scale)) < 0.01, "scale_x got %v want %v", scale_x, pixel_scale)
	testing.expectf(t, math.abs(scale_y - f32(pixel_scale)) < 0.01, "scale_y got %v want %v", scale_y, pixel_scale)

	info, info_ok := host_view_info(&h)
	if !info_ok {
		return nil, {}, "", false
	}
	b: strings.Builder
	strings.builder_init(&b)
	driver.write_tree(&b, h.frame, info)
	keep_surface = true
	keep_frame = true
	return surf, resolved, strings.to_string(b), true
}

@(test)
test_sdlhost_layout_measured_text :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	font: Font
	if !font_init(&font) {
		return
	}
	defer font_destroy(&font)

	short_lbl := dagda.Canvas_Element{info = {id = 1, role = "s"}, kind = .Label, text = "Hi"}
	long_lbl := dagda.Canvas_Element{info = {id = 2, role = "l"}, kind = .Label, text = "Hello Layout World"}
	multi_lbl := dagda.Canvas_Element{info = {id = 3, role = "m"}, kind = .Label, text = "Line 1\nLine 2\nLine 3"}
	btn := dagda.Canvas_Element{info = {id = 4, role = "b"}, kind = .Button, text = "Increment"}

	s_short := measure_canvas_element_with_font(&font, short_lbl)
	s_long := measure_canvas_element_with_font(&font, long_lbl)
	s_multi := measure_canvas_element_with_font(&font, multi_lbl)
	s_btn := measure_canvas_element_with_font(&font, btn)

	testing.expect(t, s_short.width > 0 && s_short.height > 0)
	testing.expect(t, s_long.width > s_short.width)
	testing.expect(t, s_multi.height > s_short.height * 2)
	testing.expect(t, s_btn.width > 0 && s_btn.height >= 40)

	// Custom label font size scales the measured box.
	styles := [?]dagda.Label_Style_Entry{
		{id = 1, style = {font_size = f32(48)}},
	}
	s_big := measure_canvas_element_with_font(&font, short_lbl, styles[:])
	testing.expect(t, s_big.width > s_short.width && s_big.height > s_short.height)
}

@(test)
test_sdlhost_layout_two_scale_resolve_and_pixels :: proc(t: ^testing.T) {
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

	// Build a centred column with a measured label, a measured button, and an
	// absolute badge outside the layout tree.
	build_laid_out_canvas :: proc(font: ^Font, viewport: dagda.Size, elems: ^[3]dagda.Canvas_Element) -> (dagda.Canvas, bool) {
		elems^ = {
			{info = {id = 1, role = "counter.value"}, kind = .Label, text = "42"},
			{info = {id = 2, role = "counter.increment"}, kind = .Button, text = "Increment"},
			{info = {id = 3, role = "badge"}, kind = .Label, text = "v6", bounds = {12, 12, 56, 36}},
		}
		canvas := dagda.Canvas{size = viewport, elements = elems[:]}
		items := [?]dagda.Layout_Node{
			dagda.layout_element(0, width = dagda.layout_fixed(180)),
			dagda.layout_element(1, width = dagda.layout_fixed(180)),
		}
		root := dagda.layout_column(items[:], gap = 12, padding = dagda.layout_padding_all(16), align = .Center, justify = .Center)
		ok := layout_canvas_with_font(&canvas, root, font)
		return canvas, ok
	}

	vp := dagda.Size{400, 300}
	elems_1x, elems_2x: [3]dagda.Canvas_Element
	c1, ok_c1 := build_laid_out_canvas(&font, vp, &elems_1x)
	c2, ok_c2 := build_laid_out_canvas(&font, vp, &elems_2x)
	testing.expect(t, ok_c1 && ok_c2)

	surf1, f1, tree1_str, ok1 := layout_test_render_surface(t, &font, vp, 1, c1)
	testing.expect(t, ok1)
	if !ok1 {
		return
	}
	defer sdl.DestroySurface(surf1)
	defer dagda.frame_destroy(&f1)
	defer delete(tree1_str)

	surf2, f2, tree2_str, ok2 := layout_test_render_surface(t, &font, vp, 2, c2)
	testing.expect(t, ok2)
	if !ok2 {
		return
	}
	defer sdl.DestroySurface(surf2)
	defer dagda.frame_destroy(&f2)
	defer delete(tree2_str)

	// 1. Logical resolved bounds are identical across 1x and 2x display scales.
	for id in ([?]dagda.Object_Id{1, 2, 3}) {
		e1, found1 := dagda.find(f1, id)
		e2, found2 := dagda.find(f2, id)
		testing.expect(t, found1 && found2)
		testing.expect_value(t, e1.bounds, e2.bounds)
		testing.expect_value(t, e1.canvas_bounds, e2.canvas_bounds)
	}

	// 2. Tree JSON reports identical logical bounds and 2x drawn_pixels at 2x scale.
	Tree_Rect :: struct {
		x, y, width, height: f32,
	}
	Tree_Px_Rect :: struct {
		x, y, width, height: i32,
	}
	Tree_Element :: struct {
		id:           u64,
		bounds:       Tree_Rect,
		drawn:        Tree_Rect,
		drawn_pixels: Tree_Px_Rect,
	}
	Tree_Doc :: struct {
		elements: []Tree_Element,
	}
	doc1, doc2: Tree_Doc
	testing.expect(t, json.unmarshal(transmute([]u8)tree1_str, &doc1) == nil)
	defer delete(doc1.elements)
	testing.expect(t, json.unmarshal(transmute([]u8)tree2_str, &doc2) == nil)
	defer delete(doc2.elements)
	testing.expect_value(t, len(doc1.elements), 3)
	testing.expect_value(t, len(doc2.elements), 3)

	for i in 0 ..< 3 {
		testing.expect_value(t, doc1.elements[i].bounds, doc2.elements[i].bounds)
		testing.expect_value(t, doc1.elements[i].drawn, doc1.elements[i].bounds)
		testing.expect_value(t, doc2.elements[i].drawn, doc2.elements[i].bounds)
		p1 := doc1.elements[i].drawn_pixels
		p2 := doc2.elements[i].drawn_pixels
		testing.expect_value(t, p2.x, p1.x * 2)
		testing.expect_value(t, p2.y, p1.y * 2)
		testing.expect_value(t, p2.width, p1.width * 2)
		testing.expect_value(t, p2.height, p1.height * 2)
	}

	// 3. Rendered pixels match drawn_pixels borders on both 1x and 2x surfaces.
	check_box_pixels :: proc(t: ^testing.T, surf: ^sdl.Surface, px: Tree_Px_Rect, name: string) {
		mid_y := px.y + px.height / 2
		left := px.x
		right := px.x + px.width - 1
		bg_l := layout_test_pixel_rgb(surf, left - 1, mid_y)
		edge_l := layout_test_pixel_rgb(surf, left, mid_y)
		edge_r := layout_test_pixel_rgb(surf, right, mid_y)
		bg_r := layout_test_pixel_rgb(surf, right + 1, mid_y)
		testing.expectf(t, edge_l != bg_l, "%s left edge matches bg (%v)", name, edge_l)
		testing.expectf(t, edge_r != bg_r, "%s right edge matches bg (%v)", name, edge_r)
		testing.expectf(t, edge_l == edge_r, "%s left/right border mismatch (%v vs %v)", name, edge_l, edge_r)
	}
	check_box_pixels(t, surf1, doc1.elements[0].drawn_pixels, "1x label")
	check_box_pixels(t, surf1, doc1.elements[1].drawn_pixels, "1x button")
	check_box_pixels(t, surf2, doc2.elements[0].drawn_pixels, "2x label")
	check_box_pixels(t, surf2, doc2.elements[1].drawn_pixels, "2x button")

	// 4. Resize re-centers the column and keeps hit-testing aligned.
	vp_wide := dagda.Size{640, 480}
	elems_wide: [3]dagda.Canvas_Element
	c_wide, ok_wide := build_laid_out_canvas(&font, vp_wide, &elems_wide)
	testing.expect(t, ok_wide)
	f_wide, ok_fw := dagda.resolve_canvas(c_wide, vp_wide)
	testing.expect(t, ok_fw)
	defer dagda.frame_destroy(&f_wide)
	btn_wide, found_bw := dagda.find(f_wide, 2)
	testing.expect(t, found_bw)
	testing.expect(t, math.abs(btn_wide.bounds.x - (640 - 180) * 0.5) < 0.01)
	hit_id, hit_ok := dagda.hit_test(f_wide, {btn_wide.bounds.x + btn_wide.bounds.width * 0.5, btn_wide.bounds.y + btn_wide.bounds.height * 0.5})
	testing.expect(t, hit_ok && hit_id == 2)
}
