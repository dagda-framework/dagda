#+test
package sdlhost

import "core:strings"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"

@(private = "file")
tb_make_test_host :: proc(
	elements: []dagda.Resolved_Element,
	roles: []dagda.Title_Bar_Element,
	viewport := dagda.Size{800, 600},
) -> Host {
	h: Host
	h.app.title_bar = .Custom
	h.app.title_bar_elements = roles
	h.viewport = viewport
	h.window_active = true
	h.title_bar.active = true
	h.frame.elements = elements
	h.frame.title_bar_elements = roles
	return h
}

@(test)
test_title_bar_hit_test_resize_edges :: proc(t: ^testing.T) {
	elems := [?]dagda.Resolved_Element{
		{info = {id = 1, role = "tb.drag"}, kind = .Rectangle, bounds = {0, 0, 800, 38}},
	}
	roles := [?]dagda.Title_Bar_Element{
		{id = 1, role = .Drag},
	}
	h := tb_make_test_host(elems[:], roles[:])

	// Corners and edges when restored and resizable.
	testing.expect_value(t, title_bar_hit_test(&h, {1, 1}), Title_Bar_Hit.Resize_Top_Left)
	testing.expect_value(t, title_bar_hit_test(&h, {798, 1}), Title_Bar_Hit.Resize_Top_Right)
	testing.expect_value(t, title_bar_hit_test(&h, {1, 598}), Title_Bar_Hit.Resize_Bottom_Left)
	testing.expect_value(t, title_bar_hit_test(&h, {798, 598}), Title_Bar_Hit.Resize_Bottom_Right)
	testing.expect_value(t, title_bar_hit_test(&h, {400, 2}), Title_Bar_Hit.Resize_Top)
	testing.expect_value(t, title_bar_hit_test(&h, {400, 598}), Title_Bar_Hit.Resize_Bottom)
	testing.expect_value(t, title_bar_hit_test(&h, {2, 300}), Title_Bar_Hit.Resize_Left)
	testing.expect_value(t, title_bar_hit_test(&h, {798, 300}), Title_Bar_Hit.Resize_Right)

	// Interior of drag strip is .Drag.
	testing.expect_value(t, title_bar_hit_test(&h, {400, 20}), Title_Bar_Hit.Drag)
	// Below strip is .Client.
	testing.expect_value(t, title_bar_hit_test(&h, {400, 200}), Title_Bar_Hit.Client)

	// When maximized, resize edges are disabled so top edge hits .Drag directly.
	h.window_maximized = true
	testing.expect_value(t, title_bar_hit_test(&h, {400, 1}), Title_Bar_Hit.Drag)
	testing.expect_value(t, title_bar_hit_test(&h, {1, 300}), Title_Bar_Hit.Client)
	h.window_maximized = false

	// When fixed_size, resize edges are disabled.
	h.app.fixed_size = true
	testing.expect_value(t, title_bar_hit_test(&h, {400, 1}), Title_Bar_Hit.Drag)
	testing.expect_value(t, title_bar_hit_test(&h, {798, 300}), Title_Bar_Hit.Client)
	h.app.fixed_size = false

	// When fullscreen, everything is .Client.
	h.fullscreen = true
	testing.expect_value(t, title_bar_hit_test(&h, {400, 20}), Title_Bar_Hit.Client)
	testing.expect_value(t, title_bar_hit_test(&h, {1, 1}), Title_Bar_Hit.Client)
	h.fullscreen = false

	// When custom title bar is inactive, everything is .Client.
	h.title_bar.active = false
	testing.expect_value(t, title_bar_hit_test(&h, {400, 20}), Title_Bar_Hit.Client)
	testing.expect_value(t, title_bar_hit_test(&h, {1, 1}), Title_Bar_Hit.Client)
}

