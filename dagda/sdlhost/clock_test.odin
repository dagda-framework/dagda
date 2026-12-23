#+test
package sdlhost

import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

@(private = "file")
test_clock_op :: proc(h: ^Host, op: string, raw: string) -> (reply: string, applied: bool) {
	req, ok := driver.parse_request(raw)
	if !ok {
		return driver.reply_error("Invalid_Request"), false
	}
	defer driver.request_destroy(&req)
	return clock_driver_op(h, {}, req)
}

@(private = "file")
test_clock_dispatch_multi :: proc(srv: ^driver.Server, sess: ^Window_Session, line: string) -> string {
	prev_host := dispatch_host
	prev_cb := callback_host
	prev_wid := active_dispatch_window_id
	defer {
		dispatch_host = prev_host
		callback_host = prev_cb
		active_dispatch_window_id = prev_wid
		sess.routed_slot = nil
	}
	reply, _, _, _ := driver.server_dispatch_line_routed(srv, sess, multi_window_resolve, line)
	return reply
}

@(test)
test_clock_cli_flag :: proc(t: ^testing.T) {
	opts, ok := parse_cli_args({"--driven-clock", "--socket", "/tmp/a.sock"})
	testing.expect(t, ok)
	testing.expect(t, opts.driven_clock)

	_, bad_headless := parse_cli_args({"--driven-clock", "--snap", "out.png"})
	testing.expect(t, !bad_headless)
}

@(test)
test_clock_driven_now_advance_and_wall_time_guard :: proc(t: ^testing.T) {
	h: Host
	defer host_clock_destroy(&h.clock)

	// Wall-time mode: clock read works, mutations refused.
	host_clock_init(&h, false)
	r_now, applied := test_clock_op(&h, "clock", `{"op":"clock"}`)
	defer delete(r_now)
	testing.expect(t, !applied && strings.contains(r_now, `"ok":true`) && strings.contains(r_now, `"driven":false`))

	r_adv_err, _ := test_clock_op(&h, "clock-advance", `{"op":"clock-advance","ms":100}`)
	defer delete(r_adv_err)
	testing.expect(t, strings.contains(r_adv_err, `"Clock_Not_Driven"`))

	r_set_err, _ := test_clock_op(&h, "clock-settle", `{"op":"clock-settle"}`)
	defer delete(r_set_err)
	testing.expect(t, strings.contains(r_set_err, `"Clock_Not_Driven"`))

	// Driven mode: starts at 0, advances strictly on command, rejects invalid ms.
	host_clock_init(&h, true)
	testing.expect_value(t, host_clock_now(&h), u64(0))

	r_d0, _ := test_clock_op(&h, "clock", `{"op":"clock"}`)
	defer delete(r_d0)
	testing.expect(t, strings.contains(r_d0, `"driven":true`) && strings.contains(r_d0, `"now_ms":0`))

	r_neg, _ := test_clock_op(&h, "clock-advance", `{"op":"clock-advance","ms":-5}`)
	defer delete(r_neg)
	testing.expect(t, strings.contains(r_neg, `"Invalid_Ms"`))

	r_adv, _ := test_clock_op(&h, "clock-advance", `{"op":"clock-advance","ms":250}`)
	defer delete(r_adv)
	testing.expect(t, strings.contains(r_adv, `"ok":true`) && strings.contains(r_adv, `"now_ms":250`) && strings.contains(r_adv, `"advanced_ms":250`))
	testing.expect_value(t, host_clock_now(&h), u64(250))
}

