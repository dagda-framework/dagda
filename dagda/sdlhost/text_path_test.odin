#+test
package sdlhost

import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(private = "file")
TP_Test_App :: struct {
	canvas_size:  dagda.Size,
	elements:     []dagda.Canvas_Element,
	label_styles: []dagda.Label_Style_Entry,
	styled_texts: []dagda.Styled_Text_Entry,
	text_paths:   []Text_Path_Entry,
}

@(private = "file")
tp_test_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^TP_Test_App)(data)
	return {size = a.canvas_size, elements = a.elements}
}

@(private = "file")
tp_test_destroy :: proc(h: ^Host) {
	text_path_cache_destroy(&h.text_path_cache)
	delete(h.text_paths)
	gradient_cache_destroy(&h.gradient_cache)
	delete(h.gradients)
	delete(h.gradient_stops)
	delete(h.rotations)
	delete(h.styled_texts)
	delete(h.styled_text_spans)
	delete(h.styled_text_aligns)
	delete(h.text_families)
	delete(h.label_styles)
	delete(h.button_styles)
	delete(h.toggle_buttons)
	delete(h.driver_menu_checks)
	delete(h.driver_menu_tree)
	delete(h.driver_menu_labels)
	delete(h.driver_menu_access_keys)
	delete(h.menu_walk_levels)
	menu_submenu_index_destroy(&h.submenu_index)
	font_destroy_textures(&h.font)
	font_destroy(&h.font)
	dagda.frame_destroy(&h.driver_frame)
	dagda.frame_destroy(&h.frame)
}

@(private = "file")
tp_count_non_bg :: proc(surface: ^sdl.Surface, r: dagda.Rect, bg: dagda.Color) -> int {
	x0 := max(i32(r.x) - 2, 0)
	y0 := max(i32(r.y) - 2, 0)
	x1 := min(i32(r.x + r.width) + 2, surface.w)
	y1 := min(i32(r.y + r.height) + 2, surface.h)
	n := 0
	for y in y0 ..< y1 {
		for x in x0 ..< x1 {
			cr, cg, cb, ca: u8
			_ = sdl.ReadSurfacePixel(surface, x, y, &cr, &cg, &cb, &ca)
			if abs(int(cr) - int(bg.r)) + abs(int(cg) - int(bg.g)) + abs(int(cb) - int(bg.b)) > 30 {
				n += 1
			}
		}
	}
	return n
}

