#+test
package installer

import "core:testing"

@(private = "file")
SAMPLE_EXTS := [?]string{"dcounter"}

@(private = "file")
SAMPLE_DOCS := [?]Document_Type{
	{name = "Dagda Counter Document", mime = "application/x-dagda-counter", extensions = SAMPLE_EXTS[:]},
}

@(private = "file")
SAMPLE_SCHEMES := [?]URL_Scheme{
	{scheme = "dagda-demo", name = "Dagda Demo link"},
}

@(private = "file")
SAMPLE_OWNED := [?]string{
	".dagda-install.json",
	".dagda-installed-files",
	"counter.exe",
	"counter.ico",
	"SDL3.dll",
	"uninstall.exe",
}

@(private = "file")
sample_manifest :: proc() -> Install_Manifest {
	return Install_Manifest{
		format            = 1,
		id                = "dev.dagda.Counter",
		name              = "Dagda Counter",
		version           = "0.5.0",
		publisher         = "Dagda",
		executable        = "counter.exe",
		icon              = "counter.ico",
		app_id            = "{A1B2C3D4-E5F6-4789-ABCD-0123456789AB}",
		opens_files       = false,
		estimated_size_kb = 4200,
		document_types    = SAMPLE_DOCS[:],
		url_schemes       = SAMPLE_SCHEMES[:],
		owned_files       = SAMPLE_OWNED[:],
	}
}

@(private = "file")
find_reg_str :: proc(ops: []Reg_Op, subkey, name: string) -> (val: string, found: bool) {
	for op in ops {
		if op.kind == .Set_String && op.subkey == subkey && op.value_name == name {
			return op.str_value, true
		}
	}
	return "", false
}

@(private = "file")
has_reg_op :: proc(ops: []Reg_Op, kind: Reg_Op_Kind, subkey, name: string) -> bool {
	for op in ops {
		if op.kind == kind && op.subkey == subkey && op.value_name == name {
			return true
		}
	}
	return false
}

@(test)
test_plan_fresh_install_matches_inno_registry :: proc(t: ^testing.T) {
	m := sample_manifest()
	env := Plan_Env{
		local_app_data   = `C:\Users\Alice\AppData\Local`,
		roaming_app_data = `C:\Users\Alice\AppData\Roaming`,
	}
	p := plan_install(m, {}, env)
	defer plan_destroy(&p)

	testing.expect_value(t, p.mode, Plan_Mode.Install)
	testing.expect_value(t, p.install_dir, `C:\Users\Alice\AppData\Local\Programs\Dagda Counter`)
	testing.expect(t, p.notify_associations)

	// Uninstall key (HKCU\...\Uninstall\<app_id>)
	ukey := `Software\Microsoft\Windows\CurrentVersion\Uninstall\{A1B2C3D4-E5F6-4789-ABCD-0123456789AB}`
	v, ok := find_reg_str(p.reg_ops, ukey, "DisplayName")
	testing.expect(t, ok && v == "Dagda Counter")
	v, ok = find_reg_str(p.reg_ops, ukey, "DisplayVersion")
	testing.expect(t, ok && v == "0.5.0")
	v, ok = find_reg_str(p.reg_ops, ukey, "InstallLocation")
	testing.expect(t, ok && v == `C:\Users\Alice\AppData\Local\Programs\Dagda Counter`)
	v, ok = find_reg_str(p.reg_ops, ukey, "QuietUninstallString")
	testing.expect(t, ok && v == `"C:\Users\Alice\AppData\Local\Programs\Dagda Counter\uninstall.exe" --uninstall --silent`)

	// Document type keys (exact match with inno_script)
	v, ok = find_reg_str(p.reg_ops, `Software\Classes\.dcounter\OpenWithProgids`, "dev.dagda.Counter.dcounter")
	testing.expect(t, ok && v == "")
	v, ok = find_reg_str(p.reg_ops, `Software\Classes\.dcounter`, "")
	testing.expect(t, ok && v == "dev.dagda.Counter.dcounter")
	v, ok = find_reg_str(p.reg_ops, `Software\Classes\.dcounter`, "Content Type")
	testing.expect(t, ok && v == "application/x-dagda-counter")
	v, ok = find_reg_str(p.reg_ops, `Software\Classes\dev.dagda.Counter.dcounter`, "")
	testing.expect(t, ok && v == "Dagda Counter Document")
	v, ok = find_reg_str(p.reg_ops, `Software\Classes\dev.dagda.Counter.dcounter\DefaultIcon`, "")
	testing.expect(t, ok && v == `C:\Users\Alice\AppData\Local\Programs\Dagda Counter\counter.ico,0`)
	v, ok = find_reg_str(p.reg_ops, `Software\Classes\dev.dagda.Counter.dcounter\shell\open\command`, "")
	testing.expect(t, ok && v == `"C:\Users\Alice\AppData\Local\Programs\Dagda Counter\counter.exe"`)

	// URL scheme keys (exact match with inno_script)
	v, ok = find_reg_str(p.reg_ops, `Software\Classes\dagda-demo`, "")
	testing.expect(t, ok && v == "URL:Dagda Demo link")
	v, ok = find_reg_str(p.reg_ops, `Software\Classes\dagda-demo`, "URL Protocol")
	testing.expect(t, ok && v == "")
	v, ok = find_reg_str(p.reg_ops, `Software\Classes\dagda-demo\shell\open\command`, "")
	testing.expect(t, ok && v == `"C:\Users\Alice\AppData\Local\Programs\Dagda Counter\counter.exe" "%1"`)

	// Toast AUMID
	v, ok = find_reg_str(p.reg_ops, `Software\Classes\AppUserModelId\dev.dagda.Counter`, "DisplayName")
	testing.expect(t, ok && v == "Dagda Counter")

	// Start Menu shortcut
	testing.expect(t, p.shortcut.create)
	testing.expect_value(t, p.shortcut.lnk_path, `C:\Users\Alice\AppData\Roaming\Microsoft\Windows\Start Menu\Programs\Dagda Counter.lnk`)
	testing.expect_value(t, p.shortcut.app_user_model_id, "dev.dagda.Counter")
}

