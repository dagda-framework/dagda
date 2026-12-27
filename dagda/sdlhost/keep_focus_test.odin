#+test
package sdlhost

import "core:strings"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(private = "file")
KF_FIELD_1 :: dagda.Object_Id(1)
@(private = "file")
KF_FIELD_2 :: dagda.Object_Id(2)
@(private = "file")
KF_BTN     :: dagda.Object_Id(3)
@(private = "file")
KF_OUT_BTN :: dagda.Object_Id(4)

@(private = "file")
KF_BAR_Y :: f32(400)

@(private = "file")
KF_Comp_Event :: struct {
	id:        dagda.Object_Id,
	composing: bool,
}

@(private = "file")
Keep_Focus_App :: struct {
	text1:          string,
	text2:          string,
	commit_count:   int,
	last_commit_id: dagda.Object_Id,
	btn_activates:  int,
	last_origin:    Action_Origin,
	hook_calls:     int,
	last_hit:       Hover_Event,
	comp_events:    [dynamic]KF_Comp_Event,
	editable_ids:   [2]dagda.Object_Id,
	edge_zones:     [1]Edge_Zone,
	elements:       [5]dagda.Canvas_Element,
	include_shape:  bool,
}

@(private = "file")
kf_init :: proc(a: ^Keep_Focus_App, t1 := "abcd", t2 := "second") {
	a^ = {
		text1        = strings.clone(t1),
		text2        = strings.clone(t2),
		editable_ids = {KF_FIELD_1, KF_FIELD_2},
		edge_zones   = {{id = KF_FIELD_1, band = 8}},
	}
}

@(private = "file")
kf_destroy :: proc(a: ^Keep_Focus_App) {
	delete(a.text1)
	delete(a.text2)
	delete(a.comp_events)
	a^ = {}
}

@(private = "file")
kf_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^Keep_Focus_App)(user_data)
	a.elements = {
		{info = {id = KF_FIELD_1, role = "field.1"}, kind = .Label, text = a.text1, bounds = {x = 40, y = 40, width = 560, height = 80}},
		{info = {id = KF_FIELD_2, role = "field.2"}, kind = .Label, text = a.text2, bounds = {x = 40, y = 140, width = 560, height = 80}},
		{info = {id = KF_OUT_BTN, role = "btn.out"}, kind = .Button, text = "Out", bounds = {x = 40, y = 260, width = 120, height = 40}},
		// Status-bar region is y >= 400: empty space on left, actionable button on right.
		{info = {id = KF_BTN, role = "bar.btn"}, kind = .Button, text = "Bar", bounds = {x = 460, y = 416, width = 140, height = 44}},
		{info = {id = 5, role = "shape"}, kind = .Rectangle, bounds = {x = 200, y = 340, width = 140, height = 100}},
	}
	elements := a.elements[:4]
	if a.include_shape {
		elements = a.elements[:]
	}
	return {size = {width = 640, height = 480}, elements = elements}
}

@(private = "file")
kf_commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	a := (^Keep_Focus_App)(user_data)
	a.commit_count += 1
	a.last_commit_id = id
	switch id {
	case KF_FIELD_1:
		delete(a.text1)
		a.text1 = strings.clone(new_text)
		return true
	case KF_FIELD_2:
		delete(a.text2)
		a.text2 = strings.clone(new_text)
		return true
	}
	return false
}

@(private = "file")
kf_action :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	a := (^Keep_Focus_App)(user_data)
	if action == .Activate && (id == KF_BTN || id == KF_OUT_BTN) {
		a.btn_activates += 1
		a.last_origin = current_action_origin()
		return true
	}
	return false
}

@(private = "file")
kf_composition :: proc(user_data: rawptr, id: dagda.Object_Id, composing: bool) {
	a := (^Keep_Focus_App)(user_data)
	append(&a.comp_events, KF_Comp_Event{id = id, composing = composing})
}

@(private = "file")
kf_keep_focus :: proc(user_data: rawptr, hit: Hover_Event) -> bool {
	a := (^Keep_Focus_App)(user_data)
	a.hook_calls += 1
	a.last_hit = hit
	// App-owned region policy: keep text focus when pressing anywhere in the bottom bar (y >= 400).
	return hit.point.y >= KF_BAR_Y
}

@(private = "file")
kf_pointer :: proc(user_data: rawptr, ev: Pointer_Event) -> bool {
	_ = user_data
	_ = ev
	return false
}

