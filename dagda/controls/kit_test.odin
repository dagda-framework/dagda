#+test
package controls

import "core:fmt"
import "core:math"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"
import "dagda:dagda"
import "dagda:dagda/icons"
import "dagda:dagda/sdlhost"

@(private = "file")
kit_luminance :: proc(c: Color) -> f64 {
	lin :: proc(v: u8) -> f64 {
		s := f64(v) / 255
		return s <= 0.04045 ? s / 12.92 : math.pow((s + 0.055) / 1.055, 2.4)
	}
	return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b)
}

@(private = "file")
kit_contrast :: proc(a, b: Color) -> f64 {
	x, y := kit_luminance(a) + 0.05, kit_luminance(b) + 0.05
	return max(x, y) / min(x, y)
}

@(private = "file")
find_a11y :: proc(ui: ^Ui, id: dagda.Object_Id) -> (sdlhost.Accessibility_Node, bool) {
	for n in ui.a11y[:ui.n_a11y] {
		if n.id == id {
			return n, true
		}
	}
	return {}, false
}

@(private = "file")
has_role :: proc(c: dagda.Canvas, role: string) -> bool {
	for e in c.elements {
		if e.info.role == role {
			return true
		}
	}
	return false
}

@(test)
test_kit_status_tokens_meet_contrast :: proc(t: ^testing.T) {
	for hc in ([?]bool{false, true}) do for scheme in Scheme {
		k := tokens(scheme, 1, hc)
		for surf in ([?]Color{k.surface, k.surface_raised}) {
			testing.expectf(t, kit_contrast(k.success, surf) >= 4.5, "%v hc=%v success contrast %.2f < 4.5", scheme, hc, kit_contrast(k.success, surf))
			testing.expectf(t, kit_contrast(k.warning, surf) >= 4.5, "%v hc=%v warning contrast %.2f < 4.5", scheme, hc, kit_contrast(k.warning, surf))
		}
	}
}

@(test)
test_dialog_modal_and_non_modal :: proc(t: ^testing.T) {
	ui: Ui
	testing.expect(t, ui_init(&ui, .Light))
	defer ui_destroy(&ui)

	// Modal dialog: scrim, .Modal scope, pinned footer, Return & Escape.
	ui_begin(&ui, {800, 600})
	d := dialog_begin(&ui, {100, "kit.dialog"}, "Confirm Delete", {420, 220}, modal = true)
	label(&ui, {101, "kit.dialog.body"}, {d.body.x, d.body.y, d.body.width, 24}, "Are you sure?")
	dialog_button(&ui, &d, {102, "kit.dialog.ok"}, "Delete", is_default = true, variant = .Danger)
	dialog_button(&ui, &d, {103, "kit.dialog.cancel"}, "Cancel", is_cancel = true)
	dialog_end(&ui, &d)
	canvas := ui_end(&ui)

	testing.expect(t, !ui.overflow)
	testing.expect(t, has_role(canvas, "dialog.scrim"))
	frame, ok := dagda.resolve_canvas(canvas, {800, 600})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)

	sc := scopes(&ui)
	testing.expect_value(t, len(sc), 1)
	testing.expect_value(t, sc[0].kind, Scope_Kind.Modal)
	testing.expect(t, sc[0].has_initial && sc[0].initial == 102)

	node, has_node := find_a11y(&ui, 100)
	testing.expect(t, has_node && node.role == .Dialog && node.name == "Confirm Delete")
	tnode, has_tnode := find_a11y(&ui, part_id(100, 2))
	testing.expect(t, has_tnode && tnode.role == .Heading && tnode.level == 2)

	// Return activates default when no button holds focus; Escape dismisses.
	ev, ev_ok := key(&ui, .Enter, {}, {})
	testing.expect(t, ev_ok && ev.kind == .Pressed && ev.item == 102 && ev.control == 100)
	ev, ev_ok = key(&ui, .Escape, {}, {})
	testing.expect(t, ev_ok && ev.kind == .Dismissed && ev.item == 103 && ev.control == 100)
	ev, ev_ok = dialog_default_button(&ui)
	testing.expect(t, ev_ok && ev.item == 102)

	// Non-modal dialog: no scrim, .Group scope, custom origin clamped.
	ui_begin(&ui, {800, 600})
	nd := dialog_begin(&ui, {200, "kit.nonmodal"}, "Inspector", {300, 180}, modal = false, origin = dagda.Point{460, 80})
	dialog_button(&ui, &nd, {201, "kit.nonmodal.apply"}, "Apply", is_default = true)
	dialog_button(&ui, &nd, {202, "kit.nonmodal.close"}, "Close", is_cancel = true)
	dialog_end(&ui, &nd)
	nc := ui_end(&ui)

	testing.expect(t, !ui.overflow)
	testing.expect(t, !has_role(nc, "dialog.scrim"))
	testing.expect_value(t, nd.panel.x, f32(460))
	testing.expect_value(t, nd.panel.y, f32(80))
	nsc := scopes(&ui)
	testing.expect_value(t, len(nsc), 1)
	testing.expect_value(t, nsc[0].kind, Scope_Kind.Group)

	// Dialog_State records opener.
	ds: Dialog_State
	dialog_open(&ds, modal = false, opener = dagda.Object_Id(55))
	testing.expect(t, ds.open && !ds.modal && ds.has_opener && ds.opener_id == 55)
	dialog_close(&ds)
	testing.expect(t, !ds.open)
}

