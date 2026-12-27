#+test
package sdlhost

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

@(private = "file")
LIGHT_ID :: dagda.Object_Id(300)
@(private = "file")
DARK_ID :: dagda.Object_Id(301)
@(private = "file")
RESET_ID :: dagda.Object_Id(302)
@(private = "file")
HIDDEN_ID :: dagda.Object_Id(303)

@(private = "file")
Check_Test_App :: struct {
	elements:  [1]dagda.Canvas_Element,
	items:     [4]Menu_Item,
	menus:     [1]Menu,
	ctx_items: [2]Menu_Item,
	contexts:  [1]Context_Menu,
	checks:    [4]dagda.Menu_Check,
	activated: [dynamic]dagda.Object_Id,
}

@(private = "file")
check_test_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	app := (^Check_Test_App)(user_data)
	app.elements[0] = {info = {id = 10, role = "slide"}, kind = .Label, text = "Slide", bounds = {x = 40, y = 120, width = 300, height = 60}}
	return {size = {width = 480, height = 300}, elements = app.elements[:]}
}

@(private = "file")
check_test_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	app := (^Check_Test_App)(user_data)
	append(&app.activated, id)
	return true
}

@(private = "file")
check_test_host :: proc(t: ^testing.T, h: ^Host, app: ^Check_Test_App, renderer: ^sdl.Renderer) -> (ok: bool) {
	// Positional declarations written before Menu_Check existed still compile
	// and mean the same thing: Menu_Item keeps its shape.
	app.items = {
		{{id = LIGHT_ID, role = "theme.light"}, "Light", true},
		{{id = DARK_ID, role = "theme.dark"}, "Dark", true},
		{{id = RESET_ID, role = "theme.reset"}, "Reset Theme", true},
		{{id = HIDDEN_ID, role = "theme.hc"}, "High Contrast", false},
	}
	app.menus = {{"Design", app.items[:]}}
	app.ctx_items = {
		{{id = 400, role = "slide.skip"}, "Skip Slide", true},
		{{id = 401, role = "slide.delete"}, "Delete", true},
	}
	app.contexts = {{10, app.ctx_items[:]}}
	h.app = App{
		title         = "Checks",
		width         = 480,
		height        = 300,
		user_data     = app,
		canvas        = check_test_canvas,
		handle        = check_test_handle,
		menus         = app.menus[:],
		context_menus = app.contexts[:],
	}
	h.viewport = {width = 480, height = 300}
	h.renderer = renderer
	h.menu.highlighted = -1
	if !testing.expect(t, font_init(&h.font)) {
		h^ = {}
		return false
	}
	if !testing.expect(t, host_rebuild_frame(h)) {
		font_destroy(&h.font)
		h^ = {}
		return false
	}
	return true
}

@(private = "file")
check_test_destroy :: proc(h: ^Host, app: ^Check_Test_App) {
	font_destroy_textures(&h.font)
	font_destroy(&h.font)
	text_edit_destroy(&h.text_edit)
	dagda.frame_destroy(&h.driver_frame)
	delete(h.driver_menu_checks)
	dagda.frame_destroy(&h.frame)
	delete(app.activated)
}

@(private = "file")
inspect_element :: proc(t: ^testing.T, h: ^Host, id: dagda.Object_Id) -> string {
	reply, _ := driver.dispatch(host_driver_frame(h)^, nil, nil, `{"op":"inspect"}`)
	defer delete(reply)
	needle := fmt.tprintf(`{{"id":%d,`, u64(id))
	start := strings.index(reply, needle)
	if !testing.expectf(t, start >= 0, "id %v not in inspect reply", id) {
		return ""
	}
	end := strings.index(reply[start:], "},{")
	if end < 0 {
		end = len(reply) - start
	}
	return strings.clone(reply[start:start + end], context.temp_allocator)
}

@(private = "file")
check_pixels_in_column :: proc(surface: ^sdl.Surface, row: dagda.Rect, color: sdl.Color, scale: f32) -> int {
	x0 := i32((row.x + MENU_CHECK_X - 1) * scale)
	x1 := i32((row.x + MENU_CHECK_X + MENU_CHECK_W + 1) * scale)
	y0 := i32(row.y * scale)
	y1 := i32((row.y + row.height) * scale)
	count := 0
	for y in y0 ..< y1 {
		for x in x0 ..< x1 {
			r, g, b, a: u8
			_ = sdl.ReadSurfacePixel(surface, x, y, &r, &g, &b, &a)
			if r == color.r && g == color.g && b == color.b {
				count += 1
			}
		}
	}
	return count
}

