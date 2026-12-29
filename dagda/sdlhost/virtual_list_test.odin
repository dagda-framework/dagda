#+test
package sdlhost

import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:math"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

@(private = "file")
VLIST_TEST_CID :: dagda.Object_Id(200)
@(private = "file")
VLIST_TEST_VP  :: dagda.Rect{x = 20, y = 40, width = 360, height = 300}

@(private = "file")
Vlist_Test_Row :: struct {
	id:     dagda.Object_Id,
	height: f32,
}

@(private = "file")
Vlist_Test_App :: struct {
	rows:            [dynamic]Vlist_Test_Row,
	id_to_index:     map[dagda.Object_Id]int,
	estimated_h:     f32,
	pin_to_bottom:   bool,
	anchor_prepend:  bool,
	use_table:       bool,
	height_table:    [dynamic]f32,
	measure_calls:   int,
	built_rows:      int,
	elements:        [128]dagda.Canvas_Element,
	child_ids:       [128]dagda.Object_Id,
	containers:      [1]dagda.Scroll_Container,
}

@(private = "file")
vlist_test_destroy :: proc(a: ^Vlist_Test_App) {
	delete(a.rows)
	delete(a.id_to_index)
	delete(a.height_table)
}

@(private = "file")
vlist_test_rebuild_index :: proc(a: ^Vlist_Test_App) {
	clear(&a.id_to_index)
	for r, i in a.rows {
		a.id_to_index[r.id] = i
	}
}

@(private = "file")
vlist_test_row_id :: proc(data: rawptr, row_index: int) -> (dagda.Object_Id, bool) {
	a := (^Vlist_Test_App)(data)
	if row_index < 0 || row_index >= len(a.rows) {
		return 0, false
	}
	return a.rows[row_index].id, true
}

@(private = "file")
vlist_test_row_index :: proc(data: rawptr, id: dagda.Object_Id) -> (int, bool) {
	a := (^Vlist_Test_App)(data)
	idx, ok := a.id_to_index[id]
	return idx, ok
}

@(private = "file")
vlist_test_measure :: proc(data: rawptr, row_index: int, id: dagda.Object_Id) -> (f32, bool) {
	_ = id
	a := (^Vlist_Test_App)(data)
	if row_index < 0 || row_index >= len(a.rows) {
		return 0, false
	}
	a.measure_calls += 1
	return a.rows[row_index].height, true
}

@(private = "file")
vlist_test_spec :: proc(a: ^Vlist_Test_App) -> dagda.Virtual_List_Spec {
	spec := dagda.Virtual_List_Spec{
		row_count            = len(a.rows),
		row_index_of         = vlist_test_row_index,
		row_id_of            = vlist_test_row_id,
		row_lookup_data      = a,
		estimated_row_height = a.estimated_h,
		pin_to_bottom        = a.pin_to_bottom,
		anchor_on_prepend    = a.anchor_prepend,
	}
	if a.use_table {
		spec.row_heights = a.height_table[:]
	} else {
		spec.measure_row = vlist_test_measure
		spec.measure_data = a
	}
	return spec
}

@(private = "file")
vlist_test_canvas :: proc(d: rawptr) -> dagda.Canvas {
	a := (^Vlist_Test_App)(d)
	spec := vlist_test_spec(a)
	vis := scroll_virtual_rows(VLIST_TEST_CID, VLIST_TEST_VP.height, spec, overscan = 1)
	count := min(vis.count, len(a.elements))
	a.built_rows = count
	for i in 0 ..< count {
		row := vis.first + i
		id := a.rows[row].id
		y, h := scroll_row_metrics(VLIST_TEST_CID, row, a.estimated_h)
		a.elements[i] = {
			info   = {id = id, role = "msg.row"},
			kind   = .Button,
			text   = "Msg",
			bounds = {0, y, VLIST_TEST_VP.width - 14, h},
		}
		a.child_ids[i] = id
	}
	a.containers[0] = {
		id           = VLIST_TEST_CID,
		role         = "msg.scroll",
		viewport     = VLIST_TEST_VP,
		content_size = {VLIST_TEST_VP.width, vis.total_height},
		child_ids    = a.child_ids[:count],
		virtual_list = spec,
	}
	return {size = {400, 360}, elements = a.elements[:count]}
}

