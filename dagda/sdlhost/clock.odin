package sdlhost

import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Driven host clock and host-thread app timers (#164).
//
// In normal runs (Run_Options.driven_clock == false), host_clock_now reads
// sdl.GetTicks() so production wall-time behavior is unchanged.
//
// In driven mode (--driven-clock / Run_Options.driven_clock == true), host
// time starts at 0 ms and advances only when the driver issues clock-advance
// or clock-settle. Every host time source (caret blink, tooltip delay, keymap
// sequence timeouts and file polls, element transitions, appearance polls, and
// app timers scheduled via set_timer / set_interval) reads this same clock.
//
// External I/O and compositor completions (socket reads, control_stdin, worker
// threads, fullscreen transitions delivered by the desktop compositor) remain
// asynchronous on wall time: the host event loop keeps bounded WaitEventTimeout
// waits, and advancing or settling the host clock never fabricates external
// compositor events.

Timer_Id :: distinct u64

// Timer_Callback runs on the host thread when a timer fires. Return true when
// app state changed so the host rebuilds and redraws the window.
Timer_Callback :: #type proc(user_data: rawptr, id: Timer_Id) -> bool

CLOCK_ADVANCE_MAX_MS :: u64(3_600_000) // 1 hour per advance request
CLOCK_ADVANCE_MAX_STEPS :: 100_000
CLOCK_SETTLE_DEFAULT_MAX_MS :: u64(10_000)
CLOCK_SETTLE_MAX_MS :: u64(60_000)
CLOCK_SETTLE_DEFAULT_MAX_STEPS :: 500
CLOCK_SETTLE_MAX_STEPS :: 2000
CLOCK_TRANSITION_STEP_MS :: u64(16)
CLOCK_TIMERS_PER_TICK_CAP :: 1024

@(private = "package")
Host_Timer :: struct {
	id:          Timer_Id,
	due_ms:      u64,
	interval_ms: u64,
	repeating:   bool,
	cb:          Timer_Callback,
	user_data:   rawptr,
}

@(private = "package")
Host_Clock :: struct {
	driven:       bool,
	now_ms:       u64,
	timers:       [dynamic]Host_Timer,
	next_id:      Timer_Id,
	video_driver: string,
}

@(private = "file")
active_clock_host :: proc() -> ^Host {
	if callback_host != nil {
		return callback_host
	}
	return dispatch_host
}

// host_now_ms returns the current host clock in milliseconds for the active
// window on the host thread (virtual time in driven mode, sdl.GetTicks() in
// wall-time mode).
host_now_ms :: proc() -> u64 {
	if h := active_clock_host(); h != nil {
		return host_clock_now(h)
	}
	return sdl.GetTicks()
}

// set_timer schedules a one-shot host-thread timer on the current window to
// fire after delay_ms milliseconds on the window's host clock. Returns 0 (the
// failure sentinel, leaving existing timers unchanged) when called outside a
// host window callback, when cb is nil, when now + delay_ms would overflow
// u64, or when timer storage allocation fails.
set_timer :: proc(delay_ms: u64, cb: Timer_Callback, user_data: rawptr = nil) -> Timer_Id {
	h := active_clock_host()
	if h == nil || cb == nil {
		return 0
	}
	return host_set_timer(h, delay_ms, cb, user_data)
}

// set_interval schedules a repeating host-thread timer on the current window
// firing every interval_ms milliseconds (clamped to >= 1 ms). Returns 0 (the
// failure sentinel, leaving existing timers unchanged) when called outside a
// host window callback, when cb is nil, when now + interval_ms would overflow
// u64, or when timer storage allocation fails.
set_interval :: proc(interval_ms: u64, cb: Timer_Callback, user_data: rawptr = nil) -> Timer_Id {
	h := active_clock_host()
	if h == nil || cb == nil {
		return 0
	}
	return host_set_interval(h, interval_ms, cb, user_data)
}

// cancel_timer cancels a pending one-shot or repeating timer on the current
// window. Safe to call from inside a timer callback or after it has fired.
cancel_timer :: proc(id: Timer_Id) -> bool {
	h := active_clock_host()
	if h == nil || id == 0 {
		return false
	}
	return host_cancel_timer(h, id)
}

@(private = "package")
host_clock_init :: proc(h: ^Host, driven: bool, video_driver := "") {
	if h == nil {
		return
	}
	h.clock.driven = driven
	h.clock.now_ms = 0
	h.clock.video_driver = video_driver
}

@(private = "package")
host_clock_destroy :: proc(clock: ^Host_Clock) {
	if clock == nil {
		return
	}
	delete(clock.timers)
	clock^ = {}
}

@(private = "package")
host_clock_now :: proc(h: ^Host) -> u64 {
	if h != nil && h.clock.driven {
		return h.clock.now_ms
	}
	return sdl.GetTicks()
}

@(private = "file")
clock_add_u64_checked :: proc(a, b: u64) -> (sum: u64, ok: bool) {
	if b > max(u64) - a {
		return 0, false
	}
	return a + b, true
}

@(private = "file")
clock_add_u64_saturating :: proc(a, b: u64) -> u64 {
	if b > max(u64) - a {
		return max(u64)
	}
	return a + b
}

@(private = "file")
host_append_timer :: proc(h: ^Host, timer: Host_Timer) -> bool {
	prev_alloc := h.clock.timers.allocator
	if _, aerr := append(&h.clock.timers, timer); aerr != nil {
		if cap(h.clock.timers) == 0 {
			h.clock.timers.allocator = prev_alloc
		}
		return false
	}
	return true
}

@(private = "package")
host_set_timer :: proc(h: ^Host, delay_ms: u64, cb: Timer_Callback, user_data: rawptr = nil) -> Timer_Id {
	if h == nil || cb == nil || h.clock.next_id == max(Timer_Id) {
		return 0
	}
	now := host_clock_now(h)
	due_ms, ok_due := clock_add_u64_checked(now, delay_ms)
	if !ok_due {
		return 0
	}
	id := h.clock.next_id + 1
	if !host_append_timer(h, Host_Timer{
		id        = id,
		due_ms    = due_ms,
		repeating = false,
		cb        = cb,
		user_data = user_data,
	}) {
		return 0
	}
	h.clock.next_id = id
	return id
}

@(private = "package")
host_set_interval :: proc(h: ^Host, interval_ms: u64, cb: Timer_Callback, user_data: rawptr = nil) -> Timer_Id {
	if h == nil || cb == nil || h.clock.next_id == max(Timer_Id) {
		return 0
	}
	step := interval_ms > 0 ? interval_ms : 1
	now := host_clock_now(h)
	due_ms, ok_due := clock_add_u64_checked(now, step)
	if !ok_due {
		return 0
	}
	id := h.clock.next_id + 1
	if !host_append_timer(h, Host_Timer{
		id          = id,
		due_ms      = due_ms,
		interval_ms = step,
		repeating   = true,
		cb          = cb,
		user_data   = user_data,
	}) {
		return 0
	}
	h.clock.next_id = id
	return id
}

@(private = "package")
host_cancel_timer :: proc(h: ^Host, id: Timer_Id) -> bool {
	if h == nil || id == 0 {
		return false
	}
	for t, i in h.clock.timers {
		if t.id == id {
			ordered_remove(&h.clock.timers, i)
			return true
		}
	}
	return false
}

// host_clock_wait_ms bounds SDL_WaitEventTimeout for pending app timers in
// wall-time mode. In driven mode, host time never advances on wall time, so
// wait_ms stays bounded for socket/stdin/compositor I/O.
@(private = "package")
host_clock_wait_ms :: proc(h: ^Host, now: u64, wait_ms: c.int) -> c.int {
	if h == nil || h.clock.driven || len(h.clock.timers) == 0 {
		return wait_ms
	}
	w := wait_ms
	for t in h.clock.timers {
		if t.due_ms <= now {
			return 0
		}
		rem := t.due_ms - now
		if rem < u64(w) {
			w = c.int(rem)
		}
	}
	return w
}

@(private = "file")
host_clock_window_closing :: proc(h: ^Host) -> bool {
	if active_window_session == nil {
		return false
	}
	if !active_window_session.running {
		return true
	}
	for slot in active_window_session.windows {
		if &slot.host == h {
			return slot.closing
		}
	}
	return false
}

// host_clock_fire_timers fires all app timers due at or before now in
// deterministic (due_ms, id) order. Returns (rebuilt, failed).
@(private = "package")
host_clock_fire_timers :: proc(h: ^Host, now: u64) -> (rebuilt: bool, failed: bool) {
	if h == nil || len(h.clock.timers) == 0 {
		return false, false
	}
	need_rebuild := false
	fired := 0
	prev_cb := callback_host
	prev_disp := dispatch_host
	callback_host = h
	dispatch_host = h
	// Open the focus scope only once a timer actually fires, so a tick with
	// nothing due leaves focus requests queued elsewhere untouched.
	scope: Focus_Restore_Scope
	scope_open := false
	for fired < CLOCK_TIMERS_PER_TICK_CAP {
		if host_clock_window_closing(h) {
			break
		}
		best_idx := -1
		for t, i in h.clock.timers {
			if t.due_ms > now {
				continue
			}
			if best_idx < 0 ||
			   t.due_ms < h.clock.timers[best_idx].due_ms ||
			   (t.due_ms == h.clock.timers[best_idx].due_ms && t.id < h.clock.timers[best_idx].id) {
				best_idx = i
			}
		}
		if best_idx < 0 {
			break
		}
		timer := h.clock.timers[best_idx]
		if timer.repeating {
			step := timer.interval_ms > 0 ? timer.interval_ms : 1
			if next_due, ok_next := clock_add_u64_checked(timer.due_ms, step); ok_next {
				h.clock.timers[best_idx].due_ms = next_due
			} else {
				// Next repeat deadline would overflow u64; retire timer instead of wrapping.
				ordered_remove(&h.clock.timers, best_idx)
			}
		} else {
			ordered_remove(&h.clock.timers, best_idx)
		}
		fired += 1

		if !scope_open {
			scope = focus_restore_enter(true)
			scope_open = true
		}
		cb_changed := timer.cb(timer.user_data, timer.id)
		if cb_changed {
			need_rebuild = true
		}
	}
	if scope_open {
		focus_restore_leave(scope, need_rebuild)
	}
	callback_host = prev_cb
	dispatch_host = prev_disp
	if need_rebuild && !host_clock_window_closing(h) {
		if !host_rebuild_frame(h) {
			return false, true
		}
		h.needs_redraw = true
		return true, false
	}
	return false, false
}

@(private = "file")
host_clock_pending_oneshot_count :: proc(h: ^Host) -> int {
	if h == nil {
		return 0
	}
	n := 0
	for t in h.clock.timers {
		if !t.repeating {
			n += 1
		}
	}
	return n
}

@(private = "file")
host_clock_tooltip_pending :: proc(h: ^Host) -> (due_ms: u64, pending: bool) {
	if h == nil {
		return 0, false
	}
	t := &h.tooltip
	if !t.has_target || t.visible || t.unfocused {
		return 0, false
	}
	return t.since_ms + t.delay_ms, true
}

@(private = "file")
host_clock_caret_next_ms :: proc(h: ^Host, now: u64) -> (due_ms: u64, ok: bool) {
	if h == nil || !h.text_edit.focused {
		return 0, false
	}
	b := &h.caret_blink
	if b.unfocused || b.on_ms == 0 || b.off_ms == 0 {
		return 0, false
	}
	period := b.on_ms + b.off_ms
	elapsed := now >= b.reset_ms ? now - b.reset_ms : 0
	rem := elapsed % period
	delta := rem < b.on_ms ? b.on_ms - rem : period - rem
	return now + delta, true
}

@(private = "file")
host_clock_next_event_ms :: proc(h: ^Host, include_repeating: bool, target_ms: u64) -> (next_ms: u64, has_event: bool) {
	consider :: proc(next_ms: ^u64, has_event: ^bool, candidate: u64, now: u64, target: u64) {
		c_ms := candidate < now ? now : candidate
		if c_ms > target {
			return
		}
		if !has_event^ || c_ms < next_ms^ {
			next_ms^ = c_ms
			has_event^ = true
		}
	}

	now := h.clock.now_ms
	for t in h.clock.timers {
		if !include_repeating && t.repeating {
			continue
		}
		consider(&next_ms, &has_event, t.due_ms, now, target_ms)
	}
	if tip_due, tip_pending := host_clock_tooltip_pending(h); tip_pending {
		consider(&next_ms, &has_event, tip_due, now, target_ms)
	}
	if h.keymap.pending_count > 0 {
		consider(&next_ms, &has_event, h.keymap.pending_deadline, now, target_ms)
	}
	if include_repeating && len(h.app.user_keymap_path) > 0 {
		consider(&next_ms, &has_event, h.keymap.user_next_poll, now, target_ms)
	}
	if include_repeating {
		if caret_due, caret_ok := host_clock_caret_next_ms(h, now); caret_ok {
			consider(&next_ms, &has_event, caret_due, now, target_ms)
		}
	}
	if anim_due, anim_ok := image_anim_next_due_ms(h, now, include_repeating); anim_ok {
		consider(&next_ms, &has_event, anim_due, now, target_ms)
	}
	if transition_has_active(&h.transitions) || overlay_motion_has_active(&h.overlay_motion) || scroll_has_active_motion(h) {
		step := clock_add_u64_saturating(now, CLOCK_TRANSITION_STEP_MS)
		if step > target_ms {
			step = target_ms
		}
		consider(&next_ms, &has_event, step, now, target_ms)
	}
	return next_ms, has_event
}

@(private = "file")
host_clock_drain_pending_rebuild :: proc(h: ^Host) -> (rebuilt: bool, failed: bool) {
	if h == nil || host_clock_window_closing(h) {
		return false, false
	}
	want_rebuild, want_tasks := rebuild_consume_rebuild_only(h.rebuild)
	if !want_rebuild && !want_tasks {
		return false, false
	}
	prev_cb := callback_host
	prev_disp := dispatch_host
	callback_host = h
	dispatch_host = h
	tasks_rebuilt := want_tasks ? host_tasks_pump(h) : false
	if want_rebuild {
		host_updates_pump(h)
	}
	if !want_rebuild && !tasks_rebuilt {
		callback_host = prev_cb
		dispatch_host = prev_disp
		return false, false
	}
	ok := host_rebuild_frame(h)
	callback_host = prev_cb
	dispatch_host = prev_disp
	if !ok {
		return false, true
	}
	if !host_clock_window_closing(h) {
		h.needs_redraw = true
	}
	return true, false
}

@(private = "file")
host_clock_step_subsystems :: proc(h: ^Host, dt_ms: f32) -> (changed: bool, failed: bool) {
	now := h.clock.now_ms

	// 1. App timers due at now, followed by any request_rebuild posted by them.
	timer_rebuilt, timer_failed := host_clock_fire_timers(h, now)
	if timer_failed {
		return false, true
	}
	if timer_rebuilt {
		changed = true
	}
	if !host_clock_window_closing(h) {
		rb_done, rb_failed := host_clock_drain_pending_rebuild(h)
		if rb_failed {
			return false, true
		}
		if rb_done {
			changed = true
		}
	}
	if host_clock_window_closing(h) {
		return changed, false
	}

	// 2. Periodic appearance and keymap checks (coalesced rebuild).
	prefs_changed := appearance_poll_periodic(h, now, h.clock.video_driver)
	km_changed := false
	if !host_clock_window_closing(h) {
		km_changed = keymap_tick(h, now)
	}
	if !host_clock_window_closing(h) && (prefs_changed || km_changed) {
		if !host_rebuild_frame(h) {
			return false, true
		}
		h.needs_redraw = true
		changed = true
	}
	if host_clock_window_closing(h) {
		return changed, false
	}

	// 3. Active element transitions and built-in overlay/control motion;
	// scroll physics and overlay bars follow (#440).
	if dt_ms > 0 && (transition_has_active(&h.transitions) || overlay_motion_has_active(&h.overlay_motion)) {
		if transition_advance(h, dt_ms) {
			changed = true
		}
	}
	if dt_ms > 0 && scroll_has_active_motion(h) {
		sc_changed, sc_ok := scroll_tick(h, dt_ms)
		if !sc_ok {
			return false, true
		}
		if sc_changed {
			changed = true
		}
	}

	// 4. Caret blink, animated images and tooltip delay.
	if h.text_edit.focused && caret_blink_tick(&h.caret_blink, now) {
		h.needs_redraw = true
		changed = true
	}
	if image_anim_tick(h, now) {
		h.needs_redraw = true
		changed = true
	}
	if tooltip_update(h, now) {
		h.needs_redraw = true
		changed = true
	}
	if !host_sync_text_selection(h) {
		return false, true
	}
	return changed, false
}

// host_clock_advance advances a driven host clock by delta_ms milliseconds,
// stepping chronologically through every due host/app timer and transition.
// If the step cap or same-instant loop cap is reached, advancement stops at
// h.clock.now_ms with capped = true and returns actual_advanced_ms rather than
// silently skipping or misdating callbacks.
@(private = "package")
host_clock_advance :: proc(h: ^Host, delta_ms: u64) -> (actual_advanced_ms: u64, steps: int, capped: bool, changed: bool, failed: bool) {
	if h == nil || !h.clock.driven {
		return 0, 0, false, false, false
	}
	start_ms := h.clock.now_ms
	target_ms := clock_add_u64_saturating(start_ms, delta_ms)
	same_instant_steps := 0

	for {
		if host_clock_window_closing(h) {
			break
		}
		// Drain any pending request_rebuild before computing next event.
		if rebuild_has_pending_rebuild(h.rebuild) {
			rb_done, rb_failed := host_clock_drain_pending_rebuild(h)
			if rb_failed {
				return h.clock.now_ms - start_ms, steps, false, false, true
			}
			if rb_done {
				changed = true
			}
		}
		next_ms, has_ev := host_clock_next_event_ms(h, true, target_ms)
		if !has_ev {
			break
		}
		if steps >= CLOCK_ADVANCE_MAX_STEPS {
			capped = true
			break
		}
		prev_ms := h.clock.now_ms
		if next_ms == prev_ms {
			same_instant_steps += 1
			if same_instant_steps > CLOCK_TIMERS_PER_TICK_CAP {
				capped = true
				break
			}
		} else {
			same_instant_steps = 0
		}
		h.clock.now_ms = next_ms
		dt := next_ms > prev_ms ? f32(next_ms - prev_ms) : 0
		step_changed, step_failed := host_clock_step_subsystems(h, dt)
		steps += 1
		if step_failed {
			return h.clock.now_ms - start_ms, steps, false, false, true
		}
		if step_changed {
			changed = true
		}
		// If we just ran a 0-ms step at target_ms and nothing finite/rebuild
		// remains at target_ms, stop instead of spinning on a repeating poll.
		if next_ms == prev_ms && next_ms == target_ms && !rebuild_has_pending_rebuild(h.rebuild) {
			// Check if any timer is still strictly due at target_ms.
			still_due := false
			for t in h.clock.timers {
				if t.due_ms <= target_ms {
					still_due = true
					break
				}
			}
			if !still_due {
				break
			}
		}
	}

	if !capped && !host_clock_window_closing(h) && h.clock.now_ms < target_ms {
		prev_ms := h.clock.now_ms
		h.clock.now_ms = target_ms
		dt := f32(target_ms - prev_ms)
		step_changed, step_failed := host_clock_step_subsystems(h, dt)
		steps += 1
		if step_failed {
			return h.clock.now_ms - start_ms, steps, false, false, true
		}
		if step_changed {
			changed = true
		}
	} else if !capped && !host_clock_window_closing(h) && steps == 0 {
		step_changed, step_failed := host_clock_step_subsystems(h, 0)
		if step_failed {
			return h.clock.now_ms - start_ms, steps, false, false, true
		}
		if step_changed {
			changed = true
		}
	}

	if !host_clock_window_closing(h) && h.needs_redraw {
		_ = host_present(h)
	}
	return h.clock.now_ms - start_ms, steps, capped, changed, false
}

// host_clock_settle advances a driven host clock until no finite pending work
// (one-shot app timers, pending request_rebuild, tooltip delay, keymap
// sequence timeout, or active transitions) remains, bounded by max_ms and
// max_steps. Repeating timers due before the next finite deadline still fire
// at their exact scheduled timestamps, matching host_clock_advance.
@(private = "package")
host_clock_settle :: proc(
	h: ^Host,
	max_ms: u64 = CLOCK_SETTLE_DEFAULT_MAX_MS,
	max_steps: int = CLOCK_SETTLE_DEFAULT_MAX_STEPS,
) -> (
	advanced_ms: u64,
	steps: int,
	settled: bool,
	capped: bool,
	changed: bool,
	failed: bool,
) {
	if h == nil || !h.clock.driven {
		return 0, 0, false, false, false, false
	}
	eff_max_ms := clamp(max_ms, 0, CLOCK_SETTLE_MAX_MS)
	eff_max_steps := clamp(max_steps, 1, CLOCK_SETTLE_MAX_STEPS)
	start_ms := h.clock.now_ms
	limit_ms := clock_add_u64_saturating(start_ms, eff_max_ms)

	for steps < eff_max_steps {
		if host_clock_window_closing(h) {
			break
		}
		if rebuild_has_pending_rebuild(h.rebuild) {
			rb_done, rb_failed := host_clock_drain_pending_rebuild(h)
			if rb_failed {
				return h.clock.now_ms - start_ms, steps, false, false, false, true
			}
			if rb_done {
				changed = true
			}
			steps += 1
			continue
		}
		// Check whether any finite pending work exists at all (even beyond limit_ms).
		_, any_finite := host_clock_next_event_ms(h, false, max(u64))
		if !any_finite {
			settled = true
			break
		}
		// Find next finite event within our cap.
		finite_ms, has_in_cap := host_clock_next_event_ms(h, false, limit_ms)
		if !has_in_cap {
			capped = true
			break
		}
		// Step to the earliest event (including repeating timers) <= finite_ms
		// so repeating callbacks observe their exact scheduled timestamps.
		step_ms, has_step := host_clock_next_event_ms(h, true, finite_ms)
		if !has_step {
			step_ms = finite_ms
		}
		prev_ms := h.clock.now_ms
		h.clock.now_ms = step_ms
		dt := step_ms > prev_ms ? f32(step_ms - prev_ms) : 0
		step_changed, step_failed := host_clock_step_subsystems(h, dt)
		steps += 1
		if step_failed {
			return h.clock.now_ms - start_ms, steps, false, false, false, true
		}
		if step_changed {
			changed = true
		}
	}

	if !settled && !capped && !host_clock_window_closing(h) {
		_, any_finite := host_clock_next_event_ms(h, false, max(u64))
		if !any_finite && !rebuild_has_pending_rebuild(h.rebuild) {
			settled = true
		} else {
			capped = true
		}
	}
	if !host_clock_window_closing(h) && h.needs_redraw {
		_ = host_present(h)
	}
	return h.clock.now_ms - start_ms, steps, settled, capped, changed, false
}

// --- Driver ops: "clock" (.Read), "clock-advance" (.Mutate), "clock-settle" (.Mutate) ---

@(private = "package")
clock_register_ops :: proc(srv: ^driver.Server, h: ^Host) -> driver.Host_Op_Error {
	if err := driver.server_register_op(srv, {name = "clock", access = .Read, ctx = h, handle = clock_driver_op}); err != .None {
		return err
	}
	if err := driver.server_register_op(srv, {name = "clock-advance", access = .Mutate, ctx = h, handle = clock_driver_op}); err != .None {
		return err
	}
	return driver.server_register_op(srv, {name = "clock-settle", access = .Mutate, ctx = h, handle = clock_driver_op})
}

// clock_parse_raw_u64_field validates a top-level unsigned integer field using
// driver.extract_top_level_u64 so oversized positive/negative numbers cannot
// wrap and compound JSON values ([] / {}) are rejected.
@(private = "file")
clock_parse_raw_u64_field :: proc(req: driver.Request, key: string, max_val: u64) -> (val: u64, present: bool, valid: bool) {
	if raw_obj_val, has_in_obj := req.obj[key]; has_in_obj {
		if _, is_int := raw_obj_val.(json.Integer); !is_int {
			return 0, true, false
		}
	} else if len(req.line) == 0 {
		return 0, false, true
	}

	if len(req.line) == 0 {
		iv := req.obj[key].(json.Integer)
		if iv < 0 || u64(iv) > max_val {
			return 0, true, false
		}
		return u64(iv), true, true
	}

	parsed, found, ok := driver.extract_top_level_u64(req.line, key)
	if !found {
		return 0, false, true
	}
	if !ok || parsed > max_val {
		return 0, true, false
	}
	return parsed, true, true
}

@(private = "package")
clock_reply_json :: proc(
	h: ^Host,
	has_advanced := false,
	advanced_ms: u64 = 0,
	steps: int = 0,
	has_capped := false,
	has_settle := false,
	settled := false,
	capped := false,
) -> string {
	b: strings.Builder
	strings.builder_init(&b)
	_, tip_pending := host_clock_tooltip_pending(h)
	fmt.sbprintf(
		&b,
		`{{"ok":true,"driven":%v,"now_ms":%d,"pending_timers":%d,"pending_tooltip":%v,"pending_sequence":%v,"active_transitions":%d`,
		h.clock.driven,
		host_clock_now(h),
		host_clock_pending_oneshot_count(h),
		tip_pending,
		h.keymap.pending_count > 0,
		h.transitions.active_count + h.overlay_motion.active_count,
	)
	if has_advanced {
		fmt.sbprintf(&b, `,"advanced_ms":%d,"steps":%d`, advanced_ms, steps)
	}
	if has_settle {
		fmt.sbprintf(&b, `,"settled":%v,"capped":%v`, settled, capped)
	} else if has_capped {
		fmt.sbprintf(&b, `,"capped":%v`, capped)
	}
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

@(private = "package")
clock_driver_op :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (reply: string, applied: bool) {
	_ = frame
	h := (^Host)(ctx)
	if h == nil {
		return driver.reply_error("Host_Unavailable"), false
	}

	switch req.op {
	case "clock":
		return clock_reply_json(h), false

	case "clock-advance":
		if !h.clock.driven {
			return driver.reply_error("Clock_Not_Driven"), false
		}
		ms_u64, has_ms, valid_ms := clock_parse_raw_u64_field(req, "ms", CLOCK_ADVANCE_MAX_MS)
		if !has_ms {
			return driver.reply_error("Missing_Ms"), false
		}
		if !valid_ms {
			return driver.reply_error("Invalid_Ms"), false
		}
		actual_ms, steps, capped, _, failed := host_clock_advance(h, ms_u64)
		if failed {
			return driver.reply_error("Rebuild_Failed"), false
		}
		// host_clock_advance already rebuilt and presented any dirty frame;
		// return applied=false so server_poll does not trigger a duplicate rebuild.
		return clock_reply_json(h, has_advanced = true, advanced_ms = actual_ms, steps = steps, has_capped = true, capped = capped), false

	case "clock-settle":
		if !h.clock.driven {
			return driver.reply_error("Clock_Not_Driven"), false
		}
		max_ms := CLOCK_SETTLE_DEFAULT_MAX_MS
		max_steps := CLOCK_SETTLE_DEFAULT_MAX_STEPS
		if parsed_ms, has_ms, valid_ms := clock_parse_raw_u64_field(req, "max_ms", CLOCK_SETTLE_MAX_MS); has_ms {
			if !valid_ms {
				return driver.reply_error("Invalid_Ms"), false
			}
			max_ms = parsed_ms
		}
		if parsed_steps, has_steps, valid_steps := clock_parse_raw_u64_field(req, "max_steps", u64(CLOCK_SETTLE_MAX_STEPS)); has_steps {
			if !valid_steps || parsed_steps == 0 {
				return driver.reply_error("Invalid_Steps"), false
			}
			max_steps = int(parsed_steps)
		}
		advanced_ms, steps, settled, capped, _, failed := host_clock_settle(h, max_ms, max_steps)
		if failed {
			return driver.reply_error("Rebuild_Failed"), false
		}
		return clock_reply_json(
			h,
			has_advanced = true,
			advanced_ms = advanced_ms,
			steps = steps,
			has_settle = true,
			settled = settled,
			capped = capped,
		), false
	}
	return driver.reply_error("Unknown_Operation"), false
}
