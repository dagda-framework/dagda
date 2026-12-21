#+test
package installer

import "core:testing"

@(private = "file")
SAMPLE_EXTS := [?]string{"dcounter"}

@(private = "file")
SHARED_EXTS := [?]string{"shdoc"}

@(private = "file")
SAMPLE_DOCS := [?]Document_Type{
	{name = "Dagda Counter Document", mime = "application/x-dagda-counter", extensions = SAMPLE_EXTS[:]},
	// Another app's type: offered under "Open with" only.
	{name = "Shared Document", mime = "application/x-shared-doc", extensions = SHARED_EXTS[:], open_with_only = true},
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

// reg_op_index returns the position of the first op of kind on subkey\name, or -1.
@(private = "file")
reg_op_index :: proc(ops: []Reg_Op, kind: Reg_Op_Kind, subkey, name: string) -> int {
	for op, i in ops {
		if op.kind == kind && op.subkey == subkey && op.value_name == name {
			return i
		}
	}
	return -1
}

// expect_release_if_owned checks the conditional deletes of .ext's Content
// Type and (Default), Content Type first, both guarded by this app's ProgID.
@(private = "file")
expect_release_if_owned :: proc(t: ^testing.T, ops: []Reg_Op, ext_key, progid, mime: string) {
	ct := reg_op_index(ops, .Delete_Value_If_Owned, ext_key, "Content Type")
	def := reg_op_index(ops, .Delete_Value_If_Owned, ext_key, "")
	testing.expect(t, ct >= 0 && def >= 0 && ct < def)
	if ct < 0 || def < 0 {
		return
	}
	testing.expect_value(t, ops[ct].owner, progid)
	testing.expect_value(t, ops[ct].str_value, mime)
	testing.expect_value(t, ops[def].owner, progid)
	testing.expect_value(t, ops[def].str_value, progid)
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
	// A default type claims nothing conditionally on install.
	testing.expect_value(t, reg_op_index(p.reg_ops, .Delete_Value_If_Owned, `Software\Classes\.dcounter`, ""), -1)

	// An open_with_only type: ProgID and OpenWithProgids, never .ext's
	// default or Content Type; a default an earlier version claimed is
	// released only while it still names this app.
	v, ok = find_reg_str(p.reg_ops, `Software\Classes\.shdoc\OpenWithProgids`, "dev.dagda.Counter.shdoc")
	testing.expect(t, ok && v == "")
	_, ok = find_reg_str(p.reg_ops, `Software\Classes\.shdoc`, "")
	testing.expect(t, !ok)
	_, ok = find_reg_str(p.reg_ops, `Software\Classes\.shdoc`, "Content Type")
	testing.expect(t, !ok)
	testing.expect(t, !has_reg_op(p.reg_ops, .Delete_Value, `Software\Classes\.shdoc`, ""))
	expect_release_if_owned(t, p.reg_ops, `Software\Classes\.shdoc`, "dev.dagda.Counter.shdoc", "application/x-shared-doc")
	v, ok = find_reg_str(p.reg_ops, `Software\Classes\dev.dagda.Counter.shdoc`, "")
	testing.expect(t, ok && v == "Shared Document")
	v, ok = find_reg_str(p.reg_ops, `Software\Classes\dev.dagda.Counter.shdoc\DefaultIcon`, "")
	testing.expect(t, ok && v == `C:\Users\Alice\AppData\Local\Programs\Dagda Counter\counter.ico,0`)
	v, ok = find_reg_str(p.reg_ops, `Software\Classes\dev.dagda.Counter.shdoc\shell\open\command`, "")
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
	testing.expect(t, has_reg_op(p.reg_ops, .Delete_Value, `Software\Classes\.dcounter\OpenWithProgids`, "dev.dagda.Counter.dcounter"))
	// .dcounter's default and Content Type go only while they still name this app.
	testing.expect(t, !has_reg_op(p.reg_ops, .Delete_Value, `Software\Classes\.dcounter`, ""))
	testing.expect(t, !has_reg_op(p.reg_ops, .Delete_Value, `Software\Classes\.dcounter`, "Content Type"))
	expect_release_if_owned(t, p.reg_ops, `Software\Classes\.dcounter`, "dev.dagda.Counter.dcounter", "application/x-dagda-counter")
	// An open_with_only type removes only its ProgID and OpenWithProgids entry.
	testing.expect(t, has_reg_op(p.reg_ops, .Delete_Key_Tree, `Software\Classes\dev.dagda.Counter.shdoc`, ""))
	testing.expect(t, has_reg_op(p.reg_ops, .Delete_Value, `Software\Classes\.shdoc\OpenWithProgids`, "dev.dagda.Counter.shdoc"))
	for op in p.reg_ops {
		testing.expect(t, op.subkey != `Software\Classes\.shdoc`)
	}
	testing.expect(t, has_reg_op(p.reg_ops, .Delete_Key_Tree, `Software\Classes\dagda-demo`, ""))
	testing.expect(t, has_reg_op(p.reg_ops, .Delete_Key_Tree, `Software\Classes\AppUserModelId\dev.dagda.Counter`, ""))
	testing.expect(t, has_reg_op(p.reg_ops, .Delete_Value, `Software\Microsoft\Windows\CurrentVersion\Run`, "dev.dagda.Counter"))
	testing.expect(t, has_reg_op(p.reg_ops, .Delete_Value, `Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run`, "dev.dagda.Counter"))
	testing.expect(t, has_reg_op(p.reg_ops, .Delete_Key_Tree, `Software\Microsoft\Windows\CurrentVersion\Uninstall\{A1B2C3D4-E5F6-4789-ABCD-0123456789AB}`, ""))
	testing.expect(t, p.shortcut.remove)
}

@(test)
test_delete_if_owned_only_while_ours :: proc(t: ^testing.T) {
	progid := "dev.dagda.Counter.dcounter"
	def := Reg_Op{kind = .Delete_Value_If_Owned, subkey = `Software\Classes\.dcounter`, value_name = "", str_value = progid, owner = progid}
	ct := Reg_Op{kind = .Delete_Value_If_Owned, subkey = `Software\Classes\.dcounter`, value_name = "Content Type", str_value = "application/x-dagda-counter", owner = progid}

	// Still ours: both go (ProgIDs and MIME types compare case-insensitively).
	testing.expect(t, reg_delete_if_owned_applies(def, progid, true, progid, true))
	testing.expect(t, reg_delete_if_owned_applies(def, "DEV.dagda.counter.DCOUNTER", true, "DEV.dagda.counter.DCOUNTER", true))
	testing.expect(t, reg_delete_if_owned_applies(ct, progid, true, "Application/X-Dagda-Counter", true))

	// Another app took the type over: neither is touched, even when it
	// declares the same Content Type.
	testing.expect(t, !reg_delete_if_owned_applies(def, "Other.App.dcounter", true, "Other.App.dcounter", true))
	testing.expect(t, !reg_delete_if_owned_applies(ct, "Other.App.dcounter", true, "application/x-dagda-counter", true))

	// No default at all, or a Content Type someone else changed or removed.
	testing.expect(t, !reg_delete_if_owned_applies(def, "", false, "", false))
	testing.expect(t, !reg_delete_if_owned_applies(ct, "", false, "application/x-dagda-counter", true))
	testing.expect(t, !reg_delete_if_owned_applies(ct, progid, true, "text/plain", true))
	testing.expect(t, !reg_delete_if_owned_applies(ct, progid, true, "", false))
}

@(test)
test_install_manifest_open_with_only :: proc(t: ^testing.T) {
	// Older install.json files have no open_with_only: every type stays a default.
	data := `{"format":1,"id":"dev.dagda.Counter","name":"Dagda Counter","version":"0.5.0","executable":"counter.exe","app_id":"{11111111-1111-1111-1111-111111111111}",` +
		`"document_types":[{"name":"A","mime":"application/x-a","extensions":["a"]},` +
		`{"name":"B","mime":"application/x-b","extensions":["b"],"open_with_only":true},` +
		`{"name":"C","mime":"application/x-c","extensions":["c"],"open_with_only":false}],"owned_files":["counter.exe"]}`
	m, err := parse_install_manifest(transmute([]u8)data)
	defer install_manifest_destroy(&m)
	testing.expect_value(t, err, Manifest_Error.None)
	testing.expect_value(t, len(m.document_types), 3)
	if len(m.document_types) == 3 {
		testing.expect(t, !m.document_types[0].open_with_only)
		testing.expect(t, m.document_types[1].open_with_only)
		testing.expect(t, !m.document_types[2].open_with_only)
	}
}

@(test)
test_plan_upgrade_to_open_with_only_releases_stale_default :: proc(t: ^testing.T) {
	// The same extension moves from default to open_with_only in a later
	// version: the upgrade stops writing .dcounter's default and Content Type
	// and releases them if the earlier version's values are still there.
	exts := [?]string{"dcounter"}
	docs := [?]Document_Type{{name = "Dagda Counter Document", mime = "application/x-dagda-counter", extensions = exts[:], open_with_only = true}}
	m := sample_manifest()
	m.version = "0.5.1"
	m.document_types = docs[:]
	env := Plan_Env{local_app_data = `C:\Local`, roaming_app_data = `C:\Roaming`}
	p := plan_install(m, {present = true, version = "0.5.0", install_dir = `C:\App`}, env)
	defer plan_destroy(&p)
	_, ok := find_reg_str(p.reg_ops, `Software\Classes\.dcounter`, "")
	testing.expect(t, !ok)
	expect_release_if_owned(t, p.reg_ops, `Software\Classes\.dcounter`, "dev.dagda.Counter.dcounter", "application/x-dagda-counter")
	v, found := find_reg_str(p.reg_ops, `Software\Classes\.dcounter\OpenWithProgids`, "dev.dagda.Counter.dcounter")
	testing.expect(t, found && v == "")
}
