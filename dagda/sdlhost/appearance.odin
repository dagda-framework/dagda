package sdlhost

import "base:runtime"
import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// System appearance, reduced motion, and platform font defaults (issue #170,
// coordinated with #161 reduced motion).
//
// Platform-specific OS queries are factored into appearance_linux.odin,
// appearance_darwin.odin, and appearance_windows.odin so host.odin stays free
// of OS-specific code.
//
// Deterministic test overrides (checked after platform query, before delivery):
//   DAGDA_APPEARANCE_SCHEME=light|dark
//   DAGDA_APPEARANCE_ACCENT=#RRGGBB|#RRGGBBAA
//   DAGDA_APPEARANCE_TEXT_SCALE=<float in 0.5..4.0>
//   DAGDA_APPEARANCE_CONTRAST=normal|high
//   DAGDA_REDUCED_MOTION=1|true|0|false
//   DAGDA_OVERLAY_MOTION=1|true|0|false         (default overlay fades, #438)
//   DAGDA_APPEARANCE_UI_FONT="Family 11"|none   (desktop interface font, #307)
//
// Headless runs (--snap / --tree) pin to dagda.appearance_default() plus any
// explicit env overrides above so captures remain deterministic across hosts.

APPEARANCE_POLL_INTERVAL_MS :: u64(1000)

// Appearance_Change_Handler is invoked on the host thread when the system
// appearance changes. The host rebuilds the frame once after notifying the app.
Appearance_Change_Handler :: #type proc(user_data: rawptr, appearance: dagda.System_Appearance)

APPEARANCE_LOCALE_MAX_BYTES :: 63

@(private = "package")
Appearance_Override_Mask :: enum u8 {
	Scheme,
	Accent,
	Text_Scale,
	Contrast,
	Reduced_Motion,
	Locale,
	Palette,
	Scrollbar_Style,
	Reduce_Transparency,
}
@(private = "package")
Appearance_Override_Set :: bit_set[Appearance_Override_Mask]

@(private = "package")
Appearance_State :: struct {
	initialized:         bool,
	headless:            bool,
	current:             dagda.System_Appearance,
	locale_buf:          [APPEARANCE_LOCALE_MAX_BYTES + 1]u8,
	locale_len:          int,
	ui_font_family_buf:  [APPEARANCE_FONT_FAMILY_MAX_BYTES + 1]u8,
	ui_font_family_len:  int,
	override_mask:       Appearance_Override_Set,
	override_val:        dagda.System_Appearance,
	override_locale_buf: [APPEARANCE_LOCALE_MAX_BYTES + 1]u8,
	override_locale_len: int,
	last_poll_ms:        u64,
	// Omarchy desktop palette watcher (#308, appearance_omarchy.odin).
	omarchy_root_buf:          [1024]u8,
	omarchy_root_len:          int,
	omarchy_forced:            bool, // a test-only state root was supplied
	omarchy_parse_ok:          bool,
	omarchy_seen_buf:          [256]u8,
	omarchy_seen_len:          int,
	omarchy_seen:              bool,
	omarchy_pending_buf:       [256]u8,
	omarchy_pending_len:       int,
	omarchy_has_pending:       bool,
	omarchy_pending_since_ms:  u64,
	system_locale_buf: [APPEARANCE_LOCALE_MAX_BYTES]u8,
	system_locale_len: int,
}

@(private = "package")
Platform_Font_Ref :: struct {
	path:       string,
	face_index: c.long, // >= 0: explicit TTC/font face index; < 0: match face_hint inside collection
	face_hint:  string, // optional PostScript or family name for TTC face matching
}

@(private = "package")
Platform_Font_List :: struct {
	primary:   Platform_Font_Ref,
	fallbacks: [dynamic]Platform_Font_Ref,
}

@(private = "package")
platform_font_ref_destroy :: proc(r: ^Platform_Font_Ref) {
	delete(r.path)
	delete(r.face_hint)
	r^ = {}
}

@(private = "package")
platform_font_list_destroy :: proc(l: ^Platform_Font_List) {
	platform_font_ref_destroy(&l.primary)
	for &f in l.fallbacks {
		platform_font_ref_destroy(&f)
	}
	delete(l.fallbacks)
	l^ = {}
}

@(private = "package")
platform_font_ref_same :: proc(a, b: Platform_Font_Ref) -> bool {
	if a.path != b.path { return false }
	if a.face_index >= 0 && b.face_index >= 0 {
		return a.face_index == b.face_index
	}
	if len(a.face_hint) > 0 || len(b.face_hint) > 0 {
		return a.face_hint == b.face_hint
	}
	return a.face_index == b.face_index
}

