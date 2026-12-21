#+test
package sdlhost

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"
import win32 "core:sys/windows"

when ODIN_OS == .Windows {
	foreign import launch_test_advapi32 "system:Advapi32.lib"

	@(private = "file", default_calling_convention = "system")
	foreign launch_test_advapi32 {
		@(link_name = "RegDeleteTreeW")
		win_test_reg_delete_tree_w :: proc(hKey: win32.HKEY, lpSubKey: win32.LPCWSTR) -> win32.LSTATUS ---
		// Fails while the key has subkeys, so a parallel run's root survives.
		@(link_name = "RegDeleteKeyW")
		win_test_reg_delete_key_w :: proc(hKey: win32.HKEY, lpSubKey: win32.LPCWSTR) -> win32.LSTATUS ---
	}
}

@(test)
test_launch_at_login_valid_app_id :: proc(t: ^testing.T) {
	testing.expect(t, launch_at_login_valid_app_id("dev.dagda.Tray"))
	testing.expect(t, launch_at_login_valid_app_id("com.visioffice.VisiDrive"))
	testing.expect(t, !launch_at_login_valid_app_id(""))
	testing.expect(t, !launch_at_login_valid_app_id("."))
	testing.expect(t, !launch_at_login_valid_app_id(".."))
	testing.expect(t, !launch_at_login_valid_app_id("../escape"))
	testing.expect(t, !launch_at_login_valid_app_id("foo/bar"))
	testing.expect(t, !launch_at_login_valid_app_id(`foo\bar`))
	testing.expect(t, !launch_at_login_valid_app_id("C:drive"))
	testing.expect(t, !launch_at_login_valid_app_id("bad\nline"))

	testing.expect_value(t, launch_at_login({app_id = ""}), Launch_At_Login.Unavailable)
	testing.expect(t, !set_launch_at_login({app_id = "../bad"}, true))
}

@(test)
test_desktop_entry_quoting_and_format :: proc(t: ^testing.T) {
	// Plain arguments need no quoting.
	q1 := desktop_entry_quote_arg("/usr/bin/visidrive")
	defer delete(q1)
	testing.expect_value(t, q1, "/usr/bin/visidrive")

	q2 := desktop_entry_quote_arg("--hidden")
	defer delete(q2)
	testing.expect_value(t, q2, "--hidden")

	// Spaces wrap in double quotes.
	q3 := desktop_entry_quote_arg("/home/user/My Apps/VisiDrive.AppImage")
	defer delete(q3)
	testing.expect_value(t, q3, `"/home/user/My Apps/VisiDrive.AppImage"`)

	// Special Exec chars ($, ", `, \) are escaped and string-doubled per Desktop Entry spec.
	q4 := desktop_entry_quote_arg(`a$b"c\d` + "`e")
	defer delete(q4)
	testing.expect_value(t, q4, `"a\\$b\\"c\\\\d\\` + "`e\"")

	// Literal % becomes %% (field code escaping).
	q5 := desktop_entry_quote_arg("100%sync")
	defer delete(q5)
	testing.expect_value(t, q5, "100%%sync")

	// Empty argument becomes "".
	q6 := desktop_entry_quote_arg("")
	defer delete(q6)
	testing.expect_value(t, q6, `""`)

	// Full Exec= formatting.
	args := [2]string{"--hidden", "--dir=/tmp/my folder"}
	exec_line := desktop_entry_format_exec("/opt/VisiDrive/visidrive", args[:])
	defer delete(exec_line)
	testing.expect_value(t, exec_line, `/opt/VisiDrive/visidrive --hidden "--dir=/tmp/my folder"`)

	// Full .desktop entry formatting.
	entry := desktop_entry_format("VisiDrive", "/opt/VisiDrive/visidrive", args[:1])
	defer delete(entry)
	testing.expect(t, strings.contains(entry, "[Desktop Entry]\n"))
	testing.expect(t, strings.contains(entry, "Type=Application\n"))
	testing.expect(t, strings.contains(entry, "Name=VisiDrive\n"))
	testing.expect(t, strings.contains(entry, "Exec=/opt/VisiDrive/visidrive --hidden\n"))
	testing.expect(t, strings.contains(entry, "X-GNOME-Autostart-enabled=true\n"))
	testing.expect(t, !desktop_entry_is_disabled(entry))

	// Disabled detection.
	testing.expect(t, desktop_entry_is_disabled("[Desktop Entry]\nHidden=true\n"))
	testing.expect(t, desktop_entry_is_disabled("[Desktop Entry]\nX-GNOME-Autostart-enabled=false\n"))
	testing.expect(t, !desktop_entry_is_disabled("[Other Section]\nHidden=true\n[Desktop Entry]\nName=App\n"))

	// AppImage path choice: $APPIMAGE wins over /tmp/.mount_* self_exe.
	testing.expect_value(
		t,
		linux_launch_at_login_exe_path("/home/rdo/Apps/VisiDrive.AppImage", "/tmp/.mount_VisiDr123/usr/bin/visidrive"),
		"/home/rdo/Apps/VisiDrive.AppImage",
	)
	testing.expect_value(
		t,
		linux_launch_at_login_exe_path("", "/usr/bin/visidrive"),
		"/usr/bin/visidrive",
	)
}

