#+test
package sdlhost

import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Modifier-claimed presses on editable canvas labels (#259).

@(private = "file")
MP_LABEL_A :: dagda.Object_Id(1)
@(private = "file")
MP_LABEL_B :: dagda.Object_Id(2)
@(private = "file")
MP_SHAPE :: dagda.Object_Id(3)

@(private = "file")
Mp_Claim :: struct {
	hit:  Hover_Event,
	mods: Key_Mods,
}

@(private = "file")
Mp_App :: struct {
	text_a, text_b: string,
	editable:       [2]dagda.Object_Id,
	zones:          [2]Edge_Zone,
	elements:       [3]dagda.Canvas_Element,
	claim_mods:     Key_Mods, // claim a press holding any of these
	claims:         [dynamic]Mp_Claim,
	events:         [dynamic]Pointer_Event,
	comp_events:    [dynamic]bool,
	selected:       [dynamic]dagda.Object_Id,
}

@(private = "file")
mp_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^Mp_App)(user_data)
	a.elements = {
		{info = {id = MP_LABEL_A, role = "label.a"}, kind = .Label, text = a.text_a, bounds = {x = 40, y = 40, width = 400, height = 80}},
		{info = {id = MP_LABEL_B, role = "label.b"}, kind = .Label, text = a.text_b, bounds = {x = 40, y = 160, width = 400, height = 80}},
		{info = {id = MP_SHAPE, role = "shape"}, kind = .Rectangle, bounds = {x = 40, y = 300, width = 120, height = 80}},
	}
	return {size = {width = 640, height = 480}, elements = a.elements[:]}
}

@(private = "file")
mp_commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	return false
}

@(private = "file")
mp_pointer :: proc(user_data: rawptr, ev: Pointer_Event) -> bool {
	a := (^Mp_App)(user_data)
	append(&a.events, ev)
	if ev.phase == .Press && ev.has_target && ev.modifiers & {.Shift, .Ctrl} != {} {
		// Toggle the object in the app's selection.
		for id, i in a.selected {
			if id == ev.target_id {
				ordered_remove(&a.selected, i)
				return true
			}
		}
		append(&a.selected, ev.target_id)
		return true
	}
	return false
}

@(private = "file")
mp_claim :: proc(user_data: rawptr, hit: Hover_Event, mods: Key_Mods) -> bool {
	a := (^Mp_App)(user_data)
	append(&a.claims, Mp_Claim{hit, mods})
	return mods & a.claim_mods != {}
}

@(private = "file")
mp_composition :: proc(user_data: rawptr, id: dagda.Object_Id, composing: bool) {
	a := (^Mp_App)(user_data)
	append(&a.comp_events, composing)
}

@(private = "file")
mp_setup :: proc(t: ^testing.T, a: ^Mp_App, h: ^Host, claim := true) -> bool {
	a^ = {
		text_a     = "alpha beta",
		text_b     = "gamma delta",
		editable   = {MP_LABEL_A, MP_LABEL_B},
		zones      = {{id = MP_LABEL_A, band = 8, handle_size = 8}, {id = MP_LABEL_B, band = 8, handle_size = 8}},
		claim_mods = {.Shift, .Ctrl},
	}
	h^ = Host{
		app = App{
			title                = "Modified Press Test",
			width                = 640,
			height               = 480,
			user_data            = a,
			canvas               = mp_canvas,
			text_edit            = {enabled = true, on_commit = mp_commit},
			editable_text_targets = a.editable[:],
			edge_zones           = a.zones[:],
			on_pointer           = mp_pointer,
			on_composition       = mp_composition,
			claim_modified_press = claim ? mp_claim : nil,
		},
		viewport = {width = 640, height = 480},
	}
	if !testing.expect(t, font_init(&h.font)) {
		return false
	}
	return testing.expect(t, host_rebuild_frame(h))
}