@(private = "package")
platform_font_list_set_primary :: proc(l: ^Platform_Font_List, path: string, face_index: c.long = 0, face_hint: string = "") -> bool {
	if len(path) == 0 { return false }
	p_clone, perr := strings.clone(path)
	if perr != nil || len(p_clone) != len(path) {
		delete(p_clone)
		return false
	}
	h_clone: string
	if len(face_hint) > 0 {
		herr: runtime.Allocator_Error
		h_clone, herr = strings.clone(face_hint)
		if herr != nil || len(h_clone) != len(face_hint) {
			delete(h_clone)
			delete(p_clone)
			return false
		}
	}
	platform_font_ref_destroy(&l.primary)
	l.primary = {path = p_clone, face_index = face_index, face_hint = h_clone}
	return true
}

@(private = "package")
platform_font_list_add_fallback :: proc(l: ^Platform_Font_List, path: string, face_index: c.long = 0, face_hint: string = "") -> bool {
	if len(path) == 0 { return false }
	probe := Platform_Font_Ref{path = path, face_index = face_index, face_hint = face_hint}
	if platform_font_ref_same(l.primary, probe) { return false }
	for existing in l.fallbacks {
		if platform_font_ref_same(existing, probe) { return false }
	}
	p_clone, perr := strings.clone(path)
	if perr != nil || len(p_clone) != len(path) {
		delete(p_clone)
		return false
	}
	h_clone: string
	if len(face_hint) > 0 {
		herr: runtime.Allocator_Error
		h_clone, herr = strings.clone(face_hint)
		if herr != nil || len(h_clone) != len(face_hint) {
			delete(h_clone)
			delete(p_clone)
			return false
		}
	}
	prev_len := len(l.fallbacks)
	if _, err := append(&l.fallbacks, Platform_Font_Ref{path = p_clone, face_index = face_index, face_hint = h_clone}); err != nil || len(l.fallbacks) != prev_len + 1 {
		delete(p_clone)
		delete(h_clone)
		return false
	}
	return true
}

// system_appearance returns the host's current normalized System_Appearance.
// Safe to call from App.view/canvas builders and host callbacks. Outside a
// live host, returns dagda.appearance_default() with any env overrides applied.
system_appearance :: proc() -> dagda.System_Appearance {
	h := dispatch_host != nil ? dispatch_host : callback_host
	if h != nil && h.appearance.initialized {
		return h.appearance.current
	}
	return appearance_apply_env_overrides(dagda.appearance_default())
}

// reduced_motion reports whether the user prefers reduced motion (from OS
// accessibility settings, DAGDA_REDUCED_MOTION, or --control-stdin override).
// Provided as the shared query contract for #161 transitions and animations.
reduced_motion :: proc() -> bool {
	return system_appearance().reduced_motion
}

// reduce_transparency reports whether the user prefers reduced window
// transparency/vibrancy (from OS accessibility settings,
// DAGDA_REDUCE_TRANSPARENCY, --control-stdin, or driver prefer override, #439).
reduce_transparency :: proc() -> bool {
	return system_appearance().reduce_transparency
}

// default_font_path returns the primary font file path loaded by the active
// host, or "" outside a live host.
default_font_path :: proc() -> string {
	h := dispatch_host != nil ? dispatch_host : callback_host
	if h == nil || !h.font.loaded {
		return ""
	}
	return h.font.font_path
}

// Loaded_Font_Info reports metadata directly from the live primary FT_Face
// currently used by the host for text rendering.
Loaded_Font_Info :: struct {
	path:       string,
	face_index: int,
	family:     string,
	style:      string,
	postscript: string,
}

// loaded_font_info reads the primary font path and live FT_Face metadata
// (face_index, family_name, style_name, PostScript name) from the active host.
loaded_font_info :: proc() -> (info: Loaded_Font_Info, ok: bool) {
	h := dispatch_host != nil ? dispatch_host : callback_host
	if h == nil || !h.font.loaded || h.font.face == nil {
		return {}, false
	}
	face := h.font.face
	info.path = h.font.font_path
	info.face_index = int(face.face_index)
	if face.family_name != nil {
		info.family = string(face.family_name)
	}
	if face.style_name != nil {
		info.style = string(face.style_name)
	}
	if ps := FT_Get_Postscript_Name(face); ps != nil {
		info.postscript = string(ps)
	}
	return info, true
}

@(private = "package")
Appearance_Palette :: struct {
	letterbox:    sdl.Color,
	canvas_bg:    sdl.Color,
	window_bg:    sdl.Color,
	label_bg:     sdl.Color,
	label_border: sdl.Color,
	label_text:   sdl.Color,
}