@(private = "file")
vlist_test_driver_call :: proc(t: ^testing.T, h: ^Host, line: string) -> (reply: string, applied: bool) {
	req, ok := driver.parse_request(line)
	testing.expect(t, ok)
	defer driver.request_destroy(&req)
	return host_driver_scroll_op(h, h.frame, req)
}

@(private = "file")
vlist_test_deterministic_height :: proc(seed: u64) -> f32 {
	x := seed * 6364136223846793005 + 1442695040888963407
	return f32(28 + ((x >> 32) % 92)) // 28..119 px
}

@(test)
test_vlist_lazy_measure_bottom_pin_prepend_and_jump :: proc(t: ^testing.T) {
	a: Vlist_Test_App
	a.estimated_h = 48
	a.pin_to_bottom = true
	a.anchor_prepend = true
	defer vlist_test_destroy(&a)

	// Start with 1,000 variable-height rows (IDs 10000..10999).
	for i in 0 ..< 1000 {
		id := dagda.Object_Id(10000 + u64(i))
		append(&a.rows, Vlist_Test_Row{id = id, height = vlist_test_deterministic_height(u64(i + 1))})
	}
	vlist_test_rebuild_index(&a)

	h: Host
	h.viewport = {400, 360}
	h.app = {
		user_data         = &a,
		canvas            = vlist_test_canvas,
		scroll_containers = a.containers[:],
	}
	defer {
		scroll_destroy(&h.scroll)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}

	// 1. Initial frame: starts pinned to bottom, lazily measuring ONLY visible+overscan rows.
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, a.measure_calls > 0 && a.measure_calls <= 20)
	testing.expect(t, a.built_rows > 0 && a.built_rows <= 20)

	sc0, ok0 := dagda.scroll_container_of(h.frame, VLIST_TEST_CID)
	testing.expect(t, ok0)
	testing.expect(t, sc0.pinned)
	testing.expect(t, sc0.has_visible_row_ids)
	testing.expect_value(t, sc0.last_visible_row_id, dagda.Object_Id(10999))
	// Last row's bottom must sit flush with viewport bottom (40 + 300 = 340).
	last_el, found_last := dagda.find(h.frame, dagda.Object_Id(10999))
	testing.expect(t, found_last)
	testing.expect(t, math.abs((last_el.canvas_bounds.y + last_el.canvas_bounds.height) - (VLIST_TEST_VP.y + VLIST_TEST_VP.height)) < 1.0)

	// 2. Append 5 rows while pinned -> stays pinned at new bottom!
	for k in 0 ..< 5 {
		id := dagda.Object_Id(11000 + u64(k))
		append(&a.rows, Vlist_Test_Row{id = id, height = f32(36 + k * 14)})
	}
	vlist_test_rebuild_index(&a)
	testing.expect(t, host_rebuild_frame(&h))

	sc1, _ := dagda.scroll_container_of(h.frame, VLIST_TEST_CID)
	testing.expect(t, sc1.pinned)
	testing.expect_value(t, sc1.last_visible_row_id, dagda.Object_Id(11004))
	last_new, found_new := dagda.find(h.frame, dagda.Object_Id(11004))
	testing.expect(t, found_new)
	testing.expect(t, math.abs((last_new.canvas_bounds.y + last_new.canvas_bounds.height) - (VLIST_TEST_VP.y + VLIST_TEST_VP.height)) < 1.0)

	// 3. Wheel scroll UP into unmeasured rows -> unpins AND previously visible
	//    anchor row moves smoothly by exact wheel delta (no jump despite unmeasured rows!).
	anchor_before_id := sc1.first_visible_row_id
	anchor_before_el, found_ab := dagda.find(h.frame, anchor_before_id)
	testing.expect(t, found_ab)
	anchor_before_y := anchor_before_el.canvas_bounds.y

	wev: sdl.Event
	wev.type = .MOUSE_WHEEL
	wev.wheel.mouse_x = 100
	wev.wheel.mouse_y = 100
	wev.wheel.y = 3.0 // scrolls UP by 3 * 48 = 144px
	consumed, ok_w := scroll_handle_wheel(&h, &wev)
	testing.expect(t, consumed && ok_w)

	sc2, _ := dagda.scroll_container_of(h.frame, VLIST_TEST_CID)
	testing.expect(t, !sc2.pinned)
	anchor_after_el, found_aa := dagda.find(h.frame, anchor_before_id)
	testing.expect(t, found_aa)
	// Anchor row should have moved down by EXACTLY +144px with zero jump!
	testing.expect(t, math.abs((anchor_after_el.canvas_bounds.y - anchor_before_y) - 144.0) < 0.5)

	// 4. Append 3 rows while scrolled up -> stays unpinned, offset & visible rows unchanged!
	off_before_append := sc2.offset.y
	first_before_append := sc2.first_visible_row_id
	last_before_append := sc2.last_visible_row_id
	for k in 0 ..< 3 {
		id := dagda.Object_Id(11005 + u64(k))
		append(&a.rows, Vlist_Test_Row{id = id, height = 75})
	}
	vlist_test_rebuild_index(&a)
	testing.expect(t, host_rebuild_frame(&h))

	sc3, _ := dagda.scroll_container_of(h.frame, VLIST_TEST_CID)
	testing.expect(t, !sc3.pinned)
	testing.expect_value(t, sc3.offset.y, off_before_append)
	testing.expect_value(t, sc3.first_visible_row_id, first_before_append)
	testing.expect_value(t, sc3.last_visible_row_id, last_before_append)

	// 5. Prepend 50 older rows at the top -> first visible row stays at exact same screen Y!
	first_before_pre := sc3.first_visible_row_id
	first_el_before_pre, found_fbp := dagda.find(h.frame, first_before_pre)
	testing.expect(t, found_fbp)
	screen_y_before_pre := first_el_before_pre.canvas_bounds.y

	prepended := make([dynamic]Vlist_Test_Row, 0, len(a.rows) + 50)
	for k in 0 ..< 50 {
		id := dagda.Object_Id(5000 + u64(k))
		append(&prepended, Vlist_Test_Row{id = id, height = vlist_test_deterministic_height(u64(9000 + k))})
	}
	append(&prepended, ..a.rows[:])
	delete(a.rows)
	a.rows = prepended
	vlist_test_rebuild_index(&a)
	testing.expect(t, host_rebuild_frame(&h))

	sc4, _ := dagda.scroll_container_of(h.frame, VLIST_TEST_CID)
	testing.expect(t, !sc4.pinned)
	testing.expect_value(t, sc4.first_visible_row_id, first_before_pre)
	first_el_after_pre, found_fap := dagda.find(h.frame, first_before_pre)
	testing.expect(t, found_fap)
	testing.expect(t, math.abs(first_el_after_pre.canvas_bounds.y - screen_y_before_pre) < 0.5)

	// 6. Jump to row by ID (top, center, bottom) via driver scroll-into-view!
	target_id := dagda.Object_Id(10400) // originally row 400, now row 450 after 50 prepends

	// Top alignment
	rep_top, app_top := vlist_test_driver_call(t, &h, `{"op":"scroll-into-view","id":10400,"align":"top"}`)
	defer delete(rep_top)
	testing.expect(t, app_top)
	testing.expect(t, strings.contains(rep_top, `"row":450`))
	testing.expect(t, host_rebuild_frame(&h))
	el_top, ok_top := dagda.find(h.frame, target_id)
	testing.expect(t, ok_top)
	testing.expect(t, math.abs(el_top.canvas_bounds.y - VLIST_TEST_VP.y) < 0.5)

	// Center ("centre") alignment
	rep_ctr, app_ctr := vlist_test_driver_call(t, &h, `{"op":"scroll-into-view","id":10400,"align":"centre"}`)
	defer delete(rep_ctr)
	testing.expect(t, app_ctr)
	testing.expect(t, host_rebuild_frame(&h))
	el_ctr, ok_ctr := dagda.find(h.frame, target_id)
	testing.expect(t, ok_ctr)
	el_mid := el_ctr.canvas_bounds.y + el_ctr.canvas_bounds.height * 0.5
	vp_mid := VLIST_TEST_VP.y + VLIST_TEST_VP.height * 0.5
	// Within half a pixel: rows sit on whole output pixels (#506).
	testing.expect(t, math.abs(el_mid - vp_mid) <= 0.5)

	// Bottom alignment
	rep_bot, app_bot := vlist_test_driver_call(t, &h, `{"op":"scroll-into-view","id":10400,"align":"bottom"}`)
	defer delete(rep_bot)
	testing.expect(t, app_bot)
	testing.expect(t, host_rebuild_frame(&h))
	el_bot, ok_bot := dagda.find(h.frame, target_id)
	testing.expect(t, ok_bot)
	testing.expect(t, math.abs((el_bot.canvas_bounds.y + el_bot.canvas_bounds.height) - (VLIST_TEST_VP.y + VLIST_TEST_VP.height)) < 0.5)

	// Invalid align is rejected with ok:false.
	rep_bad, app_bad := vlist_test_driver_call(t, &h, `{"op":"scroll-into-view","id":10400,"align":"diagonal"}`)
	defer delete(rep_bad)
	testing.expect(t, !app_bad)
	testing.expect(t, strings.contains(rep_bad, `"Invalid_Align"`))

	// 7. Driver scroll op reports first_visible_row_id, last_visible_row_id, offset, pinned.
	rep_sc, _ := vlist_test_driver_call(t, &h, `{"op":"scroll","id":200}`)
	defer delete(rep_sc)
	parsed, perr := json.parse_string(rep_sc, parse_integers = true)
	testing.expect_value(t, perr, json.Error.None)
	defer json.destroy_value(parsed)
	root_obj := parsed.(json.Object)
	c_obj := root_obj["container"].(json.Object)
	testing.expect_value(t, c_obj["pinned"].(json.Boolean), false)
	testing.expect(t, c_obj["first_visible_row_id"] != nil)
	testing.expect(t, c_obj["last_visible_row_id"] != nil)
	testing.expect_value(t, c_obj["last_visible_row_id"].(json.Integer), json.Integer(10400))

	// 8. Re-pin via host_scroll_pin_to_bottom -> pinned=true again!
	testing.expect(t, host_scroll_pin_to_bottom(&h, VLIST_TEST_CID))
	testing.expect(t, host_rebuild_frame(&h))
	sc5, _ := dagda.scroll_container_of(h.frame, VLIST_TEST_CID)
	testing.expect(t, sc5.pinned)
	testing.expect_value(t, sc5.last_visible_row_id, dagda.Object_Id(11007))
}

