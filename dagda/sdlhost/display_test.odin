#+test
package sdlhost

import "core:encoding/json"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Deterministic display listing, placement, chosen-display desktop fullscreen,
// compositor refusal, hot-unplug fallback, DPI/scale changes, and driver ops (#297).

@(private = "file")
dt_canvas :: proc(data: rawptr) -> dagda.Canvas {
	_ = data
	return {size = {320, 200}}
}

@(private = "file")
Dt_Log :: struct {
	events:     [dynamic]Display_Event,
	fs_changes: [dynamic]bool,
}

@(private = "file")
dt_log_destroy :: proc(l: ^Dt_Log) {
	delete(l.events)
	delete(l.fs_changes)
}

@(test)
test_display_live_listing_and_observed_window_display :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		testing.expect(t, false, "SDL_Init failed")
		return
	}
	defer sdl.Quit()

	list := displays()
	defer displays_destroy(list)
	// SDL3 dummy/offscreen reports at least one display; validate every entry.
	for d in list {
		testing.expect(t, d.id != 0, "live display has non-zero id")
		testing.expect(t, d.bounds.width > 0 && d.bounds.height > 0, "live display has positive logical bounds")
		testing.expect(t, d.pixel_bounds.width > 0 && d.pixel_bounds.height > 0, "live display has positive pixel bounds")
		testing.expect(t, d.scale > 0, "live display has positive scale")
	}

	h: Host
	h.display_sim = &h.own_display_sim
	defer host_destroy_window_resources(&h)
	ok := host_create_window_and_renderer("disp-live", 320, 200, {.HIDDEN}, 0, h.display_sim, &h.window, &h.renderer, &h.observed_display)
	testing.expect(t, ok, "host_create_window_and_renderer succeeded")
	if !ok { return }

	prev_cb := callback_host
	callback_host = &h
	defer callback_host = prev_cb

	obs, has_obs := current_window_display()
	if len(list) > 0 {
		testing.expect(t, has_obs && obs != 0, "observed window display is non-zero when displays exist")
	}
}

