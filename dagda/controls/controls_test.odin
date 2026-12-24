#+test
package controls

import "core:math"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

@(private = "file")
luminance :: proc(c: Color) -> f64 {
	lin :: proc(v: u8) -> f64 {
		s := f64(v) / 255
		return s <= 0.04045 ? s / 12.92 : math.pow((s + 0.055) / 1.055, 2.4)
	}
	return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b)
}

@(private = "file")
contrast :: proc(a, b: Color) -> f64 {
	x, y := luminance(a) + 0.05, luminance(b) + 0.05
	return max(x, y) / min(x, y)
}

// Both token sets meet WCAG 2.2 AA: 4.5:1 for text on the surfaces it is
// drawn on, 3:1 for the focus ring, control outlines and the accent fill
// that marks a checked box or the slider's value (1.4.11, non-text).
@(test)
test_tokens_meet_contrast_floors :: proc(t: ^testing.T) {
	for hc in ([?]bool{false, true}) do for scheme in Scheme {
		k := tokens(scheme, 1, hc)
		Pair :: struct { name: string, a, b: Color, floor: f64 }
		pairs := [?]Pair{
			{"text/surface", k.text, k.surface, 4.5},
			{"text/sheet", k.text, k.sheet, 4.5},
			{"text/sunken", k.text, k.surface_sunken, 4.5},
			{"text/control", k.text, k.control, 4.5},
			{"text/control_hover", k.text, k.control_hover, 4.5},
			{"text/hover", k.text, k.hover, 4.5},
			{"text_muted/surface", k.text_muted, k.surface, 4.5},
			{"text_muted/sheet", k.text_muted, k.sheet, 4.5},
			{"on_accent/accent", k.text_on_accent, k.accent, 4.5},
			{"on_accent/accent_hover", k.text_on_accent, k.accent_hover, 4.5},
			{"on_accent/accent_pressed", k.text_on_accent, k.accent_pressed, 4.5},
			{"selection_text/selection", k.selection_text, k.selection, 4.5},
			{"danger_text/danger", k.danger_text, k.danger, 4.5},
			{"danger/surface", k.danger, k.surface, 4.5},
			{"danger/sheet", k.danger, k.sheet, 4.5},
			{"focus/sheet", k.focus, k.sheet, 3},
			{"focus/surface", k.focus, k.surface, 3},
			{"border_strong/surface", k.border_strong, k.surface, 3},
			{"border_strong/sunken", k.border_strong, k.surface_sunken, 3},
			{"accent/surface", k.accent, k.surface, 3},
			{"accent/sunken", k.accent, k.surface_sunken, 3},
		}
		for p in pairs {
			c := contrast(p.a, p.b)
			testing.expectf(t, c >= p.floor, "%v (high contrast %v) %s contrast %.2f < %.1f", scheme, hc, p.name, c, p.floor)
		}
	}
}

@(test)
test_tokens_scale_and_palette :: proc(t: ^testing.T) {
	a := tokens(.Light, 2)
	testing.expect_value(t, px(a, a.control_h), f32(64))
	bad := tokens(.Dark, -1)
	testing.expect_value(t, bad.scale, f32(1))
	p := palette_of(tokens(.Dark))
	sheet, ok := p.sheet.?
	testing.expect(t, ok)
	testing.expect_value(t, sheet, tokens(.Dark).sheet)
	ring, _ := p.focus_ring.?
	testing.expect_value(t, ring, tokens(.Dark).focus)
}

@(test)
test_part_id_is_stable_and_spread :: proc(t: ^testing.T) {
	testing.expect_value(t, part_id(42, 1), part_id(42, 1))
	seen := make(map[dagda.Object_Id]bool)
	defer delete(seen)
	for owner in 0 ..< 2000 {
		seen[dagda.Object_Id(owner)] = true
	}
	for owner in 0 ..< 2000 {
		for part in u64(0) ..< 8 {
			id := part_id(dagda.Object_Id(owner), part)
			testing.expectf(t, !seen[id], "part_id(%d, %d) collides", owner, part)
			seen[id] = true
		}
	}
}

@(private = "file")
Fixture :: struct {
	ui: Ui,
}

