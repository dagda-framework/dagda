#+test
package sdlhost

import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:unicode/utf8"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

@(private = "file")
diag_op :: proc(h: ^Host, raw: string) -> (reply: string, applied: bool) {
	req, ok := driver.parse_request(raw)
	if !ok {
		return driver.reply_error("Invalid_Request"), false
	}
	defer driver.request_destroy(&req)
	switch req.op {
	case "logs":       return host_driver_logs_op(h, {}, req)
	case "perf":       return host_driver_perf_op(h, {}, req)
	case "prefer":     return host_driver_prefer_op(h, {}, req)
	case "appearance": return host_driver_appearance_op(h, {}, req)
	}
	return driver.reply_error("Unknown_Operation"), false
}

@(private = "file")
diag_dispatch_multi :: proc(srv: ^driver.Server, sess: ^Window_Session, line: string) -> string {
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
test_logs_bounded_ring_cursor_level_and_logger :: proc(t: ^testing.T) {
	buf: Log_Buffer
	log_buffer_init(&buf)
	defer log_buffer_destroy(&buf)

	h: Host
	h.logs = &buf

	forwarded := 0
	fwd_logger := log.Logger{
		procedure = proc(data: rawptr, level: log.Level, text: string, options: log.Options, location := #caller_location) {
			_ = level; _ = text; _ = options; _ = location
			(^int)(data)^ += 1
		},
		data         = &forwarded,
		lowest_level = .Warning, // must NOT receive Debug/Info lines
	}

	ld: Host_Logger_Data
	prev_logger := context.logger
	context.logger = host_logger_wrap(&ld, &buf, fwd_logger)
	defer context.logger = prev_logger

	log.debug("dbg line")
	log.info("info line")
	log.warn("warn line")
	log.error("err line")
	testing.expect_value(t, forwarded, 2) // Warning + Error only!

	// Multi-byte UTF-8 line exceeding LOG_ENTRY_MAX_BYTES truncates on a valid codepoint boundary.
	long_utf8 := strings.repeat("日本語", 400) // 3600 bytes (> 1024)
	defer delete(long_utf8)
	log.info(long_utf8)
	last_idx := (buf.head + buf.count - 1) % len(buf.entries)
	trunc_str := string(buf.entries[last_idx].msg_buf[:buf.entries[last_idx].msg_len])
	testing.expect(t, len(trunc_str) <= LOG_ENTRY_MAX_BYTES && len(trunc_str) > 0)
	testing.expect(t, utf8.valid_string(trunc_str))

	// Full read from cursor 0.
	r1, _ := diag_op(&h, `{"op":"logs"}`)
	defer delete(r1)
	testing.expect(t, strings.contains(r1, `"ok":true`))
	testing.expect(t, strings.contains(r1, `"cursor":5`))
	testing.expect(t, strings.contains(r1, `"dbg line"`) && strings.contains(r1, `"err line"`))
	testing.expect(t, strings.contains(r1, `"truncated":false`))

	// Incremental read from cursor 5 returns 0 new entries.
	r2, _ := diag_op(&h, `{"op":"logs","cursor":5}`)
	defer delete(r2)
	testing.expect(t, strings.contains(r2, `"entries":[]`) && strings.contains(r2, `"cursor":5`))

	// New log appears only after cursor 5.
	log.info("after cursor")
	r3, _ := diag_op(&h, `{"op":"logs","cursor":5}`)
	defer delete(r3)
	testing.expect(t, strings.contains(r3, `"after cursor"`) && !strings.contains(r3, `"info line"`))
	testing.expect(t, strings.contains(r3, `"cursor":6`))

	// Level filtering.
	r_warn, _ := diag_op(&h, `{"op":"logs","level":"warning"}`)
	defer delete(r_warn)
	testing.expect(t, strings.contains(r_warn, `"warn line"`) && strings.contains(r_warn, `"err line"`))
	testing.expect(t, !strings.contains(r_warn, `"dbg line"`) && !strings.contains(r_warn, `"info line"`))

	// Invalid parameters rejected.
	r_bad_cur, _ := diag_op(&h, `{"op":"logs","cursor":-1}`)
	defer delete(r_bad_cur)
	testing.expect(t, strings.contains(r_bad_cur, `"Invalid_Cursor"`))
	r_bad_lvl, _ := diag_op(&h, `{"op":"logs","level":"bogus"}`)
	defer delete(r_bad_lvl)
	testing.expect(t, strings.contains(r_bad_lvl, `"Invalid_Level"`))
	r_bad_lim, _ := diag_op(&h, `{"op":"logs","limit":0}`)
	defer delete(r_bad_lim)
	testing.expect(t, strings.contains(r_bad_lim, `"Invalid_Limit"`))

	// Overflow past LOG_BUFFER_CAPACITY stays bounded and sets dropped + truncated.
	for i in 0 ..< LOG_BUFFER_CAPACITY + 20 {
		log.infof("burst %d", i)
	}
	testing.expect_value(t, buf.count, LOG_BUFFER_CAPACITY)
	testing.expect(t, buf.dropped >= 20)
	r_trunc, _ := diag_op(&h, `{"op":"logs","cursor":1,"limit":5}`)
	defer delete(r_trunc)
	testing.expect(t, strings.contains(r_trunc, `"truncated":true`))
}

@(test)
test_perf_phases_changed_elements_and_history_cap :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO}), "SDL_Init(VIDEO)") {
		return
	}
	defer sdl.Quit()

	P_State :: struct {
		count:    int,
		buf:      [32]u8,
		elements: [2]dagda.Canvas_Element,
	}
	build_fn :: proc(ud: rawptr) -> dagda.Canvas {
		s := (^P_State)(ud)
		txt := fmt.bprintf(s.buf[:], "%d", s.count)
		s.elements = {
			{info = {id = 1, role = "perf.val"}, kind = .Label, text = txt, bounds = {}},
			{info = {id = 2, role = "perf.btn"}, kind = .Button, text = "Inc", bounds = {}},
		}
		canvas := dagda.Canvas{size = {200, 100}, elements = s.elements[:]}
		items := [?]dagda.Layout_Node{
			dagda.layout_element(0, width = dagda.layout_percent(100)),
			dagda.layout_element(1, width = dagda.layout_percent(100)),
		}
		root := dagda.layout_column(items[:], gap = 8)
		_ = layout_canvas(&canvas, root)
		return canvas
	}

	ps: P_State
	h: Host
	h.app = {title = "Perf Test", width = 200, height = 100, user_data = &ps, canvas = build_fn}
	if !testing.expect(t, sdl.CreateWindowAndRenderer("Perf Test", 200, 100, {}, &h.window, &h.renderer)) {
		return
	}
	host_init_window_resources(&h, true, false, false, string(sdl.GetCurrentVideoDriver()))
	defer host_destroy_window_resources(&h)
	h.perf.enabled = true

	// Frame 1: both elements added.
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_present(&h))
	r1, _ := diag_op(&h, `{"op":"perf"}`)
	defer delete(r1)
	testing.expect(t, strings.contains(r1, `"ok":true`) && strings.contains(r1, `"frame_count":1`))
	testing.expect(t, strings.contains(r1, `"paint_only":false`))
	testing.expect(t, strings.contains(r1, `"changed_total":2`) && strings.contains(r1, `"reason":"added"`))
	testing.expect(t, strings.contains(r1, `"build_us":`) && strings.contains(r1, `"layout_us":`) && strings.contains(r1, `"resolve_us":`) && strings.contains(r1, `"draw_us":`) && strings.contains(r1, `"present_us":`))

	// Frame 2: only element 1's text changed.
	ps.count = 1
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_present(&h))
	r2, _ := diag_op(&h, `{"op":"perf","limit":2}`)
	defer delete(r2)
	testing.expect(t, strings.contains(r2, `"frame_count":2`))
	testing.expect(t, strings.contains(r2, `"changed_total":1`))
	testing.expect(t, strings.contains(r2, `"role":"perf.val","reason":"text"`))

	// Frame 3: paint-only frame (present without rebuild).
	testing.expect(t, host_present(&h))
	r3, _ := diag_op(&h, `{"op":"perf"}`)
	defer delete(r3)
	testing.expect(t, strings.contains(r3, `"frame_count":3`) && strings.contains(r3, `"paint_only":true`) && strings.contains(r3, `"changed_total":0`))

	// History cap stays bounded at PERF_HISTORY_CAPACITY.
	for i in 0 ..< PERF_HISTORY_CAPACITY + 10 {
		ps.count = i + 2
		testing.expect(t, host_rebuild_frame(&h))
		testing.expect(t, host_present(&h))
	}
	testing.expect_value(t, h.perf.count, PERF_HISTORY_CAPACITY)
}

