#+test
package sdlhost

import "core:os"
import "core:path/filepath"
import "core:sync"
import "core:testing"
import "dagda:dagda"

@(test)
test_driver_build_flag_gating :: proc(t: ^testing.T) {
	when DRIVER_ENABLED {
		testing.expect(t, !driver_flag_is_disabled(.Driver))
		testing.expect(t, !driver_flag_is_disabled(.Socket))
		testing.expect(t, !driver_flag_is_disabled(.Control_Stdin))
		testing.expect(t, !driver_flag_is_disabled(.Auth_Token_File))
		testing.expect(t, driver_check_run_options({driver_auto = true}))
		testing.expect(t, driver_check_run_options({socket_path = "/tmp/a.sock"}))
		testing.expect(t, driver_check_run_options({control_stdin = true}))
		testing.expect(t, driver_check_run_options({auth_token_file = "/tmp/tok"}))

		opts_drv, ok_drv := parse_cli_args({"--driver"})
		testing.expect(t, ok_drv)
		testing.expect(t, opts_drv.driver_auto)

		opts_sock, ok_sock := parse_cli_args({"--socket", "/tmp/a.sock", "--control-stdin"})
		testing.expect(t, ok_sock)
		testing.expect_value(t, opts_sock.socket_path, "/tmp/a.sock")
		testing.expect(t, opts_sock.control_stdin)
	} else {
		testing.expect(t, driver_flag_is_disabled(.Driver))
		testing.expect(t, driver_flag_is_disabled(.Socket))
		testing.expect(t, driver_flag_is_disabled(.Control_Stdin))
		testing.expect(t, driver_flag_is_disabled(.Auth_Token_File))
		testing.expect(t, !driver_flag_is_disabled(.Snap))
		testing.expect(t, !driver_flag_is_disabled(.Tree))
		testing.expect(t, !driver_flag_is_disabled(.Size))

		testing.expect(t, !driver_check_run_options({driver_auto = true}))
		testing.expect(t, !driver_check_run_options({socket_path = "/tmp/a.sock"}))
		testing.expect(t, !driver_check_run_options({control_stdin = true}))
		testing.expect(t, !driver_check_run_options({auth_token_file = "/tmp/tok"}))
		testing.expect(t, driver_check_run_options({snap_path = "a.png", width = 320, height = 200}))

		// parse_cli_args refuses every disabled flag (including missing value).
		for bad in ([?][]string{
			{"--driver"},
			{"--socket", "/tmp/a.sock"},
			{"--socket"},
			{"--control-stdin"},
			{"--auth-token-file", "/tmp/tok"},
			{"--auth-token-file"},
		}) {
			_, ok := parse_cli_args(bad)
			testing.expectf(t, !ok, "parse_cli_args should refuse %v when DAGDA_DRIVER=false", bad)

			_, rem_split, ok_split := parse_cli_args_split(bad, context.allocator)
			testing.expectf(t, !ok_split, "parse_cli_args_split should refuse %v when DAGDA_DRIVER=false", bad)
			testing.expect(t, rem_split == nil)

			rem_app, ok_app := app_args(bad, context.allocator)
			testing.expectf(t, !ok_app, "app_args should refuse %v when DAGDA_DRIVER=false", bad)
			testing.expect(t, rem_app == nil)
		}

		// Non-driver flags still parse, and `--` still forwards verbatim.
		opts_snap, ok_snap := parse_cli_args({"--snap", "out.png", "--size", "320x200"})
		testing.expect(t, ok_snap)
		testing.expect_value(t, opts_snap.snap_path, "out.png")
		testing.expect_value(t, opts_snap.width, i32(320))
		testing.expect_value(t, opts_snap.height, i32(200))

		_, rem_sep, ok_sep := parse_cli_args_split({"--size", "320x200", "--", "--driver", "--socket"}, context.allocator)
		defer delete(rem_sep)
		testing.expect(t, ok_sep)
		testing.expect_value(t, len(rem_sep), 2)
		if len(rem_sep) == 2 {
			testing.expect_value(t, rem_sep[0], "--driver")
			testing.expect_value(t, rem_sep[1], "--socket")
		}
	}
}

@(test)
test_driver_build_run_refuses_direct_options :: proc(t: ^testing.T) {
	when !DRIVER_ENABLED {
		sync.mutex_guard(&sdl_test_mu)
		// Even when Run_Options is populated directly without parse_cli_args,
		// run and run_multi refuse driver/control options before opening a
		// window or creating any socket.
		tmp_dir, derr := os.make_directory_temp("", "dagda-354-*", context.allocator)
		testing.expect(t, derr == nil)
		defer {
			_ = os.remove_all(tmp_dir)
			delete(tmp_dir)
		}
		sock_path, jerr := filepath.join({tmp_dir, "app.sock"}, context.allocator)
		testing.expect(t, jerr == nil)
		defer delete(sock_path)

		dummy_canvas :: proc(rawptr) -> dagda.Canvas { return {size = {100, 100}} }
		app := App{title = "NoDriver", width = 100, height = 100, canvas = dummy_canvas}

		testing.expect_value(t, run(app, {driver_auto = true}), 2)
		testing.expect_value(t, run(app, {socket_path = sock_path}), 2)
		testing.expect_value(t, run(app, {control_stdin = true}), 2)
		testing.expect_value(t, run(app, {auth_token_file = sock_path}), 2)
		testing.expect(t, !os.exists(sock_path))

		mapp := Multi_App{}
		testing.expect_value(t, run_multi(mapp, {driver_auto = true}), 2)
		testing.expect_value(t, run_multi(mapp, {socket_path = sock_path}), 2)
		testing.expect_value(t, run_multi(mapp, {control_stdin = true}), 2)
		testing.expect_value(t, run_multi(mapp, {auth_token_file = sock_path}), 2)
		testing.expect(t, !os.exists(sock_path))
	}
}