// dialog_member(initial = true) moves a dialog's initial focus from its
// default button to a field (#518), whether it is called before or after the
// buttons, without listing the field twice; Return still finds the default.
@(test)
test_dialog_initial_focus_in_field :: proc(t: ^testing.T) {
	ui: Ui
	testing.expect(t, ui_init(&ui, .Light))
	defer ui_destroy(&ui)

	count :: proc(members: []dagda.Object_Id, id: dagda.Object_Id) -> int {
		n := 0
		for m in members {
			if m == id { n += 1 }
		}
		return n
	}

	// Named after the buttons: the field replaces the default button.
	ui_begin(&ui, {800, 600})
	d := dialog_begin(&ui, {100, "kit.dialog"}, "Rename", {420, 220})
	text_input(&ui, {101, "kit.dialog.name"}, {d.body.x, d.body.y, d.body.width, 56}, "Name", "Report")
	dialog_button(&ui, &d, {102, "kit.dialog.ok"}, "Rename", is_default = true)
	dialog_button(&ui, &d, {103, "kit.dialog.cancel"}, "Cancel", is_cancel = true)
	dialog_member(&ui, &d, 101, initial = true)
	dialog_end(&ui, &d)
	_ = ui_end(&ui)
	testing.expect(t, !ui.overflow)
	sc := scopes(&ui)
	testing.expect_value(t, len(sc), 1)
	testing.expect(t, sc[0].has_initial)
	testing.expect_value(t, sc[0].initial, dagda.Object_Id(101))
	testing.expect_value(t, count(sc[0].members, 101), 1)
	ev, ok := key(&ui, .Enter, {}, {})
	testing.expect(t, ok && ev.kind == .Pressed && ev.item == 102)
	ev, ok = key(&ui, .Escape, {}, {})
	testing.expect(t, ok && ev.kind == .Dismissed && ev.item == 103)

	// Named before the field and the buttons: the default button does not
	// take it back.
	ui_begin(&ui, {800, 600})
	d = dialog_begin(&ui, {100, "kit.dialog"}, "Rename", {420, 220})
	dialog_member(&ui, &d, 101, initial = true)
	text_input(&ui, {101, "kit.dialog.name"}, {d.body.x, d.body.y, d.body.width, 56}, "Name", "Report")
	dialog_button(&ui, &d, {102, "kit.dialog.ok"}, "Rename", is_default = true)
	dialog_button(&ui, &d, {103, "kit.dialog.cancel"}, "Cancel", is_cancel = true)
	dialog_end(&ui, &d)
	_ = ui_end(&ui)
	sc = scopes(&ui)
	testing.expect(t, sc[0].has_initial)
	testing.expect_value(t, sc[0].initial, dagda.Object_Id(101))

	// Without it the default button is initial, as before.
	ui_begin(&ui, {800, 600})
	d = dialog_begin(&ui, {100, "kit.dialog"}, "Rename", {420, 220})
	text_input(&ui, {101, "kit.dialog.name"}, {d.body.x, d.body.y, d.body.width, 56}, "Name", "Report")
	dialog_button(&ui, &d, {102, "kit.dialog.ok"}, "Rename", is_default = true)
	dialog_member(&ui, &d, 101)
	dialog_end(&ui, &d)
	_ = ui_end(&ui)
	sc = scopes(&ui)
	testing.expect_value(t, sc[0].initial, dagda.Object_Id(102))
	testing.expect_value(t, count(sc[0].members, 101), 1)
}