@(test)
test_plan_upgrade_obsolete_files_and_path_safety :: proc(t: ^testing.T) {
	m := sample_manifest()
	m.version = "0.5.1"

	installed := Installed_State{
		present     = true,
		version     = "0.5.0",
		install_dir = `C:\Custom Dir\Dagda Counter`,
		previous_owned_files = {
			"counter.exe",
			"sdl3.dll", // case-insensitive match -> NOT obsolete
			"obsolete-from-previous.dll",
			"licenses\\old-notice.txt",
			// Unsafe paths that must be ignored:
			"..\\outside.dll",
			"sub\\..\\escape.dll",
			"C:\\Windows\\System32\\kernel32.dll",
			"\\rooted.dll",
			"forward/slash.dll",
			"",
		},
	}
	env := Plan_Env{
		local_app_data   = `C:\Users\Alice\AppData\Local`,
		roaming_app_data = `C:\Users\Alice\AppData\Roaming`,
	}
	p := plan_install(m, installed, env)
	defer plan_destroy(&p)

	testing.expect_value(t, p.mode, Plan_Mode.Upgrade)
	testing.expect_value(t, p.install_dir, `C:\Custom Dir\Dagda Counter`)
	testing.expect_value(t, len(p.obsolete_files), 2)
	testing.expect_value(t, p.obsolete_files[0], "obsolete-from-previous.dll")
	testing.expect_value(t, p.obsolete_files[1], "licenses\\old-notice.txt")
}

@(test)
test_plan_reinstall_and_downgrade :: proc(t: ^testing.T) {
	m := sample_manifest()
	env := Plan_Env{local_app_data = `C:\Local`, roaming_app_data = `C:\Roaming`}

	// Same version -> Reinstall
	p_same := plan_install(m, {present = true, version = "0.5.0", install_dir = `C:\App`}, env)
	defer plan_destroy(&p_same)
	testing.expect_value(t, p_same.mode, Plan_Mode.Reinstall)

	// Newer installed -> Downgrade_Refused
	p_down := plan_install(m, {present = true, version = "0.5.1", install_dir = `C:\App`}, env)
	defer plan_destroy(&p_down)
	testing.expect_value(t, p_down.mode, Plan_Mode.Downgrade_Refused)

	// With allow_downgrade -> Upgrade
	env.allow_downgrade = true
	p_allow := plan_install(m, {present = true, version = "0.5.1", install_dir = `C:\App`}, env)
	defer plan_destroy(&p_allow)
	testing.expect_value(t, p_allow.mode, Plan_Mode.Upgrade)
}

@(test)
test_plan_uninstall_only_removes_owned :: proc(t: ^testing.T) {
	m := sample_manifest()
	env := Plan_Env{local_app_data = `C:\Local`, roaming_app_data = `C:\Roaming`}
	owned := []string{"counter.exe", "SDL3.dll", "..\\bad.dll", "C:\\bad.dll"}
	p := plan_uninstall(m, `C:\App With Spaces`, owned, env)
	defer plan_destroy(&p)

	testing.expect_value(t, p.mode, Plan_Mode.Uninstall)
	for f in p.remove_files {
		testing.expect(t, safe_relative_path(f))
		testing.expect(t, f != "user-sentinel.dll")
	}
	testing.expect(t, has_reg_op(p.reg_ops, .Delete_Key_Tree, `Software\Classes\dev.dagda.Counter.dcounter`, ""))
	testing.expect(t, has_reg_op(p.reg_ops, .Delete_Key_Tree, `Software\Classes\dagda-demo`, ""))
	testing.expect(t, has_reg_op(p.reg_ops, .Delete_Key_Tree, `Software\Classes\AppUserModelId\dev.dagda.Counter`, ""))
	testing.expect(t, has_reg_op(p.reg_ops, .Delete_Value, `Software\Microsoft\Windows\CurrentVersion\Run`, "dev.dagda.Counter"))
	testing.expect(t, has_reg_op(p.reg_ops, .Delete_Value, `Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run`, "dev.dagda.Counter"))
	testing.expect(t, has_reg_op(p.reg_ops, .Delete_Key_Tree, `Software\Microsoft\Windows\CurrentVersion\Uninstall\{A1B2C3D4-E5F6-4789-ABCD-0123456789AB}`, ""))
	testing.expect(t, p.shortcut.remove)
}
