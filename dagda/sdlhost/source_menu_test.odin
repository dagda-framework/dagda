#+test
package sdlhost

import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"

// Regression (#168): an app with a menu exposes driver_frame (not frame) to
// inspect/tree, and its annotated elements must keep their source there.

@(private = "file")
SRC_MENU_ID :: dagda.Object_Id(4)

@(private = "file")
Src_Menu_App :: struct {
	elements:   [2]dagda.Canvas_Element,
	sources:    [2]dagda.Source_Location_Entry,
	menu_items: [1]Menu_Item,
	menus:      [1]Menu,
}

@(private = "file")
src_menu_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^Src_Menu_App)(data)
	a.elements[0], a.sources[0] = dagda.declare_canvas_element({id = 17, role = "invoice.status"}, .Label, "Draft", {20, 10, 600, 120})
	a.elements[1], a.sources[1] = dagda.declare_canvas_element({id = 18, role = "invoice.approve"}, .Button, "Pay", {20, 138, 600, 120})
	return {size = {640, 400}, elements = a.elements[:]}
}

@(test)
test_source_locations_survive_menu_driver_frame :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: Src_Menu_App
	a.menu_items = {{info = {id = SRC_MENU_ID, role = "file.close"}, text = "Close", enabled = true}}
	a.menus = {{text = "File", items = a.menu_items[:]}}
	h: Host
	h.viewport = {640, 400}
	h.app = App{
		title     = "Source menu test",
		width     = 640,
		height    = 400,
		user_data = &a,
		canvas    = src_menu_canvas,
		menus     = a.menus[:],
	}
	when dagda.SOURCE_LOCATIONS_ENABLED {
		h.app.source_locations = a.sources[:]
	}
	if !font_init(&h.font) {
		testing.expect(t, false, "font_init failed")
		return
	}
	defer {
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		font_destroy(&h.font)
	}
	testing.expect(t, host_rebuild_frame(&h))
	// With a menu declared, inspect is served from driver_frame.
	testing.expect(t, host_driver_frame(&h) == &h.driver_frame)
	rep, _ := driver.dispatch(host_driver_frame(&h)^, nil, nil, `{"op":"inspect"}`)
	defer delete(rep)
	when dagda.SOURCE_LOCATIONS_ENABLED {
		testing.expect(t, strings.contains(rep, `"role":"invoice.status"`))
		testing.expect(t, strings.contains(rep, `"source":{"file":`))
		testing.expect(t, strings.contains(rep, `source_menu_test.odin","line":`))
		_, ok := dagda.source_location_of(host_driver_frame(&h)^, 17)
		testing.expect(t, ok)
		_, ok2 := dagda.source_location_of(host_driver_frame(&h)^, 18)
		testing.expect(t, ok2)
	} else {
		testing.expect(t, !strings.contains(rep, `"source"`))
	}
}
