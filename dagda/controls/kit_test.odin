#+test
package controls

import "core:fmt"
import "core:math"
import "core:testing"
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
}