@(private = "file")
build_sample :: proc(ui: ^Ui, checks := 2, dialog := false) -> dagda.Canvas {
	ui_begin(ui, {800, 600})
	tb := toolbar_begin(ui, {10, "bar"}, {0, 0, 800, 44})
	toolbar_button(ui, &tb, {11, "undo"}, "Undo")
	toolbar_separator(ui, &tb)
	toolbar_button(ui, &tb, {12, "bold"}, "Bold", true)
	toolbar_end(ui, &tb)
	l := list_begin(ui, {20, "list"}, {0, 50, 200, 200}, outline = true)
	list_row(ui, &l, {21, "row"}, "One", selected = true, disclosure = .Expanded)
	list_row(ui, &l, {22, "row"}, "Two", depth = 1)
	list_row(ui, &l, {23, "row"}, "Three")
	list_end(ui, &l)
	tab_items := [?]Tab{{{31, "tab"}, "A"}, {{32, "tab"}, "B"}, {{33, "tab"}, "C"}}
	_ = tabs(ui, {30, "tabs"}, {220, 50, 300, 150}, tab_items[:], 1)
	for i in 0 ..< checks {
		checkbox(ui, {dagda.Object_Id(40 + i), "check"}, {220, 210 + f32(i) * 36, 200, 32}, "Check", .Off)
	}
	slider(ui, {50, "slider"}, {220, 300, 300, 32}, 40, 0, 100, 10)
	a, b := split(ui, {60, "divider"}, {0, 400, 600, 100}, 0.5, vertical = true)
	_, _ = a, b
	text_input(ui, {70, "field"}, {300, 420, 200, 80}, "Name", "Ada", "Your name", "Too short")
	if dialog {
		d := dialog_begin(ui, {80, "dialog"}, "Sure?", {300, 160})
		dialog_button(ui, &d, {81, "ok"}, "OK", is_default = true)
		dialog_button(ui, &d, {82, "cancel"}, "Cancel", is_cancel = true)
		dialog_end(ui, &d)
	}
	return ui_end(ui)
}

// A full build resolves (IDs unique), and padding never matches an element.
@(test)
test_build_resolves_and_pads_tables :: proc(t: ^testing.T) {
	f: Fixture
	testing.expect(t, ui_init(&f.ui, .Light))
	defer ui_destroy(&f.ui)
	c := build_sample(&f.ui, dialog = true)
	testing.expect(t, !f.ui.overflow)
	frame, ok := dagda.resolve_canvas(c, {800, 600})
	testing.expect(t, ok, "duplicate IDs in a control build")
	defer dagda.frame_destroy(&frame)
	for e in c.elements {
		testing.expect(t, e.info.id != f.ui.reserved_id)
	}
	app: sdlhost.App
	attach(&f.ui, &app)
	testing.expect_value(t, len(app.graphics), len(f.ui.graphics))
	testing.expect(t, app.palette == &f.ui.palette)
	testing.expect(t, app.text_edit.enabled)
	testing.expect_value(t, f.ui.edit_targets[0], dagda.Object_Id(70))
	testing.expect_value(t, f.ui.edit_targets[1], f.ui.reserved_id)
	testing.expect_value(t, f.ui.graphics[f.ui.n_graphics].id, f.ui.reserved_id)
	_, set := f.ui.toggles[f.ui.n_toggles].state.?
	testing.expect(t, !set)
}

// Rebuilding with fewer controls clears what the last build left behind.
@(test)
test_rebuild_clears_stale_entries :: proc(t: ^testing.T) {
	f: Fixture
	testing.expect(t, ui_init(&f.ui, .Dark))
	defer ui_destroy(&f.ui)
	build_sample(&f.ui, checks = 3)
	n := f.ui.n_toggles
	build_sample(&f.ui, checks = 1)
	testing.expect_value(t, f.ui.n_toggles, n - 2)
	for e in f.ui.toggles[f.ui.n_toggles:n] {
		_, set := e.state.?
		testing.expect(t, !set)
		testing.expect_value(t, e.id, f.ui.reserved_id)
	}
	_, found := find_hit(&f.ui, 42)
	testing.expect(t, !found)
}

