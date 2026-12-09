#+build linux
package sdlhost

import "core:os"
import "core:strings"
import "dagda:dagda"

// Omarchy desktop palette on Linux (#308). The state root is
// $DAGDA_OMARCHY_STATE_HOME (a test-only override), else $XDG_STATE_HOME,
// else ~/.local/state. The theme lives at
// <root>/omarchy/current/theme/colors.toml and its generation counter at
// <root>/omarchy/current/theme.generation. Tests only ever point the
// override or XDG_STATE_HOME at a temporary directory; the host never
// writes to the state root.

OMARCHY_THEME_DEBOUNCE_MS :: u64(200)

@(private = "package")
omarchy_store :: proc(buf: []u8, s: string) -> int {
	n := min(len(s), len(buf))
	copy(buf[:n], s[:n])
	return n
}

@(private = "package")
omarchy_watch_init :: proc(s: ^Appearance_State) {
	s.omarchy_root_len = 0
	s.omarchy_forced = false
	s.omarchy_seen = false
	s.omarchy_has_pending = false
	if v := os.get_env("DAGDA_OMARCHY_STATE_HOME", context.temp_allocator); len(v) > 0 {
		s.omarchy_root_len = omarchy_store(s.omarchy_root_buf[:], v)
		s.omarchy_forced = true
		return
	}
	if v := os.get_env("XDG_STATE_HOME", context.temp_allocator); len(v) > 0 {
		s.omarchy_root_len = omarchy_store(s.omarchy_root_buf[:], v)
		return
	}
	if home := os.get_env("HOME", context.temp_allocator); len(home) > 0 {
		root := strings.concatenate({home, "/.local/state"}, context.temp_allocator)
		s.omarchy_root_len = omarchy_store(s.omarchy_root_buf[:], root)
	}
}

@(private = "file")
omarchy_root :: proc(s: ^Appearance_State) -> string {
	if s.omarchy_root_len == 0 {
		omarchy_watch_init(s)
	}
	return string(s.omarchy_root_buf[:s.omarchy_root_len])
}

@(private = "file")
omarchy_read :: proc(s: ^Appearance_State, suffix: string) -> ([]u8, bool) {
	root := omarchy_root(s)
	if len(root) == 0 {
		return nil, false
	}
	path := strings.concatenate({root, suffix}, context.temp_allocator)
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	if err != nil {
		return nil, false
	}
	return data, true
}

@(private = "package")
omarchy_watch_seed :: proc(s: ^Appearance_State) {
	s.omarchy_has_pending = false
	if data, ok := omarchy_read(s, "/omarchy/current/theme.generation"); ok {
		gen := strings.trim_space(string(data))
		s.omarchy_seen_len = omarchy_store(s.omarchy_seen_buf[:], gen)
		s.omarchy_seen = true
	}
}

@(private = "package")
omarchy_apply_appearance :: proc(s: ^Appearance_State, base: dagda.System_Appearance) -> dagda.System_Appearance {
	if s.headless && !s.omarchy_forced {
		return base
	}
	data, ok := omarchy_read(s, "/omarchy/current/theme/colors.toml")
	if !ok {
		return base
	}
	applied, parsed := dagda.omarchy_appearance(base, string(data))
	if parsed {
		s.omarchy_parse_ok = true
		return applied
	}
	// A half-written or invalid file keeps the last valid palette.
	s.omarchy_parse_ok = false
	if s.current.palette_source == .Omarchy {
		out := base
		out.desktop_palette = s.current.desktop_palette
		out.palette_source = .Omarchy
		out.color_scheme = s.current.color_scheme
		if palette, has := s.current.desktop_palette.?; has {
			out.accent = palette.accent
			out.has_accent = true
		}
		return out
	}
	return base
}

// omarchy_poll_generation watches theme.generation cheaply. A changed
// generation is only acted on once it has been stable for
// OMARCHY_THEME_DEBOUNCE_MS, so the several file writes of one theme
// switch fire the appearance callback at most once. An invalid
// colors.toml keeps the pending generation, so a later poll retries
// until the file parses.
@(private = "package")
omarchy_poll_generation :: proc(h: ^Host, now_ms: u64) -> bool {
	s := &h.appearance
	if s.headless && !s.omarchy_forced {
		return false
	}
	data, ok := omarchy_read(s, "/omarchy/current/theme.generation")
	if !ok {
		return false
	}
	gen := strings.trim_space(string(data))
	if !s.omarchy_seen {
		s.omarchy_seen_len = omarchy_store(s.omarchy_seen_buf[:], gen)
		s.omarchy_seen = true
		return false
	}
	seen := string(s.omarchy_seen_buf[:s.omarchy_seen_len])
	if gen == seen {
		s.omarchy_has_pending = false
		return false
	}
	pending := string(s.omarchy_pending_buf[:s.omarchy_pending_len])
	if !s.omarchy_has_pending || gen != pending {
		s.omarchy_pending_len = omarchy_store(s.omarchy_pending_buf[:], gen)
		s.omarchy_has_pending = true
		s.omarchy_pending_since_ms = now_ms
		return false
	}
	if now_ms < s.omarchy_pending_since_ms + OMARCHY_THEME_DEBOUNCE_MS {
		return false
	}
	changed := appearance_refresh(h)
	if s.omarchy_parse_ok {
		s.omarchy_seen_len = omarchy_store(s.omarchy_seen_buf[:], gen)
		s.omarchy_has_pending = false
	}
	return changed
}

// portal_desktop_palette synthesizes a Desktop_Palette from the portal /
// GSettings light-dark scheme and accent (#308), for desktops without an
// Omarchy theme.
@(private = "package")
portal_desktop_palette :: proc(out: ^dagda.System_Appearance) {
	accent := out.has_accent ? out.accent : dagda.APPEARANCE_DEFAULT_ACCENT
	if out.color_scheme == .Light {
		out.desktop_palette = dagda.desktop_palette_fix_contrast({
			window = {244, 246, 250, 255}, pane = {255, 255, 255, 255}, hover = {238, 241, 246, 255},
			border = {206, 212, 222, 255}, text = {20, 24, 32, 255}, dim_text = {96, 104, 120, 255},
			accent = accent, selection = {214, 228, 252, 255}, danger = {198, 40, 40, 255},
		})
	} else {
		out.desktop_palette = dagda.desktop_palette_fix_contrast({
			window = {22, 25, 32, 255}, pane = {31, 36, 47, 255}, hover = {52, 60, 78, 255},
			border = {56, 65, 84, 255}, text = {240, 244, 250, 255}, dim_text = {160, 170, 185, 255},
			accent = accent, selection = {38, 118, 168, 255}, danger = {230, 92, 92, 255},
		})
	}
	out.palette_source = .Portal
}