@(test)
test_vlist_prepend_at_top_and_height_table :: proc(t: ^testing.T) {
	a: Vlist_Test_App
	a.estimated_h = 44
	a.pin_to_bottom = false
	a.anchor_prepend = true
	a.use_table = true
	defer vlist_test_destroy(&a)

	for i in 0 ..< 100 {
		h := i % 2 == 0 ? f32(30 + (i % 5) * 15) : f32(0) // mix known & 0 (estimated)
		append(&a.rows, Vlist_Test_Row{id = dagda.Object_Id(2000 + u64(i)), height = h})
		append(&a.height_table, h)
	}
	vlist_test_rebuild_index(&a)

	h: Host
	h.viewport = {400, 360}
	h.app = {
		user_data         = &a,
		canvas            = vlist_test_canvas,
		scroll_containers = a.containers[:],
	}
	defer {
		scroll_destroy(&h.scroll)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}

	testing.expect(t, host_rebuild_frame(&h))
	sc0, _ := dagda.scroll_container_of(h.frame, VLIST_TEST_CID)
	testing.expect_value(t, sc0.offset.y, f32(0))
	testing.expect_value(t, sc0.first_visible_row_id, dagda.Object_Id(2000))

	// Prepend 50 rows while at offset 0 (row 0 visible at screen_y = vp.y).
	// Even though row 49 (overscan above row 50) has height 96 (not estimated 44),
	// row ID 2000 MUST stay flush at vp.y!
	new_rows := make([dynamic]Vlist_Test_Row, 0, len(a.rows) + 50)
	new_tbl := make([dynamic]f32, 0, len(a.height_table) + 50)
	for k in 0 ..< 50 {
		rh := f32(60 + (k % 4) * 12)
		append(&new_rows, Vlist_Test_Row{id = dagda.Object_Id(1000 + u64(k)), height = rh})
		append(&new_tbl, rh)
	}
	append(&new_rows, ..a.rows[:])
	append(&new_tbl, ..a.height_table[:])
	delete(a.rows)
	delete(a.height_table)
	a.rows = new_rows
	a.height_table = new_tbl
	vlist_test_rebuild_index(&a)

	testing.expect(t, host_rebuild_frame(&h))
	sc1, _ := dagda.scroll_container_of(h.frame, VLIST_TEST_CID)
	testing.expect_value(t, sc1.first_visible_row_id, dagda.Object_Id(2000))
	el_2000, found := dagda.find(h.frame, dagda.Object_Id(2000))
	testing.expect(t, found)
	testing.expect(t, math.abs(el_2000.canvas_bounds.y - VLIST_TEST_VP.y) < 0.5)
}