@(test)
test_clock_app_timers_order_cancel_and_bounded_settle :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO}), "SDL_Init(VIDEO)") {
		return
	}
	defer sdl.Quit()

	Timer_State :: struct {
		log:         [dynamic]int,
		interval_ct: int,
		cancel_id:   Timer_Id,
		builds:      int,
		elements:    [1]dagda.Canvas_Element,
	}

	build_fn :: proc(ud: rawptr) -> dagda.Canvas {
		s := (^Timer_State)(ud)
		s.builds += 1
		s.elements = {{info = {id = 1, role = "timer.box"}, kind = .Label, text = "ok", bounds = {0, 0, 100, 30}}}
		return {size = {200, 80}, elements = s.elements[:]}
	}

	ts: Timer_State
	defer delete(ts.log)

	h: Host
	h.app = {title = "Clock Timers", width = 200, height = 80, user_data = &ts, canvas = build_fn}
	if !testing.expect(t, sdl.CreateWindowAndRenderer("Clock Timers", 200, 80, {}, &h.window, &h.renderer)) {
		return
	}
	host_init_window_resources(&h, true, false, true, string(sdl.GetCurrentVideoDriver()))
	defer host_destroy_window_resources(&h)
	testing.expect(t, host_rebuild_frame(&h))

	// Schedule:
	// - repeating interval every 50 ms (must fire during advance/settle, but NOT prevent settle)
	// - one-shot #2 at +200 ms (will be cancelled by one-shot #1)
	// - one-shot #1 at +100 ms (cancels #2 and schedules chained one-shot #3 at +150 ms -> t=250)
	_ = host_set_interval(&h, 50, proc(ud: rawptr, id: Timer_Id) -> bool {
		_ = id
		(^Timer_State)(ud).interval_ct += 1
		return false
	}, &ts)

	ts.cancel_id = host_set_timer(&h, 200, proc(ud: rawptr, id: Timer_Id) -> bool {
		_ = id
		append(&(^Timer_State)(ud).log, 999)
		return true
	}, &ts)

	_ = host_set_timer(&h, 100, proc(ud: rawptr, id: Timer_Id) -> bool {
		_ = id
		s := (^Timer_State)(ud)
		append(&s.log, int(host_now_ms()))
		_ = cancel_timer(s.cancel_id)
		_ = set_timer(150, proc(ud2: rawptr, id2: Timer_Id) -> bool {
			_ = id2
			append(&(^Timer_State)(ud2).log, int(host_now_ms()))
			return true
		}, s)
		return true
	}, &ts)

	builds_before := ts.builds
	r_settle, _ := test_clock_op(&h, "clock-settle", `{"op":"clock-settle"}`)
	defer delete(r_settle)
	testing.expect(t, strings.contains(r_settle, `"ok":true`))
	testing.expect(t, strings.contains(r_settle, `"settled":true`))
	testing.expect(t, strings.contains(r_settle, `"capped":false`))
	testing.expect_value(t, host_clock_now(&h), u64(250))
	testing.expect_value(t, len(ts.log), 2)
	if len(ts.log) == 2 {
		testing.expect_value(t, ts.log[0], 100)
		testing.expect_value(t, ts.log[1], 250)
	}
	testing.expect(t, ts.builds >= builds_before + 2)
	testing.expect(t, ts.interval_ct >= 1)
}

@(test)
test_clock_settle_caps_infinite_timer_chain :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO}), "SDL_Init(VIDEO)") {
		return
	}
	defer sdl.Quit()

	Loop_State :: struct {
		fires:    int,
		elements: [1]dagda.Canvas_Element,
	}
	build_fn :: proc(ud: rawptr) -> dagda.Canvas {
		s := (^Loop_State)(ud)
		s.elements = {{info = {id = 1, role = "loop.box"}, kind = .Label, text = "x", bounds = {0, 0, 80, 24}}}
		return {size = {160, 60}, elements = s.elements[:]}
	}
	resched :: proc(ud: rawptr, id: Timer_Id) -> bool {
		_ = id
		s := (^Loop_State)(ud)
		s.fires += 1
		_ = set_timer(10, resched, s)
		return false
	}

	ls: Loop_State
	h: Host
	h.app = {title = "Clock Cap", width = 160, height = 60, user_data = &ls, canvas = build_fn}
	if !testing.expect(t, sdl.CreateWindowAndRenderer("Clock Cap", 160, 60, {}, &h.window, &h.renderer)) {
		return
	}
	host_init_window_resources(&h, true, false, true, string(sdl.GetCurrentVideoDriver()))
	defer host_destroy_window_resources(&h)
	testing.expect(t, host_rebuild_frame(&h))

	_ = host_set_timer(&h, 10, resched, &ls)
	r, _ := test_clock_op(&h, "clock-settle", `{"op":"clock-settle","max_ms":100,"max_steps":50}`)
	defer delete(r)
	testing.expect(t, strings.contains(r, `"ok":true`))
	testing.expect(t, strings.contains(r, `"settled":false`))
	testing.expect(t, strings.contains(r, `"capped":true`))
	testing.expect_value(t, host_clock_now(&h), u64(100))
	testing.expect_value(t, ls.fires, 10)
}

