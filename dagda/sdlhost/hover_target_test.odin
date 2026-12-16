#+test
package sdlhost

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Unit tests for opt-in hovered-element tracking, App.on_hover_change,
// Multi_App.on_hover_change, and driver hover / hover-set ops (#400).

@(private = "file")
HT_App :: struct {
	elements:         [16]dagda.Canvas_Element,
	hover_targets:    [8]dagda.Object_Id,
	scroll_children:  [8]dagda.Object_Id,
	containers:       [1]dagda.Scroll_Container,
	popovers:         [1]dagda.Popover,
	popover_content:  [2]dagda.Object_Id,
	popover_items:    [1]dagda.Object_Id,
	focus_scopes:     [1]dagda.Focus_Scope,
	modal_members:    [2]dagda.Object_Id,
	menus:            [1]Menu,
	menu_items:       [1]Menu_Item,

	build_count:      int,
	hovered_row:      dagda.Object_Id,
	has_hovered:      bool,
	show_row1:        bool,
	show_popover:     bool,
	show_modal:       bool,
	show_scroll:      bool,
	show_nested:      bool,
	show_floating:    bool,
	disable_row2:     bool,
	rebuild_on_hover: bool,

	changes:          [dynamic]Hover_Change,
	queried_id:       dagda.Object_Id,
	queried_ok:       bool,
}

@(private = "file") HT_ROW_1      :: dagda.Object_Id(101)
@(private = "file") HT_ROW_1_TEXT :: dagda.Object_Id(102)
@(private = "file") HT_ROW_1_EDIT :: dagda.Object_Id(103)
@(private = "file") HT_ROW_2      :: dagda.Object_Id(201)
@(private = "file") HT_ROW_3      :: dagda.Object_Id(301)
@(private = "file") HT_ROW_4      :: dagda.Object_Id(401)
@(private = "file") HT_SECTION    :: dagda.Object_Id(500)
@(private = "file") HT_BADGE      :: dagda.Object_Id(501)
@(private = "file") HT_SCROLL     :: dagda.Object_Id(600)
@(private = "file") HT_FLOAT_BTN  :: dagda.Object_Id(700)
@(private = "file") HT_POP_PANEL  :: dagda.Object_Id(800)
@(private = "file") HT_POP_ITEM   :: dagda.Object_Id(801)
@(private = "file") HT_MODAL_SCOPE :: dagda.Object_Id(900)
@(private = "file") HT_MODAL_BTN   :: dagda.Object_Id(901)
@(private = "file") HT_MENU_ITEM   :: dagda.Object_Id(950)

