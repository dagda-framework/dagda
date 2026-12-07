#+test
package sdlhost

import "core:mem"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Minimal valid 1x1 bright-green uncompressed PNG (RGBA 0, 255, 0, 255).
@(private = "file")
ROT_GREEN_PNG := [?]u8{
	0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
	0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
	0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
	0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
	0x89, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x44, 0x41,
	0x54, 0x78, 0x9C, 0x63, 0x60, 0xF8, 0xCF, 0xF0,
	0x1F, 0x00, 0x04, 0x01, 0x01, 0xFF, 0x71, 0xEB,
	0x47, 0xE5, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45,
	0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
}

@(private = "file")
rot_read_pixel :: proc(r: ^sdl.Renderer, x, y: i32) -> (rgba: [4]u8, ok: bool) {
	rect := sdl.Rect{x = x, y = y, w = 1, h = 1}
	surf := sdl.RenderReadPixels(r, &rect)
	if surf == nil {
		return {}, false
	}
	defer sdl.DestroySurface(surf)
	cr, cg, cb, ca: u8
	if !sdl.ReadSurfacePixel(surf, 0, 0, &cr, &cg, &cb, &ca) {
		return {}, false
	}
	return {cr, cg, cb, ca}, true
}

@(test)
test_element_rotation_pixels_rect_image_label_and_alloc_failure :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)

	if !sdl.Init({.VIDEO}) {
		testing.expect(t, false, "SDL_Init failed")
		return
	}
	defer sdl.Quit()

	win := sdl.CreateWindow("rot-test", 480, 320, {.HIDDEN})
	if win == nil {
		testing.expect(t, false, "CreateWindow failed")
		return
	}
	defer sdl.DestroyWindow(win)

	ren := sdl.CreateRenderer(win, nil)
	if ren == nil {
		testing.expect(t, false, "CreateRenderer failed")
		return
	}
	defer sdl.DestroyRenderer(ren)

	ROT_RECT_ID :: dagda.Object_Id(10)
	ROT_IMG_ID :: dagda.Object_Id(11)
	ROT_LBL_ID :: dagda.Object_Id(12)

	App_State :: struct {
		elems: [3]dagda.Canvas_Element,
	}
	st: App_State
	// Rect 120x24 centered at (120, 160) -> unrotated [60..180] x [148..172].
	// Rotated 90 deg -> occupies [108..132] x [100..220].
	// Image 120x24 centered at (300, 160) -> rotated 90 deg -> [288..312] x [100..220].
	st.elems = {
		{info = {id = ROT_RECT_ID, role = "rot.rect"}, kind = .Rectangle, bounds = {60, 148, 120, 24}},
		{info = {id = ROT_IMG_ID, role = "rot.img"}, kind = .Image, bounds = {240, 148, 120, 24}},
		{info = {id = ROT_LBL_ID, role = "rot.lbl"}, kind = .Label, text = "ROT", bounds = {360, 140, 100, 40}},
	}
	graphics := [2]Graphic{
		{id = ROT_RECT_ID, fill = {220, 40, 40, 255}},
		{id = ROT_IMG_ID, image_id = 1, image_fit = .Stretch},
	}
	images := [1]Image_Source{
		{id = 1, format = .PNG, bytes = ROT_GREEN_PNG[:]},
	}
	rots := [3]dagda.Element_Rotation{
		{id = ROT_RECT_ID, angle_degrees = 90},
		{id = ROT_IMG_ID, angle_degrees = 90},
		{id = ROT_LBL_ID, angle_degrees = 90},
	}

	h: Host
	h.window = win
	h.renderer = ren
	h.viewport = {480, 320}
	h.app = App{
		title     = "rot-test",
		width     = 480,
		height    = 320,
		user_data = &st,
		canvas    = proc(data: rawptr) -> dagda.Canvas {
			s := (^App_State)(data)
			return {size = {480, 320}, elements = s.elems[:]}
		},
		graphics  = graphics[:],
		images    = images[:],
		rotations = rots[:],
	}
	if !font_init(&h.font) {
		testing.expect(t, false, "font_init failed")
		return
	}
	defer {
		for item in h.image_cache {
			if item.texture != nil { sdl.DestroyTexture(item.texture) }
		}
		delete(h.image_cache)
		delete(h.rotations)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		font_destroy(&h.font)
	}

	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, dagda.rotation_of(host_driver_frame(&h)^, ROT_RECT_ID), f32(90))
	host_draw(&h)
	_ = sdl.RenderPresent(ren)

	// Rotated Rectangle pixel at (120, 115) is INSIDE 90-deg rotated rect (outside unrotated [148..172]): must be red!
	px_in, ok_in := rot_read_pixel(ren, 120, 115)
	testing.expect(t, ok_in)
	testing.expect(t, px_in[0] > 180 && px_in[1] < 80, "expected red pixel inside rotated rectangle")

	// Unrotated rect wing at (75, 160) rotated away: must be canvas background (not red).
	px_out, ok_out := rot_read_pixel(ren, 75, 160)
	testing.expect(t, ok_out)
	testing.expect(t, px_out[0] < 80, "expected background outside rotated rectangle")

	// Rotated Image pixel at (300, 115) is INSIDE 90-deg rotated image (outside unrotated [148..172]): must be green!
	img_in, ok_img_in := rot_read_pixel(ren, 300, 115)
	testing.expect(t, ok_img_in)
	testing.expect(t, img_in[1] > 180 && img_in[0] < 80, "expected green pixel inside rotated image")

	// Allocation failure in host_resolve_rotations propagates cleanly through host_rebuild_frame.
	saved_alloc := h.rotations.allocator
	delete(h.rotations)
	h.rotations = {}
	h.rotations.allocator = mem.nil_allocator()
	testing.expect(t, !host_rebuild_frame(&h))
	h.rotations.allocator = saved_alloc
}