@(test)
test_activation_events :: proc(t: ^testing.T) {
	f: Fixture
	testing.expect(t, ui_init(&f.ui, .Light))
	defer ui_destroy(&f.ui)
	build_sample(&f.ui, dialog = true)
	ev, ok := activate(&f.ui, 11)
	testing.expect(t, ok && ev.kind == .Pressed && ev.control == 10)
	ev, ok = activate(&f.ui, 12)
	testing.expect(t, ok && ev.kind == .Toggled && !ev.checked)
	ev, ok = activate(&f.ui, 40)
	testing.expect(t, ok && ev.kind == .Toggled && ev.checked)
	ev, ok = activate(&f.ui, 33)
	testing.expect(t, ok && ev.kind == .Tab_Selected && ev.index == 2 && ev.control == 30)
	ev, ok = activate(&f.ui, 22)
	testing.expect(t, ok && ev.kind == .Row_Selected && ev.item == 22 && ev.index == 1)
	ev, ok = activate(&f.ui, part_id(21, 1))
	testing.expect(t, ok && ev.kind == .Row_Expanded && ev.item == 21 && !ev.checked)
	ev, ok = activate(&f.ui, 81)
	testing.expect(t, ok && ev.kind == .Pressed && ev.control == 80)
	ev, ok = activate(&f.ui, 82)
	testing.expect(t, ok && ev.kind == .Dismissed)
	_, ok = activate(&f.ui, 50) // a slider value changes by key or pointer only
	testing.expect(t, !ok)
	_, ok = activate(&f.ui, 999)
	testing.expect(t, !ok)
}

@(test)
test_keyboard_events :: proc(t: ^testing.T) {
	f: Fixture
	testing.expect(t, ui_init(&f.ui, .Light))
	defer ui_destroy(&f.ui)
	build_sample(&f.ui, dialog = true)
	on :: proc(id: dagda.Object_Id) -> sdlhost.Focused_Button { return {focused = true, id = id} }

	ev, ok := key(&f.ui, .Right, {}, on(50))
	testing.expect(t, ok && ev.kind == .Value_Changed && ev.value == 50)
	ev, ok = key(&f.ui, .Down, {}, on(50))
	testing.expect(t, ok && ev.value == 30)
	ev, ok = key(&f.ui, .End, {}, on(50))
	testing.expect(t, ok && ev.value == 100)
	ev, ok = key(&f.ui, .PageDown, {}, on(50))
	testing.expect(t, ok && ev.value == 30)
	_, ok = key(&f.ui, .Enter, {}, on(50))
	testing.expect(t, !ok)

	// A vertical divider moves with Up/Down, not Left/Right.
	ev, ok = key(&f.ui, .Down, {}, on(60))
	testing.expect(t, ok && math.abs(ev.value - 0.51) < 1e-4)
	_, ok = key(&f.ui, .Right, {}, on(60))
	testing.expect(t, !ok)

	ev, ok = key(&f.ui, .Right, {}, on(32))
	testing.expect(t, ok && ev.kind == .Tab_Selected && ev.item == 33)
	ev, ok = key(&f.ui, .Home, {}, on(32))
	testing.expect(t, ok && ev.item == 31)
	_, ok = key(&f.ui, .Right, {}, on(33))
	testing.expect(t, !ok) // no wrap past the last tab

	ev, ok = key(&f.ui, .Down, {}, on(21))
	testing.expect(t, ok && ev.kind == .Row_Selected && ev.item == 22)
	_, ok = key(&f.ui, .Up, {}, on(21))
	testing.expect(t, !ok)

	ev, ok = key(&f.ui, .Escape, {}, {})
	testing.expect(t, ok && ev.kind == .Dismissed && ev.control == 80)
	build_sample(&f.ui, dialog = false)
	_, ok = key(&f.ui, .Escape, {}, {})
	testing.expect(t, !ok)
	_, ok = key(&f.ui, .Right, {}, {})
	testing.expect(t, !ok)
}

@(test)
test_pointer_maps_to_values :: proc(t: ^testing.T) {
	f: Fixture
	testing.expect(t, ui_init(&f.ui, .Light))
	defer ui_destroy(&f.ui)
	build_sample(&f.ui)
	h, _ := find_hit(&f.ui, 50)
	r := h.rect
	ev, ok := pointer(&f.ui, {phase = .Press, has_target = true, target_id = 50, point = {r.x + r.width * 0.83, r.y}})
	testing.expect(t, ok && ev.value == 80) // snapped to the step of 10
	ev, ok = pointer(&f.ui, {phase = .Move, has_target = true, target_id = 50, point = {r.x - 50, r.y}})
	testing.expect(t, ok && ev.value == 0)
	ev, ok = pointer(&f.ui, {phase = .Move, has_target = true, target_id = 60, point = {0, 400 + 100 * 0.9}})
	testing.expect(t, ok && math.abs(ev.value - 0.85) < 1e-4) // held at 1 - min_ratio
	_, ok = pointer(&f.ui, {phase = .Press, has_target = true, target_id = 11})
	testing.expect(t, !ok)
}