@(private = "file")
ht_build :: proc(data: rawptr) -> dagda.Canvas {
	a := (^HT_App)(data)
	a.build_count += 1
	a.queried_id, a.queried_ok = current_hovered_target()
	n := 0
	sc_n := 0

	if a.show_nested {
		a.elements[n] = {info = {id = HT_SECTION, role = "section"}, kind = .Rectangle, bounds = {10, 10, 300, 180}}
		n += 1
		a.elements[n] = {info = {id = HT_ROW_1, role = "row"}, kind = .Rectangle, bounds = {20, 20, 260, 80}}
		n += 1
		a.elements[n] = {info = {id = HT_BADGE, role = "badge"}, kind = .Label, text = "Badge", bounds = {40, 40, 80, 30}}
		n += 1
		return {size = {400, 300}, elements = a.elements[:n]}
	}

	if a.show_scroll {
		rows := [?]struct{id: dagda.Object_Id, y: f32}{
			{HT_ROW_1, 0},
			{HT_ROW_2, 50},
			{HT_ROW_3, 100},
			{HT_ROW_4, 150},
		}
		for r in rows {
			a.elements[n] = {info = {id = r.id, role = "msg.row"}, kind = .Rectangle, bounds = {0, r.y, 260, 48}}
			n += 1
			a.scroll_children[sc_n] = r.id
			sc_n += 1
		}
		if a.has_hovered && a.hovered_row == HT_ROW_1 {
			a.elements[n] = {info = {id = HT_ROW_1_EDIT, role = "msg.edit"}, kind = .Button, text = "Edit", bounds = {180, 8, 60, 24}}
			n += 1
			a.scroll_children[sc_n] = HT_ROW_1_EDIT
			sc_n += 1
		}
		a.containers[0] = {
			id           = HT_SCROLL,
			role         = "msg.list",
			viewport     = {20, 20, 280, 100},
			content_size = {280, 200},
			child_ids    = a.scroll_children[:sc_n],
		}
		if a.show_floating {
			a.elements[n] = {info = {id = HT_FLOAT_BTN, role = "float.btn"}, kind = .Button, text = "New", bounds = {20, 20, 100, 40}}
			n += 1
		}
		return {size = {400, 300}, elements = a.elements[:n]}
	}

	if a.show_row1 {
		a.elements[n] = {info = {id = HT_ROW_1, role = "msg.row"}, kind = .Rectangle, bounds = {20, 20, 300, 60}}
		n += 1
		a.elements[n] = {info = {id = HT_ROW_1_TEXT, role = "msg.text"}, kind = .Label, text = "Hello", bounds = {30, 30, 140, 24}}
		n += 1
		if a.has_hovered && a.hovered_row == HT_ROW_1 {
			a.elements[n] = {info = {id = HT_ROW_1_EDIT, role = "msg.edit"}, kind = .Button, text = "Edit", bounds = {240, 30, 60, 28}}
			n += 1
		}
	}
	a.elements[n] = {info = {id = HT_ROW_2, role = "msg.row"}, kind = .Button, text = "Row 2", bounds = {20, 100, 300, 60}, disabled = a.disable_row2}
	n += 1

	if a.show_popover {
		a.elements[n] = {info = {id = HT_POP_ITEM, role = "pop.item"}, kind = .Button, text = "React", bounds = {4, 4, 100, 28}}
		n += 1
		a.popover_content = {HT_POP_ITEM, 0}
		a.popover_items = {HT_POP_ITEM}
		a.popovers[0] = {
			info    = {id = HT_POP_PANEL, role = "pop.panel"},
			anchor  = .Point,
			point   = {20, 20},
			side    = .Below,
			size    = {120, 40},
			content = a.popover_content[:1],
			items   = a.popover_items[:],
		}
	} else {
		a.popovers[0] = {}
	}

	if a.show_modal {
		a.elements[n] = {info = {id = HT_MODAL_BTN, role = "modal.ok"}, kind = .Button, text = "OK", bounds = {150, 200, 80, 30}}
		n += 1
		a.modal_members = {HT_MODAL_BTN, 0}
		a.focus_scopes[0] = {
			id      = HT_MODAL_SCOPE,
			role    = "dialog.modal",
			kind    = .Modal,
			members = a.modal_members[:1],
		}
	} else {
		a.focus_scopes[0] = {}
	}

	return {size = {400, 300}, elements = a.elements[:n]}
}

@(private = "file")
ht_on_hover_change :: proc(data: rawptr, change: Hover_Change) -> bool {
	a := (^HT_App)(data)
	append(&a.changes, change)
	a.has_hovered = change.has_target
	a.hovered_row = change.target_id
	return a.rebuild_on_hover
}

@(private = "file")
ht_on_popover :: proc(data: rawptr, ev: Popover_Event) -> bool {
	_ = data
	_ = ev
	return false
}

@(private = "file")
ht_init_host :: proc(t: ^testing.T, a: ^HT_App, opt_in: bool, filtered: bool) -> (Host, bool) {
	h := Host{viewport = {400, 300}}
	a.menu_items[0] = {info = {id = HT_MENU_ITEM, role = "cmd.test"}, text = "Test", enabled = true}
	a.menus[0] = {text = "File", items = a.menu_items[:]}
	app := App{
		title         = "Hover Target Test",
		width         = 400,
		height        = 300,
		user_data     = a,
		canvas        = ht_build,
		popovers      = a.popovers[:],
		on_popover    = ht_on_popover,
		focus_scopes  = a.focus_scopes[:],
		menus         = a.menus[:],
	}
	if a.show_scroll {
		app.scroll_containers = a.containers[:]
	}
	if filtered {
		app.hover_targets = a.hover_targets[:]
	}
	if opt_in {
		app.on_hover_change = ht_on_hover_change
	}
	h.app = app
	if !testing.expect(t, font_init(&h.font)) {
		return {}, false
	}
	if !testing.expect(t, host_rebuild_frame(&h)) {
		font_destroy(&h.font)
		return {}, false
	}
	return h, true
}

