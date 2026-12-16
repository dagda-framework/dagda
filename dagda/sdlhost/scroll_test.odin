#+test
package sdlhost

import "core:strings"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

@(private = "file")
SCROLL_TEST_CONTAINER :: dagda.Object_Id(100)
@(private = "file")
SCROLL_TEST_ROW_BASE  :: dagda.Object_Id(1000)

@(private = "file")
Scroll_Test_App :: struct {
	elements:   [32]dagda.Canvas_Element,
	child_ids:  [32]dagda.Object_Id,
	containers: [1]dagda.Scroll_Container,
	built_rows: int,
	last_inv:   dagda.Object_Id,
}

@(private = "file")
scroll_test_canvas :: proc(d: rawptr) -> dagda.Canvas {
	a := (^Scroll_Test_App)(d)
	vis := scroll_visible_rows(SCROLL_TEST_CONTAINER, 160, 10000, 32, overscan = 1)
	count := min(vis.count, len(a.elements))
	a.built_rows = count
	for i in 0 ..< count {
		row := vis.first + i
		id := dagda.Object_Id(u64(SCROLL_TEST_ROW_BASE) + u64(row))
		a.elements[i] = {
			info   = {id = id, role = "outline.row"},
			kind   = .Button,
			text   = "Row",
			bounds = {0, f32(row) * 32, 260, 32},
		}
		a.child_ids[i] = id
	}
	a.containers[0] = {
		id           = SCROLL_TEST_CONTAINER,
		role         = "outline.scroll",
		viewport     = {20, 40, 280, 160},
		content_size = {280, vis.total_height},
		child_ids    = a.child_ids[:count],
		virtual_list = {
			row_count    = 10000,
			row_height   = 32,
			first_row_id = SCROLL_TEST_ROW_BASE,
			has_row_ids  = true,
		},
	}
	return {size = {320, 240}, elements = a.elements[:count]}
}

@(private = "file")
scroll_test_call :: proc(t: ^testing.T, h: ^Host, line: string) -> (reply: string, applied: bool) {
	req, ok := driver.parse_request(line)
	testing.expect(t, ok)
	defer driver.request_destroy(&req)
	return host_driver_scroll_op(h, h.frame, req)
}