@(test)
test_element_rotation_ignores_unsupported_button_frame_handle :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	BTN_ID :: dagda.Object_Id(30)
	FRM_ID :: dagda.Object_Id(31)
	HDL_ID :: dagda.Object_Id(32)
	S :: struct {
		elems: [3]dagda.Canvas_Element,
	}
	st := S{
		elems = {
			// Wide button [100..300] x [180..220] centered at (200, 200).
			{info = {id = BTN_ID, role = "btn"}, kind = .Button, text = "OK", bounds = {100, 180, 200, 40}},
			{info = {id = FRM_ID, role = "frm"}, kind = .Frame, bounds = {100, 180, 200, 40}},
			{info = {id = HDL_ID, role = "hdl"}, kind = .Handle, bounds = {96, 176, 8, 8}},
		},
	}
	rots := [3]dagda.Element_Rotation{
		{id = BTN_ID, angle_degrees = 90},
		{id = FRM_ID, angle_degrees = 90},
		{id = HDL_ID, angle_degrees = 45},
	}
	h: Host
	h.viewport = {400, 400}
	h.app = App{
		title     = "rot-unsupported",
		width     = 400,
		height    = 400,
		user_data = &st,
		canvas    = proc(data: rawptr) -> dagda.Canvas {
			s := (^S)(data)
			return {size = {400, 400}, elements = s.elems[:]}
		},
		rotations = rots[:],
	}
	defer {
		delete(h.rotations)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, len(h.frame.rotations), 0)
	testing.expect_value(t, dagda.rotation_of(h.frame, BTN_ID), f32(0))
	testing.expect_value(t, dagda.rotation_of(h.frame, FRM_ID), f32(0))
	testing.expect_value(t, dagda.rotation_of(h.frame, HDL_ID), f32(0))

	// Hit inside unrotated button wing (120, 200) succeeds; outside at (200, 120) misses.
	hid, hok := dagda.hit_test(h.frame, {120, 200})
	testing.expect(t, hok && hid == BTN_ID)
	_, miss := dagda.hit_test(h.frame, {200, 120})
	testing.expect(t, !miss)
}