@(private = "file")
ht_destroy :: proc(h: ^Host, a: ^HT_App) {
	delete(a.changes)
	host_destroy_window_resources(h)
	font_destroy(&h.font)
}

@(private = "file")
ht_motion :: proc(h: ^Host, x, y: f32, which: sdl.MouseID = 0) -> bool {
	ev: sdl.Event
	ev.type = .MOUSE_MOTION
	ev.motion.x = x
	ev.motion.y = y
	ev.motion.which = which
	return host_dispatch_mouse_event(h, &ev)
}

@(test)
test_hover_opt_out_no_rebuilds :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a := HT_App{show_row1 = true, rebuild_on_hover = true}
	h, ok := ht_init_host(t, &a, opt_in = false, filtered = false)
	if !ok { return }
	defer ht_destroy(&h, &a)

	initial_builds := a.build_count
	initial_serial := h.frame_serial
	for x in 25 ..< 250 {
		testing.expect(t, ht_motion(&h, f32(x), 45))
		_ = hover_flush(&h)
		testing.expect(t, host_sync_hover_target(&h))
	}
	testing.expect(t, ht_motion(&h, 100, 120))
	_ = hover_flush(&h)
	testing.expect(t, host_sync_hover_target(&h))

	leave: sdl.Event
	leave.type = .WINDOW_MOUSE_LEAVE
	testing.expect(t, host_dispatch_mouse_event(&h, &leave))
	_ = hover_flush(&h)
	testing.expect(t, host_sync_hover_target(&h))

	testing.expect_value(t, a.build_count, initial_builds)
	testing.expect_value(t, h.frame_serial, initial_serial)
	testing.expect_value(t, len(a.changes), 0)
}

@(test)
test_hover_target_transitions_and_same_target_no_rebuild :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a := HT_App{show_row1 = true, rebuild_on_hover = true}
	a.hover_targets = {HT_ROW_1, HT_ROW_2, 0, 0, 0, 0, 0, 0}
	h, ok := ht_init_host(t, &a, opt_in = true, filtered = true)
	if !ok { return }
	defer ht_destroy(&h, &a)

	testing.expect_value(t, a.build_count, 1)
	// Edit button is hidden initially.
	_, has_edit := dagda.find(h.frame, HT_ROW_1_EDIT)
	testing.expect(t, !has_edit)

	// Enter Row 1 -> 1 callback, 1 rebuild, Edit button appears.
	testing.expect(t, ht_motion(&h, 25, 45))
	testing.expect(t, host_sync_hover_target(&h))
	testing.expect_value(t, len(a.changes), 1)
	testing.expect_value(t, a.build_count, 2)
	testing.expect(t, a.changes[0].has_target)
	testing.expect_value(t, a.changes[0].target_id, HT_ROW_1)
	testing.expect(t, !a.changes[0].prev_has_target)
	testing.expect_value(t, a.changes[0].stack_len, 1)
	testing.expect(t, a.queried_ok && a.queried_id == HT_ROW_1)
	_, has_edit = dagda.find(h.frame, HT_ROW_1_EDIT)
	testing.expect(t, has_edit)

	// Move across Row 1 background, non-target text label (30..170), and revealed Edit button (240..300):
	// ZERO additional callbacks and ZERO rebuilds!
	for x in ([?]f32{35, 80, 120, 200, 255, 280, 290}) {
		testing.expect(t, ht_motion(&h, x, 42))
		testing.expect(t, host_sync_hover_target(&h))
	}
	testing.expect_value(t, len(a.changes), 1)
	testing.expect_value(t, a.build_count, 2)

	// Move to Row 2 -> 1 callback, 1 rebuild, Edit button disappears.
	testing.expect(t, ht_motion(&h, 100, 125))
	testing.expect(t, host_sync_hover_target(&h))
	testing.expect_value(t, len(a.changes), 2)
	testing.expect_value(t, a.build_count, 3)
	testing.expect(t, a.changes[1].has_target && a.changes[1].target_id == HT_ROW_2)
	testing.expect(t, a.changes[1].prev_has_target && a.changes[1].prev_target_id == HT_ROW_1)
	_, has_edit = dagda.find(h.frame, HT_ROW_1_EDIT)
	testing.expect(t, !has_edit)

	// Leave window -> 1 callback with has_target = false, 1 rebuild.
	leave: sdl.Event
	leave.type = .WINDOW_MOUSE_LEAVE
	testing.expect(t, host_dispatch_mouse_event(&h, &leave))
	testing.expect(t, host_sync_hover_target(&h))
	testing.expect_value(t, len(a.changes), 3)
	testing.expect_value(t, a.build_count, 4)
	testing.expect(t, !a.changes[2].has_target)
	testing.expect_value(t, a.changes[2].stack_len, 0)
	testing.expect(t, a.changes[2].prev_has_target && a.changes[2].prev_target_id == HT_ROW_2)
	testing.expect(t, !a.queried_ok)

	// Repeating sync while outside does nothing.
	testing.expect(t, host_sync_hover_target(&h))
	testing.expect_value(t, len(a.changes), 3)
	testing.expect_value(t, a.build_count, 4)
}