@(test)
test_windows_run_command_and_startup_approved :: proc(t: ^testing.T) {
	// Executable is always quoted; plain args are unquoted; args with spaces/quotes are quoted.
	args := [3]string{"--hidden", `--path=C:\My Folder\`, `say "hi"`}
	cmd := win_format_run_command(`C:\Users\Alice\AppData\Local\Programs\VisiDrive\visidrive.exe`, args[:])
	defer delete(cmd)
	testing.expect_value(
		t,
		cmd,
		`"C:\Users\Alice\AppData\Local\Programs\VisiDrive\visidrive.exe" --hidden "--path=C:\My Folder\\" "say \"hi\""`,
	)

	cmd_no_args := win_format_run_command(`C:\App\app.exe`, nil)
	defer delete(cmd_no_args)
	testing.expect_value(t, cmd_no_args, `"C:\App\app.exe"`)

	// StartupApproved\Run binary parsing:
	// 0x02 / 0x06 -> enabled; 0x03 / 0x07 -> disabled by Task Manager / Settings.
	enabled_02 := [12]u8{0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0}
	enabled_06 := [12]u8{0x06, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0}
	disabled_03 := [12]u8{0x03, 0, 0, 0, 0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80}
	disabled_07 := [12]u8{0x07, 0, 0, 0, 0x01, 0, 0, 0, 0, 0, 0, 0}
	short_bad := [2]u8{0x03, 0}

	testing.expect(t, !win_startup_approved_is_disabled(enabled_02[:]))
	testing.expect(t, !win_startup_approved_is_disabled(enabled_06[:]))
	testing.expect(t, win_startup_approved_is_disabled(disabled_03[:]))
	testing.expect(t, win_startup_approved_is_disabled(disabled_07[:]))
	testing.expect(t, !win_startup_approved_is_disabled(short_bad[:]))
	testing.expect(t, !win_startup_approved_is_disabled(nil))
}

@(test)
test_darwin_sm_status_mapping :: proc(t: ^testing.T) {
	testing.expect_value(t, darwin_sm_status_to_launch_at_login(0), Launch_At_Login.Off)
	testing.expect_value(t, darwin_sm_status_to_launch_at_login(1), Launch_At_Login.On)
	testing.expect_value(t, darwin_sm_status_to_launch_at_login(2), Launch_At_Login.Needs_Approval)
	testing.expect_value(t, darwin_sm_status_to_launch_at_login(3), Launch_At_Login.Unavailable)
	testing.expect_value(t, darwin_sm_status_to_launch_at_login(99), Launch_At_Login.Unavailable)
}

when ODIN_OS == .Linux {
	@(private = "file")
	restore_env :: proc(key, prev: string, had: bool) {
		if had {
			_ = os.set_env(key, prev)
		} else {
			_ = os.unset_env(key)
		}
	}

	@(test)
	test_linux_launch_at_login_roundtrip :: proc(t: ^testing.T) {
		tmp, terr := os.make_directory_temp("", "dagda-autostart-*", context.allocator)
		testing.expect(t, terr == nil, "make_directory_temp failed")
		defer {
			_ = os.remove_all(tmp)
			delete(tmp)
		}

		prev_xdg, had_xdg := os.lookup_env("XDG_CONFIG_HOME", context.allocator)
		defer { restore_env("XDG_CONFIG_HOME", prev_xdg, had_xdg); delete(prev_xdg) }
		prev_appimage, had_appimage := os.lookup_env("APPIMAGE", context.allocator)
		defer { restore_env("APPIMAGE", prev_appimage, had_appimage); delete(prev_appimage) }
		prev_flatpak, had_flatpak := os.lookup_env("FLATPAK_ID", context.allocator)
		defer { restore_env("FLATPAK_ID", prev_flatpak, had_flatpak); delete(prev_flatpak) }

		_ = os.unset_env("APPIMAGE")
		_ = os.unset_env("FLATPAK_ID")
		_ = os.set_env("XDG_CONFIG_HOME", tmp)

		cfg := Launch_At_Login_Config{app_id = "dev.dagda.LaunchTest", name = "Dagda Launch Test"}
		testing.expect_value(t, launch_at_login(cfg), Launch_At_Login.Off)

		// Enable with --hidden and $APPIMAGE set.
		_ = os.set_env("APPIMAGE", "/home/rdo/My Apps/Test.AppImage")
		args := [1]string{"--hidden"}
		testing.expect(t, set_launch_at_login(cfg, true, args[:]))
		testing.expect_value(t, launch_at_login(cfg), Launch_At_Login.On)

		desktop_path, perr := filepath.join({tmp, "autostart", "dev.dagda.LaunchTest.desktop"}, context.allocator)
		testing.expect(t, perr == nil)
		defer delete(desktop_path)
		testing.expect(t, os.exists(desktop_path))

		raw, rerr := os.read_entire_file(desktop_path, context.allocator)
		testing.expect(t, rerr == nil)
		defer delete(raw)
		content := string(raw)
		testing.expect(t, strings.contains(content, "Name=Dagda Launch Test\n"), content)
		testing.expect(t, strings.contains(content, `Exec="/home/rdo/My Apps/Test.AppImage" --hidden` + "\n"), content)

		// Simulated desktop-environment disable (Hidden=true) reads back as .Off.
		disabled_content := "[Desktop Entry]\nType=Application\nName=Dagda Launch Test\nHidden=true\n"
		testing.expect(t, os.write_entire_file(desktop_path, transmute([]u8)disabled_content) == nil)
		testing.expect_value(t, launch_at_login(cfg), Launch_At_Login.Off)

		// Disable removes the .desktop file cleanly.
		testing.expect(t, set_launch_at_login(cfg, false))
		testing.expect(t, !os.exists(desktop_path))
		testing.expect_value(t, launch_at_login(cfg), Launch_At_Login.Off)

		// Flatpak environment reports .Unavailable.
		_ = os.set_env("FLATPAK_ID", "dev.dagda.LaunchTest")
		testing.expect_value(t, launch_at_login(cfg), Launch_At_Login.Unavailable)
		testing.expect(t, !set_launch_at_login(cfg, true))
	}
}

when ODIN_OS == .Windows {
	@(test)
	test_windows_launch_at_login_roundtrip :: proc(t: ^testing.T) {
		root := fmt.aprintf(`Software\DagdaTest\LaunchAtLogin-%d`, os.get_pid())
		defer delete(root)
		defer {
			root_w := win32.utf8_to_wstring(root, context.temp_allocator)
			_ = win_test_reg_delete_tree_w(win32.HKEY_CURRENT_USER, root_w)
			_ = win_test_reg_delete_key_w(win32.HKEY_CURRENT_USER, win32.utf8_to_wstring(`Software\DagdaTest`, context.temp_allocator))
		}

		prev_root, had_root := os.lookup_env("DAGDA_LAUNCH_AT_LOGIN_REG_ROOT", context.allocator)
		defer {
			if had_root {
				_ = os.set_env("DAGDA_LAUNCH_AT_LOGIN_REG_ROOT", prev_root)
			} else {
				_ = os.unset_env("DAGDA_LAUNCH_AT_LOGIN_REG_ROOT")
			}
			delete(prev_root)
		}
		_ = os.set_env("DAGDA_LAUNCH_AT_LOGIN_REG_ROOT", root)

		cfg := Launch_At_Login_Config{app_id = "dev.dagda.LaunchTest", name = "Dagda Launch Test"}
		testing.expect_value(t, launch_at_login(cfg), Launch_At_Login.Off)

		args := [1]string{"--hidden"}
		testing.expect(t, set_launch_at_login(cfg, true, args[:]))
		testing.expect_value(t, launch_at_login(cfg), Launch_At_Login.On)

		// Simulate Task Manager disabling the app in StartupApproved\Run (0x03 ...).
		approved_key := fmt.tprintf(`%s\StartupApproved\Run`, root)
		approved_w := win32.utf8_to_wstring(approved_key, context.temp_allocator)
		hkey: win32.HKEY
		disp: win32.DWORD
		st := win32.RegCreateKeyExW(win32.HKEY_CURRENT_USER, approved_w, 0, nil, 0, win32.KEY_SET_VALUE, nil, &hkey, &disp)
		testing.expect_value(t, st, win32.LSTATUS(0))
		if st == 0 {
			defer win32.RegCloseKey(hkey)
			disabled_bytes := [12]u8{0x03, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8}
			name_w := win32.utf8_to_wstring(cfg.app_id, context.temp_allocator)
			_ = win32.RegSetValueExW(hkey, name_w, 0, 3 /* REG_BINARY */, (^win32.BYTE)(raw_data(disabled_bytes[:])), u32(len(disabled_bytes)))
		}
		testing.expect_value(t, launch_at_login(cfg), Launch_At_Login.Off)

		// Re-enabling clears StartupApproved\Run and reads back .On.
		testing.expect(t, set_launch_at_login(cfg, true, args[:]))
		testing.expect_value(t, launch_at_login(cfg), Launch_At_Login.On)

		// Disabling removes the Run value and reads back .Off.
		testing.expect(t, set_launch_at_login(cfg, false))
		testing.expect_value(t, launch_at_login(cfg), Launch_At_Login.Off)
	}
}

when ODIN_OS == .Darwin {
	@(test)
	test_darwin_launch_at_login_unbundled :: proc(t: ^testing.T) {
		// Unbundled test binary must report .Unavailable rather than failing silently.
		cfg := Launch_At_Login_Config{app_id = "dev.dagda.LaunchTest"}
		testing.expect_value(t, launch_at_login(cfg), Launch_At_Login.Unavailable)
		testing.expect(t, !set_launch_at_login(cfg, true))
	}
}