@(test)
test_prefer_overrides_validation_reset_and_multiwindow_isolation :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO}), "SDL_Init(VIDEO)") {
		return
	}
	defer sdl.Quit()

	Pref_Win :: struct {
		changes:  int,
		last_ap:  dagda.System_Appearance,
		elements: [1]dagda.Canvas_Element,
	}
	build_fn :: proc(ud: rawptr) -> dagda.Canvas {
		w := (^Pref_Win)(ud)
		w.elements = {{info = {id = 1, role = "pref.lbl"}, kind = .Label, text = "ok", bounds = {0, 0, 100, 30}}}
		return {size = {200, 80}, elements = w.elements[:]}
	}
	on_ap :: proc(ud: rawptr, ap: dagda.System_Appearance) {
		w := (^Pref_Win)(ud)
		w.changes += 1
		w.last_ap = ap
	}

	sess: Window_Session
	sess.next_id = 1
	sess.running = true
	sess.app.last_window_policy = .Keep_Running
	log_buffer_init(&sess.logs)
	defer log_buffer_destroy(&sess.logs)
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

	w1, w2: Pref_Win
	id1, _, ok1 := open_window(&sess, {title = "P1", width = 200, height = 80, user_data = &w1, canvas = build_fn, on_appearance = on_ap})
	id2, _, ok2 := open_window(&sess, {title = "P2", width = 200, height = 80, user_data = &w2, canvas = build_fn, on_appearance = on_ap})
	testing.expect(t, ok1 && ok2 && id1 == 1 && id2 == 2)

	initial := diag_dispatch_multi(&sess.srv, &sess, `{"op":"appearance","window":1}`)
	defer delete(initial)

	// Invalid prefer requests rejected atomically without mutating window 2.
	r_bad1 := diag_dispatch_multi(&sess.srv, &sess, `{"op":"prefer","window":2,"appearance":"neon"}`)
	defer delete(r_bad1)
	testing.expect(t, strings.contains(r_bad1, `"Invalid_Preference"`))
	r_bad2 := diag_dispatch_multi(&sess.srv, &sess, `{"op":"prefer","window":2}`)
	defer delete(r_bad2)
	testing.expect(t, strings.contains(r_bad2, `"Missing_Preference"`))
	testing.expect_value(t, w2.changes, 0)

	// Override window 2 only: light, text_scale 1.5, reduced_motion true, high_contrast true, locale fr-FR.
	r_p2 := diag_dispatch_multi(&sess.srv, &sess, `{"op":"prefer","window":2,"appearance":"light","text_scale":1.5,"reduced_motion":true,"high_contrast":true,"locale":"fr-FR"}`)
	defer delete(r_p2)
	testing.expect(t, strings.contains(r_p2, `"ok":true`) && strings.contains(r_p2, `"color_scheme":"light"`))
	testing.expect(t, strings.contains(r_p2, `"contrast":"high"`) && strings.contains(r_p2, `"reduced_motion":true`) && strings.contains(r_p2, `"locale":"fr-FR"`))
	testing.expect_value(t, w1.changes, 0)
	testing.expect_value(t, w2.changes, 1)
	testing.expect_value(t, w2.last_ap.locale, "fr-FR")

	// Window 1 remains untouched.
	r_a1 := diag_dispatch_multi(&sess.srv, &sess, `{"op":"appearance","window":1}`)
	defer delete(r_a1)
	testing.expect_value(t, r_a1, initial)

	// Reset restores window 2 back to defaults.
	r_rst := diag_dispatch_multi(&sess.srv, &sess, `{"op":"prefer","window":2,"reset":true}`)
	defer delete(r_rst)
	testing.expect(t, strings.contains(r_rst, `"ok":true`) && strings.contains(r_rst, `"color_scheme":"dark"`))
	after_reset := diag_dispatch_multi(&sess.srv, &sess, `{"op":"appearance","window":2}`)
	defer delete(after_reset)
	testing.expect_value(t, after_reset, initial)
}