@(private = "file")
mp_teardown :: proc(a: ^Mp_App, h: ^Host) {
	host_destroy_window_resources(h)
	font_destroy(&h.font)
	delete(a.claims)
	delete(a.events)
	delete(a.comp_events)
	delete(a.selected)
}

@(private = "file")
mp_key :: proc(t: ^testing.T, h: ^Host, key: sdl.Keycode, down: bool) {
	ev: sdl.Event
	ev.type = down ? .KEY_DOWN : .KEY_UP
	ev.key.key = key
	ev.key.down = down
	_, has_edit, edit := host_dispatch_key_event(h, &ev)
	if has_edit {
		e := edit
		dagda.edit_destroy(&h.text_edit.session, &e)
	}
}

@(private = "file")
mp_button :: proc(t: ^testing.T, h: ^Host, x, y: f32, down: bool) {
	ev: sdl.Event
	ev.type = down ? .MOUSE_BUTTON_DOWN : .MOUSE_BUTTON_UP
	ev.button.button = sdl.BUTTON_LEFT
	ev.button.down = down
	ev.button.clicks = 1
	ev.button.x = x
	ev.button.y = y
	testing.expect(t, host_dispatch_mouse_event(h, &ev))
}

@(private = "file")
mp_scoped_click :: proc(t: ^testing.T, h: ^Host, x, y: f32, mods: Key_Mods) {
	for down in ([2]bool{true, false}) {
		ev: sdl.Event
		ev.type = down ? .MOUSE_BUTTON_DOWN : .MOUSE_BUTTON_UP
		ev.button.button = sdl.BUTTON_LEFT
		ev.button.down = down
		ev.button.clicks = 1
		ev.button.which = scoped_mods_mouse_id(mods)
		ev.button.x = x
		ev.button.y = y
		testing.expect(t, host_dispatch_mouse_event(h, &ev))
	}
}

@(private = "file")
mp_move :: proc(t: ^testing.T, h: ^Host, x, y: f32) {
	ev: sdl.Event
	ev.type = .MOUSE_MOTION
	ev.motion.x = x
	ev.motion.y = y
	ev.motion.state = {.LEFT}
	testing.expect(t, host_dispatch_mouse_event(h, &ev))
}

@(private = "file")
mp_click :: proc(t: ^testing.T, h: ^Host, x, y: f32) {
	mp_button(t, h, x, y, true)
	mp_button(t, h, x, y, false)
}

@(private = "file")
mp_mod_click :: proc(t: ^testing.T, h: ^Host, key: sdl.Keycode, x, y: f32) {
	mp_key(t, h, key, true)
	mp_click(t, h, x, y)
	mp_key(t, h, key, false)
}

@(private = "file")
mp_preedit :: proc(t: ^testing.T, h: ^Host, text: cstring) {
	ev: sdl.Event
	ev.type = .TEXT_EDITING
	ev.edit.text = text
	testing.expect(t, host_dispatch_text_event(h, &ev))
}

@(private = "file")
mp_last :: proc(a: ^Mp_App, phase: Pointer_Phase) -> (Pointer_Event, bool) {
	#reverse for ev in a.events {
		if ev.phase == phase { return ev, true }
	}
	return {}, false
}