@(test)
test_select_navigation_and_selection :: proc(t: ^testing.T) {
	ui: Ui
	testing.expect(t, ui_init(&ui, .Dark))
	defer ui_destroy(&ui)

	opts := [?]Select_Option{
		{id = 1001, text = "Alpha"},
		{id = 1002, text = "Beta", disabled = true},
		{id = 1003, text = "Gamma"},
		{id = 1004, text = "Delta"},
	}

	s: Select_State
	defer select_destroy(&s)
	select_set_selected(&s, 1001)

	ui_begin(&ui, {800, 600})
	select(&ui, &s, {500, "kit.select"}, {40, 40, 220, 32}, opts[:])
	c0 := ui_end(&ui)
	testing.expect(t, !ui.overflow)
	testing.expect(t, !has_role(c0, "select.popup"))

	trig_a11y, ok_a11y := find_a11y(&ui, 500)
	testing.expect(t, ok_a11y && trig_a11y.role == .Combo_Box && trig_a11y.name == "Alpha")

	// Activating trigger opens popup and highlights selected option.
	ev, ok := select_activate(&s, 500)
	testing.expect(t, ok && ev.kind == .Opened && s.open && s.highlighted == 0)

	ui_begin(&ui, {800, 600})
	select(&ui, &s, {500, "kit.select"}, {40, 40, 220, 32}, opts[:])
	c1 := ui_end(&ui)
	testing.expect(t, !ui.overflow)
	testing.expect(t, has_role(c1, "select.popup"))
	frame, rok := dagda.resolve_canvas(c1, {800, 600})
	testing.expect(t, rok)
	defer dagda.frame_destroy(&frame)

	// Down skips disabled "Beta" (index 1) and lands on "Gamma" (index 2).
	ev, ok = select_key(&s, .Down, {}, {focused = true, id = 1001})
	testing.expect(t, ok && ev.kind == .Highlighted && ev.option == 1003 && s.highlighted == 2)

	// End jumps to "Delta" (index 3); Home returns to "Alpha" (index 0).
	ev, ok = select_key(&s, .End, {}, {focused = true, id = 1003})
	testing.expect(t, ok && ev.option == 1004 && s.highlighted == 3)
	ev, ok = select_key(&s, .Home, {}, {focused = true, id = 1004})
	testing.expect(t, ok && ev.option == 1001 && s.highlighted == 0)

	// Disabled option cannot be activated.
	_, ok = select_activate(&s, 1002)
	testing.expect(t, !ok)

	// Activating "Delta" selects and closes.
	ev, ok = select_activate(&s, 1004)
	testing.expect(t, ok && ev.kind == .Selected && ev.option == 1004 && !s.open && s.selected == 1004)

	// Re-open with Down on focused trigger, then dismiss with Escape or outside click.
	ev, ok = select_key(&s, .Down, {}, {focused = true, id = 500})
	testing.expect(t, ok && ev.kind == .Opened && s.open)
	ev, ok = select_key(&s, .Escape, {}, {focused = true, id = 1004})
	testing.expect(t, ok && ev.kind == .Closed && !s.open)

	ev, ok = select_activate(&s, 500)
	testing.expect(t, ok && s.open)
	ev, ok = select_pointer(&s, {phase = .Press, point = {700, 500}})
	testing.expect(t, ok && ev.kind == .Closed && !s.open)
}

@(test)
test_combobox_fuzzy_filter_and_virtualization :: proc(t: ^testing.T) {
	ui: Ui
	testing.expect(t, ui_init(&ui, .Light))
	defer ui_destroy(&ui)

	COUNT :: 1200
	opts := make([]Select_Option, COUNT)
	defer delete(opts)
	labels := make([]string, COUNT)
	defer {
		for s in labels { delete(s) }
		delete(labels)
	}
	for i in 0 ..< COUNT {
		name: string
		switch i {
		case 420: name = fmt.aprintf("0420 — Zephyr Quantum")
		case 777: name = fmt.aprintf("0777 — Nordic Cedar")
		case:     name = fmt.aprintf("%04d — Item %d", i, i)
		}
		labels[i] = name
		opts[i] = {id = dagda.Object_Id(20_000 + i), text = name}
	}

	cb: Combobox_State
	defer combobox_destroy(&cb)
	cb.open = true

	// Full 1,200 options: virtualization builds only visible slice (<= 10 rows).
	ui_begin(&ui, {900, 600})
	combobox(&ui, &cb, {600, "kit.combobox"}, {40, 40, 280, 34}, opts)
	c_all := ui_end(&ui)
	testing.expect(t, !ui.overflow)
	testing.expect_value(t, len(cb.filtered), COUNT)
	option_elems := 0
	for e in c_all.elements {
		if e.info.role == "combobox.option" {
			option_elems += 1
		}
	}
	testing.expectf(t, option_elems > 0 && option_elems <= 12, "expected virtualized slice <= 12, got %d", option_elems)
	testing.expect_value(t, ui.n_scroll_containers, 1)
	testing.expect_value(t, ui.scroll_containers[0].virtual_list.row_count, COUNT)

	frame, rok := dagda.resolve_canvas(c_all, {900, 600})
	testing.expect(t, rok)
	defer dagda.frame_destroy(&frame)

	// Fuzzy query "zq" matches "0420 — Zephyr Quantum".
	testing.expect(t, combobox_set_query(&cb, "zq", opts))
	testing.expect(t, len(cb.filtered) >= 1)
	testing.expect_value(t, cb.filtered[0].id, dagda.Object_Id(20_000 + 420))

	// Accept via combobox_action selects the top fuzzy match and closes popup.
	ev, ok := combobox_action(&cb, {name = "combobox.accept"}, opts)
	testing.expect(t, ok && ev.kind == .Selected && ev.option == dagda.Object_Id(20_000 + 420))
	testing.expect(t, !cb.open)
	testing.expect_value(t, combobox_query(&cb), "0420 — Zephyr Quantum")

	// Unmatched query shows empty state.
	testing.expect(t, combobox_set_query(&cb, "zzzz-no-such-item-9999", opts))
	testing.expect_value(t, len(cb.filtered), 0)
	ui_begin(&ui, {900, 600})
	combobox(&ui, &cb, {600, "kit.combobox"}, {40, 40, 280, 34}, opts)
	c_empty := ui_end(&ui)
	testing.expect(t, has_role(c_empty, "combobox.empty"))
}

