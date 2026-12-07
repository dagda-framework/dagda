#+test
package sdlhost

import "core:mem"
import "core:testing"
import "dagda:dagda"

@(private = "file")
Model_Test_App :: struct {
	elements:  [4]dagda.Canvas_Element,
	editable:  [1]dagda.Object_Id,
	nodes:     [1]Accessibility_Node,
	file:      [2]Menu_Item,
	view:      [1]Menu_Item,
	menus:     [2]Menu,
	checks:    [1]dagda.Menu_Check,
	body:      string,
}

@(private = "file")
model_test_canvas :: proc(d: rawptr) -> dagda.Canvas {
	ap := (^Model_Test_App)(d)
	ap.elements = {
		{info = {id = 1, role = "canvas.heading"}, kind = .Label, text = "Heading", bounds = {20, 40, 200, 32}},
		{info = {id = 2, role = "canvas.body"}, kind = .Label, text = ap.body, bounds = {20, 80, 200, 60}},
		{info = {id = 4, role = "canvas.submit"}, kind = .Button, text = "Submit", bounds = {20, 190, 90, 32}},
		{info = {id = 9, role = "deco"}, kind = .Frame, bounds = {0, 0, 10, 10}},
	}
	return {size = {400, 260}, elements = ap.elements[:]}
}

@(private = "file")
model_test_setup :: proc(h: ^Host, a: ^Model_Test_App) {
	a.body = "Hello"
	a.editable = {2}
	a.nodes = {{id = 1, role = .Heading, level = 1}}
	a.file = {
		{info = {id = 100, role = "menu.file.new"}, text = "New", enabled = true},
		{info = {id = 101, role = "menu.file.save"}, text = "Save", enabled = false},
	}
	a.view = {{info = {id = 102, role = "menu.view.wrap"}, text = "Word Wrap", enabled = true}}
	a.menus = {{text = "File", items = a.file[:]}, {text = "View", items = a.view[:]}}
	a.checks = {{id = 102, checked = true}}
	h.viewport = {400, 260}
	h.app = {
		user_data             = a,
		canvas                = model_test_canvas,
		text_edit             = {enabled = true},
		editable_text_targets = a.editable[:],
		accessibility_nodes   = a.nodes[:],
		menus                 = a.menus[:],
		menu_checks           = a.checks[:],
	}
}

@(private = "file")
model_test_teardown :: proc(h: ^Host, m: ^A11y_Model) {
	a11y_model_destroy(m)
	text_edit_destroy(&h.text_edit)
	dagda.frame_destroy(&h.driver_frame)
	delete(h.driver_menu_checks)
	delete(h.driver_menu_tree)
	delete(h.menu_walk_levels)
	dagda.frame_destroy(&h.frame)
}

@(test)
test_a11y_model_steady_state_is_cheap :: proc(t: ^testing.T) {
	a: Model_Test_App
	h: Host
	model_test_setup(&h, &a)
	m: A11y_Model
	defer model_test_teardown(&h, &m)
	testing.expect(t, host_rebuild_frame(&h))

	first := a11y_model_update(&h, &m)
	testing.expect(t, .Structure in first)
	// heading, body, submit (decoration skipped) + File, View titles
	testing.expect_value(t, len(m.nodes), 5)

	// Unchanged host: nothing to report, and no allocation at all.
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	{
		context.allocator = mem.tracking_allocator(&track)
		for _ in 0 ..< 100 {
			testing.expect_value(t, a11y_model_update(&h, &m), A11y_Changes{})
		}
	}
	testing.expect_value(t, track.total_allocation_count, 0)

	// Focus and caret moves are deltas, not structure.
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 2, h.app.editable_text_targets))
	c := a11y_model_update(&h, &m)
	testing.expect(t, .Focus in c && .Structure not_in c)
	testing.expect(t, m.has_focus && m.focus == A11y_Key{2, .Element})
	testing.expect(t, .Focused in a11y_model_find(&m, {2, .Element}).states)
	dagda.set_caret(&h.text_edit.session, "Hello", 2)
	c = a11y_model_update(&h, &m)
	testing.expect_value(t, c, A11y_Changes{.Selection})
	testing.expect_value(t, m.selection.caret, 2)

	// A rebuild (new serial) is a structure change that keeps focus.
	testing.expect(t, host_rebuild_frame(&h))
	c = a11y_model_update(&h, &m)
	testing.expect(t, .Structure in c && .Focus not_in c)
	testing.expect(t, .Focused in a11y_model_find(&m, {2, .Element}).states)
}

@(test)
test_a11y_model_open_menu_from_driver_overlay :: proc(t: ^testing.T) {
	a: Model_Test_App
	h: Host
	model_test_setup(&h, &a)
	m: A11y_Model
	defer model_test_teardown(&h, &m)
	testing.expect(t, host_rebuild_frame(&h))
	_ = a11y_model_update(&h, &m)

	file_title: ^A11y_Model_Node
	for &n in m.nodes {
		if n.key.kind == .Menu_Bar_Item && n.name == "File" {file_title = &n}
	}
	testing.expect(t, file_title != nil && file_title.can_activate)
	title_key := file_title.key

	// Opening a menu changes the overlay, hence the serial, hence structure.
	testing.expect(t, a11y_open_menu_bar(&h, 0))
	c := a11y_model_update(&h, &m)
	testing.expect(t, .Structure in c && .Focus in c)
	menu := a11y_model_find(&m, {title_key.id, .Menu})
	testing.expect(t, menu != nil && menu.has_parent && menu.parent == title_key)
	new_item := a11y_model_find(&m, {100, .Menu_Item})
	save := a11y_model_find(&m, {101, .Menu_Item})
	testing.expect(t, new_item != nil && save != nil)
	testing.expect(t, new_item.parent == menu.key && new_item.can_activate && new_item.bounds.width > 0)
	testing.expect(t, .Disabled in save.states && !save.can_activate)
	// The highlighted item is the focus.
	testing.expect(t, m.focus == A11y_Key{100, .Menu_Item} && .Focused in new_item.states)
	testing.expect(t, !a11y_model_find(&m, title_key).can_activate) // already open

	// Disabled items refuse; enabled items close the menu and dispatch.
	testing.expect(t, !a11y_activate_menu_item(&h, 101))
	testing.expect(t, menu_is_open(&h.menu))
	_ = menu_close(&h)
	c = a11y_model_update(&h, &m)
	testing.expect(t, .Structure in c)
	testing.expect(t, a11y_model_find(&m, {100, .Menu_Item}) == nil)

	// Checked state comes from the driver overlay.
	testing.expect(t, a11y_open_menu_bar(&h, 1))
	_ = a11y_model_update(&h, &m)
	wrap := a11y_model_find(&m, {102, .Menu_Item})
	testing.expect(t, wrap != nil && .Checked in wrap.states)
}