@(private = "file")
kf_make_host :: proc(t: ^testing.T, h: ^Host, a: ^Keep_Focus_App, with_hook: bool) {
	h^ = Host{
		app = App{
			title                    = "Keep Focus Test",
			width                    = 640,
			height                   = 480,
			user_data                = a,
			canvas                   = kf_canvas,
			handle                   = kf_action,
			text_edit                = {enabled = true, on_commit = kf_commit},
			editable_text_targets    = a.editable_ids[:],
			on_composition           = kf_composition,
			keep_text_focus_on_press = with_hook ? kf_keep_focus : nil,
		},
		viewport = {width = 640, height = 480},
	}
	testing.expect(t, host_rebuild_frame(h))
}

@(private = "file")
kf_click :: proc(t: ^testing.T, h: ^Host, x, y: f32) {
	down: sdl.Event
	down.type = .MOUSE_BUTTON_DOWN
	down.button.button = sdl.BUTTON_LEFT
	down.button.x = x
	down.button.y = y
	testing.expect(t, host_dispatch_mouse_event(h, &down))

	up: sdl.Event
	up.type = .MOUSE_BUTTON_UP
	up.button.button = sdl.BUTTON_LEFT
	up.button.x = x
	up.button.y = y
	testing.expect(t, host_dispatch_mouse_event(h, &up))
}

@(private = "file")
kf_type :: proc(t: ^testing.T, h: ^Host, text: cstring) {
	ev: sdl.Event
	ev.type = .TEXT_INPUT
	ev.text.text = text
	testing.expect(t, host_dispatch_text_event(h, &ev))
}

@(private = "file")
kf_preedit :: proc(t: ^testing.T, h: ^Host, text: cstring, start: i32 = 0, length: i32 = 0) {
	ev: sdl.Event
	ev.type = .TEXT_EDITING
	ev.edit.text = text
	ev.edit.start = start
	ev.edit.length = length
	testing.expect(t, host_dispatch_text_event(h, &ev))
}

@(test)
test_keep_text_focus_nil_default_blurs :: proc(t: ^testing.T) {
	a: Keep_Focus_App
	kf_init(&a)
	defer kf_destroy(&a)
	h: Host
	kf_make_host(t, &h, &a, false)
	defer {
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}

	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, nil, h.frame, h.app.text_edit, KF_FIELD_1, h.app.editable_text_targets))
	testing.expect(t, h.text_edit.focused)

	// Nil hook: clicking empty space in the bar blurs the focused field.
	kf_click(t, &h, 100, 430)
	testing.expect(t, !h.text_edit.focused)
	kf_type(t, &h, "X")
	testing.expect_value(t, a.commit_count, 0)
	testing.expect_value(t, a.text1, "abcd")

	// Refocus, start IME preedit, click bar button -> blurs and ends composition; button activates once locally.
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, nil, h.frame, h.app.text_edit, KF_FIELD_1, h.app.editable_text_targets))
	kf_preedit(t, &h, "kanji", 0, 5)
	testing.expect_value(t, len(a.comp_events), 1)
	testing.expect(t, a.comp_events[0].composing)

	kf_click(t, &h, 500, 430)
	testing.expect(t, !h.text_edit.focused)
	testing.expect_value(t, a.btn_activates, 1)
	testing.expect_value(t, a.last_origin, Action_Origin.Local)
	testing.expect_value(t, len(a.comp_events), 2)
	testing.expect(t, !a.comp_events[1].composing)
}

@(test)
test_keep_text_focus_chrome_region_and_outside_blur :: proc(t: ^testing.T) {
	a: Keep_Focus_App
	kf_init(&a)
	defer kf_destroy(&a)
	h: Host
	kf_make_host(t, &h, &a, true)
	defer {
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}

	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, nil, h.frame, h.app.text_edit, KF_FIELD_1, h.app.editable_text_targets))
	dagda.set_caret(&h.text_edit.session, a.text1, 2, false) // ab|cd

	// Click empty space inside bar (y=430 >= 400): hook sees has_target=false and coords, returns true -> focus kept.
	kf_click(t, &h, 120, 430)
	testing.expect_value(t, a.hook_calls, 1)
	testing.expect(t, !a.last_hit.has_target)
	testing.expect_value(t, a.last_hit.point, dagda.Point{120, 430})
	testing.expect(t, h.text_edit.focused)
	testing.expect_value(t, h.text_edit.active_id, KF_FIELD_1)
	testing.expect_value(t, h.text_edit.session.caret, 2)
	testing.expect_value(t, h.text_edit.session.anchor, 2)

	// Typing X lands at byte 2 -> abXcd.
	kf_type(t, &h, "X")
	testing.expect_value(t, a.commit_count, 1)
	testing.expect_value(t, a.text1, "abXcd")

	// Click outside opted-in bar (y=350 < 400): hook returns false -> blurs.
	kf_click(t, &h, 300, 350)
	testing.expect_value(t, a.hook_calls, 2)
	testing.expect(t, !a.last_hit.has_target)
	testing.expect_value(t, a.last_hit.point, dagda.Point{300, 350})
	testing.expect(t, !h.text_edit.focused)

	// Clicking while no field is focused must not call keep_text_focus_on_press.
	kf_click(t, &h, 120, 430)
	testing.expect_value(t, a.hook_calls, 2)
}

