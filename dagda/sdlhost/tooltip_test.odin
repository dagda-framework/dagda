#+test
package sdlhost

import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Issue #104: tooltips on toolbar hover and keyboard focus, driven by an
// injected clock.

@(private = "file")
TT_FIELD :: dagda.Object_Id(0)
@(private = "file")
TT_BOLD :: dagda.Object_Id(10)
@(private = "file")
TT_CENTER :: dagda.Object_Id(11)
@(private = "file")
TT_ICON :: dagda.Object_Id(12) // icon-only: no text of its own
@(private = "file")
TT_EDGE :: dagda.Object_Id(13) // bottom-right corner
@(private = "file")
TT_PLAIN :: dagda.Object_Id(14) // no tooltip
@(private = "file")
TT_CMD_BOLD :: dagda.Object_Id(100)
@(private = "file")
TT_CMD_ITALIC :: dagda.Object_Id(101)

@(private = "file")
TT_App :: struct {
	text:      string,
	elements:  [6]dagda.Canvas_Element,
	editable:  [1]dagda.Object_Id,
	items:     [2]Menu_Item,
	menus:     [1]Menu,
	shortcuts: [2]Menu_Shortcut,
	tips:      [4]dagda.Tooltip,
	n_tips:    int,
	edge_text: string,
	move_bold: bool,
	commits:   int,
}

@(private = "file")
tt_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^TT_App)(user_data)
	a.elements = {
		{info = {id = TT_FIELD, role = "doc"}, kind = .Label, text = a.text, bounds = {x = 20, y = 80, width = 400, height = 60}},
		{info = {id = TT_BOLD, role = "fmt.bold"}, kind = .Button, text = "B", bounds = {x = a.move_bold ? 300 : 0, y = 0, width = 40, height = 32}},
		{info = {id = TT_CENTER, role = "fmt.center"}, kind = .Button, text = "Center", bounds = {x = 60, y = 0, width = 80, height = 32}},
		{info = {id = TT_ICON, role = "fmt.italic"}, kind = .Button, text = "", bounds = {x = 160, y = 0, width = 40, height = 32}},
		{info = {id = TT_EDGE, role = "edge"}, kind = .Button, text = "E", bounds = {x = 600, y = 408, width = 40, height = 32}},
		{info = {id = TT_PLAIN, role = "plain"}, kind = .Button, text = "Plain", bounds = {x = 220, y = 0, width = 80, height = 32}},
	}
	a.tips = {
		{id = TT_BOLD, text = "Bold", command = TT_CMD_BOLD},
		{id = TT_CENTER, text = "Center paragraph"},
		{id = TT_ICON, text = "Italic", command = TT_CMD_ITALIC},
		{id = TT_EDGE, text = a.edge_text},
	}
	if a.n_tips < 4 {
		a.tips[1].text = "" // the builder removes Center's tooltip
	}
	return {size = {width = 640, height = 440}, elements = a.elements[:]}
}

@(private = "file")
tt_commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	a := (^TT_App)(user_data)
	delete(a.text)
	a.text = strings.clone(new_text)
	a.commits += 1
	return true
}

@(private = "file")
tt_host :: proc(h: ^Host, a: ^TT_App) {
	a.text = strings.clone("Sales grew")
	a.edge_text = "Edge"
	a.editable = {TT_FIELD}
	a.items = {
		{info = {id = TT_CMD_BOLD, role = "cmd.bold"}, text = "Bold", enabled = true},
		{info = {id = TT_CMD_ITALIC, role = "cmd.italic"}, text = "Italic", enabled = true},
	}
	a.menus = {{text = "Format", items = a.items[:]}}
	a.shortcuts = {{item_id = TT_CMD_BOLD, shortcut = .Bold}, {item_id = TT_CMD_ITALIC, shortcut = .Italic}}
	a.n_tips = 4
	h^ = Host{
		app = App{
			title                 = "Tooltip Test",
			width                 = 640,
			height                = 472,
			user_data             = a,
			canvas                = tt_canvas,
			text_edit             = {enabled = true, on_commit = tt_commit},
			editable_text_targets = a.editable[:],
			menus                 = a.menus[:],
			menu_shortcuts        = a.shortcuts[:],
			tooltips              = a.tips[:],
		},
		viewport = {width = 640, height = 472},
		tooltip  = {delay_ms = 500},
	}
	h.menu.highlighted = -1
}