@(test)
test_toast_stacking_hover_pause_and_timeout :: proc(t: ^testing.T) {
	ui: Ui
	testing.expect(t, ui_init(&ui, .Dark))
	defer ui_destroy(&ui)

	stack: Toast_Stack
	toast_init(&stack, 7000, .Bottom_Right)
	defer toast_destroy(&stack)

	t1 := toast_push(&stack, "Saved", "Document saved.", .Success, duration_ms = 3000, action_label = "Undo", action_id = 91)
	t2 := toast_push(&stack, "Warning", "Low disk space.", .Warning, duration_ms = 5000)
	// Pin deterministic timestamps for unit testing outside sdlhost.
	stack.items[0].started_at_ms = 1000
	stack.items[1].started_at_ms = 1000
	testing.expect_value(t, stack.count, 2)

	// Build and verify stacking geometry + a11y roles (.Status vs .Alert).
	ui_begin(&ui, {800, 600})
	toasts(&ui, &stack)
	canvas := ui_end(&ui)
	testing.expect(t, !ui.overflow)
	frame, rok := dagda.resolve_canvas(canvas, {800, 600})
	testing.expect(t, rok)
	defer dagda.frame_destroy(&frame)

	n1, ok1 := find_a11y(&ui, t1)
	n2, ok2 := find_a11y(&ui, t2)
	testing.expect(t, ok1 && n1.role == .Status)
	testing.expect(t, ok2 && n2.role == .Alert)

	// Hover pauses t1 after 1000 ms -> remaining_ms == 2000.
	hover_on := sdlhost.Hover_Change{has_target = true, target_id = t1, stack_len = 1}
	hover_on.stack[0] = t1
	testing.expect(t, toast_hover_at(&stack, hover_on, 2000))
	testing.expect(t, stack.items[0].paused && stack.items[0].remaining_ms == 2000)

	// Advancing to 5000 ms does NOT expire paused t1, while unpaused t2 (5000 ms) is still alive until 6000 ms.
	testing.expect(t, !toast_tick(&stack, 5000))
	testing.expect_value(t, stack.count, 2)

	// Unhovering t1 at 5000 ms resumes with 2000 ms remaining (expires at 7000 ms).
	hover_off := sdlhost.Hover_Change{}
	testing.expect(t, toast_hover_at(&stack, hover_off, 5000))
	testing.expect(t, !stack.items[0].paused && stack.items[0].started_at_ms == 5000 && stack.items[0].remaining_ms == 2000)

	// At 6000 ms, t2 expires (1000 + 5000), t1 stays (5000 + 2000 = 7000).
	testing.expect(t, toast_tick(&stack, 6000))
	testing.expect_value(t, stack.count, 1)
	testing.expect_value(t, stack.items[0].id, t1)

	// Action button fires .Action and dismisses t1.
	ev, aok := toast_activate(&stack, part_id(t1, 4))
	testing.expect(t, aok && ev.kind == .Action && ev.id == t1 && ev.action_id == 91)
	testing.expect_value(t, stack.count, 0)
}

@(test)
test_split_view_drag_clamp_and_keys :: proc(t: ^testing.T) {
	ui: Ui
	testing.expect(t, ui_init(&ui, .Light))
	defer ui_destroy(&ui)

	sv: Split_View_State
	split_view_init(&sv, initial_size = 240, min_first = 160, max_first = 360, min_second = 200, axis = .Horizontal, step = 20)

	ui_begin(&ui, {900, 600})
	first, second := split_view(&ui, &sv, {800, "kit.split"}, {0, 0, 900, 600})
	canvas := ui_end(&ui)
	testing.expect(t, !ui.overflow)
	testing.expect_value(t, first.width, f32(240))
	testing.expect_value(t, second.x, f32(248))
	testing.expect_value(t, second.width, f32(900 - 248))

	sn, has_sn := find_a11y(&ui, 800)
	testing.expect(t, has_sn && sn.role == .Splitter)

	frame, rok := dagda.resolve_canvas(canvas, {900, 600})
	testing.expect(t, rok)
	defer dagda.frame_destroy(&frame)

	// Drag right by 60 -> 300.
	testing.expect(t, split_view_pointer(&sv, {phase = .Press, has_target = true, target_id = 800, point = {244, 200}}))
	testing.expect(t, split_view_pointer(&sv, {phase = .Move, point = {304, 200}}))
	testing.expect_value(t, sv.size, f32(300))

	// Drag way past max_first (360) -> clamps to 360.
	testing.expect(t, split_view_pointer(&sv, {phase = .Move, point = {800, 200}}))
	testing.expect_value(t, sv.size, f32(360))

	// Drag way below min_first (160) -> clamps to 160.
	testing.expect(t, split_view_pointer(&sv, {phase = .Move, point = {20, 200}}))
	testing.expect_value(t, sv.size, f32(160))
	testing.expect(t, split_view_pointer(&sv, {phase = .Release, point = {20, 200}}))
	testing.expect(t, !sv.dragging)

	// Keyboard resize: Right grows by step (20), Shift+Right grows by 4*step (80), End hits max.
	testing.expect(t, split_view_key(&sv, .Right, {}, {focused = true, id = 800}))
	testing.expect_value(t, sv.size, f32(180))
	testing.expect(t, split_view_key(&sv, .Right, {.Shift}, {focused = true, id = 800}))
	testing.expect_value(t, sv.size, f32(260))
	testing.expect(t, split_view_key(&sv, .End, {}, {focused = true, id = 800}))
	testing.expect_value(t, sv.size, f32(360))
	testing.expect(t, split_view_key(&sv, .Home, {}, {focused = true, id = 800}))
	testing.expect_value(t, sv.size, f32(160))

	// Cursor shape reports Resize_EW on hover.
	testing.expect_value(t, split_view_cursor(&sv, {has_target = true, target_id = 800}), sdlhost.Pointer_Shape.Resize_EW)
	testing.expect_value(t, split_view_cursor(&sv, {has_target = false}), sdlhost.Pointer_Shape.Auto)
}