// appearance_palette returns the host chrome colors for the active color scheme.
// Dark (and headless default) preserves the exact legacy RGB values so existing
// --snap tests remain byte-identical.
@(private = "package")
appearance_palette :: proc(h: ^Host) -> Appearance_Palette {
	if h != nil && h.appearance.initialized && h.appearance.current.color_scheme == .Light {
		if h.appearance.current.contrast == .High {
			return {
				letterbox    = {235, 238, 242, 255},
				canvas_bg    = {255, 255, 255, 255},
				window_bg    = {255, 255, 255, 255},
				label_bg     = {248, 249, 252, 255},
				label_border = {24, 28, 36, 255},
				label_text   = {0, 0, 0, 255},
			}
		}
		return {
			letterbox    = {228, 232, 238, 255},
			canvas_bg    = {246, 248, 251, 255},
			window_bg    = {244, 246, 250, 255},
			label_bg     = {255, 255, 255, 255},
			label_border = {206, 212, 222, 255},
			label_text   = {20, 24, 32, 255},
		}
	}
	return {
		letterbox    = {14, 16, 22, 255},
		canvas_bg    = {26, 31, 42, 255},
		window_bg    = {22, 25, 32, 255},
		label_bg     = {31, 36, 47, 255},
		label_border = {56, 65, 84, 255},
		label_text   = LABEL_TEXT_COLOR,
	}
}

@(private = "package")
appearance_parse_hex_color :: proc(s: string) -> (c: dagda.Color, ok: bool) {
	t := strings.trim_space(s)
	if strings.has_prefix(t, "#") {
		t = t[1:]
	}
	if len(t) != 6 && len(t) != 8 {
		return {}, false
	}
	parse_byte :: proc(h: string) -> (u8, bool) {
		v, parsed := strconv.parse_u64_of_base(h, 16)
		if !parsed || v > 255 {
			return 0, false
		}
		return u8(v), true
	}
	r, ok_r := parse_byte(t[0:2])
	g, ok_g := parse_byte(t[2:4])
	b, ok_b := parse_byte(t[4:6])
	a: u8 = 255
	ok_a := true
	if len(t) == 8 {
		a, ok_a = parse_byte(t[6:8])
	}
	if !ok_r || !ok_g || !ok_b || !ok_a {
		return {}, false
	}
	return {r, g, b, a}, true
}

@(private = "package")
appearance_parse_bool :: proc(s: string) -> (val: bool, ok: bool) {
	t := strings.trim_space(s)
	switch t {
	case "1", "true", "TRUE", "True", "yes", "on":
		return true, true
	case "0", "false", "FALSE", "False", "no", "off":
		return false, true
	}
	return false, false
}

@(private = "package")
appearance_apply_env_overrides :: proc(base: dagda.System_Appearance) -> dagda.System_Appearance {
	out := base
	if v, ok := os.lookup_env("DAGDA_APPEARANCE_SCHEME", context.allocator); ok {
		defer delete(v)
		switch strings.trim_space(v) {
		case "light", "LIGHT", "Light": out.color_scheme = .Light
		case "dark", "DARK", "Dark":    out.color_scheme = .Dark
		}
	}
	if v, ok := os.lookup_env("DAGDA_APPEARANCE_ACCENT", context.allocator); ok {
		defer delete(v)
		tv := strings.trim_space(v)
		if tv == "none" || tv == "NONE" || tv == "None" {
			out.has_accent = false
		} else if col, col_ok := appearance_parse_hex_color(tv); col_ok {
			out.accent = col
			out.has_accent = true
		}
	}
	if v, ok := os.lookup_env("DAGDA_APPEARANCE_TEXT_SCALE", context.allocator); ok {
		defer delete(v)
		if f, fok := strconv.parse_f32(strings.trim_space(v)); fok {
			out.text_scale = f
		}
	}
	if v, ok := os.lookup_env("DAGDA_APPEARANCE_CONTRAST", context.allocator); ok {
		defer delete(v)
		switch strings.trim_space(v) {
		case "high", "HIGH", "High", "1", "true":   out.contrast = .High
		case "normal", "NORMAL", "Normal", "0", "false": out.contrast = .Normal
		}
	}
	if v, ok := os.lookup_env("DAGDA_REDUCED_MOTION", context.allocator); ok {
		defer delete(v)
		if b, bok := appearance_parse_bool(v); bok {
			out.reduced_motion = b
		}
	}
	if v, ok := os.lookup_env("DAGDA_REDUCE_TRANSPARENCY", context.allocator); ok {
		defer delete(v)
		if b, bok := appearance_parse_bool(v); bok {
			out.reduce_transparency = b
		}
	}
	if v, ok := os.lookup_env("DAGDA_SCROLLBAR_STYLE", context.allocator); ok {
		defer delete(v)
		switch strings.to_lower(strings.trim_space(v), context.temp_allocator) {
		case "overlay", "auto", "whenscrolling": out.scrollbar_style = .Overlay
		case "always", "classic":                out.scrollbar_style = .Always
		}
	}
	appearance_env_ui_font(&out)
	return dagda.appearance_normalize(out)
}