@(test)
test_display_sim_multi_placement_fullscreen_rescale_and_hot_unplug :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		testing.expect(t, false, "SDL_Init failed")
		return
	}
	defer sdl.Quit()

	multi_log: Dt_Log
	defer dt_log_destroy(&multi_log)
	aud_log: Dt_Log
	defer dt_log_destroy(&aud_log)

	session: Window_Session
	session.running = true
	session.video_driver = "dummy"
	session.app = Multi_App{
		user_data = &multi_log,
		on_display_changed = proc(data: rawptr, s: ^Window_Session, ev: Display_Event) {
			_ = s
			l := (^Dt_Log)(data)
			e := ev
			e.info.name = "" // borrowed string; do not retain
			append(&l.events, e)
		},
	}
	defer {
		for i := len(session.windows) - 1; i >= 0; i -= 1 {
			multi_window_destroy(session.windows[i])
		}
		delete(session.windows)
		display_sim_destroy(&session.display_sim)
	}

	prev_session := active_window_session
	active_window_session = &session
	defer active_window_session = prev_session

	// Configure deterministic 2-display topology: Laptop (primary, 2x) + Projector (1x).
	session.display_sim.active = true
	_, ok1 := display_sim_add_entry(&session.display_sim, {
		id = 1, name = "Laptop", bounds = {0, 0, 1440, 900}, scale = 2.0, primary = true,
	})
	_, ok2 := display_sim_add_entry(&session.display_sim, {
		id = 2, name = "Projector", bounds = {1440, 0, 1920, 1080}, scale = 1.0, primary = false,
	})
	testing.expect(t, ok1 && ok2, "seeded 2 simulated displays")

	list := displays()
	defer displays_destroy(list)
	testing.expect_value(t, len(list), 2)
	if len(list) == 2 {
		testing.expect_value(t, list[0].id, Display_Id(1))
		testing.expect_value(t, list[0].pixel_bounds.width, 2880)
		testing.expect_value(t, list[0].pixel_bounds.height, 1800)
		testing.expect(t, list[0].primary, "display 1 is primary")
		testing.expect_value(t, list[1].id, Display_Id(2))
		testing.expect_value(t, list[1].bounds.x, 1440)
		testing.expect_value(t, list[1].pixel_bounds.width, 1920)
		testing.expect(t, !list[1].primary, "display 2 is secondary")
	}

	// Open presenter on display 1 and audience on display 2.
	pres_id, _, pres_ok := open_window_on_display(&session, {title = "Presenter", width = 400, height = 240, canvas = dt_canvas}, 1)
	testing.expect(t, pres_ok && pres_id != 0, "opened presenter window")
	aud_id, aud_handle, aud_ok := open_window_on_display(&session, {
		title = "Audience", width = 400, height = 240, user_data = &aud_log, canvas = dt_canvas,
		on_fullscreen = proc(data: rawptr, fs: bool) -> bool {
			append(&((^Dt_Log)(data)).fs_changes, fs)
			return false
		},
		on_display_changed = proc(data: rawptr, ev: Display_Event) -> bool {
			e := ev
			e.info.name = ""
			append(&((^Dt_Log)(data)).events, e)
			return false
		},
	}, 2)
	testing.expect(t, aud_ok && aud_id != 0, "opened audience window")

	pd, pd_ok := window_display(&session, pres_id)
	ad, ad_ok := window_display(&session, aud_id)
	testing.expect(t, pd_ok && pd == 1, "presenter observed on display 1")
	testing.expect(t, ad_ok && ad == 2, "audience observed on display 2")

	// Request desktop fullscreen on display 2 via rebuild wake.
	testing.expect_value(t, request_fullscreen_on_display(aud_handle, true, 2), Rebuild_Result.Posted)
	wake := rebuild_consume_wake(aud_handle)
	testing.expect(t, wake.fullscreen_requested && wake.fullscreen_target && wake.fullscreen_display == 2, "wake carries target display")
	aud_slot := session.windows[1]
	prev_wid := active_dispatch_window_id
	active_dispatch_window_id = aud_id
	_ = host_apply_fullscreen_request(&aud_slot.host, wake.fullscreen_target, wake.fullscreen_display)
	active_dispatch_window_id = prev_wid

	testing.expect(t, aud_slot.host.fullscreen, "audience entered fullscreen")
	testing.expect_value(t, len(aud_log.fs_changes), 1)
	if len(aud_log.fs_changes) == 1 {
		testing.expect(t, aud_log.fs_changes[0], "on_fullscreen(true) observed")
	}

	// Simulate DPI/scale change on Projector (1.0 -> 1.5).
	rescaled, r_ok := display_sim_rescale_entry(&session.display_sim, 2, 1.5)
	testing.expect(t, r_ok, "rescaled display 2")
	testing.expect_value(t, rescaled.pixel_bounds.width, 2880)
	testing.expect_value(t, rescaled.pixel_bounds.height, 1620)
	multi_notify_display_event(&session, {kind = .Rescaled, display = 2, info = rescaled, has_info = true, simulated = true})
	testing.expect(t, len(multi_log.events) >= 1 && multi_log.events[len(multi_log.events)-1].kind == .Rescaled, "Multi_App observed Rescaled")
	testing.expect(t, len(aud_log.events) >= 1 && aud_log.events[len(aud_log.events)-1].kind == .Rescaled, "Audience App observed Rescaled")

	// Simulate hot unplug of Projector mid-show: audience must fall back to
	// primary display 1, exit fullscreen, and emit Window_Moved + Removed.
	testing.expect(t, display_sim_remove_entry(&session.display_sim, 2), "removed display 2")
	host_sim_fallback_after_remove(&aud_slot.host, 2, aud_id, &session)
	multi_notify_display_event(&session, {kind = .Removed, display = 2, info = {id = 2}, simulated = true})

	ad2, ad2_ok := window_display(&session, aud_id)
	testing.expect(t, ad2_ok && ad2 == 1, "audience fell back to primary display 1 after hot unplug")
	testing.expect(t, !aud_slot.host.fullscreen, "audience exited fullscreen after hot unplug")
	testing.expect_value(t, len(aud_log.fs_changes), 2)
	if len(aud_log.fs_changes) == 2 {
		testing.expect(t, !aud_log.fs_changes[1], "on_fullscreen(false) observed on hot unplug")
	}
	saw_moved := false
	saw_removed := false
	for ev in multi_log.events {
		if ev.kind == .Window_Moved && ev.window_id == aud_id && ev.display == 1 { saw_moved = true }
		if ev.kind == .Removed && ev.display == 2 { saw_removed = true }
	}
	testing.expect(t, saw_moved, "Window_Moved fallback notification delivered")
	testing.expect(t, saw_removed, "Removed notification delivered")
}

