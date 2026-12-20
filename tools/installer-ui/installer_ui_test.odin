package installer_ui

import "core:testing"
import "core:time"

@(test)
test_parse_demo_state :: proc(t: ^testing.T) {
	cases := [?]struct {
		input: string,
		want:  Demo_State,
		ok:    bool,
	}{
		{"ready", .Ready, true},
		{"upgrade", .Upgrade, true},
		{"reinstall", .Reinstall, true},
		{"unverified", .Unverified, true},
		{"installing", .Installing, true},
		{"waiting", .Waiting, true},
		{"done", .Done, true},
		{"failed", .Failed, true},
		{"already-newer", .Already_Newer, true},
		{"unknown", .Ready, false},
		{"", .Ready, false},
	}
	for c in cases {
		got, ok := parse_demo_state(c.input)
		testing.expect_value(t, ok, c.ok)
		if c.ok {
			testing.expect_value(t, got, c.want)
		}
	}
}

@(test)
test_format_bytes :: proc(t: ^testing.T) {
	testing.expect_value(t, format_bytes(0), "0 B")
	testing.expect_value(t, format_bytes(512), "512 B")
	testing.expect_value(t, format_bytes(1536), "1.5 KB")
	testing.expect_value(t, format_bytes(48 * 1024 * 1024), "48.0 MB")
	testing.expect_value(t, format_bytes(2 * 1024 * 1024 * 1024), "2.00 GB")
}

@(test)
test_make_demo_icon :: proc(t: ^testing.T) {
	pixels := make_demo_icon()
	defer delete(pixels)
	testing.expect_value(t, len(pixels), DEMO_ICON_SIZE * DEMO_ICON_SIZE * 4)
	// Top-left corner is outside the rounded square (transparent).
	testing.expect_value(t, pixels[3], u8(0))
	// Center pixel is opaque.
	center := ((DEMO_ICON_SIZE / 2) * DEMO_ICON_SIZE + (DEMO_ICON_SIZE / 2)) * 4
	testing.expect_value(t, pixels[center + 3], u8(255))
}

@(test)
test_fake_engine_install_progression :: proc(t: ^testing.T) {
	fe: Fake_Engine
	fake_engine_init(&fe, .Ready, step_ms = 5)
	defer fake_engine_destroy(&fe)

	eng := fake_engine_interface(&fe)
	err_buf: [128]u8
	log_buf: [128]u8

	snap := eng.snapshot(eng.user_data, err_buf[:], log_buf[:])
	testing.expect_value(t, snap.state, Install_State.Ready)
	testing.expect(t, eng.install(eng.user_data))

	// Wait up to 1s for the fake worker to finish.
	for _ in 0 ..< 100 {
		snap = eng.snapshot(eng.user_data, err_buf[:], log_buf[:])
		if snap.state == .Done {
			break
		}
		time.sleep(10 * time.Millisecond)
	}
	testing.expect_value(t, snap.state, Install_State.Done)
	testing.expect_value(t, snap.bytes_done, snap.bytes_total)
	testing.expect(t, eng.open_app(eng.user_data))
	testing.expect(t, fe.opened)
}

@(test)
test_fake_engine_retry_and_already_newer :: proc(t: ^testing.T) {
	err_buf: [128]u8
	log_buf: [128]u8

	fe_wait: Fake_Engine
	fake_engine_init(&fe_wait, .Waiting, step_ms = 5)
	defer fake_engine_destroy(&fe_wait)
	eng_wait := fake_engine_interface(&fe_wait)
	testing.expect(t, !eng_wait.install(eng_wait.user_data))
	testing.expect(t, eng_wait.retry(eng_wait.user_data))
	for _ in 0 ..< 100 {
		snap := eng_wait.snapshot(eng_wait.user_data, err_buf[:], log_buf[:])
		if snap.state == .Done {
			break
		}
		time.sleep(10 * time.Millisecond)
	}
	testing.expect_value(t, eng_wait.snapshot(eng_wait.user_data, err_buf[:], log_buf[:]).state, Install_State.Done)

	fe_newer: Fake_Engine
	fake_engine_init(&fe_newer, .Already_Newer, step_ms = 5)
	defer fake_engine_destroy(&fe_newer)
	eng_newer := fake_engine_interface(&fe_newer)
	testing.expect(t, !eng_newer.install(eng_newer.user_data))
	testing.expect(t, !eng_newer.retry(eng_newer.user_data))
	testing.expect(t, !eng_newer.open_app(eng_newer.user_data))
}