@(test)
test_sidebar_sections_rows_and_a11y :: proc(t: ^testing.T) {
	ui: Ui
	testing.expect(t, ui_init(&ui, .Dark))
	defer ui_destroy(&ui)

	ui_begin(&ui, {800, 600})
	sb := sidebar_begin(&ui, {900, "kit.sidebar"}, {0, 0, 220, 600}, "Workspace")
	if sidebar_section(&ui, &sb, {901, "sidebar.section.main"}, "General", true) {
		sidebar_row(&ui, &sb, {910, "sidebar.row.home"}, "Overview", icons.Icon.Home, selected = true, badge = "3")
		sidebar_row(&ui, &sb, {911, "sidebar.row.files"}, "Files", icons.Icon.Folder)
	}
	if sidebar_section(&ui, &sb, {902, "sidebar.section.more"}, "Settings", false) {
		sidebar_row(&ui, &sb, {912, "sidebar.row.prefs"}, "Preferences", icons.Icon.Settings)
	}
	sidebar_end(&ui, &sb)
	canvas := ui_end(&ui)

	testing.expect(t, !ui.overflow)
	testing.expect_value(t, sb.section_count, 2)
	testing.expect_value(t, sb.row_count, 2) // 912 omitted because section 902 is collapsed

	frame, rok := dagda.resolve_canvas(canvas, {800, 600})
	testing.expect(t, rok)
	defer dagda.frame_destroy(&frame)

	nav, has_nav := find_a11y(&ui, 900)
	testing.expect(t, has_nav && nav.role == .Navigation)
	sec, has_sec := find_a11y(&ui, 901)
	testing.expect(t, has_sec && sec.role == .Button)
	row, has_row := find_a11y(&ui, 910)
	testing.expect(t, has_row && row.role == .List_Item)

	// Activating section 901 collapses it; Right on collapsed section 902 expands it.
	ev, ok := activate(&ui, 901)
	testing.expect(t, ok && ev.kind == .Row_Expanded && ev.item == 901 && !ev.checked)
	ev, ok = key(&ui, .Right, {}, {focused = true, id = 902})
	testing.expect(t, ok && ev.kind == .Row_Expanded && ev.item == 902 && ev.checked)

	// Activating row 911 selects it.
	ev, ok = activate(&ui, 911)
	testing.expect(t, ok && ev.kind == .Row_Selected && ev.item == 911)

	// Section headers must NOT register as toggles (so a11y exposes .Button, not checkbox/toggle).
	testing.expect_value(t, ui.n_toggles, 0)
	testing.expect_value(t, sec.name, "General, expanded")
	sec2, has_sec2 := find_a11y(&ui, 902)
	testing.expect(t, has_sec2 && sec2.role == .Button && sec2.name == "Settings, collapsed")
}