@(test)
test_keep_text_focus_preserves_backward_selection_and_button_activates :: proc(t: ^testing.T) {
	a: Keep_Focus_App
	kf_init(&a)
	defer kf_destroy(&a)
	h: Host
	kf_make_host(t, &h, &a, true)
	defer {
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}

	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, nil, h.frame, h.app.text_edit, KF_FIELD_1, h.app.editable_text_targets))
	// Backward selection: anchor=3, caret=1 ("bc").
	dagda.set_caret(&h.text_edit.session, a.text1, 3, false)
	dagda.set_caret(&h.text_edit.session, a.text1, 1, true)
	testing.expect_value(t, h.text_edit.session.anchor, 3)
	testing.expect_value(t, h.text_edit.session.caret, 1)

	// Click actionable button in bar: hook sees has_target=true, target_id=KF_BTN -> returns true.
	// Button activates once locally, and backward selection survives intact.
	kf_click(t, &h, 500, 430)
	testing.expect_value(t, a.hook_calls, 1)
	testing.expect(t, a.last_hit.has_target)
	testing.expect_value(t, a.last_hit.target_id, KF_BTN)
	testing.expect_value(t, a.btn_activates, 1)
	testing.expect_value(t, a.last_origin, Action_Origin.Local)
	testing.expect(t, h.text_edit.focused)
	testing.expect_value(t, h.text_edit.active_id, KF_FIELD_1)
	testing.expect_value(t, h.text_edit.session.anchor, 3)
	testing.expect_value(t, h.text_edit.session.caret, 1)

	// Shift+Left extends backward selection from caret=1 to caret=0, keeping anchor=3.
	ev: sdl.Event
	ev.type = .KEY_DOWN
	ev.key.key = sdl.K_LEFT
	ev.key.mod = sdl.KMOD_LSHIFT
	_, _, _ = host_dispatch_key_event(&h, &ev)
	testing.expect_value(t, h.text_edit.session.anchor, 3)
	testing.expect_value(t, h.text_edit.session.caret, 0)
}

@(test)
test_keep_text_focus_preserves_active_ime_preedit :: proc(t: ^testing.T) {
	a: Keep_Focus_App
	kf_init(&a)
	defer kf_destroy(&a)
	h: Host
	kf_make_host(t, &h, &a, true)
	defer {
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}

	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, nil, h.frame, h.app.text_edit, KF_FIELD_1, h.app.editable_text_targets))
	// Backward selection over "bc" (anchor=3, caret=1).
	dagda.set_caret(&h.text_edit.session, a.text1, 3, false)
	dagda.set_caret(&h.text_edit.session, a.text1, 1, true)

	// Start preedit -> 1 start callback, 0 ends, 0 commits.
	kf_preedit(t, &h, "kanji", 0, 5)
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	testing.expect_value(t, len(a.comp_events), 1)
	testing.expect(t, a.comp_events[0].composing)
	testing.expect_value(t, a.commit_count, 0)

	// Press and release on bar's empty space and on bar's button.
	kf_click(t, &h, 120, 430)
	kf_click(t, &h, 500, 430)
	testing.expect_value(t, a.btn_activates, 1)
	testing.expect_value(t, a.last_origin, Action_Origin.Local)
	// Composition survived without any blur/end/restart or premature commit.
	testing.expect(t, h.text_edit.focused)
	testing.expect_value(t, h.text_edit.active_id, KF_FIELD_1)
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	testing.expect_value(t, h.text_edit.session.preedit, "kanji")
	testing.expect_value(t, h.text_edit.session.anchor, 3)
	testing.expect_value(t, h.text_edit.session.caret, 1)
	testing.expect_value(t, len(a.comp_events), 1)
	testing.expect_value(t, a.commit_count, 0)

	// Final TEXT_INPUT commits once replacing "bc" with "漢" and ends composition once.
	kf_type(t, &h, "漢")
	testing.expect_value(t, a.commit_count, 1)
	testing.expect_value(t, a.text1, "a漢d")
	testing.expect(t, !dagda.is_composing(&h.text_edit.session))
	testing.expect_value(t, len(a.comp_events), 2)
	testing.expect(t, !a.comp_events[1].composing)
}