@(private = "file")
tt_destroy :: proc(h: ^Host, a: ^TT_App) {
	text_edit_destroy(&h.text_edit)
	dagda.frame_destroy(&h.driver_frame)
	dagda.frame_destroy(&h.frame)
	font_destroy(&h.font)
	delete(h.tooltips)
	delete(h.toggle_buttons)
	delete(h.label_styles)
	delete(h.styled_texts)
	delete(h.styled_text_spans)
	delete(h.styled_text_aligns)
	delete(a.text)
}

// tt_hover is pointer motion: onto the centre of id in the current frame, or
// out of the window for nil.
@(private = "file")
tt_hover :: proc(h: ^Host, id: Maybe(dagda.Object_Id)) {
	h.tooltip.modality = .Pointer
	v, ok := id.?
	if !ok {
		h.hover.outside = true
		return
	}
	el, _ := dagda.find(h.frame, v)
	h.hover.has_point, h.hover.outside = true, false
	h.hover.point = {el.bounds.x + el.bounds.width * 0.5, el.bounds.y + el.bounds.height * 0.5}
}

@(private = "file")
tt_shown :: proc(h: ^Host) -> (id: dagda.Object_Id, ok: bool) {
	for e in h.frame.tooltips {
		if e.visible {
			return e.id, true
		}
	}
	return 0, false
}

@(private = "file")
tt_key :: proc(h: ^Host, key: sdl.Keycode) -> bool {
	ev: sdl.Event
	ev.type = .KEY_DOWN
	ev.key.key = key
	return tooltip_observe_event(h, &ev)
}

@(test)
test_tooltip_delay_switch_and_warm_handoff :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: TT_App
	h: Host
	tt_host(&h, &a)
	defer tt_destroy(&h, &a)
	if !testing.expect(t, font_init(&h.font)) { return }
	if !testing.expect(t, host_rebuild_frame(&h)) { return }

	tt_hover(&h, TT_BOLD)
	testing.expect(t, !tooltip_update(&h, 1000))
	_, shown := tt_shown(&h)
	testing.expect(t, !shown)
	testing.expect_value(t, tooltip_wait_ms(&h.tooltip, 1000, 100), 100)
	testing.expect_value(t, tooltip_wait_ms(&h.tooltip, 1450, 100), 50)
	testing.expect(t, !tooltip_update(&h, 1499))
	testing.expect(t, tooltip_update(&h, 1500))
	id, ok := tt_shown(&h)
	testing.expect(t, ok && id == TT_BOLD)
	testing.expect_value(t, tooltip_wait_ms(&h.tooltip, 1500, 100), 100)

	// Straight to another control: immediate.
	tt_hover(&h, TT_CENTER)
	testing.expect(t, tooltip_update(&h, 1510))
	id, ok = tt_shown(&h)
	testing.expect(t, ok && id == TT_CENTER)

	// Across a gap within TOOLTIP_WARM_MS: still immediate.
	tt_hover(&h, nil)
	testing.expect(t, tooltip_update(&h, 1600))
	_, shown = tt_shown(&h)
	testing.expect(t, !shown)
	tt_hover(&h, TT_ICON)
	testing.expect(t, tooltip_update(&h, 1600 + TOOLTIP_WARM_MS - 1))
	id, ok = tt_shown(&h)
	testing.expect(t, ok && id == TT_ICON)

	// After the warm period: the full delay again.
	tt_hover(&h, nil)
	_ = tooltip_update(&h, 3000)
	tt_hover(&h, TT_BOLD)
	_ = tooltip_update(&h, 3000 + TOOLTIP_WARM_MS)
	_, shown = tt_shown(&h)
	testing.expect(t, !shown)
	_ = tooltip_update(&h, 3000 + TOOLTIP_WARM_MS + 500)
	id, ok = tt_shown(&h)
	testing.expect(t, ok && id == TT_BOLD)

	// A control without a tooltip shows nothing.
	tt_hover(&h, TT_PLAIN)
	_ = tooltip_update(&h, 9000)
	_ = tooltip_update(&h, 9999)
	_, shown = tt_shown(&h)
	testing.expect(t, !shown)
}