@(test)
test_hover_nested_targets_stack :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a := HT_App{show_nested = true, rebuild_on_hover = false}
	a.hover_targets = {HT_SECTION, HT_ROW_1, HT_BADGE, 0, 0, 0, 0, 0}
	h, ok := ht_init_host(t, &a, opt_in = true, filtered = true)
	if !ok { return }
	defer ht_destroy(&h, &a)

	// Section only (bottom area of section outside row).
	testing.expect(t, ht_motion(&h, 50, 150))
	testing.expect(t, host_sync_hover_target(&h))
	if testing.expect_value(t, len(a.changes), 1) {
		c := a.changes[0]
		testing.expect_value(t, c.target_id, HT_SECTION)
		testing.expect_value(t, c.stack_len, 1)
		testing.expect(t, hover_change_contains(c, HT_SECTION))
		testing.expect(t, !hover_change_contains(c, HT_ROW_1))
	}

	// Row inside section (outside badge).
	testing.expect(t, ht_motion(&h, 200, 50))
	testing.expect(t, host_sync_hover_target(&h))
	if testing.expect_value(t, len(a.changes), 2) {
		c := a.changes[1]
		testing.expect_value(t, c.target_id, HT_ROW_1)
		testing.expect_value(t, c.stack_len, 2)
		testing.expect_value(t, c.stack[0], HT_ROW_1)
		testing.expect_value(t, c.stack[1], HT_SECTION)
	}

	// Badge inside row inside section.
	testing.expect(t, ht_motion(&h, 60, 55))
	testing.expect(t, host_sync_hover_target(&h))
	if testing.expect_value(t, len(a.changes), 3) {
		c := a.changes[2]
		testing.expect_value(t, c.target_id, HT_BADGE)
		testing.expect_value(t, c.stack_len, 3)
		testing.expect_value(t, c.stack[0], HT_BADGE)
		testing.expect_value(t, c.stack[1], HT_ROW_1)
		testing.expect_value(t, c.stack[2], HT_SECTION)
		testing.expect(t, hover_change_contains(c, HT_SECTION))
	}
}

@(test)
test_hover_unfiltered_disabled_button_blocks :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a := HT_App{show_row1 = true, disable_row2 = true, rebuild_on_hover = false}
	h, ok := ht_init_host(t, &a, opt_in = true, filtered = false)
	if !ok { return }
	defer ht_destroy(&h, &a)

	// Unfiltered mode: over label inside row1 reports [HT_ROW_1_TEXT, HT_ROW_1].
	testing.expect(t, ht_motion(&h, 50, 40))
	testing.expect(t, host_sync_hover_target(&h))
	if testing.expect_value(t, len(a.changes), 1) {
		testing.expect_value(t, a.changes[0].target_id, HT_ROW_1_TEXT)
		testing.expect_value(t, a.changes[0].stack_len, 2)
	}

	// Moving over disabled Row 2 reports no target (docs/disabled-buttons.md).
	testing.expect(t, ht_motion(&h, 100, 125))
	testing.expect(t, host_sync_hover_target(&h))
	if testing.expect_value(t, len(a.changes), 2) {
		testing.expect(t, !a.changes[1].has_target)
		testing.expect_value(t, a.changes[1].stack_len, 0)
	}
}