@(test)
test_toolbar_hides_what_does_not_fit :: proc(t: ^testing.T) {
	f: Fixture
	testing.expect(t, ui_init(&f.ui, .Light))
	defer ui_destroy(&f.ui)
	ui_begin(&f.ui, {300, 200})
	tb := toolbar_begin(&f.ui, {1, "bar"}, {0, 0, 200, 40})
	_, a := toolbar_button(&f.ui, &tb, {2, "a"}, "Alpha")
	_, b := toolbar_button(&f.ui, &tb, {3, "b"}, "Beta")
	_, c := toolbar_button(&f.ui, &tb, {4, "c"}, "Gamma Delta")
	_, d := toolbar_button(&f.ui, &tb, {5, "d"}, "E")
	ui_end(&f.ui)
	testing.expect(t, a && b && !c && !d)
	testing.expect_value(t, tb.hidden, 2)
	_, found := find_hit(&f.ui, 4)
	testing.expect(t, !found)
	for e in f.ui.elements[:f.ui.n_elements] {
		testing.expect(t, e.bounds.x + e.bounds.width <= 200 + 0.001)
	}
}

@(test)
test_focus_scopes_for_179 :: proc(t: ^testing.T) {
	f: Fixture
	testing.expect(t, ui_init(&f.ui, .Light))
	defer ui_destroy(&f.ui)
	build_sample(&f.ui, dialog = true)
	s := scopes(&f.ui)
	testing.expect_value(t, len(s), 4)
	testing.expect(t, s[0].kind == .Toolbar && len(s[0].members) == 2 && s[0].initial == 11)
	testing.expect(t, s[1].kind == .Toolbar && s[1].axis == .Vertical && len(s[1].members) == 3 && s[1].initial == 21)
	testing.expect(t, s[2].kind == .Toolbar && s[2].initial == 32)
	testing.expect(t, s[3].kind == .Modal && s[3].id == 80 && s[3].initial == 81 && len(s[3].members) == 2)
}

// A Ui that runs out of room says so and never leaves half a control.
@(test)
test_overflow_is_reported :: proc(t: ^testing.T) {
	f: Fixture
	small := DEFAULT_CAPACITY
	small.elements = 6
	testing.expect(t, ui_init(&f.ui, .Light, capacity = small))
	defer ui_destroy(&f.ui)
	ui_begin(&f.ui, {400, 300})
	checkbox(&f.ui, {1, "a"}, {0, 0, 200, 30}, "A", .On) // 4 elements
	checkbox(&f.ui, {2, "b"}, {0, 40, 200, 30}, "B", .On) // does not fit
	c := ui_end(&f.ui)
	testing.expect(t, f.ui.overflow)
	testing.expect_value(t, len(c.elements), 4)
	_, found := find_hit(&f.ui, 2)
	testing.expect(t, !found)
}

// --- admission is atomic across every table (review of #227) ---------------

@(private = "file")
Tables :: [14]int

// admit_case builds control 0, then control 1 with one table too small for
// it, and checks that control 1 left nothing behind in any table.
@(private = "file")
admit_case :: proc(t: ^testing.T, name: string, cap: Capacity, build: proc(ui: ^Ui, which: int), dropped_id: dagda.Object_Id) {
	ui: Ui
	testing.expect(t, ui_init(&ui, .Light, capacity = cap), name)
	defer ui_destroy(&ui)
	ui_begin(&ui, {800, 600})
	build(&ui, 0)
	after_first := counts(&ui)
	testing.expect(t, !ui.overflow, name)
	build(&ui, 1)
	testing.expectf(t, ui.overflow, "%s: overflow is reported", name)
	testing.expectf(t, counts(&ui) == after_first, "%s: the dropped control left entries: %v -> %v", name, after_first, counts(&ui))
	c := ui_end(&ui)
	for e in c.elements {
		testing.expectf(t, e.info.id != dropped_id, "%s: dropped element %d is in the canvas", name, dropped_id)
	}
	_, active := activate(&ui, dropped_id)
	testing.expectf(t, !active, "%s: dropped control %d still activates", name, dropped_id)
	for s in scopes(&ui) {
		for mem in s.members {
			testing.expectf(t, mem != dropped_id, "%s: dropped control %d is a scope member", name, dropped_id)
		}
	}
	// The next build, with nothing too big, is whole again.
	ui_begin(&ui, {800, 600})
	build(&ui, 0)
	_ = ui_end(&ui)
	testing.expect(t, !ui.overflow, name)
}

@(private = "file")
shared_bar: Toolbar
@(private = "file")
shared_t: ^testing.T