@(private = "file")
appearance_apply_control_overrides :: proc(s: ^Appearance_State, base: dagda.System_Appearance) -> dagda.System_Appearance {
	out := base
	if .Scheme in s.override_mask         { out.color_scheme = s.override_val.color_scheme }
	if .Accent in s.override_mask         { out.accent = s.override_val.accent; out.has_accent = s.override_val.has_accent }
	if .Text_Scale in s.override_mask     { out.text_scale = s.override_val.text_scale }
	if .Contrast in s.override_mask       { out.contrast = s.override_val.contrast }
	if .Reduced_Motion in s.override_mask      { out.reduced_motion = s.override_val.reduced_motion }
	if .Reduce_Transparency in s.override_mask { out.reduce_transparency = s.override_val.reduce_transparency }
	if .Scrollbar_Style in s.override_mask     { out.scrollbar_style = s.override_val.scrollbar_style }
	if .Locale in s.override_mask         { out.locale = string(s.override_locale_buf[:s.override_locale_len]) }
	if .Palette in s.override_mask {
		out.desktop_palette = s.override_val.desktop_palette
		out.palette_source = s.override_val.palette_source
		if palette, has := out.desktop_palette.?; has {
			out.accent = palette.accent
			out.has_accent = true
		}
	}
	return dagda.appearance_normalize(out)
}

@(private = "package")
appearance_sdl_color_scheme :: proc() -> dagda.Color_Scheme {
	#partial switch sdl.GetSystemTheme() {
	case .LIGHT: return .Light
	case .DARK:  return .Dark
	}
	return .Unspecified
}

@(private = "package")
appearance_query_effective :: proc(s: ^Appearance_State) -> dagda.System_Appearance {
	base: dagda.System_Appearance
	if s.headless {
		base = dagda.appearance_default()
	} else {
		base = platform_query_appearance()
		if base.color_scheme == .Unspecified {
			base.color_scheme = .Dark
		}
	}
	base.locale = string(s.system_locale_buf[:s.system_locale_len])
	base = omarchy_apply_appearance(s, base)
	with_env := appearance_apply_env_overrides(base)
	return appearance_apply_control_overrides(s, with_env)
}

@(private = "package")
appearance_is_headless_driver :: proc(video_driver: string) -> bool {
	return video_driver == "dummy" || video_driver == "offscreen"
}

@(private = "package")
appearance_use_system_fonts :: proc(deterministic: bool) -> bool {
	if v, ok := os.lookup_env("DAGDA_FONT_SYSTEM", context.allocator); ok {
		defer delete(v)
		if b, bok := appearance_parse_bool(v); bok {
			return b
		}
	}
	return !deterministic
}

@(private = "file")
appearance_store_current :: proc(s: ^Appearance_State, next: dagda.System_Appearance) {
	n := min(len(next.locale), APPEARANCE_LOCALE_MAX_BYTES)
	copy(s.locale_buf[:n], next.locale[:n])
	s.locale_len = n
	// The family is cut on a UTF-8 boundary to fit its buffer.
	fam := next.ui_font_family
	f := min(len(fam), APPEARANCE_FONT_FAMILY_MAX_BYTES)
	for f > 0 && f < len(fam) && (fam[f] & 0xC0) == 0x80 {
		f -= 1
	}
	copy(s.ui_font_family_buf[:f], fam[:f])
	s.ui_font_family_len = f
	s.current = next
	s.current.locale = string(s.locale_buf[:s.locale_len])
	s.current.ui_font_family = string(s.ui_font_family_buf[:s.ui_font_family_len])
}

@(private = "package")
appearance_init :: proc(h: ^Host, headless: bool) {
	h.appearance = {
		initialized  = true,
		headless     = headless,
		last_poll_ms = host_clock_now(h),
	}
	read_system_locale(h)
	omarchy_watch_init(&h.appearance)
	appearance_store_current(&h.appearance, appearance_query_effective(&h.appearance))
	omarchy_watch_seed(&h.appearance)
	h.system_reduced_motion = h.appearance.current.reduced_motion
	// First apply of App.palette's title bar colours, now that the system
	// scheme is known; windows with colours are still hidden here (#449).
	title_bar_color_sync(h)
	// First apply of native window materials (#439), respecting headless and
	// reduce_transparency before the first frame paints.
	material_init(h, headless)
}

// appearance_refresh re-queries the OS appearance (plus overrides) and, if
// anything changed, updates h.appearance.current, notifies App.on_appearance,
// and returns true so the host rebuilds the frame.
@(private = "package")
appearance_refresh :: proc(h: ^Host) -> bool {
	if !h.appearance.initialized {
		return false
	}
	next := appearance_query_effective(&h.appearance)
	if dagda.appearance_equal(h.appearance.current, next) {
		return false
	}
	font_changed := next.ui_font_family != h.appearance.current.ui_font_family ||
		next.ui_font_size != h.appearance.current.ui_font_size
	appearance_store_current(&h.appearance, next)
	if font_changed && !h.appearance.headless {
		// The desktop font changed (#307): a live host that draws with the
		// system UI font loads the new one before the app rebuilds.
		_ = font_reload_system_primary(&h.font)
	}
	// SDL resets Windows dark mode on a desktop theme change (#449).
	title_bar_color_invalidate(h)
	// Live reduce_transparency or color scheme changes immediately update OS
	// window materials so on_appearance and the rebuilt frame see the new state (#439).
	material_invalidate(h)
	material_sync(h)
	h.system_reduced_motion = h.appearance.current.reduced_motion
	if h.appearance.current.scrollbar_style != .Overlay {
		scroll_clear_overlay_state(h)
	}
	if host_reduced_motion(h) {
		_ = transition_advance(h, 0)
		image_anim_apply_reduced_motion(h)
		scroll_apply_reduced_motion(h)
	}
	if h.app.on_appearance != nil {
		prev_host := dispatch_host
		dispatch_host = h
		defer dispatch_host = prev_host
		h.app.on_appearance(h.app.user_data, h.appearance.current)
	}
	return true
}