@(test)
test_modal_select_and_combobox_options_in_modal_scope :: proc(t: ^testing.T) {
	ui: Ui
	testing.expect(t, ui_init(&ui, .Light))
	defer ui_destroy(&ui)

	opts := [?]Select_Option{
		{id = 3001, text = "Immediate"},
		{id = 3002, text = "Canary"},
	}
	s: Select_State
	defer select_destroy(&s)
	s.open = true

	cb_opts := [?]Select_Option{
		{id = 4001, text = "Alpha"},
		{id = 4002, text = "Beta"},
	}
	cb: Combobox_State
	defer combobox_destroy(&cb)
	cb.open = true

	// Test both inline select() inside dialog AND split select_trigger inside +
	// select_popup after dialog_end (for z-order above footer buttons).
	ui_begin(&ui, {800, 600})
	d := dialog_begin(&ui, {2000, "dlg.modal"}, "Deploy", {420, 260}, modal = true)
	select_trigger(&ui, &s, {2010, "dlg.select"}, {d.body.x, d.body.y, 200, 32}, opts[:])
	combobox(&ui, &cb, {2020, "dlg.combo"}, {d.body.x, d.body.y + 40, 200, 32}, cb_opts[:])
	dialog_button(&ui, &d, {2001, "dlg.ok"}, "OK", is_default = true)
	dialog_button(&ui, &d, {2002, "dlg.cancel"}, "Cancel", is_cancel = true)
	dialog_end(&ui, &d)
	select_popup(&ui, &s, {2010, "dlg.select"}, opts[:])
	canvas := ui_end(&ui)
	testing.expect(t, !ui.overflow)

	frame, ok := dagda.resolve_canvas(canvas, {800, 600})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)

	sc := scopes(&ui)
	testing.expect_value(t, len(sc), 1)
	testing.expect_value(t, sc[0].kind, Scope_Kind.Modal)

	has_member :: proc(members: []dagda.Object_Id, id: dagda.Object_Id) -> bool {
		for m in members {
			if m == id { return true }
		}
		return false
	}
	// Trigger, popup surface, and every materialized option must be in the modal scope.
	testing.expect(t, has_member(sc[0].members, 2010))
	testing.expect(t, has_member(sc[0].members, s.popup_id))
	testing.expect(t, has_member(sc[0].members, 3001))
	testing.expect(t, has_member(sc[0].members, 3002))
	testing.expect(t, has_member(sc[0].members, 2020))
	testing.expect(t, has_member(sc[0].members, cb.popup_id))
	testing.expect(t, has_member(sc[0].members, 4001))
	testing.expect(t, has_member(sc[0].members, 4002))

	// dialog_action forwards unhandled combobox.accept / combobox.close when closed.
	cb.open = false
	_, cb_ok := combobox_action(&cb, {name = "combobox.accept"}, cb_opts[:])
	testing.expect(t, !cb_ok)
	dev, dok := dialog_action(&ui, {name = "combobox.accept"})
	testing.expect(t, dok && dev.kind == .Pressed && dev.item == 2001)
	dev, dok = dialog_action(&ui, {name = "combobox.close"})
	testing.expect(t, dok && dev.kind == .Dismissed && dev.item == 2002)
}

@(test)
test_combobox_reopen_browses_all_and_utf8_clamping :: proc(t: ^testing.T) {
	ui: Ui
	testing.expect(t, ui_init(&ui, .Light))
	defer ui_destroy(&ui)

	opts := [?]Select_Option{
		{id = 5001, text = "Alpha Service"},
		{id = 5002, text = "Beta Service"},
		{id = 5003, text = "Zephyr Quantum"},
	}
	cb: Combobox_State
	defer combobox_destroy(&cb)

	// Filter to "zq" -> only Zephyr Quantum matches.
	testing.expect(t, combobox_set_query(&cb, "zq", opts[:]))
	testing.expect(t, cb.filter_active)
	testing.expect(t, !cb.query_is_picked_label)
	testing.expect_value(t, len(cb.filtered), 1)
	testing.expect_value(t, cb.filtered[0].id, dagda.Object_Id(5003))

	// Pressing Escape and reopening with a typed query preserves the filter.
	ev, ok := combobox_action(&cb, {name = "combobox.close"}, opts[:])
	testing.expect(t, ok && ev.kind == .Closed && !cb.open)
	testing.expect_value(t, combobox_query(&cb), "zq")
	ev, ok = combobox_action(&cb, {name = "combobox.down"}, opts[:])
	testing.expect(t, ok && ev.kind == .Opened && cb.open)
	testing.expect(t, cb.filter_active)
	testing.expect_value(t, len(cb.filtered), 1)
	testing.expect_value(t, cb.filtered[0].id, dagda.Object_Id(5003))

	// Pick Zephyr Quantum -> popup closes, query shows picked label, filter_active resets.
	ev, ok = combobox_action(&cb, {name = "combobox.accept"}, opts[:])
	testing.expect(t, ok && ev.kind == .Selected && ev.option == 5003 && !cb.open)
	testing.expect(t, !cb.filter_active)
	testing.expect(t, cb.query_is_picked_label)
	testing.expect_value(t, combobox_query(&cb), "Zephyr Quantum")

	// Reopening via Down shows ALL 3 options (with picked item highlighted and scroll requested).
	ev, ok = combobox_action(&cb, {name = "combobox.down"}, opts[:])
	testing.expect(t, ok && ev.kind == .Opened && cb.open)
	testing.expect(t, !cb.filter_active)
	testing.expect_value(t, len(cb.filtered), 3)
	testing.expect_value(t, cb.highlighted, 2)
	testing.expect(t, cb.scroll_to_highlighted)

	// Reopening after programmatic combobox_set_selected also browses all options.
	cb.open = false
	combobox_set_selected(&cb, opts[1])
	ev, ok = combobox_action(&cb, {name = "combobox.down"}, opts[:])
	testing.expect(t, ok && ev.kind == .Opened && cb.open && !cb.filter_active)
	testing.expect_value(t, len(cb.filtered), 3)
	testing.expect_value(t, cb.highlighted, 1)

	// Editing the filter immediately filters again.
	testing.expect(t, combobox_set_query(&cb, "beta", opts[:]))
	testing.expect_value(t, len(cb.filtered), 1)
	testing.expect_value(t, cb.filtered[0].id, dagda.Object_Id(5002))

	// Borrowed storage: element text is copied into Ui's double buffer, not pointing into cb.query_buf.
	ui_begin(&ui, {800, 600})
	combobox(&ui, &cb, {5100, "cb"}, {20, 20, 240, 32}, opts[:])
	c := ui_end(&ui)
	var_text := ""
	for e in c.elements {
		if e.info.id == 5100 {
			var_text = e.text
			break
		}
	}
	testing.expect_value(t, var_text, "beta")
	cb.query_buf[0] = 'X'
	testing.expect_value(t, var_text, "beta")

	// UTF-8 safe clamping on combobox_set_selected (> 256 bytes of 4-byte emoji).
	long_emoji := strings.repeat("😀", 80) // 320 bytes
	defer delete(long_emoji)
	combobox_set_selected(&cb, {id = 5999, text = long_emoji})
	q := combobox_query(&cb)
	testing.expect(t, len(q) <= COMBOBOX_QUERY_MAX)
	testing.expect(t, len(q) == 256)
	testing.expect(t, utf8.valid_string(q))

	// Also test misaligned 1-byte prefix + 4-byte runes (255 + 4 crosses 256).
	misaligned := strings.concatenate({"a", long_emoji})
	defer delete(misaligned)
	combobox_set_selected(&cb, {id = 5998, text = misaligned})
	q2 := combobox_query(&cb)
	testing.expect(t, len(q2) == 253) // 1 + 63*4 = 253 (did not split the 64th emoji)
	testing.expect(t, utf8.valid_string(q2))
}