@(test)
test_menu_checks_omitted_keep_layout_and_inspect :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	app: Check_Test_App
	h: Host
	ok := check_test_host(t, &h, &app, nil)
	if !ok { return }
	defer check_test_destroy(&h, &app)

	menu_open_bar(&h, 0, false)
	plain := menu_popup_rect(&h)
	plain_dark, _ := dagda.find(host_driver_frame(&h)^, DARK_ID)

	// A table with only unbound slots and an ID that is no menu item changes
	// nothing: no column, no "checked" key.
	app.checks = {{id = DARK_ID}, {id = 10, checked = true}, {}, {}}
	h.app.menu_checks = app.checks[:]
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, menu_popup_rect(&h), plain)
	dark, _ := dagda.find(host_driver_frame(&h)^, DARK_ID)
	testing.expect_value(t, dark, plain_dark)
	testing.expect(t, !strings.contains(inspect_element(t, &h, DARK_ID), `"checked"`))
	testing.expect(t, !strings.contains(inspect_element(t, &h, 10), `"checked"`))
	testing.expect_value(t, len(host_driver_frame(&h).menu_checks), 0)
}

@(test)
test_menu_checks_inspect_and_follow_rebuild :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	app: Check_Test_App
	h: Host
	ok := check_test_host(t, &h, &app, nil)
	if !ok { return }
	defer check_test_destroy(&h, &app)

	menu_open_bar(&h, 0, false)
	plain := menu_popup_rect(&h)

	// Dark is the current theme. High Contrast is disabled but still reports
	// its state. The first bound entry wins for a repeated ID.
	app.checks = {{id = LIGHT_ID, checked = false}, {id = DARK_ID, checked = true}, {id = HIDDEN_ID, checked = true}, {id = DARK_ID, checked = false}}
	h.app.menu_checks = app.checks[:]
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, menu_is_open(&h.menu), "a rebuild keeps the menu open")

	light := inspect_element(t, &h, LIGHT_ID)
	dark := inspect_element(t, &h, DARK_ID)
	reset := inspect_element(t, &h, RESET_ID)
	hc := inspect_element(t, &h, HIDDEN_ID)
	testing.expect(t, strings.contains(light, `"checked":false`), light)
	testing.expect(t, strings.contains(dark, `"checked":true`), dark)
	testing.expect(t, strings.contains(dark, `"text":"Dark"`), "the label stays the app's text")
	testing.expect(t, !strings.contains(reset, `"checked"`), reset)
	testing.expect(t, strings.contains(hc, `"checked":true`) && strings.contains(hc, `"kind":"label"`), hc)

	// The check column shifts labels right; the popup never gets narrower
	// (here its minimum width already has room) and keeps its rows.
	checked := menu_popup_rect(&h)
	testing.expect(t, checked.width >= plain.width)
	testing.expect_value(t, checked.height, plain.height)

	// Choosing Light activates it like any command; the app moves the mark
	// and it follows on the next rebuild, while the closed menu's items keep
	// reporting their state.
	h.menu.highlighted = 0
	h.menu.has_highlighted = true
	h.menu.highlighted_id = LIGHT_ID
	ev: sdl.Event
	ev.type = .KEY_DOWN
	ev.key.key = sdl.K_RETURN
	consumed, rebuild := menu_handle_key_event(&h, &ev)
	testing.expect(t, consumed && rebuild)
	testing.expect_value(t, len(app.activated), 1)
	if len(app.activated) == 1 {
		testing.expect_value(t, app.activated[0], LIGHT_ID)
	}
	testing.expect(t, !menu_is_open(&h.menu))
	app.checks[0].checked = true
	app.checks[1].checked = false
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, strings.contains(inspect_element(t, &h, LIGHT_ID), `"checked":true`))
	testing.expect(t, strings.contains(inspect_element(t, &h, DARK_ID), `"checked":false`))

	// Context menu items take checks from the same table.
	app.checks[2] = {id = 400, checked = true}
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, strings.contains(inspect_element(t, &h, 400), `"checked":true`))
	testing.expect(t, !strings.contains(inspect_element(t, &h, 401), `"checked"`))
}