@(test)
test_modified_press_claims_editable_label_and_leaves_editing :: proc(t: ^testing.T) {
	a: Mp_App
	h: Host
	defer mp_teardown(&a, &h)
	if !mp_setup(t, &a, &h) { return }

	// A plain press inside label A edits text; the claim hook is not asked.
	mp_click(t, &h, 120, 80)
	testing.expect(t, h.text_edit.focused)
	testing.expect_value(t, h.text_edit.active_id, MP_LABEL_A)
	testing.expect_value(t, len(a.claims), 0)

	// Compose in A, then Shift+press inside label B: claimed before text
	// handling. A leaves editing (the composition is cancelled, not
	// committed), B gets no caret, and the app sees a Shift Interior press.
	mp_preedit(t, &h, "ka")
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	n_comp := len(a.comp_events)
	mp_mod_click(t, &h, sdl.K_LSHIFT, 120, 200)
	testing.expect_value(t, len(a.claims), 1)
	testing.expect_value(t, a.claims[0].mods, Key_Mods{.Shift})
	testing.expect_value(t, a.claims[0].hit.target_id, MP_LABEL_B)
	testing.expect_value(t, a.claims[0].hit.region, Edge_Region.Interior)
	testing.expect(t, !h.text_edit.focused)
	testing.expect(t, !h.text_edit.dragging)
	testing.expect(t, len(a.comp_events) > n_comp && !a.comp_events[len(a.comp_events) - 1])
	testing.expect_value(t, a.text_a, "alpha beta")
	press, has_press := mp_last(&a, .Press)
	testing.expect(t, has_press)
	testing.expect_value(t, press.target_id, MP_LABEL_B)
	testing.expect_value(t, press.region, Edge_Region.Interior)
	testing.expect_value(t, press.modifiers, Key_Mods{.Shift})
	release, _ := mp_last(&a, .Release)
	testing.expect_value(t, release.modifiers, Key_Mods{.Shift})
	testing.expect_value(t, len(a.selected), 1)

	// Ctrl+press inside label A toggles it in too, also without editing.
	mp_mod_click(t, &h, sdl.K_LCTRL, 120, 80)
	testing.expect_value(t, a.claims[len(a.claims) - 1].mods, Key_Mods{.Ctrl})
	testing.expect(t, !h.text_edit.focused)
	testing.expect_value(t, len(a.selected), 2)
	// Ctrl+press on B again toggles it back out.
	mp_mod_click(t, &h, sdl.K_RCTRL, 120, 200)
	testing.expect_value(t, len(a.selected), 1)
	testing.expect_value(t, a.selected[0], MP_LABEL_A)

	// The app declines Alt: the default text handling places the caret.
	mp_mod_click(t, &h, sdl.K_LALT, 120, 200)
	testing.expect_value(t, a.claims[len(a.claims) - 1].mods, Key_Mods{.Alt})
	testing.expect(t, h.text_edit.focused)
	testing.expect_value(t, h.text_edit.active_id, MP_LABEL_B)
}

@(test)
test_modified_press_default_keeps_shift_selection :: proc(t: ^testing.T) {
	// Without the hook, Shift+press extends the field's selection and every
	// Pointer_Event still reports its modifiers.
	a: Mp_App
	h: Host
	defer mp_teardown(&a, &h)
	if !mp_setup(t, &a, &h, claim = false) { return }

	mp_click(t, &h, 60, 80)
	testing.expect(t, h.text_edit.focused)
	caret := h.text_edit.session.caret
	mp_mod_click(t, &h, sdl.K_LSHIFT, 300, 80)
	testing.expect(t, h.text_edit.focused)
	testing.expect_value(t, h.text_edit.active_id, MP_LABEL_A)
	testing.expect_value(t, h.text_edit.session.anchor, caret)
	testing.expect(t, h.text_edit.session.caret > caret)

	// Ctrl+press places the caret like a plain press.
	mp_mod_click(t, &h, sdl.K_LCTRL, 120, 200)
	testing.expect(t, h.text_edit.focused)
	testing.expect_value(t, h.text_edit.active_id, MP_LABEL_B)
	testing.expect_value(t, h.text_edit.session.anchor, h.text_edit.session.caret)
	testing.expect_value(t, len(a.selected), 0)

	// A Ctrl press on a plain shape reaches the app with its modifiers.
	mp_mod_click(t, &h, sdl.K_LCTRL, 100, 340)
	press, _ := mp_last(&a, .Press)
	testing.expect_value(t, press.target_id, MP_SHAPE)
	testing.expect_value(t, press.modifiers, Key_Mods{.Ctrl})
}

