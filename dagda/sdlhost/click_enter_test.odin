#+test
package sdlhost

import "core:sync"
import "core:testing"
import "core:thread"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(test)
test_key_enter_ordinal_and_keypad_enter :: proc(t: ^testing.T) {
	testing.expect_value(t, int(Key.Delete), 10)
	testing.expect_value(t, int(Key.Enter), 11)

	Rec :: struct {
		calls:  int,
		key:    Key,
		mods:   Key_Mods,
		repeat: bool,
	}
	rec: Rec
	h: Host
	h.app.user_data = &rec
	h.app.on_key = proc(data: rawptr, key: Key, mods: Key_Mods, repeat: bool) -> bool {
		r := (^Rec)(data)
		r^ = {r.calls + 1, key, mods, repeat}
		return true
	}

	ev: sdl.Event
	ev.type = .KEY_DOWN
	ev.key.key = sdl.K_RETURN
	ev.key.mod = sdl.KMOD_LSHIFT
	ev.key.repeat = false
	rebuild, _, _ := host_dispatch_key_event(&h, &ev)
	testing.expect(t, rebuild)
	testing.expect_value(t, rec, Rec{1, .Enter, {.Shift}, false})

	ev.key.key = sdl.K_KP_ENTER
	ev.key.mod = sdl.KMOD_LCTRL
	ev.key.repeat = true
	rebuild, _, _ = host_dispatch_key_event(&h, &ev)
	testing.expect(t, rebuild)
	testing.expect_value(t, rec, Rec{2, .Enter, {.Ctrl}, true})

	ev.type = .KEY_UP
	ev.key.key = sdl.K_RETURN
	rebuild, _, _ = host_dispatch_key_event(&h, &ev)
	testing.expect(t, !rebuild)
	testing.expect_value(t, rec.calls, 2)
}

