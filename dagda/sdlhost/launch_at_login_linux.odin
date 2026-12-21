#+build linux
package sdlhost

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

// Linux XDG autostart backend for launch_at_login (#432).
//
// Writes $XDG_CONFIG_HOME/autostart/<app_id>.desktop (default
// ~/.config/autostart/<app_id>.desktop). Tests may set DAGDA_AUTOSTART_DIR or
// XDG_CONFIG_HOME to isolate autostart files without touching the user's real
// ~/.config/autostart directory.

@(private = "file")
linux_is_flatpak :: proc() -> bool {
	if v := os.get_env("FLATPAK_ID", context.temp_allocator); len(v) > 0 {
		return true
	}
	return os.exists("/.flatpak-info")
}

@(private = "file")
linux_autostart_dir :: proc(allocator := context.temp_allocator) -> (dir: string, ok: bool) {
	if override := os.get_env("DAGDA_AUTOSTART_DIR", context.temp_allocator); len(override) > 0 {
		return strings.clone(override, allocator), true
	}
	if xdg := os.get_env("XDG_CONFIG_HOME", context.temp_allocator); len(xdg) > 0 {
		joined, err := filepath.join({xdg, "autostart"}, allocator)
		if err == nil && len(joined) > 0 {
			return joined, true
		}
		return "", false
	}
	if home := os.get_env("HOME", context.temp_allocator); len(home) > 0 {
		joined, err := filepath.join({home, ".config", "autostart"}, allocator)
		if err == nil && len(joined) > 0 {
			return joined, true
		}
		return "", false
	}
	return "", false
}

@(private = "file")
linux_autostart_entry_path :: proc(app_id: string, allocator := context.temp_allocator) -> (dir: string, path: string, ok: bool) {
	d, has_dir := linux_autostart_dir(allocator)
	if !has_dir {
		return "", "", false
	}
	filename := fmt.tprintf("%s.desktop", app_id)
	p, err := filepath.join({d, filename}, allocator)
	if err != nil || len(p) == 0 {
		delete(d, allocator)
		return "", "", false
	}
	return d, p, true
}

@(private = "package")
launch_at_login_platform :: proc(cfg: Launch_At_Login_Config) -> Launch_At_Login {
	// TODO: Flatpak sandboxes cannot write ~/.config/autostart directly; wire
	// org.freedesktop.portal.Background.RequestBackground (autostart=true) when
	// Flatpak packaging needs launch-at-login support.
	if linux_is_flatpak() {
		return .Unavailable
	}
	_, path, ok := linux_autostart_entry_path(cfg.app_id, context.temp_allocator)
	if !ok {
		return .Unavailable
	}
	if !os.exists(path) {
		return .Off
	}
	data, rerr := os.read_entire_file(path, context.temp_allocator)
	if rerr != nil {
		return .Off
	}
	if desktop_entry_is_disabled(string(data)) {
		return .Off
	}
	return .On
}

@(private = "package")
set_launch_at_login_platform :: proc(cfg: Launch_At_Login_Config, enabled: bool, args: []string) -> bool {
	// TODO: Flatpak Background portal (see launch_at_login_platform).
	if linux_is_flatpak() {
		return false
	}
	dir, path, ok := linux_autostart_entry_path(cfg.app_id, context.temp_allocator)
	if !ok {
		return false
	}
	if !enabled {
		if !os.exists(path) {
			return true
		}
		return os.remove(path) == nil
	}

	appimage := os.get_env("APPIMAGE", context.temp_allocator)
	self_exe, eerr := os.get_executable_path(context.temp_allocator)
	if eerr != nil && len(appimage) == 0 {
		return false
	}
	exe := linux_launch_at_login_exe_path(appimage, self_exe)
	if len(exe) == 0 {
		return false
	}
	if merr := os.make_directory_all(dir); merr != nil && !os.is_dir(dir) {
		return false
	}
	display_name := len(cfg.name) > 0 ? cfg.name : cfg.app_id
	content := desktop_entry_format(display_name, exe, args, context.temp_allocator)

	// Write to a sibling temp file and rename so a crash never leaves a half-written .desktop entry.
	tmp_path := fmt.tprintf("%s.tmp.%d", path, os.get_pid())
	if werr := os.write_entire_file(tmp_path, transmute([]u8)content); werr != nil {
		_ = os.remove(tmp_path)
		return false
	}
	if rerr := os.rename(tmp_path, path); rerr != nil {
		_ = os.remove(tmp_path)
		return false
	}
	return true
}