@(test)
test_clock_driven_host_subsystems_and_multiwindow_isolation :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO}), "SDL_Init(VIDEO)") {
		return
	}
	defer sdl.Quit()

	MW_Clock :: struct {
		fired:    int,
		elements: [1]dagda.Canvas_Element,
		tooltips: [1]dagda.Tooltip,
	}
	build_fn :: proc(ud: rawptr) -> dagda.Canvas {
		d := (^MW_Clock)(ud)
		d.elements = {{info = {id = 1, role = "btn.tip"}, kind = .Button, text = "Tip", bounds = {10, 10, 80, 32}}}
		return {size = {200, 80}, elements = d.elements[:]}
	}

	sess: Window_Session
	sess.next_id = 1
	sess.running = true
	sess.opts.driven_clock = true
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

	d1 := MW_Clock{tooltips = {{id = 1, text = "Tip 1"}}}
	d2 := MW_Clock{tooltips = {{id = 1, text = "Tip 2"}}}
	id1, _, ok1 := open_window(&sess, {title = "C1", width = 200, height = 80, user_data = &d1, canvas = build_fn, tooltips = d1.tooltips[:]})
	id2, _, ok2 := open_window(&sess, {title = "C2", width = 200, height = 80, user_data = &d2, canvas = build_fn, tooltips = d2.tooltips[:]})
	testing.expect(t, ok1 && ok2 && id1 == 1 && id2 == 2)

	// Schedule one timer on each window at +200 ms.
	_ = host_set_timer(&sess.windows[0].host, 200, proc(ud: rawptr, id: Timer_Id) -> bool {
		_ = id
		(^MW_Clock)(ud).fired += 1
		return false
	}, &d1)
	_ = host_set_timer(&sess.windows[1].host, 200, proc(ud: rawptr, id: Timer_Id) -> bool {
		_ = id
		(^MW_Clock)(ud).fired += 1
		return false
	}, &d2)

	// Advance ONLY window 2 by 250 ms via addressed driver op.
	r_adv2 := test_clock_dispatch_multi(&sess.srv, &sess, `{"op":"clock-advance","window":2,"ms":250}`)
	defer delete(r_adv2)
	testing.expect(t, strings.contains(r_adv2, `"ok":true`) && strings.contains(r_adv2, `"now_ms":250`))
	testing.expect_value(t, d2.fired, 1)
	testing.expect_value(t, d1.fired, 0)
	testing.expect_value(t, host_clock_now(&sess.windows[0].host), u64(0))
	testing.expect_value(t, host_clock_now(&sess.windows[1].host), u64(250))

	// Caret blink on window 2 toggles strictly on driven clock advance.
	w2 := &sess.windows[1].host
	w2.text_edit.focused = true
	w2.caret_blink = {on_ms = 500, off_ms = 500, reset_ms = 250, unfocused = false, hidden = false}
	r_b1 := test_clock_dispatch_multi(&sess.srv, &sess, `{"op":"clock-advance","window":2,"ms":500}`)
	defer delete(r_b1)
	testing.expect(t, w2.caret_blink.hidden)
	r_b2 := test_clock_dispatch_multi(&sess.srv, &sess, `{"op":"clock-advance","window":2,"ms":500}`)
	defer delete(r_b2)
	testing.expect(t, !w2.caret_blink.hidden)
}