@(test)
test_diagnostics_driver_permissions_enforcement :: proc(t: ^testing.T) {
	buf: Log_Buffer
	log_buffer_init(&buf)
	defer log_buffer_destroy(&buf)
	h: Host
	h.logs = &buf
	appearance_init(&h, true)

	srv: driver.Server
	testing.expect_value(t, logs_register_ops(&srv, &h), driver.Host_Op_Error.None)
	testing.expect_value(t, perf_register_ops(&srv, &h), driver.Host_Op_Error.None)
	testing.expect_value(t, appearance_register_ops(&srv, &h), driver.Host_Op_Error.None)
	srv.policy = {enabled = true}

	// Inspect-only client: appearance allowed, logs/perf/prefer denied.
	inspect_client := driver.Client_Conn{authenticated = true, scopes = {.Inspect}}
	r_ap, _ := driver.server_dispatch_line(&srv, {}, nil, nil, {}, false, `{"op":"appearance"}`, &inspect_client)
	defer delete(r_ap)
	testing.expect(t, strings.contains(r_ap, `"ok":true`))

	r_logs_deny, _ := driver.server_dispatch_line(&srv, {}, nil, nil, {}, false, `{"op":"logs"}`, &inspect_client)
	defer delete(r_logs_deny)
	testing.expect(t, strings.contains(r_logs_deny, `"Permission_Denied"`))

	r_perf_deny, _ := driver.server_dispatch_line(&srv, {}, nil, nil, {}, false, `{"op":"perf"}`, &inspect_client)
	defer delete(r_perf_deny)
	testing.expect(t, strings.contains(r_perf_deny, `"Permission_Denied"`))

	r_pref_deny, _ := driver.server_dispatch_line(&srv, {}, nil, nil, {}, false, `{"op":"prefer","appearance":"light"}`, &inspect_client)
	defer delete(r_pref_deny)
	testing.expect(t, strings.contains(r_pref_deny, `"Permission_Denied"`))

	// Trace client: logs and perf allowed.
	trace_client := driver.Client_Conn{authenticated = true, scopes = {.Trace}}
	r_logs_ok, _ := driver.server_dispatch_line(&srv, {}, nil, nil, {}, false, `{"op":"logs"}`, &trace_client)
	defer delete(r_logs_ok)
	testing.expect(t, strings.contains(r_logs_ok, `"ok":true`))

	r_perf_ok, _ := driver.server_dispatch_line(&srv, {}, nil, nil, {}, false, `{"op":"perf"}`, &trace_client)
	defer delete(r_perf_ok)
	testing.expect(t, strings.contains(r_perf_ok, `"ok":true`))

	// Invoke client: prefer allowed (Mutate host op).
	invoke_client := driver.Client_Conn{authenticated = true, scopes = {.Invoke}}
	r_pref_ok, _ := driver.server_dispatch_line(&srv, {}, nil, nil, {}, false, `{"op":"prefer","appearance":"light"}`, &invoke_client)
	defer delete(r_pref_ok)
	testing.expect(t, strings.contains(r_pref_ok, `"ok":true`) && strings.contains(r_pref_ok, `"color_scheme":"light"`))

	// Default no-driver footprint: disabled log buffer and perf state allocate 0 bytes
	// and keep Host stack footprint small (Perf_State history is off-stack).
	testing.expect(t, size_of(Perf_State) < 4096)
	testing.expect(t, size_of(Log_Buffer) < 256)
	nodrv_buf: Log_Buffer
	log_buffer_init(&nodrv_buf, false)
	log_buffer_push(&nodrv_buf, .Info, "ignored", "app", 0, 1)
	testing.expect_value(t, len(nodrv_buf.entries), 0)
	nodrv_h: Host
	perf_note_scroll_move(&nodrv_h)
	perf_finish_build(&nodrv_h, 100, 50)
	perf_finish_present(&nodrv_h, 100, 50)
	testing.expect_value(t, len(nodrv_h.perf.frames), 0)
	testing.expect_value(t, len(nodrv_h.perf.prev_elements), 0)
	testing.expect_value(t, len(nodrv_h.perf.prev_index), 0)
}