@(test)
test_attach_merges_app_scroll_containers_and_field_styles :: proc(t: ^testing.T) {
	ui: Ui
	testing.expect(t, ui_init(&ui, .Light))
	defer ui_destroy(&ui)

	app_scrolls := [1]dagda.Scroll_Container{
		{id = 9001, role = "app.page_scroll", viewport = {0, 0, 800, 600}, content_size = {800, 2000}},
	}
	app_fields := [1]dagda.Field_Style{
		{id = 9002, font_size = 18},
	}
	app := sdlhost.App{
		scroll_containers = app_scrolls[:],
		field_styles      = app_fields[:],
	}
	attach(&ui, &app)

	opts := [?]Select_Option{
		{id = 9101, text = "One"},
		{id = 9102, text = "Two"},
	}
	cb: Combobox_State
	defer combobox_destroy(&cb)
	cb.open = true

	ui_begin(&ui, {800, 600})
	combobox(&ui, &cb, {9100, "kit.combo"}, {40, 40, 240, 32}, opts[:])
	_ = ui_end(&ui)

	// Both app's scroll container AND combobox's virtual-list container must survive in app.scroll_containers.
	found_app_scroll := false
	found_cb_scroll := false
	for sc in app.scroll_containers {
		if sc.id == 9001 { found_app_scroll = true }
		if sc.id == cb.scroll_id { found_cb_scroll = true }
	}
	testing.expect(t, found_app_scroll, "app scroll container lost after attach")
	testing.expect(t, found_cb_scroll, "combobox scroll container lost after attach")

	// Both app's field style AND combobox's field style must survive in app.field_styles.
	found_app_field := false
	found_cb_field := false
	for fs in app.field_styles {
		if fs.id == 9002 { found_app_field = true }
		if fs.id == 9100 { found_cb_field = true }
	}
	testing.expect(t, found_app_field, "app field style lost after attach")
	testing.expect(t, found_cb_field, "combobox field style lost after attach")
}

@(test)
test_toast_bounded_ids_and_non_hovered_eviction :: proc(t: ^testing.T) {
	stack: Toast_Stack
	base :: dagda.Object_Id(7000)
	toast_init(&stack, base, .Bottom_Right, max_visible = 4)
	defer toast_destroy(&stack)

	// Push 1,000+ toasts: every ID must remain strictly inside [base, base + TOAST_ID_SLOTS).
	for i in 0 ..< 1200 {
		id := toast_push(&stack, "Notice", duration_ms = 0)
		testing.expectf(
			t,
			u64(id) >= u64(base) && u64(id) < u64(base) + TOAST_ID_SLOTS,
			"toast %d id %d escaped reserved range [%d, %d)",
			i, u64(id), u64(base), u64(base) + TOAST_ID_SLOTS,
		)
		testing.expect(t, stack.count <= 4)
		// All live toast IDs must be distinct.
		for a in 0 ..< stack.count {
			for b in a + 1 ..< stack.count {
				testing.expect(t, stack.items[a].id != stack.items[b].id)
			}
		}
	}

	// Eviction prefers the oldest non-hovered toast when full.
	toast_destroy(&stack)
	toast_init(&stack, base, .Bottom_Right, max_visible = 3)
	id0 := toast_push(&stack, "Pinned by hover", duration_ms = 5000)
	id1 := toast_push(&stack, "Oldest unhovered", duration_ms = 5000)
	id2 := toast_push(&stack, "Recent", duration_ms = 5000)
	stack.items[0].started_at_ms = 100
	hover_on := sdlhost.Hover_Change{has_target = true, target_id = id0, stack_len = 1}
	hover_on.stack[0] = id0
	testing.expect(t, toast_hover_at(&stack, hover_on, 200))
	testing.expect(t, stack.items[0].paused)

	id3 := toast_push(&stack, "Newest", duration_ms = 5000)
	testing.expect_value(t, stack.count, 3)
	// id0 (hovered) survived; id1 (oldest non-hovered) was evicted; id2 & id3 remain.
	testing.expect_value(t, stack.items[0].id, id0)
	testing.expect_value(t, stack.items[1].id, id2)
	testing.expect_value(t, stack.items[2].id, id3)
	_ = id1
}