@(test)
test_scrollbar_colors_palette_tokens_and_pixels :: proc(t: ^testing.T) {
	// 1. Resolution: dark default (legacy), light appearance, derived palette,
	//    explicit palette, and controls tokens.
	h_res: Host
	dark := host_chrome(&h_res)
	testing.expect_value(t, dark.scrollbar_track, sdl.Color{24, 28, 36, 200})
	testing.expect_value(t, dark.scrollbar_thumb, sdl.Color{102, 118, 148, 225})
	testing.expect_value(t, dark.scrollbar_thumb_active, sdl.Color{148, 176, 224, 255})

	h_res.appearance.initialized = true
	h_res.appearance.current.color_scheme = .Light
	light := host_chrome(&h_res)
	testing.expect_value(t, light.scrollbar_track, CHROME_LIGHT.scrollbar_track)
	testing.expect_value(t, light.scrollbar_thumb, CHROME_LIGHT.scrollbar_thumb)
	testing.expect_value(t, light.scrollbar_thumb_active, CHROME_LIGHT.scrollbar_thumb_active)

	// Derived palette (field_background / chrome_border / accent) derives scrollbar colours.
	derived := dagda.Palette{
		field_background = dagda.Color{236, 238, 242, 255},
		chrome_border    = dagda.Color{160, 170, 185, 255},
		chrome_text      = dagda.Color{27, 34, 48, 255},
		accent           = dagda.Color{37, 99, 235, 255},
	}
	h_res.app.palette = &derived
	c_der := host_chrome(&h_res)
	testing.expect_value(t, c_der.scrollbar_track, sdl.Color{236, 238, 242, 255})
	testing.expect_value(t, c_der.scrollbar_thumb, chrome_mix({160, 170, 185, 255}, {27, 34, 48, 255}, 0.25))
	testing.expect_value(t, c_der.scrollbar_thumb_active, sdl.Color{37, 99, 235, 255})

	// Explicit Palette scrollbar fields override everything.
	custom := dagda.Palette{
		scrollbar_track        = dagda.Color{12, 34, 56, 255},
		scrollbar_thumb        = dagda.Color{78, 90, 123, 255},
		scrollbar_thumb_active = dagda.Color{210, 45, 90, 255},
	}
	h_res.app.palette = &custom
	c_custom := host_chrome(&h_res)
	testing.expect_value(t, c_custom.scrollbar_track, sdl.Color{12, 34, 56, 255})
	testing.expect_value(t, c_custom.scrollbar_thumb, sdl.Color{78, 90, 123, 255})
	testing.expect_value(t, c_custom.scrollbar_thumb_active, sdl.Color{210, 45, 90, 255})

	// 2. Real software-rendered pixel verification at 1x and 2x (normal and dragging).
	sync.mutex_guard(&sdl_test_mu)
	Pixel_Scroll_App :: struct {
		elements:   [2]dagda.Canvas_Element,
		child_ids:  [2]dagda.Object_Id,
		containers: [1]dagda.Scroll_Container,
	}
	pa: Pixel_Scroll_App
	canvas_fn :: proc(d: rawptr) -> dagda.Canvas {
		ap := (^Pixel_Scroll_App)(d)
		ap.elements[0] = {info = {1, "row"}, kind = .Rectangle, bounds = {0, 0, 100, 40}}
		ap.elements[1] = {info = {2, "row"}, kind = .Rectangle, bounds = {0, 40, 100, 40}}
		ap.child_ids = {1, 2}
		ap.containers[0] = {
			id           = 50,
			viewport     = {10, 10, 180, 120},
			content_size = {180, 600},
			child_ids    = ap.child_ids[:],
		}
		return {size = {200, 140}, elements = ap.elements[:]}
	}

	for scale in ([2]i32{1, 2}) {
		w := 200 * scale
		ht := 140 * scale
		surf := sdl.CreateSurface(w, ht, .RGBA32)
		testing.expect(t, surf != nil)
		defer sdl.DestroySurface(surf)
		rend := sdl.CreateSoftwareRenderer(surf)
		testing.expect(t, rend != nil)
		defer sdl.DestroyRenderer(rend)

		h: Host
		h.renderer = rend
		h.viewport = {200, 140}
		h.app = {
			user_data         = &pa,
			canvas            = canvas_fn,
			scroll_containers = pa.containers[:],
			palette           = &custom,
		}
		defer {
			scroll_destroy(&h.scroll)
			dagda.frame_destroy(&h.driver_frame)
			dagda.frame_destroy(&h.frame)
		}
		testing.expect(t, host_rebuild_frame(&h))

		sc, ok_sc := dagda.scroll_container_of(h.frame, 50)
		testing.expect(t, ok_sc)
		track, thumb, ok_bar := scroll_vbar_rects(sc)
		testing.expect(t, ok_bar)

		// Sample center of thumb and lower half of track (below thumb).
		thumb_px_x := int(math.floor((thumb.x + thumb.width * 0.5) * f32(scale)))
		thumb_px_y := int(math.floor((thumb.y + thumb.height * 0.5) * f32(scale)))
		track_px_x := int(math.floor((track.x + track.width * 0.5) * f32(scale)))
		track_px_y := int(math.floor((track.y + track.height - 6) * f32(scale)))

		testing.expect(t, host_render(&h))
		pixels := ([^]u8)(surf.pixels)
		pitch := int(surf.pitch)
		px_at :: proc(p: [^]u8, pitch, x, y: int) -> [3]u8 {
			off := y * pitch + x * 4
			return {p[off], p[off + 1], p[off + 2]}
		}
		testing.expect_value(t, px_at(pixels, pitch, track_px_x, track_px_y), [3]u8{12, 34, 56})
		testing.expect_value(t, px_at(pixels, pitch, thumb_px_x, thumb_px_y), [3]u8{78, 90, 123})

		// While dragging, thumb paints scrollbar_thumb_active.
		h.scroll.dragging = true
		h.scroll.drag_id = 50
		h.scroll.drag_horizontal = false
		testing.expect(t, host_render(&h))
		testing.expect_value(t, px_at(pixels, pitch, thumb_px_x, thumb_px_y), [3]u8{210, 45, 90})
	}
}