@(test)
test_tooltip_dismissal_rules :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: TT_App
	h: Host
	tt_host(&h, &a)
	defer tt_destroy(&h, &a)
	if !testing.expect(t, font_init(&h.font)) { return }
	if !testing.expect(t, host_rebuild_frame(&h)) { return }

	show :: proc(h: ^Host, id: dagda.Object_Id, now: u64) -> bool {
		tt_hover(h, id)
		_ = tooltip_update(h, now)
		_ = tooltip_update(h, now + 500)
		got, ok := tt_shown(h)
		return ok && got == id
	}

	// A press hides it, and it stays hidden on that control.
	testing.expect(t, show(&h, TT_BOLD, 1000))
	press: sdl.Event
	press.type = .MOUSE_BUTTON_DOWN
	press.button.button = sdl.BUTTON_LEFT
	testing.expect(t, !tooltip_observe_event(&h, &press)) // never consumes a click
	_, shown := tt_shown(&h)
	testing.expect(t, !shown)
	_ = tooltip_update(&h, 5000)
	_, shown = tt_shown(&h)
	testing.expect(t, !shown)
	// Moving to another control re-arms.
	testing.expect(t, show(&h, TT_CENTER, 6000))

	// Modifiers do not hide; Escape hides and is consumed.
	testing.expect(t, !tt_key(&h, sdl.K_LCTRL))
	_, shown = tt_shown(&h)
	testing.expect(t, shown)
	testing.expect(t, tt_key(&h, sdl.K_ESCAPE))
	_, shown = tt_shown(&h)
	testing.expect(t, !shown)
	// Escape with nothing shown is not consumed.
	testing.expect(t, !tt_key(&h, sdl.K_ESCAPE))

	// Other keys hide without being consumed.
	testing.expect(t, show(&h, TT_BOLD, 8000))
	testing.expect(t, !tt_key(&h, sdl.K_A))
	_, shown = tt_shown(&h)
	testing.expect(t, !shown)

	// An unfocused window or open menu hides it.
	testing.expect(t, show(&h, TT_ICON, 10000))
	lost: sdl.Event
	lost.type = .WINDOW_FOCUS_LOST
	_ = tooltip_observe_event(&h, &lost)
	tt_hover(&h, TT_CENTER)
	_ = tooltip_update(&h, 12000)
	_, shown = tt_shown(&h)
	testing.expect(t, !shown)
	gained: sdl.Event
	gained.type = .WINDOW_FOCUS_GAINED
	_ = tooltip_observe_event(&h, &gained)
	testing.expect(t, show(&h, TT_CENTER, 13000))
	h.menu.kind = .Menu_Bar
	_ = tooltip_update(&h, 13600)
	_, shown = tt_shown(&h)
	testing.expect(t, !shown)
	h.menu.kind = .None

	// Removing the tooltip entry while shown hides it.
	testing.expect(t, show(&h, TT_CENTER, 20000))
	a.n_tips = 3
	testing.expect(t, host_rebuild_frame(&h))
	_, shown = tt_shown(&h)
	testing.expect(t, !shown)
	_ = tooltip_update(&h, 21000)
	_, shown = tt_shown(&h)
	testing.expect(t, !shown)
}