@(test)
test_zoomed_styled_multiline_placeholder_uses_zoom_layout :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		testing.expect(t, false, "SDL_Init failed")
		return
	}
	defer sdl.Quit()
	win := sdl.CreateWindow("zoom-ph", 480, 320, {.HIDDEN})
	if win == nil { testing.expect(t, false, "CreateWindow failed"); return }
	defer sdl.DestroyWindow(win)
	ren := sdl.CreateRenderer(win, nil)
	if ren == nil { testing.expect(t, false, "CreateRenderer failed"); return }
	defer sdl.DestroyRenderer(ren)

	PH_ID :: dagda.Object_Id(40)
	S :: struct {
		elems: [1]dagda.Canvas_Element,
	}
	st := S{elems = {{info = {id = PH_ID, role = "ph.field"}, kind = .Label, text = "", bounds = {80, 80, 200, 80}}}}
	editable := [1]dagda.Object_Id{PH_ID}
	multiline := [1]dagda.Object_Id{PH_ID}
	styled := [1]dagda.Styled_Text_Entry{{id = PH_ID}}
	phs := [1]Text_Placeholder{{id = PH_ID, text = "Type here\nLine 2"}}
	zoom := dagda.Canvas_Zoom{scale = 2.0, pan = {0, 0}, region = {0, 0, 480, 320}}

	h: Host
	h.window = win
	h.renderer = ren
	h.viewport = {480, 320}
	h.app = App{
		title                  = "zoom-ph",
		width                  = 480,
		height                 = 320,
		user_data              = &st,
		canvas                 = proc(data: rawptr) -> dagda.Canvas {
			s := (^S)(data)
			return {size = {480, 320}, elements = s.elems[:]}
		},
		canvas_zoom            = &zoom,
		text_edit              = {enabled = true},
		editable_text_targets  = editable[:],
		multiline_text_targets = multiline[:],
		styled_texts           = styled[:],
		text_placeholders      = phs[:],
	}
	if !font_init(&h.font) { testing.expect(t, false, "font_init failed"); return }
	defer {
		text_edit_destroy(&h.text_edit)
		delete(h.styled_texts)
		delete(h.styled_text_spans)
		delete(h.styled_text_aligns)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		font_destroy(&h.font)
	}
	testing.expect(t, host_rebuild_frame(&h))
	el, ok := dagda.find(h.frame, PH_ID)
	testing.expect(t, ok && el.zoomed)
	_, _, px_zoomed, _, _, _ := text_edit_multiline_layout(h.frame, el.bounds, el.zoomed)
	_, _, px_base, _, _, _ := text_edit_multiline_layout(h.frame, el.bounds, false)
	testing.expect(t, px_zoomed > px_base * 1.5)
	host_draw(&h)
	_ = sdl.RenderPresent(ren)
}

@(test)
test_driver_frame_retains_menu_tree_and_rotations :: proc(t: ^testing.T) {
	RECT_ID :: dagda.Object_Id(50)
	SUB_PARENT_ID :: dagda.Object_Id(500)
	SUB_CHILD_ID :: dagda.Object_Id(501)
	S :: struct {
		elems: [1]dagda.Canvas_Element,
	}
	st := S{elems = {{info = {id = RECT_ID, role = "rot.rect"}, kind = .Rectangle, bounds = {80, 80, 120, 60}}}}
	rots := [1]dagda.Element_Rotation{{id = RECT_ID, angle_degrees = 45}}
	top_items := [1]Menu_Item{{{id = SUB_PARENT_ID, role = "menu.arrange"}, "Arrange", true}}
	sub_items := [1]Menu_Item{{{id = SUB_CHILD_ID, role = "menu.front"}, "Bring to Front", true}}
	menus := [1]Menu{{"Slide", top_items[:]}}
	submenus := [1]Submenu{{SUB_PARENT_ID, sub_items[:]}}

	h: Host
	h.viewport = {480, 320}
	h.app = App{
		title     = "rot-submenu",
		width     = 480,
		height    = 320,
		user_data = &st,
		canvas    = proc(data: rawptr) -> dagda.Canvas {
			s := (^S)(data)
			return {size = {480, 320}, elements = s.elems[:]}
		},
		menus     = menus[:],
		submenus  = submenus[:],
		rotations = rots[:],
	}
	defer {
		delete(h.rotations)
		delete(h.driver_menu_checks)
		delete(h.driver_menu_tree)
		delete(h.menu_walk_levels)
		menu_submenu_index_destroy(&h.submenu_index)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	testing.expect(t, host_rebuild_frame(&h))
	df := host_driver_frame(&h)
	testing.expect_value(t, dagda.rotation_of(df^, RECT_ID), f32(45))
	parent_entry, pok := dagda.menu_tree_of(df^, SUB_PARENT_ID)
	testing.expect(t, pok && parent_entry.submenu && !parent_entry.has_parent)
	child_entry, cok := dagda.menu_tree_of(df^, SUB_CHILD_ID)
	testing.expect(t, cok && child_entry.has_parent && child_entry.parent == SUB_PARENT_ID && !child_entry.submenu)

	resp, _ := driver.dispatch(df^, nil, nil, `{"op":"inspect"}`)
	defer delete(resp)
	testing.expect(t, strings.contains(resp, `"rotation":45`))
	testing.expect(t, strings.contains(resp, `"submenu":true`))
	testing.expect(t, strings.contains(resp, `"menu_parent":500`))
}