@(test)
test_clock_settle_interval_timestamps_match_advance :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO}), "SDL_Init(VIDEO)") {
		return
	}
	defer sdl.Quit()

	Rec :: struct {
		times:    [dynamic]u64,
		elements: [1]dagda.Canvas_Element,
	}
	build_fn :: proc(ud: rawptr) -> dagda.Canvas {
		r := (^Rec)(ud)
		r.elements = {{info = {id = 1, role = "rec.box"}, kind = .Label, text = "ok", bounds = {0, 0, 80, 24}}}
		return {size = {160, 60}, elements = r.elements[:]}
	}

	rec: Rec
	defer delete(rec.times)
	h: Host
	h.app = {title = "Interval Settle", width = 160, height = 60, user_data = &rec, canvas = build_fn}
	if !testing.expect(t, sdl.CreateWindowAndRenderer("Interval Settle", 160, 60, {}, &h.window, &h.renderer)) {
		return
	}
	host_init_window_resources(&h, true, false, true, string(sdl.GetCurrentVideoDriver()))
	defer host_destroy_window_resources(&h)
	testing.expect(t, host_rebuild_frame(&h))

	// 5ms interval + finite 20ms timer: settle must deliver 5, 10, 15, 20.
	_ = host_set_interval(&h, 5, proc(ud: rawptr, id: Timer_Id) -> bool {
		_ = id
		append(&(^Rec)(ud).times, host_now_ms())
		return false
	}, &rec)
	_ = host_set_timer(&h, 20, proc(ud: rawptr, id: Timer_Id) -> bool {
		_ = ud; _ = id
		return false
	}, &rec)

	r, _ := test_clock_op(&h, "clock-settle", `{"op":"clock-settle"}`)
	defer delete(r)
	testing.expect(t, strings.contains(r, `"settled":true`))
	testing.expect_value(t, host_clock_now(&h), u64(20))
	testing.expect_value(t, len(rec.times), 4)
	if len(rec.times) == 4 {
		testing.expect_value(t, rec.times[0], u64(5))
		testing.expect_value(t, rec.times[1], u64(10))
		testing.expect_value(t, rec.times[2], u64(15))
		testing.expect_value(t, rec.times[3], u64(20))
	}
}

@(test)
test_clock_settle_drains_request_rebuild_and_builder_timers :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO}), "SDL_Init(VIDEO)") {
		return
	}
	defer sdl.Quit()

	Stage :: struct {
		step:     int,
		handle:   Rebuild_Handle,
		label:    string,
		elements: [1]dagda.Canvas_Element,
	}
	build_fn :: proc(ud: rawptr) -> dagda.Canvas {
		s := (^Stage)(ud)
		if s.step == 1 {
			s.step = 2
			s.label = "stage-20"
			_ = set_timer(7, proc(ud2: rawptr, id: Timer_Id) -> bool {
				_ = id
				st := (^Stage)(ud2)
				st.step = 3
				_ = request_rebuild(st.handle)
				return false
			}, s)
		} else if s.step == 3 {
			s.step = 4
			s.label = "stage-27"
			_ = set_timer(13, proc(ud2: rawptr, id: Timer_Id) -> bool {
				_ = id
				st := (^Stage)(ud2)
				st.step = 5
				st.label = "stage-40"
				return true
			}, s)
		}
		s.elements = {{info = {id = 1, role = "stage.label"}, kind = .Label, text = s.label, bounds = {0, 0, 120, 24}}}
		return {size = {160, 60}, elements = s.elements[:]}
	}

	st := Stage{label = "stage-0"}
	h: Host
	h.app = {title = "Rebuild Settle", width = 160, height = 60, user_data = &st, canvas = build_fn}
	if !testing.expect(t, sdl.CreateWindowAndRenderer("Rebuild Settle", 160, 60, {}, &h.window, &h.renderer)) {
		return
	}
	host_init_window_resources(&h, true, false, true, string(sdl.GetCurrentVideoDriver()))
	defer host_destroy_window_resources(&h)
	h.rebuild, _ = rebuild_register()
	defer {
		rebuild_mark_closing(h.rebuild)
		rebuild_unregister(h.rebuild)
	}
	st.handle = h.rebuild
	testing.expect(t, host_rebuild_frame(&h))

	// Timer at t=20 calls public request_rebuild and returns false; builder arms +7 then +13 -> t=40.
	_ = host_set_timer(&h, 20, proc(ud: rawptr, id: Timer_Id) -> bool {
		_ = id
		s := (^Stage)(ud)
		s.step = 1
		_ = request_rebuild(s.handle)
		return false
	}, &st)

	r, _ := test_clock_op(&h, "clock-settle", `{"op":"clock-settle"}`)
	defer delete(r)
	testing.expect(t, strings.contains(r, `"settled":true`))
	testing.expect_value(t, host_clock_now(&h), u64(40))
	testing.expect_value(t, st.step, 5)
	el, found := dagda.find(h.frame, 1)
	testing.expect(t, found && el.text == "stage-40")
}