@(test)
test_tooltip_keyboard_focus_names_and_bindings :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: TT_App
	h: Host
	tt_host(&h, &a)
	defer tt_destroy(&h, &a)
	if !testing.expect(t, font_init(&h.font)) { return }
	if !testing.expect(t, host_rebuild_frame(&h)) { return }

	// Names exist while nothing is shown.
	icon, _ := dagda.find(h.frame, TT_ICON)
	testing.expect_value(t, dagda.accessible_name(h.frame, icon), "Italic")
	testing.expect_value(t, dagda.accessible_description(h.frame, icon), "")
	bold, _ := dagda.find(h.frame, TT_BOLD)
	testing.expect_value(t, dagda.accessible_name(h.frame, bold), "B")
	testing.expect_value(t, dagda.accessible_description(h.frame, bold), "Bold")
	entry, ok := dagda.tooltip_of(h.frame, TT_BOLD)
	testing.expect(t, ok)
	testing.expect_value(t, entry.shortcut, menu_shortcut_label(.Bold))
	when ODIN_OS == .Darwin {
		testing.expect_value(t, entry.shortcut, "Cmd+B")
	} else {
		testing.expect_value(t, entry.shortcut, "Ctrl+B")
	}
	entry, _ = dagda.tooltip_of(h.frame, TT_CENTER)
	testing.expect_value(t, entry.shortcut, "")

	// Inspect carries the same, hidden.
	reply, _ := driver.dispatch(host_driver_frame(&h)^, nil, nil, `{"op":"inspect","role":"fmt.italic"}`)
	testing.expect(t, strings.contains(reply, `"accessible_name":"Italic","tooltip":{"text":"Italic","shortcut":"`))
	testing.expect(t, strings.contains(reply, `"visible":false}`))
	delete(reply)

	// Keyboard focus without a pointer.
	_ = tt_key(&h, sdl.K_TAB)
	h.focus.has_focus, h.focus.focused_id = true, TT_ICON
	_ = tooltip_update(&h, 1000)
	_ = tooltip_update(&h, 1500)
	id, shown := tt_shown(&h)
	testing.expect(t, shown && id == TT_ICON)
	// Pointer motion makes the pointer's control the target again.
	tt_hover(&h, TT_BOLD)
	_ = tooltip_update(&h, 1510)
	id, shown = tt_shown(&h)
	testing.expect(t, shown && id == TT_BOLD)
	reply, _ = driver.dispatch(host_driver_frame(&h)^, nil, nil, `{"op":"inspect","role":"fmt.bold"}`)
	testing.expect(t, strings.contains(reply, `"visible":true,"bounds":{`))
	delete(reply)

	// An updated binding shows on the next rebuild, while shown.
	a.shortcuts[0].shortcut = .Underline
	testing.expect(t, host_rebuild_frame(&h))
	entry, _ = dagda.tooltip_of(h.frame, TT_BOLD)
	testing.expect_value(t, entry.shortcut, menu_shortcut_label(.Underline))
	testing.expect(t, entry.visible)
	// Removed.
	a.shortcuts[0].shortcut = .None
	testing.expect(t, host_rebuild_frame(&h))
	entry, _ = dagda.tooltip_of(h.frame, TT_BOLD)
	testing.expect_value(t, entry.shortcut, "")
	// Conflicting: both commands claim primary+I, so neither shows it.
	a.shortcuts[0].shortcut = .Italic
	testing.expect(t, host_rebuild_frame(&h))
	entry, _ = dagda.tooltip_of(h.frame, TT_BOLD)
	testing.expect_value(t, entry.shortcut, "")
	entry, _ = dagda.tooltip_of(h.frame, TT_ICON)
	testing.expect_value(t, entry.shortcut, "")
}