@(test)
test_admission_is_atomic_per_table :: proc(t: ^testing.T) {
	shared_t = t
	cap := DEFAULT_CAPACITY
	cap.styles = 1
	admit_case(t, "button styles", cap, proc(ui: ^Ui, i: int) {
		button(ui, {dagda.Object_Id(1 + i), "b"}, {0, f32(i) * 40, 100, 30}, "B")
	}, 2)

	cap = DEFAULT_CAPACITY
	cap.toggles = 1
	admit_case(t, "toggles", cap, proc(ui: ^Ui, i: int) {
		checkbox(ui, {dagda.Object_Id(1 + i), "c"}, {0, f32(i) * 40, 200, 30}, "C", .On)
	}, 2)

	cap = DEFAULT_CAPACITY
	cap.toggles = 1
	admit_case(t, "toolbar toggle item", cap, proc(ui: ^Ui, i: int) {
		if i == 0 {
			shared_bar = toolbar_begin(ui, {50, "bar"}, {0, 100, 600, 40})
		}
		_, ok := toolbar_button(ui, &shared_bar, {dagda.Object_Id(1 + i), "item"}, "Item", i == 0)
		testing.expect(shared_t, ok == (i == 0))
	}, 2)

	cap = DEFAULT_CAPACITY
	cap.scopes = 1
	admit_case(t, "scopes", cap, proc(ui: ^Ui, i: int) {
		d := dialog_begin(ui, {dagda.Object_Id(100 + i), "dlg"}, "Title", {300, 200})
		dialog_end(ui, &d)
	}, 101)

	cap = DEFAULT_CAPACITY
	cap.scope_members = 1
	admit_case(t, "scope members", cap, proc(ui: ^Ui, i: int) {
		if i == 0 {
			shared_bar = toolbar_begin(ui, {50, "bar"}, {0, 100, 600, 40})
		}
		_, ok := toolbar_button(ui, &shared_bar, {dagda.Object_Id(1 + i), "item"}, "Item")
		testing.expect(shared_t, ok == (i == 0))
	}, 2)

	cap = DEFAULT_CAPACITY
	cap.text_bytes = 3
	admit_case(t, "text bytes", cap, proc(ui: ^Ui, i: int) {
		slider(ui, {dagda.Object_Id(1 + i), "s"}, {0, f32(i) * 40, 300, 30}, i == 0 ? 5 : 100, 0, 100)
	}, 2)

	cap = DEFAULT_CAPACITY
	cap.edit_targets = 1
	admit_case(t, "edit targets", cap, proc(ui: ^Ui, i: int) {
		text_input(ui, {dagda.Object_Id(1 + i), "f"}, {0, f32(i) * 80, 300, 70}, "Name", "x", "placeholder")
	}, 2)

	cap = DEFAULT_CAPACITY
	cap.graphics = 3
	admit_case(t, "graphics", cap, proc(ui: ^Ui, i: int) {
		checkbox(ui, {dagda.Object_Id(1 + i), "c"}, {0, f32(i) * 40, 200, 30}, "C", .On)
	}, 2)
}

// The review's own case: two styles are needed, one fits.
@(test)
test_review_capacity_is_atomic :: proc(t: ^testing.T) {
	ui: Ui
	cap := DEFAULT_CAPACITY
	cap.styles = 1
	testing.expect(t, ui_init(&ui, .Light, capacity = cap))
	defer ui_destroy(&ui)
	ui_begin(&ui, {480, 640})
	button(&ui, {1, "first"}, {0, 0, 100, 25}, "A")
	button(&ui, {2, "second"}, {0, 30, 100, 25}, "B")
	canvas := ui_end(&ui)
	testing.expect(t, ui.overflow)
	// The first button and its depth shape; nothing of the second.
	testing.expect_value(t, len(canvas.elements), 2)
	testing.expect_value(t, canvas.elements[1].info.id, dagda.Object_Id(1))
	_, active := activate(&ui, 2)
	testing.expect(t, !active, "dropped button must not activate")
}