@(test)
test_display_sim_compositor_refusal_is_observable :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		testing.expect(t, false, "SDL_Init failed")
		return
	}
	defer sdl.Quit()

	log: Dt_Log
	defer dt_log_destroy(&log)

	h: Host
	h.display_sim = &h.own_display_sim
	h.display_sim.active = true
	_, _ = display_sim_add_entry(h.display_sim, {id = 1, name = "Primary", bounds = {0, 0, 1280, 720}, scale = 1.0, primary = true})
	_, _ = display_sim_add_entry(h.display_sim, {id = 2, name = "External", bounds = {1280, 0, 1920, 1080}, scale = 1.0})
	h.display_sim.refuse_placement = true
	h.app = App{
		title = "refusal", width = 320, height = 200, user_data = &log, canvas = dt_canvas,
		on_fullscreen = proc(data: rawptr, fs: bool) -> bool {
			append(&((^Dt_Log)(data)).fs_changes, fs)
			return false
		},
	}
	defer host_destroy_window_resources(&h)

	ok := host_create_window_and_renderer("refusal", 320, 200, {.HIDDEN}, 2, h.display_sim, &h.window, &h.renderer, &h.observed_display)
	testing.expect(t, ok, "window created")
	// Compositor refused placement on display 2: observed display stays primary 1.
	testing.expect_value(t, h.observed_display, Display_Id(1))

	// Compositor refuses fullscreen: state stays false and on_fullscreen does not fire.
	h.display_sim.refuse_fullscreen = true
	_ = host_apply_fullscreen_request(&h, true, 2)
	testing.expect(t, !h.fullscreen, "fullscreen remained false when compositor refused")
	testing.expect_value(t, len(log.fs_changes), 0)

	// Missing display 999 is also refused even when fullscreen is allowed.
	h.display_sim.refuse_fullscreen = false
	_ = host_apply_fullscreen_request(&h, true, 999)
	testing.expect(t, !h.fullscreen, "fullscreen on nonexistent display 999 refused")
	testing.expect_value(t, len(log.fs_changes), 0)

	// Fullscreen allowed while placement is refused: enters fullscreen on observed display 1, not 2.
	_ = host_apply_fullscreen_request(&h, true, 2)
	testing.expect(t, h.fullscreen, "fullscreen entered on fallback display")
	testing.expect_value(t, h.observed_display, Display_Id(1))
	testing.expect_value(t, len(log.fs_changes), 1)
}