@(test)
test_hover_overlays_menu_popover_modal :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a := HT_App{show_row1 = true, rebuild_on_hover = true}
	a.hover_targets = {HT_ROW_1, HT_ROW_2, HT_MODAL_BTN, 0, 0, 0, 0, 0}
	h, ok := ht_init_host(t, &a, opt_in = true, filtered = true)
	if !ok { return }
	defer ht_destroy(&h, &a)

	// Hover Row 1.
	testing.expect(t, ht_motion(&h, 60, 45))
	testing.expect(t, host_sync_hover_target(&h))
	testing.expect_value(t, len(a.changes), 1)
	testing.expect(t, a.changes[0].has_target && a.changes[0].target_id == HT_ROW_1)

	// Opening a menu clears hover even without pointer motion or rebuild.
	h.menu.kind = .Menu_Bar
	testing.expect(t, host_sync_hover_target(&h))
	testing.expect_value(t, len(a.changes), 2)
	testing.expect(t, !a.changes[1].has_target)

	// Closing the menu restores hover to Row 1 under the stationary pointer.
	h.menu.kind = .None
	testing.expect(t, host_sync_hover_target(&h))
	testing.expect_value(t, len(a.changes), 3)
	testing.expect(t, a.changes[2].has_target && a.changes[2].target_id == HT_ROW_1)

	// Opening a popover anchored over Row 1 occludes Row 1 beneath the popover.
	a.show_popover = true
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, h.popover.shown)
	testing.expect(t, host_sync_hover_target(&h))
	testing.expect_value(t, len(a.changes), 4)
	testing.expect(t, !a.changes[3].has_target)

	// Closing the popover restores Row 1 hover.
	a.show_popover = false
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_sync_hover_target(&h))
	testing.expect_value(t, len(a.changes), 5)
	testing.expect(t, a.changes[4].has_target && a.changes[4].target_id == HT_ROW_1)

	// Opening a modal suppresses hover on rows outside the modal.
	a.show_modal = true
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_sync_hover_target(&h))
	testing.expect_value(t, len(a.changes), 6)
	testing.expect(t, !a.changes[5].has_target)

	// Moving into the modal button hovers it.
	testing.expect(t, ht_motion(&h, 180, 215))
	testing.expect(t, host_sync_hover_target(&h))
	testing.expect_value(t, len(a.changes), 7)
	testing.expect(t, a.changes[6].has_target && a.changes[6].target_id == HT_MODAL_BTN)
}