// appearance_poll_periodic checks for OS appearance changes that SDL does not
// deliver as SDL_EVENT_SYSTEM_THEME_CHANGED (such as reduced motion, high
// contrast, text scale, or accent colour) at a bounded 1s cadence on live
// desktop runs. Skipped on headless runs and dummy/offscreen video drivers.
@(private = "package")
appearance_poll_periodic :: proc(h: ^Host, now_ms: u64, video_driver: string) -> bool {
	if !h.appearance.initialized {
		return false
	}
	// Headless and dummy/offscreen runs stay deterministic, except when a
	// test supplied an Omarchy state root (#308), which opts the watcher in.
	forced := h.appearance.omarchy_forced
	if h.appearance.headless && !forced {
		return false
	}
	if (video_driver == "dummy" || video_driver == "offscreen") && !forced {
		return false
	}
	if now_ms < appearance_next_poll_ms(h) {
		return false
	}
	h.appearance.last_poll_ms = now_ms
	if omarchy_poll_generation(h, now_ms) {
		return true
	}
	return appearance_refresh(h)
}

// appearance_next_poll_ms is when the next periodic poll is due: the first
// whole multiple of APPEARANCE_POLL_INTERVAL_MS after the last poll, on the
// host clock. Every window of a multi-window app polls on the same
// boundaries, so their polls share one loop pass instead of each waking the
// loop at its own time.
@(private = "package")
appearance_next_poll_ms :: proc(h: ^Host) -> u64 {
	return (h.appearance.last_poll_ms / APPEARANCE_POLL_INTERVAL_MS + 1) * APPEARANCE_POLL_INTERVAL_MS
}

// appearance_wait_ms shortens an idle wait to the next periodic appearance
// poll, so the poll runs on time without the loop waking more often.
@(private = "package")
appearance_wait_ms :: proc(h: ^Host, now_ms: u64, video_driver: string, wait: c.int) -> c.int {
	if !h.appearance.initialized || wait <= 0 {
		return wait
	}
	forced := h.appearance.omarchy_forced
	if (h.appearance.headless || video_driver == "dummy" || video_driver == "offscreen") && !forced {
		return wait
	}
	next := appearance_next_poll_ms(h)
	if next <= now_ms {
		return 0
	}
	return c.int(min(u64(wait), next - now_ms))
}

// appearance_apply_control_line handles `--control-stdin` lines of the form:
//   appearance scheme=light|dark contrast=normal|high reduced_motion=0|1 text_scale=1.25 accent=#rrggbb
//   appearance reset
@(private = "package")
appearance_apply_control_line :: proc(h: ^Host, args_str: string) -> (changed: bool, ok: bool) {
	fields := strings.fields(args_str)
	defer delete(fields)
	if len(fields) == 0 {
		return false, false
	}
	next_mask := h.appearance.override_mask
	next_val := h.appearance.override_val
	for f in fields {
		if f == "reset" {
			next_mask = {}
			next_val = {}
			continue
		}
		eq := strings.index_byte(f, '=')
		if eq <= 0 || eq + 1 >= len(f) {
			return false, false
		}
		k := f[:eq]
		v := f[eq + 1:]
		switch k {
		case "scheme":
			switch v {
			case "light": next_val.color_scheme = .Light
			case "dark":  next_val.color_scheme = .Dark
			case: return false, false
			}
			next_mask += {.Scheme}
		case "contrast":
			switch v {
			case "normal": next_val.contrast = .Normal
			case "high":   next_val.contrast = .High
			case: return false, false
			}
			next_mask += {.Contrast}
		case "reduced_motion":
			b, bok := appearance_parse_bool(v)
			if !bok { return false, false }
			next_val.reduced_motion = b
			next_mask += {.Reduced_Motion}
		case "reduce_transparency":
			b, bok := appearance_parse_bool(v)
			if !bok { return false, false }
			next_val.reduce_transparency = b
			next_mask += {.Reduce_Transparency}
		case "text_scale":
			tf, tok := strconv.parse_f32(v)
			if !tok { return false, false }
			next_val.text_scale = tf
			next_mask += {.Text_Scale}
		case "accent":
			if v == "none" {
				next_val.has_accent = false
				next_val.accent = dagda.APPEARANCE_DEFAULT_ACCENT
			} else {
				col, cok := appearance_parse_hex_color(v)
				if !cok { return false, false }
				next_val.accent = col
				next_val.has_accent = true
			}
			next_mask += {.Accent}
		case:
			return false, false
		}
	}
	h.appearance.override_mask = next_mask
	h.appearance.override_val = next_val
	return appearance_refresh(h), true
}