@(test)
test_modified_press_edges_keep_capture :: proc(t: ^testing.T) {
	// Edge bands and handles keep their capture: the hook is not asked and
	// the drag reports the press's modifiers to its end, even after Shift
	// goes up mid-drag.
	a: Mp_App
	h: Host
	defer mp_teardown(&a, &h)
	if !mp_setup(t, &a, &h) { return }

	mp_key(t, &h, sdl.K_LSHIFT, true)
	mp_button(t, &h, 42, 120 - 2, true) // SW handle of label A
	press, _ := mp_last(&a, .Press)
	testing.expect_value(t, press.region, Edge_Region.SW)
	testing.expect_value(t, press.modifiers, Key_Mods{.Shift})
	mp_key(t, &h, sdl.K_LSHIFT, false)
	mp_move(t, &h, 30, 150)
	move, _ := mp_last(&a, .Move)
	testing.expect_value(t, move.region, Edge_Region.SW)
	testing.expect_value(t, move.modifiers, Key_Mods{.Shift})
	mp_button(t, &h, 30, 150, false)
	release, _ := mp_last(&a, .Release)
	testing.expect_value(t, release.modifiers, Key_Mods{.Shift})
	testing.expect_value(t, len(a.claims), 0)
	testing.expect(t, !h.text_edit.focused)

	// Ctrl on the border band of B: a Border press, not a claim.
	mp_key(t, &h, sdl.K_LCTRL, true)
	mp_button(t, &h, 200, 163, true)
	press, _ = mp_last(&a, .Press)
	testing.expect_value(t, press.region, Edge_Region.Border)
	testing.expect_value(t, press.modifiers, Key_Mods{.Ctrl})
	mp_button(t, &h, 200, 163, false)
	mp_key(t, &h, sdl.K_LCTRL, false)
	testing.expect_value(t, len(a.claims), 0)
}

@(test)
test_modified_press_reads_event_order :: proc(t: ^testing.T) {
	// Plain, modified, plain: each press sees only the key events dispatched
	// before it, and focus loss forgets held modifiers.
	a: Mp_App
	h: Host
	defer mp_teardown(&a, &h)
	if !mp_setup(t, &a, &h) { return }

	mp_click(t, &h, 100, 340)
	mp_key(t, &h, sdl.K_LGUI, true)
	mp_key(t, &h, sdl.K_LSHIFT, true)
	mp_click(t, &h, 100, 340)
	mp_key(t, &h, sdl.K_LSHIFT, false)
	mp_key(t, &h, sdl.K_LGUI, false)
	mp_click(t, &h, 100, 340)
	want := [3]Key_Mods{{}, {.Shift, .GUI}, {}}
	got: [dynamic]Key_Mods
	defer delete(got)
	for ev in a.events {
		if ev.phase == .Press { append(&got, ev.modifiers) }
	}
	testing.expect_value(t, len(got), 3)
	for i in 0 ..< min(len(got), 3) {
		testing.expect_value(t, got[i], want[i])
	}

	mp_key(t, &h, sdl.K_RALT, true)
	lost: sdl.Event
	lost.type = .WINDOW_FOCUS_LOST
	_, _, _ = host_dispatch_key_event(&h, &lost)
	testing.expect_value(t, host_pointer_modifiers(&h), Key_Mods{})

	// Focus gain takes the keyboard's state as its starting point.
	host_seed_held_modifiers(&h, sdl.KMOD_RCTRL)
	testing.expect_value(t, host_pointer_modifiers(&h), Key_Mods{.Ctrl})
	host_seed_held_modifiers(&h, {})
}