@(test)
test_scroll_virtual_list_clip_hit_wheel_keyboard_and_driver :: proc(t: ^testing.T) {
	a: Scroll_Test_App
	h: Host
	h.viewport = {320, 240}
	h.app = {
		user_data         = &a,
		canvas            = scroll_test_canvas,
		scroll_containers = a.containers[:],
		handle            = proc(d: rawptr, id: dagda.Object_Id, act: dagda.Action) -> bool {
			if act != .Activate { return false }
			(^Scroll_Test_App)(d).last_inv = id
			return true
		},
	}
	defer {
		scroll_destroy(&h.scroll)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	testing.expect(t, host_rebuild_frame(&h))

	// Only visible rows + overscan are built (6 rows, not 10,000!).
	testing.expect(t, a.built_rows > 0 && a.built_rows <= 8)
	testing.expect_value(t, len(h.frame.elements), a.built_rows)

	// Row 0 is shifted into container viewport (20, 40) and clipped to (20, 40, 280, 160).
	r0, found0 := dagda.find(h.frame, SCROLL_TEST_ROW_BASE)
	testing.expect(t, found0)
	testing.expect_value(t, r0.bounds.x, f32(20))
	testing.expect_value(t, r0.bounds.y, f32(40))
	testing.expect(t, r0.has_clip)
	testing.expect_value(t, r0.clip_window.y, f32(40))
	testing.expect_value(t, r0.clip_window.height, f32(160))

	// Hit-test inside viewport hits Row 0; outside viewport (Row 5 overscan at y=205) misses!
	hit_id, hit_ok := dagda.hit_test(h.frame, {50, 50})
	testing.expect(t, hit_ok)
	testing.expect_value(t, hit_id, SCROLL_TEST_ROW_BASE)
	_, miss_clip := dagda.hit_test(h.frame, {50, 205})
	testing.expect(t, !miss_clip)

	// driver.element_view clips overscan Row 5 (y=200..232, outside viewport [40, 200)) to visible=false.
	r5, found5 := dagda.find(h.frame, dagda.Object_Id(u64(SCROLL_TEST_ROW_BASE) + 5))
	testing.expect(t, found5)
	v5 := driver.element_view(h.frame, {window = {320, 240}, pixel_width = 320, pixel_height = 240}, r5)
	testing.expect(t, !v5.visible)

	// Wheel scroll down (negative wheel.y) advances offset smoothly.
	wev: sdl.Event
	wev.type = .MOUSE_WHEEL
	wev.wheel.mouse_x = 100
	wev.wheel.mouse_y = 100
	wev.wheel.y = -2.5 // fractional trackpad/wheel delta -> +120px
	consumed, ok_w := scroll_handle_wheel(&h, &wev)
	testing.expect(t, consumed && ok_w)
	sc_after_w, _ := dagda.scroll_container_of(h.frame, SCROLL_TEST_CONTAINER)
	testing.expect_value(t, sc_after_w.offset.y, f32(120))

	// Keyboard PageDown scrolls by one page.
	testing.expect(t, scroll_handle_key(&h, .PageDown, {}))
	testing.expect(t, host_rebuild_frame(&h))
	sc_after_k, _ := dagda.scroll_container_of(h.frame, SCROLL_TEST_CONTAINER)
	testing.expect(t, sc_after_k.offset.y > 120)

	// Driver op registration & permissions access classes.
	srv: driver.Server
	testing.expect_value(t, scroll_register_ops(&srv, &h), driver.Host_Op_Error.None)
	acc_r, ok_r := driver.op_access(&srv, "scroll")
	testing.expect(t, ok_r && acc_r == .Read)
	acc_s, ok_s := driver.op_access(&srv, "scroll-set")
	testing.expect(t, ok_s && acc_s == .Mutate)
	acc_v, ok_v := driver.op_access(&srv, "scroll-into-view")
	testing.expect(t, ok_v && acc_v == .Mutate)

	// Driver scroll-into-view by stable unbuilt row 9,000 ID (1000 + 9000 = 10000).
	rep, applied := scroll_test_call(t, &h, `{"op":"scroll-into-view","id":10000}`)
	defer delete(rep)
	testing.expect(t, applied)
	testing.expect(t, strings.contains(rep, `"row":9000`))
	testing.expect(t, host_rebuild_frame(&h))

	// Row 9,000 is now built, visible inside the viewport, and invocable!
	r9000, found9000 := dagda.find(h.frame, dagda.Object_Id(10000))
	testing.expect(t, found9000)
	v9000 := driver.element_view(h.frame, {window = {320, 240}, pixel_width = 320, pixel_height = 240}, r9000)
	testing.expect(t, v9000.visible)
	testing.expect_value(t, dagda.invoke(h.frame, dagda.Object_Id(10000), .Activate, h.app.handle, h.app.user_data), dagda.Invoke_Result.Applied)
	testing.expect_value(t, a.last_inv, dagda.Object_Id(10000))
}

@(test)
test_scroll_focused_element_scrolls_into_view :: proc(t: ^testing.T) {
	Static_Scroll_App :: struct {
		elements:   [10]dagda.Canvas_Element,
		child_ids:  [10]dagda.Object_Id,
		containers: [1]dagda.Scroll_Container,
	}
	a: Static_Scroll_App
	h: Host
	h.viewport = {300, 160}
	h.app = {
		user_data         = &a,
		scroll_containers = a.containers[:],
		canvas            = proc(d: rawptr) -> dagda.Canvas {
			ap := (^Static_Scroll_App)(d)
			for i in 0 ..< len(ap.elements) {
				id := dagda.Object_Id(i + 1)
				ap.elements[i] = {
					info   = {id = id, role = "item"},
					kind   = .Button,
					text   = "Item",
					bounds = {0, f32(i) * 40, 240, 36},
				}
				ap.child_ids[i] = id
			}
			ap.containers[0] = {
				id           = 99,
				viewport     = {10, 10, 260, 120},
				content_size = {260, 400},
				child_ids    = ap.child_ids[:],
			}
			return {size = {300, 160}, elements = ap.elements[:]}
		},
	}
	defer {
		scroll_destroy(&h.scroll)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	testing.expect(t, host_rebuild_frame(&h))

	// Focus item 8 (y = 280..316, below initial viewport [0..120]).
	h.focus.has_focus = true
	h.focus.focused_id = 8
	testing.expect(t, scroll_ensure_focused_visible(&h))
	testing.expect(t, host_rebuild_frame(&h))

	sc, _ := dagda.scroll_container_of(h.frame, 99)
	testing.expect_value(t, sc.offset.y, f32(196)) // 280 + 36 - 120 = 196
}

@(test)
test_scroll_virtual_list_reorder_preserves_stable_offscreen_id :: proc(t: ^testing.T) {
	// 10,000-row model with noncontiguous stable Object_Ids that can be reordered.
	// Swapping row 9,000 and row 4,500 moves the same stable Object_Id to row 4,500;
	// driver scroll-into-view + invoke by that Object_Id reveals and activates the
	// record at its new position while still building only visible rows.
	Reorder_App :: struct {
		row_ids:       [10000]dagda.Object_Id,
		elements:      [32]dagda.Canvas_Element,
		child_ids:     [32]dagda.Object_Id,
		containers:    [1]dagda.Scroll_Container,
		built_rows:    int,
		activated_id:  dagda.Object_Id,
		activated_row: int,
	}
	a := new(Reorder_App)
	defer free(a)
	for i in 0 ..< len(a.row_ids) {
		// Noncontiguous stable IDs (e.g. stride 7 starting at 5000).
		a.row_ids[i] = dagda.Object_Id(5000 + u64(i) * 7)
	}
	target_id := a.row_ids[9000] // stable ID of the record originally at row 9,000

	lookup :: proc(data: rawptr, id: dagda.Object_Id) -> (int, bool) {
		ap := (^Reorder_App)(data)
		for rid, idx in ap.row_ids {
			if rid == id { return idx, true }
		}
		return 0, false
	}

	h: Host
	h.viewport = {320, 240}
	h.app = {
		user_data         = a,
		scroll_containers = a.containers[:],
		canvas            = proc(d: rawptr) -> dagda.Canvas {
			ap := (^Reorder_App)(d)
			vis := scroll_visible_rows(SCROLL_TEST_CONTAINER, 160, len(ap.row_ids), 32, overscan = 1)
			count := min(vis.count, len(ap.elements))
			ap.built_rows = count
			for i in 0 ..< count {
				row := vis.first + i
				id := ap.row_ids[row]
				ap.elements[i] = {
					info   = {id = id, role = "outline.row"},
					kind   = .Button,
					text   = "Row",
					bounds = {0, f32(row) * 32, 260, 32},
				}
				ap.child_ids[i] = id
			}
			ap.containers[0] = {
				id           = SCROLL_TEST_CONTAINER,
				role         = "outline.scroll",
				viewport     = {20, 40, 280, 160},
				content_size = {280, vis.total_height},
				child_ids    = ap.child_ids[:count],
				virtual_list = {
					row_count       = len(ap.row_ids),
					row_height      = 32,
					row_index_of    = lookup,
					row_lookup_data = ap,
				},
			}
			return {size = {320, 240}, elements = ap.elements[:count]}
		},
		handle            = proc(d: rawptr, id: dagda.Object_Id, act: dagda.Action) -> bool {
			if act != .Activate { return false }
			ap := (^Reorder_App)(d)
			row, ok := lookup(ap, id)
			if !ok { return false }
			ap.activated_id = id
			ap.activated_row = row
			return true
		},
	}
	defer {
		scroll_destroy(&h.scroll)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, a.built_rows <= 8)

	// Reorder: swap row 9,000 and row 4,500 while both are offscreen!
	a.row_ids[9000], a.row_ids[4500] = a.row_ids[4500], a.row_ids[9000]
	testing.expect(t, host_rebuild_frame(&h))

	// Reveal the same stable Object_Id -> must scroll to its NEW position (row 4,500).
	req_line := strings.concatenate({`{"op":"scroll-into-view","id":`, `68000}`}) // 5000 + 9000*7 = 68000
	defer delete(req_line)
	testing.expect_value(t, u64(target_id), u64(68000))
	rep, applied := scroll_test_call(t, &h, req_line)
	defer delete(rep)
	testing.expect(t, applied)
	testing.expect(t, strings.contains(rep, `"row":4500`))
	testing.expect(t, host_rebuild_frame(&h))

	// Still builds only visible rows (~7 rows), and target_id is now materialized & invocable at row 4,500.
	testing.expect(t, a.built_rows <= 8)
	el, found := dagda.find(h.frame, target_id)
	testing.expect(t, found)
	v := driver.element_view(h.frame, {window = {320, 240}, pixel_width = 320, pixel_height = 240}, el)
	testing.expect(t, v.visible)
	testing.expect_value(t, dagda.invoke(h.frame, target_id, .Activate, h.app.handle, h.app.user_data), dagda.Invoke_Result.Applied)
	testing.expect_value(t, a.activated_id, target_id)
	testing.expect_value(t, a.activated_row, 4500)
}

@(test)
test_scroll_flow_view_clip_and_driver_element_view_at_2x :: proc(t: ^testing.T) {
	// Non-canvas flow View frame: scroll clip must apply identically in
	// dagda.hit_test, host_draw, and driver.element_view (1x and 2x).
	parent := dagda.Rect{10, 20, 100, 40}
	child := dagda.Resolved_Element{
		info                = {1, "row"},
		kind                = .Button,
		bounds              = {10, 5, 100, 30},
		has_clip            = true,
		clip_window         = parent,
		scroll_container_id = 7,
	}
	frame := dagda.Frame{elements = []dagda.Resolved_Element{child}}
	info_2x := driver.View_Info{window = {200, 100}, pixel_width = 400, pixel_height = 200}

	v := driver.element_view(frame, info_2x, child)
	testing.expect(t, v.visible)
	testing.expect_value(t, v.drawn, dagda.Rect{10, 20, 100, 15})
	testing.expect_value(t, v.drawn_pixels, driver.Pixel_Rect{x = 20, y = 40, width = 200, height = 30})

	// Point above scroll clip misses; point inside clipped portion hits.
	_, stray_hit := dagda.hit_test(frame, {12, 10})
	testing.expect(t, !stray_hit)
	hit_id, in_hit := dagda.hit_test(frame, {12, 25})
	testing.expect(t, in_hit)
	testing.expect_value(t, hit_id, dagda.Object_Id(1))
}

@(test)
test_scroll_zoomed_container_and_zero_viewport_fallback :: proc(t: ^testing.T) {
	// 1. Zero-sized Scroll_Container.viewport falls back to element[id].canvas_bounds
	//    (supporting #149 layout containers sizing the scroll container).
	// 2. Under Canvas_Zoom (scale = 2.0), container viewport_window, child bounds,
	//    clip_window, hit_test, and driver.element_view all use the zoomed transform.
	Zoom_Scroll_App :: struct {
		elements:   [2]dagda.Canvas_Element,
		child_ids:  [1]dagda.Object_Id,
		containers: [1]dagda.Scroll_Container,
		zoom:       dagda.Canvas_Zoom,
	}
	a: Zoom_Scroll_App
	a.zoom = {scale = 2.0, pan = {0, 0}, region = {0, 0, 200, 200}}
	h: Host
	h.viewport = {200, 200}
	h.app = {
		user_data         = &a,
		canvas_zoom       = &a.zoom,
		scroll_containers = a.containers[:],
		canvas            = proc(d: rawptr) -> dagda.Canvas {
			ap := (^Zoom_Scroll_App)(d)
			// Container element (id=50) laid out at (50, 50, 100, 60); Scroll_Container.viewport is zero!
			ap.elements[0] = {
				info   = {id = 50, role = "scroll.box"},
				kind   = .Rectangle,
				bounds = {50, 50, 100, 60},
			}
			// Child button (id=51) in content coords: (0, 0, 80, 40)
			ap.elements[1] = {
				info   = {id = 51, role = "scroll.item"},
				kind   = .Button,
				text   = "Zoomed",
				bounds = {0, 0, 80, 40},
			}
			ap.child_ids[0] = 51
			ap.containers[0] = {
				id           = 50,
				viewport     = {}, // zero -> adopts element[50].canvas_bounds (50, 50, 100, 60)
				content_size = {100, 200},
				child_ids    = ap.child_ids[:],
			}
			return {size = {200, 200}, elements = ap.elements[:]}
		},
	}
	defer {
		scroll_destroy(&h.scroll)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	testing.expect(t, host_rebuild_frame(&h))

	// Container inherited (50, 50, 100, 60) in canvas coords; at 2x zoom about (100, 100),
	// canvas (50, 50) maps to window (0, 0) and size (100, 60) maps to (200, 120).
	sc, ok_sc := dagda.scroll_container_of(h.frame, 50)
	testing.expect(t, ok_sc)
	testing.expect_value(t, sc.viewport_canvas, dagda.Rect{50, 50, 100, 60})
	testing.expect_value(t, sc.viewport_window, dagda.Rect{0, 0, 200, 120})

	// Scroll down by 20 canvas pts -> child y shifts from 50 to 30 in canvas coords -> window y = -40, height = 80.
	testing.expect(t, host_scroll_set_offset(&h, 50, {0, 20}))
	testing.expect(t, host_rebuild_frame(&h))

	el, found := dagda.find(h.frame, 51)
	testing.expect(t, found)
	testing.expect(t, el.has_clip)
	testing.expect_value(t, el.clip_window, dagda.Rect{0, 0, 200, 120})
	testing.expect_value(t, el.bounds, dagda.Rect{0, -40, 160, 80})

	// driver.element_view clips child to (0, 0, 160, 40) matching zoomed clip_window!
	v := driver.element_view(h.frame, {window = {200, 200}, pixel_width = 200, pixel_height = 200}, el)
	testing.expect(t, v.visible)
	testing.expect_value(t, v.drawn, dagda.Rect{0, 0, 160, 40})

	// Hit-test inside clipped zoomed bounds (10, 10) hits child 51; outside (10, 50) hits container 50, not 51.
	hid, hok := dagda.hit_test(h.frame, {10, 10})
	testing.expect(t, hok && hid == 51)
	hid2, _ := dagda.hit_test(h.frame, {10, 50})
	testing.expect(t, hid2 != 51)
}

@(test)
test_scroll_driver_full_u64_ids_and_invalid_tokens :: proc(t: ^testing.T) {
	// Container ID and virtualized row IDs above 2^63-1 (full u64 range).
	HIGH_CID  :: dagda.Object_Id(max(u64) - 10)          // 18446744073709551605
	HIGH_BASE :: dagda.Object_Id((u64(1) << 63) + 100)   // 9223372036854775908
	// Row 9000 -> 9223372036854784908

	High_Id_App :: struct {
		elements:   [32]dagda.Canvas_Element,
		child_ids:  [32]dagda.Object_Id,
		containers: [1]dagda.Scroll_Container,
	}
	a: High_Id_App
	h: Host
	h.viewport = {320, 240}
	h.app = {
		user_data         = &a,
		scroll_containers = a.containers[:],
		canvas            = proc(d: rawptr) -> dagda.Canvas {
			ap := (^High_Id_App)(d)
			vis := scroll_visible_rows(HIGH_CID, 160, 10000, 32, overscan = 1)
			count := min(vis.count, len(ap.elements))
			for i in 0 ..< count {
				row := vis.first + i
				id := dagda.Object_Id(u64(HIGH_BASE) + u64(row))
				ap.elements[i] = {
					info   = {id = id, role = "outline.row"},
					kind   = .Button,
					text   = "Row",
					bounds = {0, f32(row) * 32, 260, 32},
				}
				ap.child_ids[i] = id
			}
			ap.containers[0] = {
				id           = HIGH_CID,
				role         = "outline.scroll",
				viewport     = {20, 40, 280, 160},
				content_size = {280, vis.total_height},
				child_ids    = ap.child_ids[:count],
				virtual_list = {
					row_count    = 10000,
					row_height   = 32,
					first_row_id = HIGH_BASE,
					has_row_ids  = true,
				},
			}
			return {size = {320, 240}, elements = ap.elements[:count]}
		},
	}
	defer {
		scroll_destroy(&h.scroll)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	testing.expect(t, host_rebuild_frame(&h))

	// 1. Positive round-trips with full-width u64 container & row IDs (> 2^63-1) + fractional y.
	r_get, _ := scroll_test_call(t, &h, `{"op":"scroll","id":18446744073709551605}`)
	defer delete(r_get)
	testing.expect(t, strings.contains(r_get, `"id":18446744073709551605`))

	r_set, set_app := scroll_test_call(t, &h, `{"op":"scroll-set","id":18446744073709551605,"y":12.5}`)
	defer delete(r_set)
	testing.expect(t, set_app)
	testing.expect(t, strings.contains(r_set, `"y":12.5`))
	testing.expect(t, host_rebuild_frame(&h))

	r_rev, rev_app := scroll_test_call(t, &h, `{"op":"scroll-into-view","id":9223372036854784908}`)
	defer delete(r_rev)
	testing.expect(t, rev_app)
	testing.expect(t, strings.contains(r_rev, `"row":9000`))
	testing.expect(t, strings.contains(r_rev, `"id":9223372036854784908`))
	testing.expect(t, host_rebuild_frame(&h))
	_, found_high := dagda.find(h.frame, dagda.Object_Id(u64(HIGH_BASE) + 9000))
	testing.expect(t, found_high)

	r_row, row_app := scroll_test_call(t, &h, `{"op":"scroll-into-view","container":18446744073709551605,"row":100}`)
	defer delete(r_row)
	testing.expect(t, row_app)
	testing.expect(t, strings.contains(r_row, `"row":100`))

	// 2. Reject decimals, negatives, strings, and u64 overflow (> max(u64)) with zero mutation.
	bad_cases := [?]string{
		`{"op":"scroll","id":1.5}`,
		`{"op":"scroll","id":-1}`,
		`{"op":"scroll","id":"18446744073709551605"}`,
		`{"op":"scroll","id":18446744073709551616}`,
		`{"op":"scroll-set","id":1.5,"y":10}`,
		`{"op":"scroll-set","id":18446744073709551616,"y":10}`,
		`{"op":"scroll-into-view","id":1.5}`,
		`{"op":"scroll-into-view","id":-5}`,
		`{"op":"scroll-into-view","container":18446744073709551605,"row":2.5}`,
		`{"op":"scroll-into-view","container":18446744073709551605,"row":-1}`,
	}
	for bad in bad_cases {
		rep, app := scroll_test_call(t, &h, bad)
		testing.expect(t, !app)
		testing.expect(t, strings.contains(rep, `"ok":false`))
		delete(rep)
	}
}

@(test)
test_scroll_wheel_target_and_clip_only_fallthrough :: proc(t: ^testing.T) {
	Gutter_Wheel_App :: struct {
		elements:   [2]dagda.Canvas_Element,
		containers: [3]dagda.Scroll_Container,
	}
	a: Gutter_Wheel_App
	h: Host
	h.viewport = {320, 200}
	h.app = {
		user_data         = &a,
		scroll_containers = a.containers[:],
		canvas            = proc(d: rawptr) -> dagda.Canvas {
			ap := (^Gutter_Wheel_App)(d)
			ap.elements[0] = {info = {id = 1, role = "code"}, kind = .Rectangle, bounds = {60, 0, 260, 200}}
			ap.elements[1] = {info = {id = 2, role = "gutter"}, kind = .Rectangle, bounds = {0, 0, 60, 200}}
			// 0: main scrollable pane
			ap.containers[0] = {id = 1, viewport = {60, 0, 260, 200}, content_size = {260, 1000}}
			// 1: clip-only gutter forwarding wheel events to pane 1
			ap.containers[1] = {id = 2, viewport = {0, 0, 60, 200}, content_size = {60, 200}, wheel_target = dagda.Object_Id(1)}
			// 2: plain clip-only box without wheel_target (should not consume wheel)
			ap.containers[2] = {id = 3, viewport = {260, 0, 60, 200}, content_size = {60, 200}}
			return {size = {320, 200}, elements = ap.elements[:]}
		},
	}
	defer {
		scroll_destroy(&h.scroll)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	testing.expect(t, host_rebuild_frame(&h))

	// Wheel over the pinned gutter (x=20, y=100) scrolls container 1!
	wev: sdl.Event
	wev.type = .MOUSE_WHEEL
	wev.wheel.mouse_x = 20
	wev.wheel.mouse_y = 100
	wev.wheel.y = -2.0 // down by 96px
	consumed, ok := scroll_handle_wheel(&h, &wev)
	testing.expect(t, consumed && ok)
	sc, ok_sc := dagda.scroll_container_of(h.frame, 1)
	testing.expect(t, ok_sc)
	testing.expect_value(t, sc.offset.y, f32(96))

	// Wheel over clip-only overlay (id=3) on top of scrollable pane (id=1)
	// skips id=3 and scrolls id=1 instead of swallowing the event!
	wev.wheel.mouse_x = 290
	wev.wheel.y = -1.0 // down by another 48px -> 144px
	consumed, ok = scroll_handle_wheel(&h, &wev)
	testing.expect(t, consumed && ok)
	sc, ok_sc = dagda.scroll_container_of(h.frame, 1)
	testing.expect(t, ok_sc)
	testing.expect_value(t, sc.offset.y, f32(144))
}