@(test)
test_text_path_render_arcs_mixed_style_hangul_and_cache :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(640, 360, .RGBA8888)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	renderer := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, renderer != nil) { return }
	defer sdl.DestroyRenderer(renderer)

	spans := [2]dagda.Text_Style_Span{
		{start = 0, end = 4, style = {bold = true, color = dagda.Color{255, 110, 80, 255}, font_size = 22}},
		{start = 4, end = 10, style = {italic = true, color = dagda.Color{100, 230, 170, 255}, font_size = 22}},
	}
	poly := [2]dagda.Point{{340, 260}, {600, 260}}
	elems := [3]dagda.Canvas_Element{
		{info = {1, "arc.up"}, kind = .Label, text = "AV TOP"},
		{info = {2, "cubic.styled"}, kind = .Label, text = "BoldItalic"},
		{info = {3, "poly.hangul"}, kind = .Label, text = "To 한글"},
	}
	styles := [3]dagda.Label_Style_Entry{
		{id = 1, style = {font_size = 22, color = dagda.Color{245, 248, 255, 255}}},
		{id = 2, style = {font_size = 22, color = dagda.Color{245, 248, 255, 255}}},
		{id = 3, style = {font_size = 22, color = dagda.Color{245, 248, 255, 255}}},
	}
	styled := [1]dagda.Styled_Text_Entry{
		{id = 2, spans = spans[:]},
	}
	paths := [3]Text_Path_Entry{
		{
			id      = 1,
			path    = dagda.Path_Arc{center = {160, 180}, radii = {100, 100}, start = 200, sweep = 140},
			options = {align = .Center, side = .Outside},
		},
		{
			id      = 2,
			path    = dagda.Path_Cubic{p0 = {40, 270}, p1 = {120, 210}, p2 = {200, 320}, p3 = {300, 260}},
			options = {align = .Center},
		},
		{
			id      = 3,
			path    = dagda.Path_Polyline{points = poly[:], closed = false},
			options = {align = .Center},
		},
	}
	a := TP_Test_App{
		canvas_size  = {640, 360},
		elements     = elems[:],
		label_styles = styles[:],
		styled_texts = styled[:],
		text_paths   = paths[:],
	}

	h: Host
	h.renderer = renderer
	h.viewport = {640, 360}
	if !testing.expect(t, font_init(&h.font)) { return }
	h.app = {
		title        = "tp-test",
		width        = 640,
		height       = 360,
		user_data    = &a,
		canvas       = tp_test_canvas,
		label_styles = a.label_styles,
		styled_texts = a.styled_texts,
		text_paths   = a.text_paths,
	}
	defer tp_test_destroy(&h)

	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	testing.expect_value(t, len(h.frame.text_paths), 3)

	// Driver frame carries resolved text_paths and non-empty extents.
	df := host_driver_frame(&h)
	tp1, ok1 := dagda.text_path_of(df^, 1)
	testing.expect(t, ok1 && tp1.extent_window.width > 30 && tp1.extent_window.height > 15)

	// Hit-test finds ID 1 inside its measured extent.
	hit_id, hit_ok := dagda.hit_test_canvas(df^, {
		tp1.extent_window.x + tp1.extent_window.width * 0.5,
		tp1.extent_window.y + tp1.extent_window.height * 0.5,
	})
	testing.expect(t, hit_ok)
	testing.expect_value(t, hit_id, dagda.Object_Id(1))

	// Draw twice: verifies painted ink and cache reuse (3 entries, stable byte count).
	host_draw(&h)
	testing.expect(t, sdl.FlushRenderer(renderer))
	testing.expect_value(t, len(h.text_path_cache.entries), 3)
	bytes_first := h.text_path_cache.total_bytes
	testing.expect(t, bytes_first > 0)

	bg := dagda.Color{26, 31, 42, 255}
	for id in ([?]dagda.Object_Id{1, 2, 3}) {
		tp, ok := dagda.text_path_of(df^, id)
		testing.expect(t, ok)
		testing.expect(t, tp_count_non_bg(surface, tp.extent_window, bg) > 50)
	}

	host_draw(&h)
	testing.expect(t, sdl.FlushRenderer(renderer))
	testing.expect_value(t, len(h.text_path_cache.entries), 3)
	testing.expect_value(t, h.text_path_cache.total_bytes, bytes_first)

	// Verify explicit clockwise (+sweep) vs counter-clockwise (-sweep) arc orientation:
	// Upward clockwise arc (200° -> 340°, mid 270°) and downward CCW arc (160° -> 20°, mid 90°)
	// both travel left-to-right with ~0° upright midpoint tangent under .Outside.
	cw_entry := Text_Path_Entry{
		id      = 1,
		path    = dagda.Path_Arc{center = {160, 180}, radii = {100, 100}, start = 200, sweep = 140},
		options = {align = .Center, side = .Outside},
	}
	ccw_entry := Text_Path_Entry{
		id      = 1,
		path    = dagda.Path_Arc{center = {160, 180}, radii = {100, 100}, start = 160, sweep = -140},
		options = {align = .Center, side = .Outside},
	}
	cw_lay, cw_refs, cw_ok := text_path_build_layout(&h, h.frame.elements[0], cw_entry, 1)
	if testing.expect(t, cw_ok && len(cw_lay.placements) >= 2) {
		defer dagda.path_text_layout_destroy(&cw_lay)
		defer delete(cw_refs)
		first := cw_lay.placements[0]
		last := cw_lay.placements[len(cw_lay.placements) - 1]
		mid := cw_lay.placements[len(cw_lay.placements) / 2]
		testing.expect(t, first.pos.x < last.pos.x)
		testing.expect(t, first.pos.y < 180 && last.pos.y < 180)
		testing.expect(t, abs(mid.angle) < 15)
	}
	ccw_lay, ccw_refs, ccw_ok := text_path_build_layout(&h, h.frame.elements[0], ccw_entry, 1)
	if testing.expect(t, ccw_ok && len(ccw_lay.placements) >= 2) {
		defer dagda.path_text_layout_destroy(&ccw_lay)
		defer delete(ccw_refs)
		first := ccw_lay.placements[0]
		last := ccw_lay.placements[len(ccw_lay.placements) - 1]
		mid := ccw_lay.placements[len(ccw_lay.placements) / 2]
		testing.expect(t, first.pos.x < last.pos.x)
		testing.expect(t, first.pos.y > 180 && last.pos.y > 180)
		testing.expect(t, abs(mid.angle) < 15)
	}
}