@(test)
test_hover_touch_and_pen_input :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a := HT_App{show_row1 = true, rebuild_on_hover = false}
	a.hover_targets = {HT_ROW_1, HT_ROW_2, 0, 0, 0, 0, 0, 0}
	h, ok := ht_init_host(t, &a, opt_in = true, filtered = true)
	if !ok { return }
	defer ht_destroy(&h, &a)

	// Touch motion does not establish hover.
	testing.expect(t, ht_motion(&h, 60, 45, which = sdl.TOUCH_MOUSEID))
	testing.expect(t, host_sync_hover_target(&h))
	testing.expect_value(t, len(a.changes), 0)

	// Mouse motion establishes hover on Row 1.
	testing.expect(t, ht_motion(&h, 60, 45))
	testing.expect(t, host_sync_hover_target(&h))
	testing.expect_value(t, len(a.changes), 1)
	testing.expect(t, a.changes[0].has_target && a.changes[0].target_id == HT_ROW_1)

	// Touch button tap clears hover (no sticky hover on touch).
	touch_down: sdl.Event
	touch_down.type = .MOUSE_BUTTON_DOWN
	touch_down.button.button = sdl.BUTTON_LEFT
	touch_down.button.x = 60
	touch_down.button.y = 45
	touch_down.button.which = sdl.TOUCH_MOUSEID
	testing.expect(t, host_dispatch_mouse_event(&h, &touch_down))
	testing.expect(t, host_sync_hover_target(&h))
	testing.expect_value(t, len(a.changes), 2)
	testing.expect(t, !a.changes[1].has_target)

	// Pen motion updates hover target, and pen proximity out clears it.
	pen_ev: sdl.Event
	pen_ev.type = .PEN_MOTION
	pen_ev.pmotion.x = 100
	pen_ev.pmotion.y = 125
	next: sdl.Event
	ev_ok, _ := host_dispatch_window_event_body(&h, &pen_ev, "", &next)
	testing.expect(t, ev_ok)
	testing.expect(t, host_sync_hover_target(&h))
	testing.expect_value(t, len(a.changes), 3)
	testing.expect(t, a.changes[2].has_target && a.changes[2].target_id == HT_ROW_2)

	prox_out: sdl.Event
	prox_out.type = .PEN_PROXIMITY_OUT
	ev_ok, _ = host_dispatch_window_event_body(&h, &prox_out, "", &next)
	testing.expect(t, ev_ok)
	testing.expect(t, host_sync_hover_target(&h))
	testing.expect_value(t, len(a.changes), 4)
	testing.expect(t, !a.changes[3].has_target)
}

@(test)
test_hover_scroll_under_still_pointer_and_occlusion :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a := HT_App{show_scroll = true, rebuild_on_hover = true}
	a.hover_targets = {HT_ROW_1, HT_ROW_2, HT_ROW_3, HT_ROW_4, 0, 0, 0, 0}
	h, ok := ht_init_host(t, &a, opt_in = true, filtered = true)
	if !ok { return }
	defer ht_destroy(&h, &a)

	// Pointer rests at (60, 45) inside scroll viewport (20,20,280,100) -> over Row 1 (y=0..48 -> win 20..68).
	testing.expect(t, ht_motion(&h, 60, 45))
	testing.expect(t, host_sync_hover_target(&h))
	testing.expect_value(t, len(a.changes), 1)
	testing.expect(t, a.changes[0].has_target && a.changes[0].target_id == HT_ROW_1)

	// Scroll down by 100pt without moving the pointer -> Row 3 (y=100..148 -> win 20..68) is now under (60, 45)!
	testing.expect(t, host_scroll_set_offset(&h, HT_SCROLL, {0, 100}))
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_sync_hover_target(&h))
	testing.expect_value(t, len(a.changes), 2)
	testing.expect(t, a.changes[1].has_target && a.changes[1].target_id == HT_ROW_3)
	testing.expect(t, a.changes[1].prev_has_target && a.changes[1].prev_target_id == HT_ROW_1)

	// Moving over the vertical scrollbar track (right edge of viewport x=295) does not hover scrolled rows.
	testing.expect(t, ht_motion(&h, 295, 45))
	testing.expect(t, host_sync_hover_target(&h))
	testing.expect_value(t, len(a.changes), 3)
	testing.expect(t, !a.changes[2].has_target)

	// Move back over Row 3, then show a floating overlay button outside the scroll container at (20,20,100,40):
	// the floating overlay occludes Row 3 underneath it.
	testing.expect(t, ht_motion(&h, 60, 45))
	testing.expect(t, host_sync_hover_target(&h))
	testing.expect_value(t, len(a.changes), 4)
	testing.expect(t, a.changes[3].has_target && a.changes[3].target_id == HT_ROW_3)

	a.show_floating = true
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_sync_hover_target(&h))
	testing.expect_value(t, len(a.changes), 5)
	testing.expect(t, !a.changes[4].has_target)
}