@(test)
test_tooltip_placement_at_edges :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: TT_App
	h: Host
	tt_host(&h, &a)
	defer tt_destroy(&h, &a)
	if !testing.expect(t, font_init(&h.font)) { return }
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	vw, vh := h.viewport.width, h.viewport.height

	inside :: proc(t: ^testing.T, b: dagda.Rect, vw, vh: f32, loc := #caller_location) {
		testing.expect(t, b.x >= TOOLTIP_MARGIN && b.y >= TOOLTIP_MARGIN, loc = loc)
		testing.expect(t, b.x + b.width <= vw - TOOLTIP_MARGIN && b.y + b.height <= vh - TOOLTIP_MARGIN, loc = loc)
	}
	shown_bounds :: proc(h: ^Host, id: dagda.Object_Id, now: u64) -> (anchor, b: dagda.Rect) {
		tt_hover(h, id)
		_ = tooltip_update(h, now)
		_ = tooltip_update(h, now + 500)
		el, _ := dagda.find(h.frame, id)
		e, _ := dagda.tooltip_of(h.frame, id)
		return el.bounds, e.bounds
	}

	// Left edge of the toolbar: below, pulled right of the window edge.
	anchor, b := shown_bounds(&h, TT_BOLD, 1000)
	inside(t, b, vw, vh)
	testing.expect(t, b.y >= anchor.y + anchor.height)
	testing.expect_value(t, b.x, TOOLTIP_MARGIN)

	// Bottom-right corner: above, pulled left.
	tt_hover(&h, nil)
	_ = tooltip_update(&h, 5000)
	anchor, b = shown_bounds(&h, TT_EDGE, 9000)
	inside(t, b, vw, vh)
	testing.expect(t, b.y + b.height <= anchor.y)
	testing.expect(t, b.x + b.width <= anchor.x + anchor.width)

	// Wider than the window: clamped to it.
	a.edge_text = "A very long tooltip that cannot possibly fit across this small window at the default size, so it must be shortened"
	testing.expect(t, host_rebuild_frame(&h))
	e, _ := dagda.tooltip_of(h.frame, TT_EDGE)
	testing.expect(t, e.visible)
	inside(t, e.bounds, vw, vh)
	testing.expect_value(t, e.bounds.width, vw - 2 * TOOLTIP_MARGIN)

	// A resized window re-places it.
	h.viewport = {width = 320, height = 240}
	testing.expect(t, host_rebuild_frame(&h))
	e, _ = dagda.tooltip_of(h.frame, TT_EDGE)
	testing.expect(t, !e.visible) // the control moved away from the pointer
	_, b = shown_bounds(&h, TT_EDGE, 30000)
	testing.expect(t, b.width > 0)
	inside(t, b, 320, 240)
}

@(test)
test_tooltip_keeps_text_focus_selection_and_composition :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: TT_App
	h: Host
	tt_host(&h, &a)
	defer tt_destroy(&h, &a)
	if !testing.expect(t, font_init(&h.font)) { return }
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, TT_FIELD, h.app.editable_text_targets))
	dagda.set_caret(&h.text_edit.session, a.text, 0, false)
	dagda.set_caret(&h.text_edit.session, a.text, 5, true)
	pre: sdl.Event
	pre.type = .TEXT_EDITING
	pre.edit.text, pre.edit.start, pre.edit.length = "日本", 0, 2
	testing.expect(t, host_dispatch_text_event(&h, &pre))
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	anchor, caret := h.text_edit.session.anchor, h.text_edit.session.caret

	tt_hover(&h, TT_BOLD)
	_ = tooltip_update(&h, 1000)
	_ = tooltip_update(&h, 1500)
	id, shown := tt_shown(&h)
	testing.expect(t, shown && id == TT_BOLD)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == TT_FIELD)
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	testing.expect_value(t, h.text_edit.session.preedit, "日本")
	testing.expect_value(t, h.text_edit.session.anchor, anchor)
	testing.expect_value(t, h.text_edit.session.caret, caret)
	testing.expect(t, !h.focus.has_focus)

	// Escape during a composition reaches the IME: not consumed.
	testing.expect(t, !tt_key(&h, sdl.K_ESCAPE))
	_, shown = tt_shown(&h)
	testing.expect(t, !shown)
	testing.expect_value(t, a.commits, 0)
}