@(test)
test_display_driver_ops_roundtrip :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		testing.expect(t, false, "SDL_Init failed")
		return
	}
	defer sdl.Quit()

	log: Dt_Log
	defer dt_log_destroy(&log)

	h: Host
	h.display_sim = &h.own_display_sim
	h.app = App{
		title = "driver-disp", width = 320, height = 200, user_data = &log, canvas = dt_canvas,
		on_display_changed = proc(data: rawptr, ev: Display_Event) -> bool {
			e := ev
			e.info.name = ""
			append(&((^Dt_Log)(data)).events, e)
			return false
		},
	}
	defer host_destroy_window_resources(&h)
	if !testing.expect(t, host_create_window_and_renderer("driver-disp", 320, 200, {.HIDDEN}, 0, h.display_sim, &h.window, &h.renderer, &h.observed_display)) {
		return
	}

	srv: driver.Server
	testing.expect_value(t, host_register_display_ops(&srv, &h), driver.Host_Op_Error.None)
	defer driver.server_stop(&srv)

	dispatch :: proc(srv: ^driver.Server, frame: dagda.Frame, line: string) -> string {
		r, _ := driver.server_dispatch_line(srv, frame, nil, nil, {}, false, line)
		return r
	}

	// 1. Add simulated display via driver.
	r1 := dispatch(&srv, h.frame, `{"op":"display-sim","action":"add","id":20,"name":"HDMI-1","x":1920,"y":0,"width":1920,"height":1080,"scale":1.0}`)
	defer delete(r1)
	testing.expect(t, strings.contains(r1, `"ok":true`), r1)

	// 2. List displays via driver.
	r2 := dispatch(&srv, h.frame, `{"op":"displays"}`)
	defer delete(r2)
	testing.expect(t, strings.contains(r2, `"simulated":true`) && strings.contains(r2, `"HDMI-1"`), r2)

	// 3. Rescale + Move + Policy + Remove + Reset.
	r3 := dispatch(&srv, h.frame, `{"op":"display-sim","action":"rescale","id":20,"scale":2.0}`)
	defer delete(r3)
	testing.expect(t, strings.contains(r3, `"ok":true`), r3)

	r4 := dispatch(&srv, h.frame, `{"op":"display-sim","action":"move","id":20,"x":0,"y":-1080}`)
	defer delete(r4)
	testing.expect(t, strings.contains(r4, `"ok":true`), r4)

	r5 := dispatch(&srv, h.frame, `{"op":"display-sim","action":"policy","refuse_placement":true,"refuse_fullscreen":false}`)
	defer delete(r5)
	testing.expect(t, strings.contains(r5, `"refuse_placement":true`), r5)

	r6 := dispatch(&srv, h.frame, `{"op":"display-sim","action":"remove","id":20}`)
	defer delete(r6)
	testing.expect(t, strings.contains(r6, `"ok":true`), r6)

	r7 := dispatch(&srv, h.frame, `{"op":"display-sim","action":"reset"}`)
	defer delete(r7)
	testing.expect(t, strings.contains(r7, `"simulated":false`), r7)

	// Invalid action returns ok:false.
	r8 := dispatch(&srv, h.frame, `{"op":"display-sim","action":"bogus"}`)
	defer delete(r8)
	testing.expect(t, strings.contains(r8, `"ok":false`), r8)

	// Verify 4 events arrived (Added, Rescaled, Moved, Removed).
	testing.expect_value(t, len(log.events), 4)
	if len(log.events) == 4 {
		testing.expect_value(t, log.events[0].kind, Display_Change_Kind.Added)
		testing.expect_value(t, log.events[1].kind, Display_Change_Kind.Rescaled)
		testing.expect_value(t, log.events[2].kind, Display_Change_Kind.Moved)
		testing.expect_value(t, log.events[3].kind, Display_Change_Kind.Removed)
	}
}