// --- Driver ops: {"op":"appearance"} (.Read) and {"op":"prefer"} (.Mutate) ---

@(private = "package")
appearance_register_ops :: proc(srv: ^driver.Server, h: ^Host) -> driver.Host_Op_Error {
	if srv == nil || h == nil {
		return .Invalid
	}
	if err := driver.server_register_op(srv, {
		name   = "appearance",
		access = .Read,
		ctx    = h,
		handle = host_driver_appearance_op,
	}); err != .None {
		return err
	}
	return driver.server_register_op(srv, {
		name   = "prefer",
		access = .Mutate,
		ctx    = h,
		handle = host_driver_prefer_op,
	})
}

@(private = "file")
appearance_format_json :: proc(h: ^Host, include_changed := false, changed := false) -> string {
	ap := h.appearance.current
	b: strings.Builder
	strings.builder_init(&b)
	strings.write_string(&b, "{\"ok\":true,\"color_scheme\":")
	driver.write_json_string(&b, dagda.color_scheme_name(ap.color_scheme))
	strings.write_string(&b, ",\"contrast\":")
	driver.write_json_string(&b, dagda.contrast_mode_name(ap.contrast))
	strings.write_string(&b, ap.reduced_motion ? ",\"reduced_motion\":true" : ",\"reduced_motion\":false")
	strings.write_string(&b, ",\"text_scale\":")
	driver.write_f32_exact(&b, ap.text_scale)
	strings.write_string(&b, ap.has_accent ? ",\"has_accent\":true" : ",\"has_accent\":false")
	fmt.sbprintf(&b, ",\"accent\":\"#%02x%02x%02x%02x\"", ap.accent.r, ap.accent.g, ap.accent.b, ap.accent.a)
	strings.write_string(&b, ",\"locale\":")
	driver.write_json_string(&b, ap.locale)
	strings.write_string(&b, ",\"ui_font_family\":")
	driver.write_json_string(&b, ap.ui_font_family)
	strings.write_string(&b, ",\"ui_font_size\":")
	driver.write_f32_exact(&b, ap.ui_font_size)
	strings.write_string(&b, ",\"palette_source\":")
	driver.write_json_string(&b, dagda.palette_source_name(ap.palette_source))
	if palette, has := ap.desktop_palette.?; has {
		strings.write_string(&b, ",\"desktop_palette\":{")
		fmt.sbprintf(&b, "\"window\":\"#%02x%02x%02x%02x\",\"pane\":\"#%02x%02x%02x%02x\",\"hover\":\"#%02x%02x%02x%02x\",\"border\":\"#%02x%02x%02x%02x\",\"text\":\"#%02x%02x%02x%02x\",\"dim_text\":\"#%02x%02x%02x%02x\",\"accent\":\"#%02x%02x%02x%02x\",\"selection\":\"#%02x%02x%02x%02x\",\"danger\":\"#%02x%02x%02x%02x\"",
			palette.window.r, palette.window.g, palette.window.b, palette.window.a,
			palette.pane.r, palette.pane.g, palette.pane.b, palette.pane.a,
			palette.hover.r, palette.hover.g, palette.hover.b, palette.hover.a,
			palette.border.r, palette.border.g, palette.border.b, palette.border.a,
			palette.text.r, palette.text.g, palette.text.b, palette.text.a,
			palette.dim_text.r, palette.dim_text.g, palette.dim_text.b, palette.dim_text.a,
			palette.accent.r, palette.accent.g, palette.accent.b, palette.accent.a,
			palette.selection.r, palette.selection.g, palette.selection.b, palette.selection.a,
			palette.danger.r, palette.danger.g, palette.danger.b, palette.danger.a)
		strings.write_byte(&b, '}')
	} else {
		strings.write_string(&b, ",\"desktop_palette\":null")
	}
	strings.write_string(&b, ",\"font_path\":")
	driver.write_json_string(&b, h.font.loaded ? h.font.font_path : "")
	// The face actually loaded, as FreeType names it, and why it was chosen:
	// a path alone does not say "Segoe UI Variable" or "SF Pro".
	family, style_name := "", ""
	if h.font.loaded && h.font.face != nil {
		if h.font.face.family_name != nil { family = string(h.font.face.family_name) }
		if h.font.face.style_name != nil { style_name = string(h.font.face.style_name) }
	}
	strings.write_string(&b, ",\"font_family\":")
	driver.write_json_string(&b, family)
	strings.write_string(&b, ",\"font_style\":")
	driver.write_json_string(&b, style_name)
	strings.write_string(&b, ",\"font_source\":")
	driver.write_json_string(&b, font_primary_source_name(h.font.primary_source))
	strings.write_string(&b, ",\"scrollbar_style\":")
	driver.write_json_string(&b, dagda.scrollbar_style_name(ap.scrollbar_style))
	strings.write_string(&b, ap.reduce_transparency ? ",\"reduce_transparency\":true" : ",\"reduce_transparency\":false")
	strings.write_string(&b, ",\"material_requested\":")
	driver.write_json_string(&b, dagda.window_material_name(material_requested_of(h)))
	strings.write_string(&b, ",\"material_active\":")
	driver.write_json_string(&b, dagda.window_material_name(material_active_of(h)))
	strings.write_string(&b, material_transparent_of(h) ? ",\"transparent\":true" : ",\"transparent\":false")
	if include_changed {
		strings.write_string(&b, changed ? ",\"changed\":true" : ",\"changed\":false")
	}
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

@(private = "package")
host_driver_appearance_op :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (reply: string, applied: bool) {
	_ = frame
	_ = req
	h := (^Host)(ctx)
	if h == nil {
		return driver.reply_error("Host_Unavailable"), false
	}
	return appearance_format_json(h), false
}

@(private = "file")
prefer_parse_number :: proc(v: json.Value) -> (f: f32, ok: bool) {
	#partial switch val in v {
	case json.Float:
		if math.is_nan(val) || math.is_inf(val) {
			return 0, false
		}
		return f32(val), true
	case json.Integer:
		return f32(val), true
	}
	return 0, false
}