// Review: the pointer rests on one control while Tab moves focus to another,
// and a rebuild moves the hovered control away from a stationary pointer.
@(test)
test_tooltip_modality_and_rebuild_under_stationary_pointer :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: TT_App
	h: Host
	tt_host(&h, &a)
	defer tt_destroy(&h, &a)
	if !testing.expect(t, font_init(&h.font)) { return }
	if !testing.expect(t, host_rebuild_frame(&h)) { return }

	tt_hover(&h, TT_BOLD)
	_ = tooltip_update(&h, 1000)
	_ = tooltip_update(&h, 1500)
	id, shown := tt_shown(&h)
	testing.expect(t, shown && id == TT_BOLD)
	// Tab to the icon button; the pointer has not moved.
	testing.expect(t, !tt_key(&h, sdl.K_TAB))
	h.focus.has_focus, h.focus.focused_id = true, TT_ICON
	_ = tooltip_update(&h, 1600)
	_, shown = tt_shown(&h)
	testing.expect(t, !shown) // the key hid Bold; Italic waits its delay
	_ = tooltip_update(&h, 2100)
	id, shown = tt_shown(&h)
	testing.expect(t, shown && id == TT_ICON)
	// Tab on to a control without a tooltip: nothing, and Bold does not return.
	_ = tt_key(&h, sdl.K_TAB)
	h.focus.focused_id = TT_PLAIN
	_ = tooltip_update(&h, 2200)
	_ = tooltip_update(&h, 4000)
	_, shown = tt_shown(&h)
	testing.expect(t, !shown)
	// Moving the pointer again brings back the control under it.
	tt_hover(&h, TT_BOLD)
	_ = tooltip_update(&h, 5000)
	_ = tooltip_update(&h, 5500)
	id, shown = tt_shown(&h)
	testing.expect(t, shown && id == TT_BOLD)

	// A rebuild moves Bold from under the stationary pointer: hidden at once,
	// never laid out against Bold's new position.
	a.move_bold = true
	testing.expect(t, host_rebuild_frame(&h))
	_, shown = tt_shown(&h)
	testing.expect(t, !shown)
	_ = tooltip_update(&h, 6000)
	_ = tooltip_update(&h, 9000)
	_, shown = tt_shown(&h)
	testing.expect(t, !shown)
	// Moving it back under the pointer re-arms with the full delay.
	a.move_bold = false
	testing.expect(t, host_rebuild_frame(&h))
	_ = tooltip_update(&h, 10000)
	_, shown = tt_shown(&h)
	testing.expect(t, !shown)
	_ = tooltip_update(&h, 10500)
	id, shown = tt_shown(&h)
	testing.expect(t, shown && id == TT_BOLD)

	// Menus, presses and drags still take precedence over a focused control.
	_ = tt_key(&h, sdl.K_TAB)
	h.focus.focused_id = TT_ICON
	h.menu.kind = .Menu_Bar
	_ = tooltip_update(&h, 20000)
	_ = tooltip_update(&h, 21000)
	_, shown = tt_shown(&h)
	testing.expect(t, !shown)
	h.menu.kind = .None
	h.text_edit.dragging = true
	_ = tooltip_update(&h, 22000)
	_ = tooltip_update(&h, 23000)
	_, shown = tt_shown(&h)
	testing.expect(t, !shown)
	h.text_edit.dragging = false
}

@(test)
test_tooltip_wait_and_layout_are_safe_at_extremes :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: TT_App
	h: Host
	tt_host(&h, &a)
	defer tt_destroy(&h, &a)
	if !testing.expect(t, font_init(&h.font)) { return }
	if !testing.expect(t, host_rebuild_frame(&h)) { return }

	h.tooltip.delay_ms = max(u64)
	tt_hover(&h, TT_BOLD)
	_ = tooltip_update(&h, max(u64) - 10)
	testing.expect_value(t, tooltip_wait_ms(&h.tooltip, max(u64) - 10, 100), 100)
	testing.expect_value(t, tooltip_wait_ms(&h.tooltip, max(u64), 16), 16)
	testing.expect_value(t, tooltip_wait_ms(&h.tooltip, 0, 16), 16) // clock behind since: no wrap
	testing.expect(t, tooltip_wait_ms(&h.tooltip, max(u64), -1) > 0) // SDL's "no deadline"
	_ = tooltip_update(&h, max(u64))
	_, shown := tt_shown(&h)
	testing.expect(t, !shown)

	h.tooltip.delay_ms = 10
	_ = tooltip_update(&h, 0) // retargets at 0
	testing.expect_value(t, tooltip_wait_ms(&h.tooltip, 0, -1), 10)
	for size in ([?]dagda.Size{{1, 1}, {0, 0}, {6, 300}, {300, 6}}) {
		h.viewport = size
		testing.expect(t, host_rebuild_frame(&h))
		e, _ := dagda.tooltip_of(h.frame, TT_EDGE)
		b := tooltip_layout(&h, e, {x = 600, y = 400, width = 40, height = 32})
		testing.expect(t, b.width >= 0 && b.height >= 0 && b.x >= 0 && b.y >= 0)
		testing.expect(t, b.width <= max(size.width - 2 * TOOLTIP_MARGIN, 0))
		testing.expect(t, b.height <= max(size.height - 2 * TOOLTIP_MARGIN, 0))
	}
}