@(test)
test_perf_scroll_moved_distinguishes_moves_from_rebuilds :: proc(t: ^testing.T) {
	h: Host
	h.perf.enabled = true
	defer perf_destroy(&h.perf)

	// 1. Full rebuild frame: paint_only=false, scroll_moved=false.
	h.frame_serial = 1
	perf_finish_build(&h, 10_000, 5_000)
	perf_finish_present(&h, 2_000, 1_000)

	// 2. Scroll-moved frame (no rebuild): paint_only=true, scroll_moved=true.
	perf_note_scroll_move(&h)
	perf_finish_present(&h, 1_500, 500)

	// 3. Plain paint-only frame: paint_only=true, scroll_moved=false.
	perf_finish_present(&h, 1_000, 500)

	// 4. Scroll move superseded by a rebuild before present: scroll_moved=false.
	perf_note_scroll_move(&h)
	h.frame_serial = 2
	perf_finish_build(&h, 8_000, 4_000)
	perf_finish_present(&h, 2_000, 1_000)

	testing.expect_value(t, h.perf.count, 4)
	testing.expect(t, !h.perf.frames[0].paint_only && !h.perf.frames[0].scroll_moved)
	testing.expect(t, h.perf.frames[1].paint_only && h.perf.frames[1].scroll_moved)
	testing.expect(t, h.perf.frames[2].paint_only && !h.perf.frames[2].scroll_moved)
	testing.expect(t, !h.perf.frames[3].paint_only && !h.perf.frames[3].scroll_moved)

	srv: driver.Server
	testing.expect_value(t, perf_register_ops(&srv, &h), driver.Host_Op_Error.None)
	reply, _ := driver.server_dispatch_line(&srv, {}, nil, nil, {}, false, `{"op":"perf","limit":4}`, nil)
	defer delete(reply)
	testing.expect(t, strings.contains(reply, `"paint_only":true,"scroll_moved":true`))
	testing.expect(t, strings.contains(reply, `"paint_only":false,"scroll_moved":false`))
}