@(test)
test_clock_rejects_oversized_positive_and_negative_json_ms :: proc(t: ^testing.T) {
	h: Host
	defer host_clock_destroy(&h.clock)
	host_clock_init(&h, true)

	bad_reqs := [?]string{
		`{"op":"clock-advance","ms":18446744073709551616}`,
		`{"op":"clock-advance","ms":99999999999999999999}`,
		`{"op":"clock-advance","ms":-18446744073709551616}`,
		`{"op":"clock-advance","ms":-99999999999999999999}`,
		`{"op":"clock-advance","ms":3600001}`,
		`{"op":"clock-advance","ms":1.5}`,
		`{"op":"clock-advance","ms":[]}`,
		`{"op":"clock-advance","ms":{}}`,
		`{"op":"clock-settle","max_ms":18446744073709551616}`,
		`{"op":"clock-settle","max_ms":-1}`,
		`{"op":"clock-settle","max_ms":[]}`,
		`{"op":"clock-settle","max_ms":{}}`,
		`{"op":"clock-settle","max_ms":[1]}`,
		`{"op":"clock-settle","max_ms":{"v":1}}`,
	}
	for raw in bad_reqs {
		r, _ := test_clock_op(&h, "", raw)
		testing.expect(t, strings.contains(r, `"Invalid_Ms"`), raw)
		delete(r)
		testing.expect_value(t, host_clock_now(&h), u64(0))
	}
	bad_steps := [?]string{
		`{"op":"clock-settle","max_steps":[]}`,
		`{"op":"clock-settle","max_steps":{}}`,
		`{"op":"clock-settle","max_steps":[1]}`,
		`{"op":"clock-settle","max_steps":{"v":1}}`,
		`{"op":"clock-settle","max_steps":0}`,
	}
	for raw in bad_steps {
		r, _ := test_clock_op(&h, "", raw)
		testing.expect(t, strings.contains(r, `"Invalid_Steps"`), raw)
		delete(r)
		testing.expect_value(t, host_clock_now(&h), u64(0))
	}
	// Ordinary positive wire requests still succeed cleanly.
	r_ok, _ := test_clock_op(&h, "", `{"op":"clock-advance","ms":19}`)
	defer delete(r_ok)
	testing.expect(t, strings.contains(r_ok, `"ok":true`) && strings.contains(r_ok, `"now_ms":19`))
	testing.expect_value(t, host_clock_now(&h), u64(19))
}

@(test)
test_clock_timer_return_true_single_build_and_fresh_frame :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO}), "SDL_Init(VIDEO)") {
		return
	}
	defer sdl.Quit()

	S :: struct {
		builds:   int,
		text:     string,
		elements: [1]dagda.Canvas_Element,
	}
	build_fn :: proc(ud: rawptr) -> dagda.Canvas {
		s := (^S)(ud)
		s.builds += 1
		s.elements = {{info = {id = 1, role = "single.lbl"}, kind = .Label, text = s.text, bounds = {0, 0, 120, 24}}}
		return {size = {160, 60}, elements = s.elements[:]}
	}

	s := S{text = "before"}
	h: Host
	h.app = {title = "Single Build", width = 160, height = 60, user_data = &s, canvas = build_fn}
	if !testing.expect(t, sdl.CreateWindowAndRenderer("Single Build", 160, 60, {}, &h.window, &h.renderer)) {
		return
	}
	host_init_window_resources(&h, true, false, true, string(sdl.GetCurrentVideoDriver()))
	defer host_destroy_window_resources(&h)
	testing.expect(t, host_rebuild_frame(&h))

	srv: driver.Server
	testing.expect_value(t, clock_register_ops(&srv, &h), driver.Host_Op_Error.None)

	_ = host_set_timer(&h, 150, proc(ud: rawptr, id: Timer_Id) -> bool {
		_ = id
		(^S)(ud).text = "after"
		return true
	}, &s)

	builds_before := s.builds
	r_adv, applied := driver.server_dispatch_line(&srv, host_driver_frame(&h)^, nil, nil, {}, false, `{"op":"clock-advance","ms":150}`)
	defer delete(r_adv)
	testing.expect(t, strings.contains(r_adv, `"ok":true`) && strings.contains(r_adv, `"now_ms":150`))
	testing.expect(t, !applied, "clock-advance already rebuilt; must not trigger duplicate server rebuild")
	testing.expect_value(t, s.builds, builds_before + 1)

	// Immediate inspect on host_driver_frame sees the fresh rebuilt frame.
	r_insp, _ := driver.server_dispatch_line(&srv, host_driver_frame(&h)^, nil, nil, {}, false, `{"op":"inspect","role":"single.lbl"}`)
	defer delete(r_insp)
	testing.expect(t, strings.contains(r_insp, `"text":"after"`))
}