@(test)
test_enter_precedence_menu_field_ime_button :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		testing.expect(t, false, "SDL_Init failed")
		return
	}
	defer sdl.Quit()

	SINGLE_ID :: dagda.Object_Id(101)
	MULTI_ID :: dagda.Object_Id(102)
	BTN_ID :: dagda.Object_Id(103)
	TILE_ID :: dagda.Object_Id(104)
	MENU_ACT_ID :: dagda.Object_Id(105)

	State :: struct {
		single_text:    string,
		single_buf:     [64]u8,
		multi_text:     string,
		multi_buf:      [128]u8,
		elements:       [4]dagda.Canvas_Element,
		editable:       [2]dagda.Object_Id,
		multiline:      [1]dagda.Object_Id,
		menu_items:     [1]Menu_Item,
		menus:          [1]Menu,
		enter_calls:    int,
		btn_calls:      int,
		menu_calls:     int,
		decline_button: bool,
	}

	st := State{
		single_text = "Title",
		multi_text  = "Line1",
		editable    = {SINGLE_ID, MULTI_ID},
		multiline   = {MULTI_ID},
		menu_items  = {{{id = MENU_ACT_ID, role = "file.open"}, "Open", true}},
	}
	st.menus = {{"File", st.menu_items[:]}}

	h: Host
	h.viewport = {640, 400}
	h.app = App{
		title                  = "enter-precedence",
		width                  = 640,
		height                 = 400,
		user_data              = &st,
		canvas                 = proc(data: rawptr) -> dagda.Canvas {
			s := (^State)(data)
			s.elements = {
				{info = {id = SINGLE_ID, role = "field.single"}, kind = .Label, text = s.single_text, bounds = {20, 40, 200, 32}},
				{info = {id = MULTI_ID, role = "field.multi"}, kind = .Label, text = s.multi_text, bounds = {20, 90, 200, 80}},
				{info = {id = BTN_ID, role = "action.btn"}, kind = .Button, text = "Run", bounds = {20, 190, 120, 36}},
				{info = {id = TILE_ID, role = "tile.a"}, kind = .Rectangle, text = "A", bounds = {260, 40, 140, 100}},
			}
			return {size = {640, 400}, elements = s.elements[:]}
		},
		handle                 = proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
			s := (^State)(data)
			if action != .Activate { return false }
			if id == MENU_ACT_ID {
				s.menu_calls += 1
				return true
			}
			if id == BTN_ID {
				s.btn_calls += 1
				return !s.decline_button
			}
			return false
		},
		text_edit              = {
			enabled = true,
			on_commit = proc(data: rawptr, id: dagda.Object_Id, proposed: string) -> bool {
				s := (^State)(data)
				if id == SINGLE_ID && len(proposed) <= len(s.single_buf) {
					copy(s.single_buf[:], proposed)
					s.single_text = string(s.single_buf[:len(proposed)])
					return true
				}
				if id == MULTI_ID && len(proposed) <= len(s.multi_buf) {
					copy(s.multi_buf[:], proposed)
					s.multi_text = string(s.multi_buf[:len(proposed)])
					return true
				}
				return false
			},
		},
		editable_text_targets  = st.editable[:],
		multiline_text_targets = st.multiline[:],
		menus                  = st.menus[:],
		on_key                 = proc(data: rawptr, key: Key, mods: Key_Mods, repeat: bool) -> bool {
			if key == .Enter {
				(^State)(data).enter_calls += 1
				return true
			}
			return false
		},
	}
	if !font_init(&h.font) {
		testing.expect(t, false, "font_init failed")
		return
	}
	defer {
		text_edit_destroy(&h.text_edit)
		delete(h.driver_menu_checks)
		delete(h.driver_menu_tree)
		delete(h.menu_walk_levels)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		font_destroy(&h.font)
	}
	testing.expect(t, host_rebuild_frame(&h))

	send_key :: proc(h: ^Host, k: sdl.Keycode, repeat := false) -> bool {
		ev: sdl.Event
		ev.type = .KEY_DOWN
		ev.key.key = k
		ev.key.repeat = repeat
		rebuild, has_pe, pe := host_dispatch_key_event(h, &ev)
		if has_pe {
			delete(pe.text)
		}
		if rebuild {
			_ = host_rebuild_frame(h)
		}
		return rebuild
	}

	// 1. No menu, field, or button focused: Return and KP_ENTER reach on_key.
	testing.expect(t, send_key(&h, sdl.K_RETURN))
	testing.expect_value(t, st.enter_calls, 1)
	testing.expect(t, send_key(&h, sdl.K_KP_ENTER))
	testing.expect_value(t, st.enter_calls, 2)

	// 2. Open menu consumes Return and KP_ENTER.
	menu_open_bar(&h, 0, true)
	_ = send_key(&h, sdl.K_RETURN)
	testing.expect_value(t, st.menu_calls, 1)
	testing.expect_value(t, st.enter_calls, 2)
	menu_open_bar(&h, 0, true)
	_ = send_key(&h, sdl.K_KP_ENTER)
	testing.expect_value(t, st.menu_calls, 2)
	testing.expect_value(t, st.enter_calls, 2)

	// 3. Focused single-line text field consumes Return and KP_ENTER.
	_ = text_edit_focus_id(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, SINGLE_ID, h.app.editable_text_targets, h.app.multiline_text_targets)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == SINGLE_ID)
	_ = send_key(&h, sdl.K_RETURN)
	_ = send_key(&h, sdl.K_KP_ENTER)
	testing.expect_value(t, st.enter_calls, 2)

	// 4. Active IME composition consumes Return and KP_ENTER.
	_ = dagda.begin_composition(&h.text_edit.session, "kanji", 0, 5)
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	_ = send_key(&h, sdl.K_RETURN)
	_ = send_key(&h, sdl.K_KP_ENTER)
	testing.expect_value(t, st.enter_calls, 2)
	_ = dagda.cancel_composition(&h.text_edit.session)

	// 5. Focused multiline field inserts newline on Return and KP_ENTER without calling on_key.
	_ = text_edit_focus_id(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, MULTI_ID, h.app.editable_text_targets, h.app.multiline_text_targets)
	_ = send_key(&h, sdl.K_RETURN)
	testing.expect_value(t, st.multi_text, "Line1\n")
	testing.expect_value(t, st.enter_calls, 2)
	_ = send_key(&h, sdl.K_KP_ENTER)
	testing.expect_value(t, st.multi_text, "Line1\n\n")
	testing.expect_value(t, st.enter_calls, 2)
	_ = text_edit_blur(&h.text_edit, h.ime_window)

	// 6. Focused Button owns Return and KP_ENTER (activation, repeat, and declined activation).
	h.focus.has_focus = true
	h.focus.focused_id = BTN_ID
	_ = send_key(&h, sdl.K_RETURN)
	testing.expect_value(t, st.btn_calls, 1)
	testing.expect_value(t, st.enter_calls, 2)
	_ = send_key(&h, sdl.K_KP_ENTER)
	testing.expect_value(t, st.btn_calls, 2)
	testing.expect_value(t, st.enter_calls, 2)
	// Repeat Enter on focused button must not leak to on_key.
	_ = send_key(&h, sdl.K_RETURN, true)
	testing.expect_value(t, st.btn_calls, 2)
	testing.expect_value(t, st.enter_calls, 2)
	// Declined button activation must not leak to on_key.
	st.decline_button = true
	_ = send_key(&h, sdl.K_RETURN)
	testing.expect_value(t, st.btn_calls, 3)
	testing.expect_value(t, st.enter_calls, 2)

	// Clearing button focus restores Enter delivery to on_key.
	_ = focus_clear(&h.focus)
	testing.expect(t, send_key(&h, sdl.K_KP_ENTER))
	testing.expect_value(t, st.enter_calls, 3)
}

