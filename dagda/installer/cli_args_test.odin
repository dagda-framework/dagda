#+test
package installer

import "core:testing"

@(test)
test_parse_stub_args_native_and_inno_aliases :: proc(t: ^testing.T) {
	// Inno Setup flags, as deployment scripts for the earlier Inno installers and windows_clean_host.ps1 pass them
	inno_argv := []string{
		"/VERYSILENT",
		"/SUPPRESSMSGBOXES",
		"/NORESTART",
		"/CURRENTUSER",
		`/DIR="C:\Users\Alice\AppData\Local\Programs\Dagda Test Apps\Dagda Counter"`,
		`/LOG="C:\Temp\install first.log"`,
	}
	a, msg, ok := parse_stub_args(inno_argv)
	testing.expect(t, ok, msg)
	testing.expect(t, a.silent)
	testing.expect(t, !a.uninstall)
	testing.expect_value(t, a.dir, `C:\Users\Alice\AppData\Local\Programs\Dagda Test Apps\Dagda Counter`)
	testing.expect_value(t, a.log_path, `C:\Temp\install first.log`)

	// Native flags
	native_argv := []string{
		"--silent",
		"--wait-pid", "4321",
		"--relaunch",
		"--allow-downgrade",
		"--dir", `C:\My App`,
		`--log=C:\My Log.txt`,
		"--cleanup-dir", `C:\Temp\dagda-update-123`,
	}
	b, msg2, ok2 := parse_stub_args(native_argv)
	testing.expect(t, ok2, msg2)
	testing.expect(t, b.silent)
	testing.expect_value(t, b.wait_pid, u32(4321))
	testing.expect(t, b.relaunch)
	testing.expect(t, b.allow_downgrade)
	testing.expect_value(t, b.dir, `C:\My App`)
	testing.expect_value(t, b.log_path, `C:\My Log.txt`)
	testing.expect_value(t, b.cleanup_dir, `C:\Temp\dagda-update-123`)

	c, msg3, ok3 := parse_stub_args([]string{`--cleanup-dir="C:\Temp\d u"`})
	testing.expect(t, ok3, msg3)
	testing.expect_value(t, c.cleanup_dir, `C:\Temp\d u`)
	d, msg4, ok4 := parse_stub_args([]string{"--relaunch", "--relaunch-args", `--socket "C:\a b\app.sock"`})
	testing.expect(t, ok4, msg4)
	testing.expect_value(t, d.relaunch_args, `--socket "C:\a b\app.sock"`)
	_, _, missing_ok := parse_stub_args([]string{"--cleanup-dir"})
	testing.expect(t, !missing_ok)

	// Invalid flag
	_, _, bad_ok := parse_stub_args([]string{"--bogus"})
	testing.expect(t, !bad_ok)
}