@(test)
test_title_bar_hit_test_drag_vs_interactive_vs_max :: proc(t: ^testing.T) {
	elems := [?]dagda.Resolved_Element{
		// Background drag strip
		{info = {id = 1, role = "tb.drag"}, kind = .Rectangle, bounds = {0, 0, 800, 40}},
		// Static title label over drag strip (non-interactive -> passes through to .Drag)
		{info = {id = 2, role = "tb.title"}, kind = .Label, text = "Workspace", bounds = {16, 8, 120, 24}},
		// Editable search field over drag strip (interactive -> .Client)
		{info = {id = 3, role = "tb.search"}, kind = .Label, text = "", bounds = {200, 6, 260, 28}},
		// Regular button over drag strip (interactive -> .Client)
		{info = {id = 4, role = "tb.action"}, kind = .Button, text = "New", bounds = {480, 6, 60, 28}, actions = {.Activate}},
		// Window buttons
		{info = {id = 5, role = "window.minimize"}, kind = .Button, bounds = {662, 0, 46, 40}, actions = {.Activate}},
		{info = {id = 6, role = "window.maximize"}, kind = .Button, bounds = {708, 0, 46, 40}, actions = {.Activate}},
		{info = {id = 7, role = "window.close"}, kind = .Button, bounds = {754, 0, 46, 40}, actions = {.Activate}},
	}
	roles := [?]dagda.Title_Bar_Element{
		{id = 1, role = .Drag},
		{id = 5, role = .Window_Minimize},
		{id = 6, role = .Window_Maximize},
		{id = 7, role = .Window_Close},
	}
	editable_ids := [?]dagda.Object_Id{3}
	h := tb_make_test_host(elems[:], roles[:])
	h.app.text_edit.enabled = true
	h.app.editable_text_targets = editable_ids[:]

	// Static label over drag region stays draggable.
	testing.expect_value(t, title_bar_hit_test(&h, {50, 20}), Title_Bar_Hit.Drag)
	// Empty drag region between controls stays draggable.
	testing.expect_value(t, title_bar_hit_test(&h, {160, 20}), Title_Bar_Hit.Drag)
	// Editable search field stays client (clickable/focusable).
	testing.expect_value(t, title_bar_hit_test(&h, {300, 20}), Title_Bar_Hit.Client)
	// Ordinary button stays client.
	testing.expect_value(t, title_bar_hit_test(&h, {510, 20}), Title_Bar_Hit.Client)
	// Minimize and Close buttons stay client.
	testing.expect_value(t, title_bar_hit_test(&h, {680, 20}), Title_Bar_Hit.Client)
	testing.expect_value(t, title_bar_hit_test(&h, {770, 20}), Title_Bar_Hit.Client)
	// Maximize button returns .Maximize_Button (HTMAXBUTTON on Windows 11).
	testing.expect_value(t, title_bar_hit_test(&h, {730, 20}), Title_Bar_Hit.Maximize_Button)

	// Open menu forces .Client everywhere (even over drag/maximize).
	h.menu.kind = .Menu_Bar
	testing.expect_value(t, title_bar_hit_test(&h, {160, 20}), Title_Bar_Hit.Client)
	testing.expect_value(t, title_bar_hit_test(&h, {730, 20}), Title_Bar_Hit.Client)
	h.menu.kind = .None

	// Disabled maximize button falls back to .Client.
	elems[5].disabled = true
	testing.expect_value(t, title_bar_hit_test(&h, {730, 20}), Title_Bar_Hit.Client)
}

@(test)
test_title_bar_actions_and_double_click :: proc(t: ^testing.T) {
	elems := [?]dagda.Resolved_Element{
		{info = {id = 1, role = "tb.drag"}, kind = .Rectangle, bounds = {0, 0, 800, 40}},
		{info = {id = 5, role = "window.minimize"}, kind = .Button, bounds = {662, 0, 46, 40}, actions = {.Activate}},
		{info = {id = 6, role = "window.maximize"}, kind = .Button, bounds = {708, 0, 46, 40}, actions = {.Activate}},
	}
	roles := [?]dagda.Title_Bar_Element{
		{id = 1, role = .Drag},
		{id = 5, role = .Window_Minimize},
		{id = 6, role = .Window_Maximize},
	}
	h := tb_make_test_host(elems[:], roles[:])

	// Driver invoke and local click both go through action_dispatch_trampoline.
	d := Action_Dispatch{origin = .Driver, host = &h}
	testing.expect(t, !h.window_maximized)
	testing.expect(t, action_dispatch_trampoline(&d, 6, .Activate))
	testing.expect(t, h.window_maximized)
	testing.expect(t, action_dispatch_trampoline(&d, 6, .Activate))
	testing.expect(t, !h.window_maximized)

	// Minimize sets window_minimized.
	testing.expect(t, action_dispatch_trampoline(&d, 5, .Activate))
	testing.expect(t, h.window_minimized)
	h.window_minimized = false

	// Double-click on drag region toggles maximize/restore.
	consumed, rebuild := title_bar_handle_double_click(&h, {100, 20})
	testing.expect(t, consumed && rebuild)
	testing.expect(t, h.window_maximized)
	consumed, rebuild = title_bar_handle_double_click(&h, {100, 20})
	testing.expect(t, consumed && rebuild)
	testing.expect(t, !h.window_maximized)

	// Double-click on a button does NOT trigger drag double-click.
	consumed, _ = title_bar_handle_double_click(&h, {680, 20})
	testing.expect(t, !consumed)
}