@(test)
test_clock_host_ops_registration_capacity :: proc(t: ^testing.T) {
	h: Host
	srv: driver.Server
	h.view_source = host_view_source(&h)
	testing.expect_value(t, driver.server_register_view(&srv, &h.view_source), driver.Host_Op_Error.None)
	testing.expect_value(t, file_dialog_register_ops(&srv, &h), driver.Host_Op_Error.None)
	testing.expect_value(t, host_register_cli_ops(&srv, &h), driver.Host_Op_Error.None)
	testing.expect_value(t, scroll_register_ops(&srv, &h), driver.Host_Op_Error.None)
	testing.expect_value(t, keymap_register_ops(&srv, &h), driver.Host_Op_Error.None)
	testing.expect_value(t, appearance_register_ops(&srv, &h), driver.Host_Op_Error.None)
	testing.expect_value(t, clock_register_ops(&srv, &h), driver.Host_Op_Error.None)
	testing.expect_value(t, host_register_windows_op(&srv, &h), driver.Host_Op_Error.None)
}

@(test)
test_clock_advance_5200_1ms_interval_no_dropped_or_misdated_callbacks :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO}), "SDL_Init(VIDEO)") {
		return
	}
	defer sdl.Quit()

	Tick_Check :: struct {
		count:    u64,
		misdated: int,
		elements: [1]dagda.Canvas_Element,
	}
	build_fn :: proc(ud: rawptr) -> dagda.Canvas {
		tc := (^Tick_Check)(ud)
		tc.elements = {{info = {id = 1, role = "tick.box"}, kind = .Label, text = "ok", bounds = {0, 0, 80, 24}}}
		return {size = {160, 60}, elements = tc.elements[:]}
	}

	tc: Tick_Check
	h: Host
	h.app = {title = "Long Advance", width = 160, height = 60, user_data = &tc, canvas = build_fn}
	if !testing.expect(t, sdl.CreateWindowAndRenderer("Long Advance", 160, 60, {}, &h.window, &h.renderer)) {
		return
	}
	host_init_window_resources(&h, true, false, true, string(sdl.GetCurrentVideoDriver()))
	defer host_destroy_window_resources(&h)
	testing.expect(t, host_rebuild_frame(&h))

	_ = host_set_interval(&h, 1, proc(ud: rawptr, id: Timer_Id) -> bool {
		_ = id
		s := (^Tick_Check)(ud)
		s.count += 1
		if host_now_ms() != s.count {
			s.misdated += 1
		}
		return false
	}, &tc)

	r, _ := test_clock_op(&h, "clock-advance", `{"op":"clock-advance","ms":5200}`)
	defer delete(r)
	testing.expect(t, strings.contains(r, `"ok":true`) && strings.contains(r, `"advanced_ms":5200`) && strings.contains(r, `"capped":false`))
	testing.expect_value(t, host_clock_now(&h), u64(5200))
	testing.expect_value(t, tc.count, u64(5200))
	testing.expect_value(t, tc.misdated, 0)
}