@(test)
test_menu_check_mark_pixels_two_scales :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	for scale in ([?]i32{1, 2}) {
		surface := sdl.CreateSurface(480 * scale, 300 * scale, .RGBA8888)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		renderer := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, renderer != nil) { return }
		defer sdl.DestroyRenderer(renderer)

		app: Check_Test_App
		h: Host
		ok := check_test_host(t, &h, &app, renderer)
		if !ok { return }
		defer check_test_destroy(&h, &app)
		app.checks = {{id = LIGHT_ID, checked = false}, {id = DARK_ID, checked = true}, {id = HIDDEN_ID, checked = true}, {}}
		h.app.menu_checks = app.checks[:]
		testing.expect(t, host_rebuild_frame(&h))

		// Highlight Dark so the mark is checked on the highlight background too.
		menu_open_bar(&h, 0, false)
		menu_set_highlight(&h, h.app.menus[0].items, 1)
		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))
		popup := menu_popup_rect(&h)
		f := f32(scale)
		testing.expect(t, check_pixels_in_column(surface, menu_popup_item_rect(&h, popup, 1), MENU_ITEM_ENABLED_TEXT, f) >= int(8 * f), "Dark shows a mark")
		testing.expect_value(t, check_pixels_in_column(surface, menu_popup_item_rect(&h, popup, 0), MENU_ITEM_ENABLED_TEXT, f), 0)
		testing.expect_value(t, check_pixels_in_column(surface, menu_popup_item_rect(&h, popup, 2), MENU_ITEM_ENABLED_TEXT, f), 0)
		testing.expect(t, check_pixels_in_column(surface, menu_popup_item_rect(&h, popup, 3), MENU_ITEM_DISABLED_TEXT, f) >= int(8 * f), "a disabled checked item shows a dim mark")
	}
}

// An allocator that refuses everything, and one that reports success while
// handing back no memory.
@(private = "file")
refusing_allocator_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	if mode == .Free || mode == .Free_All {
		return nil, nil
	}
	return nil, (uintptr(data) == 1 ? nil : .Out_Of_Memory)
}

@(test)
test_menu_checks_publish_whole_table_or_nothing :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	app: Check_Test_App
	h: Host
	ok := check_test_host(t, &h, &app, nil)
	if !ok { return }
	defer check_test_destroy(&h, &app)

	app.checks = {{id = LIGHT_ID, checked = false}, {id = DARK_ID, checked = true}, {id = 400, checked = true}, {id = 10, checked = true}}
	h.app.menu_checks = app.checks[:]

	for short in ([?]bool{false, true}) {
		delete(h.driver_menu_checks)
		h.driver_menu_checks = make([dynamic]dagda.Menu_Check, 0, 0, mem.Allocator{procedure = refusing_allocator_proc, data = rawptr(uintptr(short ? 1 : 0))})
		host_sync_driver_frame(&h)
		df := host_driver_frame(&h)
		// No partial table and no driver frame that would present a checkable
		// item as an ordinary command.
		testing.expectf(t, len(df.elements) == 0 && len(df.menu_checks) == 0, "short=%v: published %d elements and %d checks", short, len(df.elements), len(df.menu_checks))
		testing.expect_value(t, len(h.driver_menu_checks), 0)
	}

	// With working storage the next sync publishes every live entry, once
	// each, and never the canvas element's.
	delete(h.driver_menu_checks)
	h.driver_menu_checks = nil
	testing.expect(t, host_rebuild_frame(&h))
	df := host_driver_frame(&h)
	testing.expect_value(t, len(df.menu_checks), 3)
	testing.expect(t, strings.contains(inspect_element(t, &h, DARK_ID), `"checked":true`))
	testing.expect(t, !strings.contains(inspect_element(t, &h, 10), `"checked"`))

	// A menu item ID declared twice takes one slot, with no zero-ID filler.
	app.ctx_items[1].info.id = DARK_ID
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, len(host_driver_frame(&h).menu_checks), 3)
	for entry in host_driver_frame(&h).menu_checks {
		testing.expect(t, entry.id == LIGHT_ID || entry.id == DARK_ID || entry.id == 400)
	}
	app.ctx_items[1].info.id = 401

	// Stale rows: an item that leaves the menu takes its entry with it on the
	// next rebuild even though the app's table still binds it, and an
	// unbound slot reverts to the old shape with no key.
	h.app.menus[0].items = app.items[:1] // Light only
	app.checks[2].checked = nil
	testing.expect(t, host_rebuild_frame(&h))
	df = host_driver_frame(&h)
	testing.expect_value(t, len(df.menu_checks), 1)
	if len(df.menu_checks) == 1 {
		testing.expect_value(t, df.menu_checks[0].id, LIGHT_ID)
	}
	_, dark_listed := dagda.find(df^, DARK_ID)
	testing.expect(t, !dark_listed)
	testing.expect(t, !strings.contains(inspect_element(t, &h, 400), `"checked"`))
}