@(private = "file")
tt_px :: proc(surface: ^sdl.Surface, x, y: i32) -> sdl.Color {
	c: sdl.Color
	_ = sdl.ReadSurfacePixel(surface, x, y, &c.r, &c.g, &c.b, &c.a)
	return c
}

// Paint at 1x and 2x pixel density over the same logical viewport: the
// tooltip's logical bounds are identical, its outline lands on the scaled
// edges, and its text and chord are drawn inside.
@(test)
test_tooltip_rendering_two_scales :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	logical: [2]dagda.Rect
	for scale, si in ([?]i32{1, 2}) {
		a: TT_App
		h: Host
		tt_host(&h, &a)
		surface := sdl.CreateSurface(i32(h.viewport.width) * scale, i32(h.viewport.height) * scale, .RGBA8888)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		renderer := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, renderer != nil) { return }
		defer sdl.DestroyRenderer(renderer)
		h.renderer = renderer
		defer {
			font_destroy_textures(&h.font)
			tt_destroy(&h, &a)
		}
		if !testing.expect(t, font_init(&h.font)) { return }
		if !testing.expect(t, host_rebuild_frame(&h)) { return }
		sx, sy := host_render_scale(&h)
		testing.expect_value(t, sx, f32(scale))
		testing.expect_value(t, sy, f32(scale))

		tt_hover(&h, TT_BOLD)
		_ = tooltip_update(&h, 1000)
		_ = tooltip_update(&h, 1500)
		e, _ := dagda.tooltip_of(h.frame, TT_BOLD)
		anchor, _ := dagda.find(h.frame, TT_BOLD)
		if !testing.expect(t, e.visible) { return }
		logical[si] = e.bounds
		// Logical anchor: below the control, inside the window.
		testing.expect_value(t, e.bounds.y, anchor.bounds.y + anchor.bounds.height + TOOLTIP_OFFSET)

		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))
		s := f32(scale)
		b := e.bounds
		x0, y0 := i32(b.x * s), i32(b.y * s)
		x1, y1 := i32((b.x + b.width) * s) - 1, i32((b.y + b.height) * s) - 1
		testing.expect_value(t, tt_px(surface, x0, y0), TOOLTIP_BORDER)
		testing.expect_value(t, tt_px(surface, x1, y1), TOOLTIP_BORDER)
		testing.expect_value(t, tt_px(surface, x1, y0), TOOLTIP_BORDER)
		testing.expect_value(t, tt_px(surface, x0, y1), TOOLTIP_BORDER)
		testing.expect(t, tt_px(surface, x1 + 1, y1 + 1) != TOOLTIP_BORDER) // nothing past the edge
		testing.expect_value(t, tt_px(surface, x0 + i32(2 * s), y1 - i32(2 * s)), TOOLTIP_BG)

		// Text in the left part, chord in the right part, both brighter than the fill.
		bright :: proc(surface: ^sdl.Surface, x0, y0, x1, y1: i32) -> int {
			best := 0
			for y in y0 ..< y1 {
				for x in x0 ..< x1 {
					c := tt_px(surface, x, y)
					best = max(best, int(c.r) + int(c.g) + int(c.b))
				}
			}
			return best
		}
		bg := int(TOOLTIP_BG.r) + int(TOOLTIP_BG.g) + int(TOOLTIP_BG.b)
		mid := (b.x + b.width * 0.5) * s
		testing.expect(t, bright(surface, x0 + 2, y0 + 2, i32(mid), y1 - 1) > bg + 300)
		testing.expect(t, bright(surface, i32(mid), y0 + 2, x1 - 1, y1 - 1) > bg + 200)
		// Nothing drawn while hidden.
		_ = tt_key(&h, sdl.K_ESCAPE)
		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))
		testing.expect(t, tt_px(surface, x0, y0) != TOOLTIP_BORDER)
	}
	testing.expect_value(t, logical[1], logical[0])
}