@(test)
test_display_sim_validation_control_chars_and_rejected_keeps_real_topology :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		testing.expect(t, false, "SDL_Init failed")
		return
	}
	defer sdl.Quit()

	h: Host
	h.display_sim = &h.own_display_sim
	h.app = App{title = "sim-val", width = 320, height = 200, canvas = dt_canvas}
	defer host_destroy_window_resources(&h)
	if !testing.expect(t, host_create_window_and_renderer("sim-val", 320, 200, {.HIDDEN}, 0, h.display_sim, &h.window, &h.renderer, &h.observed_display)) {
		return
	}

	srv: driver.Server
	testing.expect_value(t, host_register_display_ops(&srv, &h), driver.Host_Op_Error.None)
	defer driver.server_stop(&srv)

	dispatch :: proc(srv: ^driver.Server, frame: dagda.Frame, line: string) -> string {
		r, _ := driver.server_dispatch_line(srv, frame, nil, nil, {}, false, line)
		return r
	}

	// 1. Rejected simulation commands when no simulation is active must leave
	//    simulated=false and real topology intact.
	r_rem_miss := dispatch(&srv, h.frame, `{"op":"display-sim","action":"remove","id":999999}`)
	defer delete(r_rem_miss)
	testing.expect(t, strings.contains(r_rem_miss, `"ok":false`), r_rem_miss)
	testing.expect(t, !h.own_display_sim.active, "rejected remove must not activate simulation")

	r_move_miss := dispatch(&srv, h.frame, `{"op":"display-sim","action":"move","id":999999,"x":0,"y":0}`)
	defer delete(r_move_miss)
	testing.expect(t, strings.contains(r_move_miss, `"ok":false`), r_move_miss)
	testing.expect(t, !h.own_display_sim.active, "rejected move must not activate simulation")

	r_scale_miss := dispatch(&srv, h.frame, `{"op":"display-sim","action":"rescale","id":999999,"scale":2.0}`)
	defer delete(r_scale_miss)
	testing.expect(t, strings.contains(r_scale_miss, `"ok":false`), r_scale_miss)
	testing.expect(t, !h.own_display_sim.active, "rejected rescale must not activate simulation")

	// 2. Values > max(u32) (e.g. 4294967297 == max(u32)+2, which would wrap to 1)
	//    must be rejected for every operation before casting to Display_Id.
	r_ovf_add := dispatch(&srv, h.frame, `{"op":"display-sim","action":"add","id":4294967297,"name":"Wrap","width":800,"height":600}`)
	defer delete(r_ovf_add)
	testing.expect(t, strings.contains(r_ovf_add, `"ok":false`), r_ovf_add)

	r_ovf_rem := dispatch(&srv, h.frame, `{"op":"display-sim","action":"remove","id":4294967297}`)
	defer delete(r_ovf_rem)
	testing.expect(t, strings.contains(r_ovf_rem, `"ok":false`), r_ovf_rem)

	r_ovf_mov := dispatch(&srv, h.frame, `{"op":"display-sim","action":"move","id":4294967297,"x":10,"y":10}`)
	defer delete(r_ovf_mov)
	testing.expect(t, strings.contains(r_ovf_mov, `"ok":false`), r_ovf_mov)

	r_ovf_scl := dispatch(&srv, h.frame, `{"op":"display-sim","action":"rescale","id":4294967297,"scale":1.5}`)
	defer delete(r_ovf_scl)
	testing.expect(t, strings.contains(r_ovf_scl, `"ok":false`), r_ovf_scl)

	r_chk := dispatch(&srv, h.frame, `{"op":"displays"}`)
	defer delete(r_chk)
	testing.expect(t, strings.contains(r_chk, `"simulated":false`), r_chk)

	// 3. Even once simulation is active with display 1, remove 4294967297 must
	//    NOT wrap and remove display 1.
	r_add_ok := dispatch(&srv, h.frame, `{"op":"display-sim","action":"add","id":25,"name":"HDMI\u0001\u001f\"\\Ctrl","x":1920,"y":0,"width":1920,"height":1080,"scale":1.0}`)
	defer delete(r_add_ok)
	testing.expect(t, strings.contains(r_add_ok, `"ok":true`), r_add_ok)

	r_ovf_rem2 := dispatch(&srv, h.frame, `{"op":"display-sim","action":"remove","id":4294967297}`)
	defer delete(r_ovf_rem2)
	testing.expect(t, strings.contains(r_ovf_rem2, `"ok":false`), r_ovf_rem2)

	// 4. Verify display name containing JSON control characters (0x01, 0x1f)
	//    produces strictly valid JSON via driver.write_json_string and round-trips.
	r_list := dispatch(&srv, h.frame, `{"op":"displays"}`)
	defer delete(r_list)
	parsed, perr := json.parse_string(r_list, .JSON, true)
	testing.expect_value(t, perr, json.Error.None)
	if perr == .None {
		defer json.destroy_value(parsed)
		if root, ok_r := parsed.(json.Object); ok_r {
			if arr, ok_a := root["displays"].(json.Array); ok_a {
				found_ctrl := false
				for item in arr {
					dobj, ok_d := item.(json.Object)
					if !ok_d { continue }
					id_ok := false
					#partial switch iv in dobj["id"] {
					case json.Integer: id_ok = (iv == 25)
					case json.Float:   id_ok = (iv == 25)
					}
					if id_ok {
						if nm, ok_n := dobj["name"].(json.String); ok_n {
							found_ctrl = (nm == "HDMI\x01\x1f\"\\Ctrl")
						}
					}
				}
				testing.expect(t, found_ctrl, "control-character display name round-tripped cleanly as valid JSON")
			} else {
				testing.expect(t, false, "displays field is not an array")
			}
		} else {
			testing.expect(t, false, "root JSON is not an object")
		}
	}
}