@(test)
test_title_bar_a11y_names :: proc(t: ^testing.T) {
	elems := [?]dagda.Resolved_Element{
		{info = {id = 5, role = "window.minimize"}, kind = .Button, bounds = {662, 0, 46, 40}, actions = {.Activate}},
		{info = {id = 6, role = "window.maximize"}, kind = .Button, bounds = {708, 0, 46, 40}, actions = {.Activate}},
		{info = {id = 7, role = "window.close"}, kind = .Button, bounds = {754, 0, 46, 40}, actions = {.Activate}},
	}
	roles := [?]dagda.Title_Bar_Element{
		{id = 5, role = .Window_Minimize},
		{id = 6, role = .Window_Maximize},
		{id = 7, role = .Window_Close},
	}
	h := tb_make_test_host(elems[:], roles[:])

	n_min := a11y_resolve_element(&h, elems[0])
	n_max := a11y_resolve_element(&h, elems[1])
	n_cls := a11y_resolve_element(&h, elems[2])
	testing.expect_value(t, n_min.role, Accessibility_Role.Button)
	testing.expect_value(t, n_min.name, "Minimize")
	testing.expect_value(t, n_max.role, Accessibility_Role.Button)
	testing.expect_value(t, n_max.name, "Maximize")
	testing.expect_value(t, n_cls.role, Accessibility_Role.Button)
	testing.expect_value(t, n_cls.name, "Close")

	// When maximized, maximize button exposes "Restore".
	h.window_maximized = true
	n_res := a11y_resolve_element(&h, elems[1])
	testing.expect_value(t, n_res.name, "Restore")

	// Explicit Accessibility_Node.name overrides the default.
	overrides := [?]Accessibility_Node{{id = 7, name = "Close Window"}}
	h.app.accessibility_nodes = overrides[:]
	n_ovr := a11y_resolve_element(&h, elems[2])
	testing.expect_value(t, n_ovr.name, "Close Window")
}

@(test)
test_title_bar_menu_in_strip_and_driver :: proc(t: ^testing.T) {
	items := [?]Menu_Item{
		{info = {id = 100, role = "menu.save"}, text = "Save", enabled = true},
	}
	menus := [?]Menu{
		{text = "File", items = items[:]},
		{text = "Edit", items = items[:]},
	}
	elems := [?]dagda.Resolved_Element{
		{info = {id = 1, role = "tb.drag"}, kind = .Rectangle, bounds = {0, 0, 800, 40}},
		{info = {id = 2, role = "tb.menus"}, kind = .Rectangle, bounds = {120, 4, 240, 32}},
		{info = {id = 3, role = "plain.label"}, kind = .Label, text = "Hello", bounds = {20, 80, 100, 24}},
	}
	roles := [?]dagda.Title_Bar_Element{
		{id = 1, role = .Drag},
		{id = 2, role = .Menu_Bar},
	}
	h := tb_make_test_host(elems[:], roles[:])
	h.app.menus = menus[:]

	// First menu title starts at the .Menu_Bar slot's x (120), not the default 8.
	tr0 := menu_bar_title_rect(&h, 0)
	testing.expect_value(t, tr0.x, f32(120))
	testing.expect(t, tr0.y >= 4 && tr0.y + tr0.height <= 36)

	// Hit-testing over the menu title returns .Client (clickable, not drag).
	testing.expect_value(t, title_bar_hit_test(&h, {tr0.x + 10, tr0.y + 10}), Title_Bar_Hit.Client)
	// Hit-testing outside the menu titles on the strip returns .Drag.
	testing.expect_value(t, title_bar_hit_test(&h, {50, 20}), Title_Bar_Hit.Drag)

	// Open menu popup anchors at the bottom of the .Menu_Bar slot (4 + 32 = 36).
	h.menu.kind = .Menu_Bar
	h.menu.menu_index = 0
	popup := menu_popup_rect(&h)
	testing.expect_value(t, popup.y, f32(36))
	h.menu.kind = .None

	// Driver inspect reports "title_bar" only on marked elements.
	inspect_reply, _ := driver.dispatch(h.frame, nil, nil, `{"op":"inspect"}`)
	defer delete(inspect_reply)
	testing.expect(t, strings.contains(inspect_reply, `"title_bar":"drag"`))
	testing.expect(t, strings.contains(inspect_reply, `"title_bar":"menu_bar"`))

	// Plain element has no "title_bar" field.
	plain_reply, _ := driver.dispatch(h.frame, nil, nil, `{"op":"inspect","role":"plain.label"}`)
	defer delete(plain_reply)
	testing.expect(t, !strings.contains(plain_reply, `"title_bar"`))

	// "title-bar" driver op reports state and regions.
	tb_reply := title_bar_format_driver_reply(&h, h.frame)
	defer delete(tb_reply)
	testing.expect(t, strings.contains(tb_reply, `"mode":"custom"`))
	testing.expect(t, strings.contains(tb_reply, `"active":true`))
	testing.expect(t, strings.contains(tb_reply, `"maximized":false`))
	testing.expect(t, strings.contains(tb_reply, `"role":"drag"`))
	testing.expect(t, strings.contains(tb_reply, `"role":"menu_bar"`))
}