@(test)
test_hover_rebuild_removes_hovered_element :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a := HT_App{show_row1 = true, rebuild_on_hover = true}
	a.hover_targets = {HT_ROW_1, HT_ROW_2, 0, 0, 0, 0, 0, 0}
	h, ok := ht_init_host(t, &a, opt_in = true, filtered = true)
	if !ok { return }
	defer ht_destroy(&h, &a)

	testing.expect(t, ht_motion(&h, 60, 45))
	testing.expect(t, host_sync_hover_target(&h))
	testing.expect_value(t, len(a.changes), 1)
	testing.expect(t, a.changes[0].has_target && a.changes[0].target_id == HT_ROW_1)

	// Rebuild removes Row 1 while pointer stays still -> on_hover_change fires with has_target = false.
	a.show_row1 = false
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_sync_hover_target(&h))
	testing.expect_value(t, len(a.changes), 2)
	testing.expect(t, !a.changes[1].has_target)
	testing.expect(t, a.changes[1].prev_has_target && a.changes[1].prev_target_id == HT_ROW_1)
}

@(test)
test_hover_keyboard_focus_is_not_hover :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a := HT_App{show_row1 = true, rebuild_on_hover = true}
	a.hover_targets = {HT_ROW_1, HT_ROW_2, 0, 0, 0, 0, 0, 0}
	h, ok := ht_init_host(t, &a, opt_in = true, filtered = true)
	if !ok { return }
	defer ht_destroy(&h, &a)

	// Moving keyboard focus to Row 2 button does NOT trigger hover.
	testing.expect(t, host_set_keyboard_focus(&h, HT_ROW_2))
	testing.expect(t, host_sync_hover_target(&h))
	testing.expect_value(t, len(a.changes), 0)
	testing.expect(t, !a.has_hovered)
}

@(test)
test_hover_driver_ops_same_handler :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a := HT_App{show_row1 = true, rebuild_on_hover = true}
	a.hover_targets = {HT_ROW_1, HT_ROW_2, 0, 0, 0, 0, 0, 0}
	h, ok := ht_init_host(t, &a, opt_in = true, filtered = true)
	if !ok { return }
	defer ht_destroy(&h, &a)

	srv: driver.Server
	testing.expect_value(t, hover_register_ops(&srv, &h), driver.Host_Op_Error.None)

	dispatch :: proc(srv: ^driver.Server, h: ^Host, line: string) -> string {
		reply, _ := driver.server_dispatch_line(srv, host_driver_frame(h)^, nil, nil, {}, false, line)
		return reply
	}

	// Initial read: nothing hovered.
	r0 := dispatch(&srv, &h, `{"op":"hover"}`)
	defer delete(r0)
	testing.expect_value(t, r0, `{"ok":true,"hovered":false,"id":null,"stack":[],"point":null}`)

	// Driver hover-set by element ID -> fires App.on_hover_change, rebuilds once, reveals Edit button.
	builds_before := a.build_count
	r1 := dispatch(&srv, &h, fmt.tprintf(`{{"op":"hover-set","id":%d}}`, u64(HT_ROW_1)))
	defer delete(r1)
	testing.expect(t, strings.contains(r1, `"ok":true,"hovered":true,"id":101,"stack":[101]`), r1)
	testing.expect_value(t, len(a.changes), 1)
	testing.expect_value(t, a.build_count, builds_before + 1)
	_, has_edit := dagda.find(h.frame, HT_ROW_1_EDIT)
	testing.expect(t, has_edit)

	// Hovering the same target again causes 0 extra callbacks and 0 extra rebuilds.
	r2 := dispatch(&srv, &h, fmt.tprintf(`{{"op":"hover-set","id":%d}}`, u64(HT_ROW_1)))
	defer delete(r2)
	testing.expect_value(t, len(a.changes), 1)
	testing.expect_value(t, a.build_count, builds_before + 1)

	// Hover by coordinates onto Row 2.
	r3 := dispatch(&srv, &h, `{"op":"hover-set","x":100,"y":125}`)
	defer delete(r3)
	testing.expect(t, strings.contains(r3, `"ok":true,"hovered":true,"id":201,"stack":[201]`), r3)
	testing.expect_value(t, len(a.changes), 2)
	testing.expect_value(t, a.build_count, builds_before + 2)

	// Driver hover-set clear -> fires on_hover_change with has_target = false.
	r4 := dispatch(&srv, &h, `{"op":"hover-set","clear":true}`)
	defer delete(r4)
	testing.expect_value(t, r4, `{"ok":true,"hovered":false,"id":null,"stack":[],"point":null}`)
	testing.expect_value(t, len(a.changes), 3)
	testing.expect(t, !a.changes[2].has_target)

	// Unknown ID returns Unknown_Object.
	r5 := dispatch(&srv, &h, `{"op":"hover-set","id":99999}`)
	defer delete(r5)
	testing.expect(t, strings.contains(r5, `"error":"Unknown_Object"`), r5)

	// Under an open menu, driver hover-set respects occlusion (no bypass).
	h.menu.kind = .Menu_Bar
	r6 := dispatch(&srv, &h, fmt.tprintf(`{{"op":"hover-set","id":%d}}`, u64(HT_ROW_1)))
	defer delete(r6)
	testing.expect(t, strings.contains(r6, `"ok":true,"hovered":false,"id":null,"stack":[]`), r6)
	testing.expect_value(t, len(a.changes), 3)
}