// A toolbar built between a dialog's buttons: the dialog keeps both buttons
// and gains the toolbar as a child scope (#179 nesting: a member that names
// a scope), and the toolbar keeps its own members.
@(test)
test_interleaved_scopes_nest :: proc(t: ^testing.T) {
	ui: Ui
	testing.expect(t, ui_init(&ui, .Light))
	defer ui_destroy(&ui)
	ui_begin(&ui, {800, 600})
	dlg := dialog_begin(&ui, {100, "dialog"}, "Preferences", {580, 450})
	dialog_button(&ui, &dlg, {101, "reset"}, "Reset")
	bar := toolbar_begin(&ui, {200, "fmt"}, {140, 140, 500, 50})
	_, ok1 := toolbar_button(&ui, &bar, {201, "bold"}, "Bold")
	_, ok2 := toolbar_button(&ui, &bar, {202, "italic"}, "Italic")
	testing.expect(t, ok1 && ok2)
	toolbar_end(&ui, &bar)
	checkbox(&ui, {300, "opt"}, {140, 200, 300, 30}, "Option", .Off)
	dialog_button(&ui, &dlg, {102, "cancel"}, "Cancel", is_default = true, is_cancel = true)
	dialog_end(&ui, &dlg)
	button(&ui, {400, "outside"}, {0, 0, 80, 30}, "Out")
	_ = ui_end(&ui)

	s := scopes(&ui)
	testing.expect_value(t, len(s), 2)
	modal, toolbar := s[0], s[1]
	testing.expect(t, modal.kind == .Modal && modal.id == 100)
	testing.expect_value(t, len(modal.members), 4)
	if len(modal.members) == 4 {
		testing.expect_value(t, modal.members[0], dagda.Object_Id(101))
		testing.expect_value(t, modal.members[1], part_id(200, 1)) // the toolbar scope
		testing.expect_value(t, modal.members[2], dagda.Object_Id(300))
		testing.expect_value(t, modal.members[3], dagda.Object_Id(102))
	}
	testing.expect_value(t, modal.initial, dagda.Object_Id(102))
	testing.expect(t, toolbar.kind == .Toolbar && toolbar.id == part_id(200, 1))
	testing.expect_value(t, len(toolbar.members), 2)
	if len(toolbar.members) == 2 {
		testing.expect_value(t, toolbar.members[0], dagda.Object_Id(201))
		testing.expect_value(t, toolbar.members[1], dagda.Object_Id(202))
	}
	// A button built after dialog_end is in no scope.
	for sc in s {
		for m in sc.members {
			testing.expect(t, m != 400)
		}
	}
}

// Through #179's own path code (dagda/focus_scope.odin): the interleaved dialog and toolbar give the
// toolbar items a path toolbar -> modal, and the dialog's buttons and
// checkbox the modal; the table validates.
@(test)
test_scopes_through_179_focus_path :: proc(t: ^testing.T) {
	ui: Ui
	testing.expect(t, ui_init(&ui, .Light))
	defer ui_destroy(&ui)
	ui_begin(&ui, {800, 600})
	dlg := dialog_begin(&ui, {100, "dialog"}, "Preferences", {580, 450})
	dialog_button(&ui, &dlg, {101, "reset"}, "Reset")
	bar := toolbar_begin(&ui, {200, "fmt"}, {140, 140, 500, 50})
	_, _ = toolbar_button(&ui, &bar, {201, "bold"}, "Bold")
	_, _ = toolbar_button(&ui, &bar, {202, "italic"}, "Italic")
	toolbar_end(&ui, &bar)
	checkbox(&ui, {300, "opt"}, {140, 200, 300, 30}, "Option", .Off)
	dialog_button(&ui, &dlg, {102, "cancel"}, "Cancel", is_default = true, is_cancel = true)
	dialog_end(&ui, &dlg)
	button(&ui, {400, "outside"}, {0, 0, 80, 30}, "Out")
	c := ui_end(&ui)

	els := make([]dagda.Resolved_Element, len(c.elements))
	defer delete(els)
	for e, i in c.elements {
		els[i] = {info = e.info, kind = e.kind, bounds = e.bounds}
		if e.kind == .Button {
			els[i].actions = {.Activate}
		}
	}
	f := dagda.Frame{elements = els, focus_scopes = ui.scopes}
	testing.expect_value(t, dagda.focus_scopes_validate(ui.scopes), dagda.Focus_Scope_Error.None)

	p, ok := dagda.focus_path_of(f, 201)
	testing.expect(t, ok)
	testing.expect_value(t, p.count, 3)
	testing.expect(t, p.entries[1].id == part_id(200, 1) && p.entries[1].kind == .Toolbar)
	testing.expect(t, p.entries[2].id == 100 && p.entries[2].kind == .Modal)
	for id in ([?]dagda.Object_Id{101, 102, 300}) {
		p, ok = dagda.focus_path_of(f, id)
		testing.expectf(t, ok && p.count == 2 && p.entries[1].id == 100, "%d: %v", id, p.entries[:p.count])
	}
	p, ok = dagda.focus_path_of(f, 400)
	testing.expect(t, ok && p.count == 1, "a button after dialog_end is outside every scope")
	for id in ([?]dagda.Object_Id{101, 201, 202, 300, 102}) {
		testing.expectf(t, dagda.focus_scope_contains(f, 100, id), "modal contains %d", id)
	}
	testing.expect(t, !dagda.focus_scope_contains(f, 100, 400))
	m, has := dagda.focus_active_modal(f)
	testing.expect(t, has && m == 100)
}