@(test)
test_perf_utf8_role_truncation_valid_json_added_and_removed :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO}), "SDL_Init(VIDEO)") {
		return
	}
	defer sdl.Quit()

	U_State :: struct {
		show:     bool,
		role:     string,
		elements: [1]dagda.Canvas_Element,
	}
	build_fn :: proc(ud: rawptr) -> dagda.Canvas {
		s := (^U_State)(ud)
		if !s.show {
			return {size = {200, 80}}
		}
		s.elements = {{info = {id = 1, role = s.role}, kind = .Label, text = "ok", bounds = {0, 0, 100, 30}}}
		return {size = {200, 80}, elements = s.elements[:]}
	}

	// 63 ASCII bytes + 2-byte UTF-8 "é" = 65 bytes (straddles PERF_ROLE_MAX_BYTES = 64).
	prefix63 := strings.repeat("a", 63)
	defer delete(prefix63)
	role65 := strings.concatenate({prefix63, "é"})
	defer delete(role65)

	us := U_State{show = true, role = role65}
	h: Host
	h.app = {title = "UTF8 Role Perf", width = 200, height = 80, user_data = &us, canvas = build_fn}
	if !testing.expect(t, sdl.CreateWindowAndRenderer("UTF8 Role Perf", 200, 80, {}, &h.window, &h.renderer)) {
		return
	}
	host_init_window_resources(&h, true, false, false, string(sdl.GetCurrentVideoDriver()))
	defer host_destroy_window_resources(&h)
	h.perf.enabled = true

	// Added entry with truncated UTF-8 role produces valid UTF-8 and valid JSON.
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_present(&h))
	r_add, _ := diag_op(&h, `{"op":"perf"}`)
	defer delete(r_add)
	testing.expect(t, utf8.valid_string(r_add))
	v_add, err_add := json.parse_string(r_add)
	defer json.destroy_value(v_add)
	testing.expect_value(t, err_add, json.Error.None)
	testing.expect(t, strings.contains(r_add, `"reason":"added"`))

	// Removed entry with truncated UTF-8 role also produces valid UTF-8 and valid JSON.
	us.show = false
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, host_present(&h))
	r_rem, _ := diag_op(&h, `{"op":"perf"}`)
	defer delete(r_rem)
	testing.expect(t, utf8.valid_string(r_rem))
	v_rem, err_rem := json.parse_string(r_rem)
	defer json.destroy_value(v_rem)
	testing.expect_value(t, err_rem, json.Error.None)
	testing.expect(t, strings.contains(r_rem, `"reason":"removed"`))
}