@(test)
test_hover_multi_window_observer :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	defer sdl.Quit()

	Multi_Rec :: struct {
		win_id: Window_Id,
		change: Hover_Change,
	}
	Multi_State :: struct {
		recs: [dynamic]Multi_Rec,
	}
	ms: Multi_State
	defer delete(ms.recs)

	multi_cb :: proc(ud: rawptr, wid: Window_Id, ch: Hover_Change) -> bool {
		m := (^Multi_State)(ud)
		append(&m.recs, Multi_Rec{win_id = wid, change = ch})
		return false
	}

	a1 := HT_App{show_row1 = true}
	a1.hover_targets = {HT_ROW_1, HT_ROW_2, 0, 0, 0, 0, 0, 0}
	a2 := HT_App{show_row1 = true}
	a2.hover_targets = {HT_ROW_1, HT_ROW_2, 0, 0, 0, 0, 0, 0}

	sess: Window_Session
	sess.next_id = 1
	sess.running = true
	sess.app.user_data = &ms
	sess.app.on_hover_change = multi_cb
	sess.app.last_window_policy = .Keep_Running
	prev_sess := active_window_session
	active_window_session = &sess
	defer {
		active_window_session = prev_sess
		for i := len(sess.windows) - 1; i >= 0; i -= 1 {
			multi_window_destroy(sess.windows[i])
		}
		delete(sess.windows)
	}
	testing.expect_value(t, multi_register_host_ops(&sess), driver.Host_Op_Error.None)

	w1, _, ok1 := open_window(&sess, App{
		title         = "Win 1",
		width         = 400,
		height        = 300,
		user_data     = &a1,
		canvas        = ht_build,
		hover_targets = a1.hover_targets[:],
	})
	w2, _, ok2 := open_window(&sess, App{
		title         = "Win 2",
		width         = 400,
		height        = 300,
		user_data     = &a2,
		canvas        = ht_build,
		hover_targets = a2.hover_targets[:],
	})
	if !testing.expect(t, ok1 && ok2) {
		return
	}

	// Hover Row 1 in window 1 via driver op routed to window 1.
	r1, _, _, _ := driver.server_dispatch_line_routed(&sess.srv, &sess, multi_window_resolve, fmt.tprintf(`{{"window":%d,"op":"hover-set","id":%d}}`, u64(w1), u64(HT_ROW_1)))
	defer delete(r1)
	testing.expect(t, strings.contains(r1, `"hovered":true,"id":101`), r1)

	// Hover Row 2 in window 2 via driver op routed to window 2.
	r2, _, _, _ := driver.server_dispatch_line_routed(&sess.srv, &sess, multi_window_resolve, fmt.tprintf(`{{"window":%d,"op":"hover-set","id":%d}}`, u64(w2), u64(HT_ROW_2)))
	defer delete(r2)
	testing.expect(t, strings.contains(r2, `"hovered":true,"id":201`), r2)

	if testing.expect_value(t, len(ms.recs), 2) {
		testing.expect_value(t, ms.recs[0].win_id, w1)
		testing.expect_value(t, ms.recs[0].change.target_id, HT_ROW_1)
		testing.expect_value(t, ms.recs[1].win_id, w2)
		testing.expect_value(t, ms.recs[1].change.target_id, HT_ROW_2)
	}
}