@(test)
test_pointer_click_count_single_double_drag_and_thread_isolation :: proc(t: ^testing.T) {
	// Outside on_pointer, current_pointer_clicks() is always 0.
	testing.expect_value(t, current_pointer_clicks(), u8(0))

	TILE_A :: dagda.Object_Id(10)
	elems := [1]dagda.Canvas_Element{
		{info = {id = TILE_A, role = "tile.a"}, kind = .Rectangle, text = "A", bounds = {20, 20, 120, 80}},
	}
	frame, ok := dagda.resolve_canvas({size = {320, 200}, elements = elems[:]}, {320, 200})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)

	Sample :: struct {
		phase:  Pointer_Phase,
		clicks: u8,
		target: dagda.Object_Id,
	}
	Rec :: struct {
		samples:           [16]Sample,
		count:             int,
		selected:          dagda.Object_Id,
		opened_count:      int,
		other_thread_seen: u8,
		check_thread:      bool,
	}
	rec: Rec
	handler :: proc(data: rawptr, ev: Pointer_Event) -> bool {
		r := (^Rec)(data)
		c := current_pointer_clicks()
		if r.count < len(r.samples) {
			r.samples[r.count] = {ev.phase, c, ev.target_id}
			r.count += 1
		}
		if r.check_thread && ev.phase == .Press {
			r.check_thread = false
			th := thread.create_and_start_with_poly_data(r, proc(rr: ^Rec) {
				rr.other_thread_seen = current_pointer_clicks()
			})
			thread.join(th)
			thread.destroy(th)
		}
		if ev.phase == .Press && ev.has_target {
			r.selected = ev.target_id
			if c == 2 {
				r.opened_count += 1
			}
		}
		return true
	}

	p: Pointer_State
	mk_btn :: proc(down: bool, x, y: f32, clicks: u8) -> sdl.Event {
		ev: sdl.Event
		ev.type = down ? .MOUSE_BUTTON_DOWN : .MOUSE_BUTTON_UP
		ev.button.button = sdl.BUTTON_LEFT
		ev.button.down = down
		ev.button.x = x
		ev.button.y = y
		ev.button.clicks = clicks
		return ev
	}

	// 1. Zero-initialized clicks normalizes to 1 on .Press; .Release reports 0.
	d0 := mk_btn(true, 50, 50, 0)
	u0 := mk_btn(false, 50, 50, 0)
	_ = pointer_handle_event(&p, frame, &d0, handler, &rec)
	_ = pointer_handle_event(&p, frame, &u0, handler, &rec)
	testing.expect_value(t, rec.samples[0], Sample{.Press, 1, TILE_A})
	testing.expect_value(t, rec.samples[1], Sample{.Release, 0, TILE_A})
	testing.expect_value(t, rec.opened_count, 0)
	testing.expect_value(t, current_pointer_clicks(), u8(0))

	// 2. Native double-click sequence: clicks=1 down/up then clicks=2 down/up -> opens once.
	rec.check_thread = true
	d1 := mk_btn(true, 50, 50, 1)
	u1 := mk_btn(false, 50, 50, 1)
	d2 := mk_btn(true, 50, 50, 2)
	u2 := mk_btn(false, 50, 50, 2)
	_ = pointer_handle_event(&p, frame, &d1, handler, &rec)
	_ = pointer_handle_event(&p, frame, &u1, handler, &rec)
	_ = pointer_handle_event(&p, frame, &d2, handler, &rec)
	_ = pointer_handle_event(&p, frame, &u2, handler, &rec)
	testing.expect_value(t, rec.samples[2], Sample{.Press, 1, TILE_A})
	testing.expect_value(t, rec.samples[3], Sample{.Release, 0, TILE_A})
	testing.expect_value(t, rec.samples[4], Sample{.Press, 2, TILE_A})
	testing.expect_value(t, rec.samples[5], Sample{.Release, 0, TILE_A})
	testing.expect_value(t, rec.opened_count, 1)
	testing.expect_value(t, rec.other_thread_seen, u8(0))

	// 3. Drag sequence: Press(1), Move(0), Release(0) -> never opens.
	m1: sdl.Event
	m1.type = .MOUSE_MOTION
	m1.motion.x = 70
	m1.motion.y = 60
	u_drag := mk_btn(false, 70, 60, 1)
	_ = pointer_handle_event(&p, frame, &d1, handler, &rec)
	_ = pointer_handle_event(&p, frame, &m1, handler, &rec)
	_ = pointer_handle_event(&p, frame, &u_drag, handler, &rec)
	testing.expect_value(t, rec.samples[6], Sample{.Press, 1, TILE_A})
	testing.expect_value(t, rec.samples[7], Sample{.Move, 0, TILE_A})
	testing.expect_value(t, rec.samples[8], Sample{.Release, 0, TILE_A})
	testing.expect_value(t, rec.opened_count, 1)

	// 4. Triple-click passes through clicks=3, and Escape cancel reports 0.
	d3 := mk_btn(true, 50, 50, 3)
	esc: sdl.Event
	esc.type = .KEY_DOWN
	esc.key.key = sdl.K_ESCAPE
	_ = pointer_handle_event(&p, frame, &d3, handler, &rec)
	_ = pointer_handle_event(&p, frame, &esc, handler, &rec)
	testing.expect_value(t, rec.samples[9], Sample{.Press, 3, TILE_A})
	testing.expect_value(t, rec.samples[10], Sample{.Cancel, 0, TILE_A})
	testing.expect_value(t, current_pointer_clicks(), u8(0))
}