@(test)
test_toast_eviction_and_dismiss_focus_handoff :: proc(t: ^testing.T) {
	stack: Toast_Stack
	base :: dagda.Object_Id(7400)
	toast_init(&stack, base, .Bottom_Right, max_visible = 3)
	defer toast_destroy(&stack)

	// Record a pre-toast page control as return focus.
	stack.return_focus_id = 42
	stack.has_return_focus = true

	id0 := toast_push(&stack, "First", duration_ms = 0, action_label = "Undo", action_id = 1)
	id1 := toast_push(&stack, "Second", duration_ms = 0, action_label = "Retry", action_id = 2)
	id2 := toast_push(&stack, "Third", duration_ms = 0)

	// Evicting id0 while its dismiss button holds focus hands focus to id1's dismiss button.
	stack.pending_focus_id = part_id(id0, 3)
	_ = toast_push(&stack, "Fourth", duration_ms = 0)
	testing.expect_value(t, stack.count, 3)
	testing.expect_value(t, stack.items[0].id, id1)
	testing.expect(t, stack.has_pending_focus)
	testing.expect_value(t, stack.pending_focus_id, part_id(id1, 3))

	// Evicting id1 while its action button holds focus prefers id2's dismiss button
	// (since id2 has no action button).
	stack.pending_focus_id = part_id(id1, 4)
	stack.has_pending_focus = false
	_ = toast_push(&stack, "Fifth", duration_ms = 0)
	testing.expect_value(t, stack.items[0].id, id2)
	testing.expect(t, stack.has_pending_focus)
	testing.expect_value(t, stack.pending_focus_id, part_id(id2, 3))

	// Dismissing the last item when focus is on it falls back to the preceding toast.
	last_id := stack.items[stack.count - 1].id
	prev_id := stack.items[stack.count - 2].id
	stack.pending_focus_id = part_id(last_id, 3)
	stack.has_pending_focus = false
	testing.expect(t, toast_dismiss(&stack, last_id))
	testing.expect(t, stack.has_pending_focus)
	testing.expect_value(t, stack.pending_focus_id, part_id(prev_id, 3))

	// Evicting the sole toast (max_visible = 1) falls back to return_focus_id.
	toast_destroy(&stack)
	toast_init(&stack, base, .Bottom_Right, max_visible = 1)
	stack.return_focus_id = 99
	stack.has_return_focus = true
	solo := toast_push(&stack, "Solo", duration_ms = 0)
	stack.pending_focus_id = part_id(solo, 3)
	_ = toast_push(&stack, "Replacement", duration_ms = 0)
	testing.expect_value(t, stack.count, 1)
	testing.expect(t, stack.has_pending_focus)
	testing.expect_value(t, stack.pending_focus_id, dagda.Object_Id(99))

	// Evicting a toast that does NOT hold focus leaves focus_lost untouched.
	stack.pending_focus_id = 0
	stack.has_pending_focus = false
	stack.focus_lost = false
	_ = toast_push(&stack, "Another", duration_ms = 0)
	testing.expect(t, !stack.has_pending_focus)
	testing.expect(t, !stack.focus_lost)
}

@(test)
test_split_view_narrow_preserves_size_and_stable_a11y_name :: proc(t: ^testing.T) {
	ui: Ui
	testing.expect(t, ui_init(&ui, .Light))
	defer ui_destroy(&ui)

	sv: Split_View_State
	split_view_init(&sv, initial_size = 240, min_first = 180, max_first = 360, min_second = 220, axis = .Horizontal, step = 16)

	// Narrow container (total = 300 < 180 + 220 + 8): no room to move.
	ui_begin(&ui, {300, 400})
	_, _ = split_view(&ui, &sv, {850, "narrow.split"}, {0, 0, 300, 400})
	_ = ui_end(&ui)

	sn, ok := find_a11y(&ui, 850)
	testing.expect(t, ok && sn.role == .Splitter && sn.name == "Split view divider")

	// Arrows, Home, and End must report false and preserve sv.size == 240.
	for k in ([?]sdlhost.Key{.Left, .Right, .Home, .End}) {
		testing.expect(t, !split_view_key(&sv, k, {}, {focused = true, id = 850}))
		testing.expect_value(t, sv.size, f32(240))
	}
}