// Selection follows focus: entering an unselected tab or row reports the
// selection; entering the selected one, a scope, or leaving reports nothing.
@(test)
test_focus_changed_selects :: proc(t: ^testing.T) {
	ui: Ui
	testing.expect(t, ui_init(&ui, .Light))
	defer ui_destroy(&ui)
	ui_begin(&ui, {800, 600})
	items := [?]Tab{{{11, "tab"}, "A"}, {{12, "tab"}, "B"}}
	_ = tabs(&ui, {10, "tabs"}, {0, 0, 400, 200}, items[:], 0)
	l := list_begin(&ui, {20, "list"}, {0, 300, 300, 200}, outline = true)
	list_row(&ui, &l, {21, "row"}, "One", selected = true, disclosure = .Expanded)
	list_row(&ui, &l, {22, "row"}, "Two", disclosure = .Collapsed)
	list_end(&ui, &l)
	_ = ui_end(&ui)

	ev, ok := focus_changed(&ui, {id = 12, entered = true})
	testing.expect(t, ok && ev.kind == .Tab_Selected && ev.item == 12 && ev.index == 1 && ev.control == 10)
	_, ok = focus_changed(&ui, {id = 11, entered = true})
	testing.expect(t, !ok, "the selected tab")
	_, ok = focus_changed(&ui, {id = 12, entered = false})
	testing.expect(t, !ok, "leaving")
	_, ok = focus_changed(&ui, {id = part_id(10, 1), is_scope = true, entered = true})
	testing.expect(t, !ok, "a scope")
	ev, ok = focus_changed(&ui, {id = 22, entered = true})
	testing.expect(t, ok && ev.kind == .Row_Selected && ev.item == 22)
	// Entering the list (its scope first) selects nothing.
	_, ok = focus_changed(&ui, {id = part_id(20, 1), is_scope = true, entered = true})
	testing.expect(t, !ok)
	_, ok = focus_changed(&ui, {id = 22, entered = true})
	testing.expect(t, !ok, "Tab into the list lands on its last focused row without selecting it")
	ev, ok = focus_changed(&ui, {id = 22, entered = true})
	testing.expect(t, ok, "a move inside the list selects again")

	// Right and Left (off a vertical list's axis) open and close rows.
	focused :: proc(id: dagda.Object_Id) -> sdlhost.Focused_Button {
		return {focused = true, id = id}
	}
	ev, ok = key(&ui, .Right, {}, focused(22))
	testing.expect(t, ok && ev.kind == .Row_Expanded && ev.item == 22 && ev.checked)
	_, ok = key(&ui, .Right, {}, focused(21))
	testing.expect(t, !ok, "already open")
	ev, ok = key(&ui, .Left, {}, focused(21))
	testing.expect(t, ok && ev.kind == .Row_Expanded && ev.item == 21 && !ev.checked)
}

// The system appearance (#170) picks the scheme; high contrast draws every
// outline at 3:1 or better and secondary text as body text.
@(test)
test_tokens_follow_system_appearance :: proc(t: ^testing.T) {
	a := dagda.appearance_default()
	testing.expect_value(t, scheme_for(a), Scheme.Dark)
	a.color_scheme = .Light
	testing.expect_value(t, scheme_for(a), Scheme.Light)
	a.color_scheme = .Unspecified
	testing.expect_value(t, scheme_for(a), Scheme.Dark)
	for scheme in Scheme {
		k := tokens(scheme, 1, true)
		testing.expect(t, k.high_contrast && k.border == k.border_strong && k.text_muted == k.text)
		testing.expect(t, contrast(k.border, k.surface) >= 3)
		n := tokens(scheme)
		testing.expect(t, !n.high_contrast && n.border != n.border_strong)
	}
}