@(private = "file")
prefer_parse_desktop_palette :: proc(current: dagda.System_Appearance, obj: json.Object) -> (dagda.Desktop_Palette, bool) {
	palette, has := current.desktop_palette.?
	if !has {
		palette = {
			window = {22, 25, 32, 255}, pane = {31, 36, 47, 255}, hover = {52, 60, 78, 255},
			border = {56, 65, 84, 255}, text = {240, 244, 250, 255}, dim_text = {160, 170, 185, 255},
			accent = dagda.APPEARANCE_DEFAULT_ACCENT, selection = {58, 118, 212, 255}, danger = {214, 69, 69, 255},
		}
	}
	for key, val in obj {
		s, is_str := val.(json.String)
		if !is_str {
			return {}, false
		}
		col, ok_col := appearance_parse_hex_color(s)
		if !ok_col {
			return {}, false
		}
		switch key {
		case "window":    palette.window = col
		case "pane":      palette.pane = col
		case "hover":     palette.hover = col
		case "border":    palette.border = col
		case "text":      palette.text = col
		case "dim_text":  palette.dim_text = col
		case "accent":    palette.accent = col
		case "selection": palette.selection = col
		case "danger":    palette.danger = col
		case: return {}, false
		}
	}
	return dagda.desktop_palette_fix_contrast(palette), true
}