@(test)
test_modified_press_injection_parsing :: proc(t: ^testing.T) {
	mods, ok := parse_pointer_modifiers("ctrl+shift")
	testing.expect(t, ok)
	testing.expect_value(t, mods, Key_Mods{.Ctrl, .Shift})
	mods, ok = parse_pointer_modifiers("primary")
	testing.expect_value(t, mods, ODIN_OS == .Darwin ? Key_Mods{.GUI} : Key_Mods{.Ctrl})
	mods, ok = parse_pointer_modifiers("cmd+option")
	testing.expect_value(t, mods, Key_Mods{.GUI, .Alt})
	for bad in ([?]string{"", "shift+", "hyper", "shift+shift", "+ctrl"}) {
		_, ok = parse_pointer_modifiers(bad)
		testing.expectf(t, !ok, "%q parsed", bad)
	}

	verb, m, rest, is_click := parse_control_modified_click("ctrl+shift+click 10 20")
	testing.expect(t, is_click)
	testing.expect_value(t, verb, "click")
	testing.expect_value(t, m, Key_Mods{.Ctrl, .Shift})
	testing.expect_value(t, rest, "10 20")
	verb, m, _, is_click = parse_control_modified_click("cmd+double-click 1 2")
	testing.expect(t, is_click)
	testing.expect_value(t, verb, "double-click")
	testing.expect_value(t, m, Key_Mods{.GUI})
	for line in ([?]string{"click 1 2", "double-click 1 2", "hyper+click 1 2", "shift+tab", "+click 1 2"}) {
		_, _, _, is_click = parse_control_modified_click(line)
		testing.expectf(t, !is_click, "%q parsed as a modified click", line)
	}
}

@(test)
test_modified_press_injected_mods_are_scoped :: proc(t: ^testing.T) {
	// An injected modified click carries its modifiers for its own gesture:
	// it neither releases a modifier held at the keyboard nor leaves its own
	// behind (#259 review: a driver Ctrl+click between an operator's Ctrl
	// down and up).
	a: Mp_App
	h: Host
	defer mp_teardown(&a, &h)
	if !mp_setup(t, &a, &h) { return }

	mp_key(t, &h, sdl.K_LCTRL, true) // the operator holds Ctrl
	mp_scoped_click(t, &h, 120, 80, {.Ctrl}) // a driver Ctrl+click on A
	testing.expect_value(t, host_pointer_modifiers(&h), Key_Mods{.Ctrl})
	mp_click(t, &h, 120, 200) // the operator's own click on B, Ctrl still down
	mp_key(t, &h, sdl.K_LCTRL, false)
	testing.expect_value(t, len(a.claims), 2)
	if len(a.claims) == 2 {
		testing.expect_value(t, a.claims[0].hit.target_id, MP_LABEL_A)
		testing.expect_value(t, a.claims[1].hit.target_id, MP_LABEL_B)
		testing.expect_value(t, a.claims[1].mods, Key_Mods{.Ctrl})
	}
	testing.expect(t, !h.text_edit.focused)
	testing.expect_value(t, len(a.selected), 2)

	// A scoped Shift click leaves nothing held: the next plain press edits,
	// and the scoped click adds to what is held rather than replacing it.
	mp_scoped_click(t, &h, 120, 80, {.Shift})
	testing.expect_value(t, host_pointer_modifiers(&h), Key_Mods{})
	mp_click(t, &h, 120, 200)
	testing.expect(t, h.text_edit.focused)
	mp_key(t, &h, sdl.K_LALT, true)
	mp_scoped_click(t, &h, 100, 340, {.Shift})
	mp_key(t, &h, sdl.K_LALT, false)
	press, _ := mp_last(&a, .Press)
	testing.expect_value(t, press.modifiers, Key_Mods{.Shift, .Alt})

	// Only the scoped mouse ID range carries modifiers.
	testing.expect_value(t, scoped_pointer_modifiers(0), Key_Mods{})
	testing.expect_value(t, scoped_pointer_modifiers(sdl.TOUCH_MOUSEID), Key_Mods{})
	testing.expect_value(t, scoped_pointer_modifiers(scoped_mods_mouse_id({.Ctrl, .GUI})), Key_Mods{.Ctrl, .GUI})
}