@(test)
test_keep_text_focus_precedence_and_field_switch :: proc(t: ^testing.T) {
	a: Keep_Focus_App
	kf_init(&a)
	defer kf_destroy(&a)
	h: Host
	kf_make_host(t, &h, &a, true)
	defer {
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}

	// 1. Pressing another editable field follows existing field-switch rules and does not call hook.
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, nil, h.frame, h.app.text_edit, KF_FIELD_1, h.app.editable_text_targets))
	kf_click(t, &h, 100, 170) // KF_FIELD_2
	testing.expect_value(t, a.hook_calls, 0)
	testing.expect(t, h.text_edit.focused)
	testing.expect_value(t, h.text_edit.active_id, KF_FIELD_2)
	kf_type(t, &h, "!")
	testing.expect_value(t, a.text2, "second!")

	// 2. While composing on field 2, clicking field 1 keeps focus/preedit on field 2 (existing IME rule) without calling hook.
	kf_preedit(t, &h, "pre", 0, 3)
	kf_click(t, &h, 100, 70) // KF_FIELD_1
	testing.expect_value(t, a.hook_calls, 0)
	testing.expect(t, h.text_edit.focused)
	testing.expect_value(t, h.text_edit.active_id, KF_FIELD_2)
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	_ = dagda.cancel_composition(&h.text_edit.session)

	// 3. Captured edge gesture on field 1 border (region != .Interior) does not call hook.
	h.app.on_pointer = kf_pointer
	h.app.edge_zones = a.edge_zones[:]
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, nil, h.frame, h.app.text_edit, KF_FIELD_1, h.app.editable_text_targets))
	kf_click(t, &h, 42, 42) // inside 8px border band of KF_FIELD_1
	testing.expect_value(t, a.hook_calls, 0)
	testing.expect(t, h.text_edit.focused)

	// 4. Open menu popup retains precedence: clicking anywhere closes/routes through menu without calling hook.
	items := [1]Menu_Item{{info = {id = 99, role = "menu.item"}, text = "Item", enabled = true}}
	menus := [1]Menu{{text = "File", items = items[:]}}
	h.app.menus = menus[:]
	testing.expect(t, host_rebuild_frame(&h))
	h.menu.kind = .Menu_Bar
	h.menu.menu_index = 0
	testing.expect(t, menu_is_open(&h.menu))
	kf_click(t, &h, 120, 430) // inside bar, but menu popup is open!
	testing.expect_value(t, a.hook_calls, 0)
	testing.expect(t, !menu_is_open(&h.menu))
}

@(test)
test_shape_edges_apply_text_focus_policy :: proc(t: ^testing.T) {
	for with_hook in ([?]bool{false, true}) {
		a: Keep_Focus_App
		kf_init(&a)
		a.include_shape = true
		defer kf_destroy(&a)
		h: Host
		kf_make_host(t, &h, &a, with_hook)
		defer {
			text_edit_destroy(&h.text_edit)
			dagda.frame_destroy(&h.driver_frame)
			dagda.frame_destroy(&h.frame)
		}
		a.edge_zones[0] = {id=5, band=8, handle_size=8}
		h.app.edge_zones = a.edge_zones[:]
		h.app.on_pointer = kf_pointer
		for press, i in ([?]struct {x, y: f32, region: Edge_Region}{{222,342,.Border}, {338,438,.SE}}) {
			testing.expect(t, text_edit_focus_id(&h.text_edit, nil, nil, h.frame, h.app.text_edit, KF_FIELD_1, h.app.editable_text_targets))
			kf_click(t, &h, press.x, press.y)
			kept := with_hook && press.y >= KF_BAR_Y
			testing.expect_value(t, h.text_edit.focused, kept)
			if with_hook {
				testing.expect_value(t, a.hook_calls, i+1)
				testing.expect_value(t, a.last_hit.region, press.region)
				testing.expect_value(t, a.last_hit.target_id, dagda.Object_Id(5))
			}
			kf_type(t, &h, "X")
			testing.expect_value(t, a.commit_count, kept ? 1 : 0)
		}
	}
}