@(test)
test_clock_timer_bounds_and_alloc_failure :: proc(t: ^testing.T) {
	cb :: proc(ud: rawptr, id: Timer_Id) -> bool {
		_ = id
		if ud != nil {
			(^int)(ud)^ += 1
		}
		return false
	}

	// 1. Checked arithmetic: overflow returns 0 and leaves existing valid timers intact.
	h: Host
	host_clock_init(&h, true)
	defer host_clock_destroy(&h.clock)
	h.clock.now_ms = 5

	fired := 0
	valid_id := host_set_timer(&h, 10, cb, &fired)
	testing.expect(t, valid_id != 0)
	testing.expect_value(t, len(h.clock.timers), 1)

	bad_oneshot := host_set_timer(&h, max(u64), cb, &fired)
	testing.expect_value(t, bad_oneshot, Timer_Id(0))
	testing.expect_value(t, len(h.clock.timers), 1)
	testing.expect_value(t, h.clock.timers[0].id, valid_id)
	testing.expect_value(t, h.clock.timers[0].due_ms, u64(15))

	bad_interval := host_set_interval(&h, max(u64), cb, &fired)
	testing.expect_value(t, bad_interval, Timer_Id(0))
	testing.expect_value(t, len(h.clock.timers), 1)
	testing.expect_value(t, h.clock.timers[0].id, valid_id)

	// Exact final representable deadline (now + (max(u64) - now) == max(u64)) succeeds.
	max_id := host_set_timer(&h, max(u64) - 5, cb, &fired)
	testing.expect(t, max_id != 0)
	testing.expect_value(t, len(h.clock.timers), 2)
	testing.expect_value(t, h.clock.timers[1].due_ms, max(u64))

	// 2. Allocation failure under mem.nil_allocator() returns 0, does not stick
	//    the failed allocator onto an empty timer array, and retrying under the
	//    ordinary allocator on the same host succeeds.
	h_oom: Host
	host_clock_init(&h_oom, true)
	defer host_clock_destroy(&h_oom.clock)
	{
		context.allocator = mem.nil_allocator()
		testing.expect_value(t, host_set_timer(&h_oom, 10, cb, nil), Timer_Id(0))
		testing.expect_value(t, host_set_interval(&h_oom, 10, cb, nil), Timer_Id(0))
	}
	testing.expect_value(t, len(h_oom.clock.timers), 0)
	testing.expect_value(t, h_oom.clock.next_id, Timer_Id(0))
	retry_one := host_set_timer(&h_oom, 10, cb, nil)
	retry_rep := host_set_interval(&h_oom, 20, cb, nil)
	testing.expect(t, retry_one != 0 && retry_rep != 0)
	testing.expect_value(t, len(h_oom.clock.timers), 2)

	// 3. Repeating timer whose next deadline would overflow max(u64) retires instead of wrapping.
	h_wrap: Host
	host_clock_init(&h_wrap, true)
	defer host_clock_destroy(&h_wrap.clock)
	h_wrap.clock.now_ms = max(u64) - 5
	wrap_fires := 0
	rep_id := host_set_interval(&h_wrap, 5, cb, &wrap_fires)
	testing.expect(t, rep_id != 0)
	testing.expect_value(t, h_wrap.clock.timers[0].due_ms, max(u64))
	_, failed := host_clock_fire_timers(&h_wrap, max(u64))
	testing.expect(t, !failed)
	testing.expect_value(t, wrap_fires, 1)
	testing.expect_value(t, len(h_wrap.clock.timers), 0)
}

// A tick with timers registered but none due must not touch focus requests
// queued elsewhere (for example while a tray-hidden window skips rebuilds).
@(test)
test_clock_fire_timers_nothing_due_keeps_pending_focus_request :: proc(t: ^testing.T) {
	never :: proc(user_data: rawptr, id: Timer_Id) -> bool {
		(^bool)(user_data)^ = true
		return false
	}
	fired := false
	h: Host
	defer delete(h.clock.timers)
	append(&h.clock.timers, Host_Timer{id = 1, due_ms = 1000, cb = never, user_data = &fired})
	h.has_focus_request = true
	rebuilt, failed := host_clock_fire_timers(&h, 0)
	testing.expect(t, !rebuilt && !failed)
	testing.expect(t, !fired, "timer due at 1000 ms must not fire at 0 ms")
	testing.expect(t, h.has_focus_request, "a tick with nothing due must keep a pending focus request")
	testing.expect(t, !h.focus_restore_scope, "the focus scope must not be left open")
}