@(private = "package")
host_driver_prefer_op :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (reply: string, applied: bool) {
	_ = frame
	h := (^Host)(ctx)
	if h == nil {
		return driver.reply_error("Host_Unavailable"), false
	}
	if !h.appearance.initialized {
		appearance_init(h, false)
	}

	next_mask := h.appearance.override_mask
	next_val := h.appearance.override_val
	next_loc_buf := h.appearance.override_locale_buf
	next_loc_len := h.appearance.override_locale_len
	any_field := false
	saw_palette, saw_source := false, false

	// Process "reset": true first so callers can combine reset with new overrides.
	if raw_reset, has_reset := req.obj["reset"]; has_reset {
		b_reset, is_bool := raw_reset.(json.Boolean)
		if !is_bool {
			return driver.reply_error("Invalid_Preference"), false
		}
		any_field = true
		if b_reset {
			next_mask = {}
			next_val = {}
			next_loc_len = 0
		}
	}

	for key, val in req.obj {
		switch key {
		case "op", "window", "reset":
			continue
		case "appearance", "scheme", "color_scheme":
			s, is_str := val.(json.String)
			if !is_str {
				return driver.reply_error("Invalid_Preference"), false
			}
			switch strings.to_lower(s, context.temp_allocator) {
			case "light": next_val.color_scheme = .Light
			case "dark":  next_val.color_scheme = .Dark
			case: return driver.reply_error("Invalid_Preference"), false
			}
			next_mask += {.Scheme}
			any_field = true
		case "text_scale", "text_size":
			tf, ok_f := prefer_parse_number(val)
			if !ok_f || tf <= 0 || math.is_nan(tf) || math.is_inf(tf) {
				return driver.reply_error("Invalid_Preference"), false
			}
			next_val.text_scale = tf
			next_mask += {.Text_Scale}
			any_field = true
		case "reduced_motion":
			b, is_bool := val.(json.Boolean)
			if !is_bool {
				return driver.reply_error("Invalid_Preference"), false
			}
			next_val.reduced_motion = b
			next_mask += {.Reduced_Motion}
			any_field = true
		case "reduce_transparency":
			b, is_bool := val.(json.Boolean)
			if !is_bool {
				return driver.reply_error("Invalid_Preference"), false
			}
			next_val.reduce_transparency = b
			next_mask += {.Reduce_Transparency}
			any_field = true
		case "high_contrast":
			b, is_bool := val.(json.Boolean)
			if !is_bool {
				return driver.reply_error("Invalid_Preference"), false
			}
			next_val.contrast = b ? .High : .Normal
			next_mask += {.Contrast}
			any_field = true
		case "contrast":
			s, is_str := val.(json.String)
			if !is_str {
				return driver.reply_error("Invalid_Preference"), false
			}
			switch strings.to_lower(s, context.temp_allocator) {
			case "normal": next_val.contrast = .Normal
			case "high":   next_val.contrast = .High
			case: return driver.reply_error("Invalid_Preference"), false
			}
			next_mask += {.Contrast}
			any_field = true
		case "locale":
			s, is_str := val.(json.String)
			if !is_str { return driver.reply_error("Invalid_Preference"), false }
			if err := prepare_locale_override(h, s, &next_mask, next_loc_buf[:], &next_loc_len); err != "" {
				return driver.reply_error(err), false
			}
			any_field = true
		case "accent":
			s, is_str := val.(json.String)
			if !is_str {
				return driver.reply_error("Invalid_Preference"), false
			}
			if strings.to_lower(s, context.temp_allocator) == "none" {
				next_val.has_accent = false
				next_val.accent = dagda.APPEARANCE_DEFAULT_ACCENT
			} else {
				col, ok_col := appearance_parse_hex_color(s)
				if !ok_col {
					return driver.reply_error("Invalid_Preference"), false
				}
				next_val.accent = col
				next_val.has_accent = true
			}
			next_mask += {.Accent}
			any_field = true
		case "desktop_palette":
			obj, is_obj := val.(json.Object)
			if !is_obj {
				return driver.reply_error("Invalid_Preference"), false
			}
			palette, ok_pal := prefer_parse_desktop_palette(h.appearance.current, obj)
			if !ok_pal {
				return driver.reply_error("Invalid_Preference"), false
			}
			next_val.desktop_palette = palette
			next_mask += {.Palette}
			saw_palette = true
			any_field = true
		case "palette_source":
			s, is_str := val.(json.String)
			if !is_str {
				return driver.reply_error("Invalid_Preference"), false
			}
			switch strings.to_lower(s, context.temp_allocator) {
			case "omarchy": next_val.palette_source = .Omarchy
			case "portal":  next_val.palette_source = .Portal
			case "none":    next_val.palette_source = .None; next_val.desktop_palette = nil
			case: return driver.reply_error("Invalid_Preference"), false
			}
			next_mask += {.Palette}
			saw_source = true
			any_field = true
		case "scrollbar_style":
			s, is_str := val.(json.String)
			if !is_str {
				return driver.reply_error("Invalid_Preference"), false
			}
			switch strings.to_lower(s, context.temp_allocator) {
			case "overlay": next_val.scrollbar_style = .Overlay
			case "always":  next_val.scrollbar_style = .Always
			case: return driver.reply_error("Invalid_Preference"), false
			}
			next_mask += {.Scrollbar_Style}
			any_field = true
		case:
			return driver.reply_error("Invalid_Preference"), false
		}
	}
	if saw_palette && !saw_source {
		// A simulated palette is an Omarchy theme switch by default (#308).
		next_val.palette_source = .Omarchy
	}

	if !any_field {
		return driver.reply_error("Missing_Preference"), false
	}

	h.appearance.override_mask = next_mask
	h.appearance.override_val = next_val
	h.appearance.override_locale_buf = next_loc_buf
	h.appearance.override_locale_len = next_loc_len

	changed := appearance_refresh(h)
	if changed {
		host_log(h, .Info, fmt.tprintf("prefer applied: scheme=%s contrast=%s reduced_motion=%v text_scale=%.2f locale=%s",
			dagda.color_scheme_name(h.appearance.current.color_scheme),
			dagda.contrast_mode_name(h.appearance.current.contrast),
			h.appearance.current.reduced_motion,
			h.appearance.current.text_scale,
			h.appearance.current.locale,
		))
		if h.app.canvas != nil || h.app.view != nil {
			if !host_rebuild_frame(h) {
				return driver.reply_error("Rebuild_Failed"), false
			}
			h.needs_redraw = true
			if h.renderer != nil {
				_ = host_present(h)
			}
		}
	}
	// Already rebuilt and presented in-place if changed; return applied=false
	// to avoid a duplicate server rebuild.
	return appearance_format_json(h, include_changed = true, changed = changed), false
}