@(private = "file")
thumb_over :: proc(fg, bg: Color) -> Color {
	a := f64(fg.a) / 255.0
	mix :: proc(f, b: u8, a: f64) -> u8 { return u8(f64(f) * a + f64(b) * (1 - a) + 0.5) }
	return {mix(fg.r, bg.r, a), mix(fg.g, bg.g, a), mix(fg.b, bg.b, a), 255}
}

// Text on every enabled button face, at rest, hovered and pressed, keeps
// 4.5:1 (WCAG 1.4.3). A translucent or clear face is composed over the
// sheet and the surface it sits on. Disabled faces are exempt (1.4.3).
@(test)
test_button_states_meet_text_contrast :: proc(t: ^testing.T) {
	for hc in ([?]bool{false, true}) do for scheme in Scheme do for v in Button_Variant do for selected in ([?]bool{false, true}) {
		k := tokens(scheme, 1, hc)
		s := button_style(k, v, selected)
		text := s.text.? or_else k.text
		State :: struct { name: string, face: Maybe(Color) }
		states := [?]State{{"rest", s.fill}, {"hover", s.hover}, {"pressed", s.pressed}}
		for st in states do for bg in ([?]Color{k.sheet, k.surface}) {
			face := thumb_over(st.face.? or_else Color{}, bg)
			c := contrast(text, face)
			testing.expectf(t, c >= 4.5, "%v (high contrast %v) %v selected=%v %s: text %v on %v is %.2f:1",
				scheme, hc, v, selected, st.name, text, face, c)
		}
	}
}

// The slider thumb is white; its edge (or, with none, the thumb itself) is
// 3:1 against the sheet and the surface, and the edge or the fill 3:1
// against the unfilled track it rests on (WCAG 1.4.11).
@(test)
test_slider_thumb_is_findable :: proc(t: ^testing.T) {
	white := Color{255, 255, 255, 255}
	for hc in ([?]bool{false, true}) do for scheme in Scheme {
		k := tokens(scheme, 1, hc)
		edge := k.thumb_border.a > 0 ? k.thumb_border : white
		for bg in ([?]Color{k.sheet, k.surface}) {
			testing.expectf(t, contrast(edge, bg) >= 3, "%v hc=%v thumb edge %v on %v: %.2f", scheme, hc, edge, bg, contrast(edge, bg))
		}
		// On the track, the edge or the white fill sets the thumb apart.
		on_track := max(contrast(edge, k.track), contrast(white, k.track))
		testing.expectf(t, on_track >= 3, "%v hc=%v thumb on track: %.2f", scheme, hc, on_track)
	}
}

@(test)
test_palette_of_scrollbar_tokens :: proc(t: ^testing.T) {
	for scheme in Scheme {
		tok := tokens(scheme)
		pal := palette_of(tok)
		trk, has_trk := pal.scrollbar_track.?
		thm, has_thm := pal.scrollbar_thumb.?
		act, has_act := pal.scrollbar_thumb_active.?
		// No track at rest; a neutral translucent thumb that still meets
		// 3:1 non-text contrast over the sheet and the surface (WCAG 1.4.11),
		// and is stronger while dragged.
		testing.expect(t, has_trk && trk.a == 0)
		testing.expect(t, has_thm && has_act && act.a > thm.a)
		for bg in ([]Color{tok.sheet, tok.surface}) {
			testing.expectf(t, contrast(thumb_over(thm, bg), bg) >= 3, "%v thumb over %v: %.2f", scheme, bg, contrast(thumb_over(thm, bg), bg))
		}
	}
}

@(test)
test_tokens_code_syntax_and_diff_contrast :: proc(t: ^testing.T) {
	light := tokens(.Light)
	dark := tokens(.Dark)
	testing.expect(t, light.code.background != dark.code.background)
	testing.expect(t, light.code.diff_add_bg != dark.code.diff_add_bg)
	testing.expect(t, light.code.diff_remove_bg != dark.code.diff_remove_bg)
	for scheme in Scheme {
		tok := tokens(scheme)
		c := tok.code
		testing.expect(t, contrast(c.plain, c.background) >= 4.5)
		testing.expect(t, contrast(c.keyword, c.background) >= 4.5)
		testing.expect(t, contrast(c.string_lit, c.background) >= 4.5)
		testing.expect(t, contrast(c.comment, c.background) >= 4.5)
		testing.expect(t, contrast(c.plain, c.diff_add_bg) >= 4.5)
		testing.expect(t, contrast(c.plain, c.diff_remove_bg) >= 4.5)
		testing.expect(t, contrast(c.diff_hunk_text, c.diff_hunk_bg) >= 4.5)
	}
}
