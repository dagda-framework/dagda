package sdlhost

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import sdl "vendor:sdl3"

// Startup phase timing (#185).
//
// Enabled by `--timing` or `DAGDA_TIMING=1`. Records wall-clock milliseconds
// for each startup phase from process entry through the first presented frame
// and prints a single `DAGDA_TIMING ...` line to stderr. When the caller (such
// as `dagda dev` or scripts/bench-edit-to-present.py) sets `DAGDA_SPAWN_NS` to
// the Unix nanosecond timestamp right before spawning the process,
// `process_start_ms` and `spawn_to_present_ms` include OS process-launch cost.
// Inert (a single branch on `enabled`) when off.

TIMING_ENV :: "DAGDA_TIMING"
SPAWN_NS_ENV :: "DAGDA_SPAWN_NS"

@(private = "package")
Startup_Timing :: struct {
	enabled:             bool,
	start_tick:          time.Tick,
	mark_tick:           time.Tick,
	has_spawn:           bool,
	process_start_ms:    f64,
	sdl_init_ms:         f64,
	font_init_ms:        f64,
	window_init_ms:      f64,
	dev_restore_ms:      f64,
	appearance_ms:       f64,
	first_build_ms:      f64,
	services_ms:         f64,
	first_present_ms:    f64,
	total_ms:            f64,
	spawn_to_present_ms: f64,
}

@(private = "package")
timing_env_value_enabled :: proc(v: string) -> bool {
	trimmed := strings.trim_space(v)
	if len(trimmed) == 0 {
		return false
	}
	if trimmed == "0" || strings.equal_fold(trimmed, "false") || strings.equal_fold(trimmed, "off") || strings.equal_fold(trimmed, "no") {
		return false
	}
	return true
}

@(private = "file")
timing_env_enabled :: proc() -> bool {
	v, ok := os.lookup_env(TIMING_ENV, context.temp_allocator)
	if !ok {
		return false
	}
	return timing_env_value_enabled(v)
}

@(private = "package")
startup_timing_parse_spawn_ms :: proc(raw: string, now_ns: i64) -> (ms: f64, ok: bool) {
	trimmed := strings.trim_space(raw)
	if len(trimmed) == 0 {
		return 0, false
	}
	spawn_ns, parsed := strconv.parse_i64(trimmed)
	if !parsed || spawn_ns <= 0 || now_ns < spawn_ns {
		return 0, false
	}
	// Guard against obviously stale or mismatched clocks (> 1 hour).
	diff := now_ns - spawn_ns
	if diff > 3600 * 1_000_000_000 {
		return 0, false
	}
	return f64(diff) / 1_000_000.0, true
}

@(private = "package")
startup_timing_begin :: proc(flag: bool) -> (t: Startup_Timing) {
	if !flag && !timing_env_enabled() {
		return
	}
	t.enabled = true
	now_ns := time.to_unix_nanoseconds(time.now())
	t.start_tick = time.tick_now()
	t.mark_tick = t.start_tick
	if raw, ok := os.lookup_env(SPAWN_NS_ENV, context.temp_allocator); ok {
		t.process_start_ms, t.has_spawn = startup_timing_parse_spawn_ms(raw, now_ns)
		// Measured from this process's own spawn; don't hand it to children.
		_ = os.unset_env(SPAWN_NS_ENV)
	}
	return
}

@(private = "package")
startup_timing_phase :: proc(t: ^Startup_Timing, dst: ^f64) {
	if !t.enabled {
		return
	}
	now := time.tick_now()
	dst^ = time.duration_milliseconds(time.tick_diff(t.mark_tick, now))
	t.mark_tick = now
}

@(private = "package")
startup_timing_format :: proc(t: ^Startup_Timing, video_driver, renderer_name: string, headless: bool, allocator := context.temp_allocator) -> string {
	vd := len(video_driver) > 0 ? video_driver : "unknown"
	rn := len(renderer_name) > 0 ? renderer_name : "unknown"
	return fmt.aprintf(
		"DAGDA_TIMING video=%s renderer=%s headless=%v process_start_ms=%.3f sdl_init_ms=%.3f font_init_ms=%.3f window_init_ms=%.3f dev_restore_ms=%.3f appearance_ms=%.3f first_build_ms=%.3f services_ms=%.3f first_present_ms=%.3f total_ms=%.3f spawn_to_present_ms=%.3f",
		vd, rn, headless,
		t.process_start_ms,
		t.sdl_init_ms,
		t.font_init_ms,
		t.window_init_ms,
		t.dev_restore_ms,
		t.appearance_ms,
		t.first_build_ms,
		t.services_ms,
		t.first_present_ms,
		t.total_ms,
		t.spawn_to_present_ms,
		allocator = allocator,
	)
}

@(private = "package")
startup_timing_emit :: proc(t: ^Startup_Timing, h: ^Host, headless: bool) {
	if !t.enabled {
		return
	}
	now := time.tick_now()
	t.total_ms = time.duration_milliseconds(time.tick_diff(t.start_tick, now))
	t.spawn_to_present_ms = t.has_spawn ? t.process_start_ms + t.total_ms : t.total_ms
	vd := string(sdl.GetCurrentVideoDriver())
	rn := h != nil && h.renderer != nil ? string(sdl.GetRendererName(h.renderer)) : ""
	line := startup_timing_format(t, vd, rn, headless, context.temp_allocator)
	fmt.eprintln(line)
	_ = os.flush(os.stderr)
}