@(test)
test_vlist_100k_frame_time_flat :: proc(t: ^testing.T) {
	Vlist_Run :: struct { avg_ns: f64, measure_calls, built_rows: int }
	measure_avg_rebuild_ns :: proc(row_count: int) -> Vlist_Run {
		a := new(Vlist_Test_App)
		defer {
			vlist_test_destroy(a)
			free(a)
		}
		a.estimated_h = 48
		a.pin_to_bottom = true
		a.anchor_prepend = true
		reserve(&a.rows, row_count)
		for i in 0 ..< row_count {
			id := dagda.Object_Id(100000 + u64(i))
			append(&a.rows, Vlist_Test_Row{id = id, height = vlist_test_deterministic_height(u64(i + 1))})
		}
		// Use O(1) arithmetic lookup via contiguous IDs for pure O(log N) scaling check.
		h: Host
		h.viewport = {400, 360}
		h.app = {
			user_data         = a,
			scroll_containers = a.containers[:],
			canvas            = proc(d: rawptr) -> dagda.Canvas {
				ap := (^Vlist_Test_App)(d)
				spec := dagda.Virtual_List_Spec{
					row_count            = len(ap.rows),
					first_row_id         = dagda.Object_Id(100000),
					has_row_ids          = true,
					estimated_row_height = ap.estimated_h,
					measure_row          = vlist_test_measure,
					measure_data         = ap,
					pin_to_bottom        = true,
					anchor_on_prepend    = true,
				}
				vis := scroll_virtual_rows(VLIST_TEST_CID, VLIST_TEST_VP.height, spec, overscan = 1)
				count := min(vis.count, len(ap.elements))
				ap.built_rows = count
				for i in 0 ..< count {
					row := vis.first + i
					id := ap.rows[row].id
					y, rh := scroll_row_metrics(VLIST_TEST_CID, row, ap.estimated_h)
					ap.elements[i] = {
						info   = {id = id, role = "msg.row"},
						kind   = .Button,
						text   = "Msg",
						bounds = {0, y, VLIST_TEST_VP.width - 14, rh},
					}
					ap.child_ids[i] = id
				}
				ap.containers[0] = {
					id           = VLIST_TEST_CID,
					role         = "msg.scroll",
					viewport     = VLIST_TEST_VP,
					content_size = {VLIST_TEST_VP.width, vis.total_height},
					child_ids    = ap.child_ids[:count],
					virtual_list = spec,
				}
				return {size = {400, 360}, elements = ap.elements[:count]}
			},
		}
		defer {
			scroll_destroy(&h.scroll)
			dagda.frame_destroy(&h.driver_frame)
			dagda.frame_destroy(&h.frame)
		}
		// Warm up initial build.
		_ = host_rebuild_frame(&h)

		// Time 50 steady-state scroll rebuilds (stepping up by 48px each frame).
		ITERS :: 50
		a.measure_calls = 0
		built := 0
		t0 := sdl.GetTicksNS()
		for _ in 0 ..< ITERS {
			sc, _ := dagda.scroll_container_of(h.frame, VLIST_TEST_CID)
			_ = host_scroll_set_offset_f64(&h, VLIST_TEST_CID, 0, max(f64(sc.offset.y) - 48, 0))
			_ = host_rebuild_frame(&h)
			built += a.built_rows
		}
		t1 := sdl.GetTicksNS()
		return {f64(t1 - t0) / f64(ITERS), a.measure_calls, built}
	}

	r_1k := measure_avg_rebuild_ns(1000)
	r_100k := measure_avg_rebuild_ns(100000)
	// 100x more rows must NOT add work per rebuild: about as many rows are
	// built and measured (row heights differ, so not exactly as many).
	// Counted, not timed, so load cannot fail it (#333).
	log.infof("vlist steady state over 50 rebuilds: 1k measured %d built %d; 100k measured %d built %d", r_1k.measure_calls, r_1k.built_rows, r_100k.measure_calls, r_100k.built_rows)
	testing.expectf(t, r_100k.measure_calls <= 2 * r_1k.measure_calls + 16, "100k measured %d rows, 1k measured %d", r_100k.measure_calls, r_1k.measure_calls)
	testing.expectf(t, r_100k.built_rows <= 2 * r_1k.built_rows, "100k built %d rows, 1k built %d", r_100k.built_rows, r_1k.built_rows)
	// Wall-clock bounds run only in the benchmark build:
	// -define:DAGDA_VLIST_BENCH=true
	when #config(DAGDA_VLIST_BENCH, false) {
		avg_1k, avg_100k := r_1k.avg_ns, r_100k.avg_ns
		testing.expectf(t, avg_100k < 5_000_000, "100k rebuild too slow: %.1fus (1k=%.1fus)", avg_100k / 1000.0, avg_1k / 1000.0)
		testing.expectf(t, avg_100k < max(avg_1k * 8.0, 1_000_000), "100k rebuild scaled unexpectedly: 1k=%.1fus 100k=%.1fus", avg_1k / 1000.0, avg_100k / 1000.0)
	}
	_ = fmt.aprintf // keep fmt import used if needed
}
