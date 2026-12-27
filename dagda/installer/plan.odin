package installer

import "core:fmt"
import "core:strings"

// Pure, portable install/upgrade/uninstall planning.
// Runs identically on Linux (for unit tests) and Windows (for apply).

Plan_Mode :: enum {
	Install,
	Upgrade,
	Reinstall,
	Downgrade_Refused,
	Uninstall,
}

Installed_State :: struct {
	present:              bool,
	version:              string,
	install_dir:          string,
	previous_owned_files: []string, // raw lines from .dagda-installed-files
	// An Inno Setup install of the same app (#428), found under
	// Uninstall\<app_id>_is1. Appended last.
	inno:                 Inno_State,
}

// Inno_State describes an Inno Setup install of the app: per user (HKCU),
// which the Dagda installer takes over, and machine-wide (HKLM), which it
// cannot change without elevation and installs beside.
Inno_State :: struct {
	present:              bool, // HKCU ..._is1 exists
	version:              string,
	install_dir:          string,
	previous_owned_files: []string,
	machine_wide:         bool, // HKLM ..._is1 exists
	machine_dir:          string,
}

// UPDATE_DONE_MARKER is the file setup.exe --cleanup-dir writes into the
// update download folder once the install has finished. dagda/update removes
// any dagda-update-* folder that holds it (#428).
UPDATE_DONE_MARKER :: ".dagda-update-done"

// INNO_UNINSTALLER_FILES are the files Inno Setup's uninstaller keeps in the
// app folder. They are removed after a takeover succeeds.
INNO_UNINSTALLER_FILES :: [?]string{"unins000.exe", "unins000.dat"}

// inno_uninstall_key is the Apps & features key Inno Setup writes for app_id.
inno_uninstall_key :: proc(app_id: string, allocator := context.allocator) -> string {
	return fmt.aprintf("Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\%s_is1", app_id, allocator = allocator)
}

Reg_Op_Kind :: enum {
	Set_String,
	Set_Dword,
	Delete_Value,
	Delete_Key_Tree,
	// Delete value_name only while the key still belongs to this app: the
	// key's (Default) value equals owner and value_name still holds
	// str_value (both compared case-insensitively). Otherwise another app
	// has taken the file type over since, and its entries are left alone.
	Delete_Value_If_Owned,
}

// All registry operations target HKCU (per-user, no elevation).
Reg_Op :: struct {
	kind:        Reg_Op_Kind,
	subkey:      string, // relative to HKCU, e.g. "Software\\Classes\\.dcounter"
	value_name:  string, // "" for (Default) value
	str_value:   string, // used for Set_String; the expected value for Delete_Value_If_Owned
	dword_value: u32,    // used for Set_Dword
	owner:       string, // used for Delete_Value_If_Owned: the (Default) value that marks the key as ours
}

// reg_delete_if_owned_applies decides a Delete_Value_If_Owned op from the
// key's current (Default) value and the current value of op.value_name.
reg_delete_if_owned_applies :: proc(op: Reg_Op, current_default: string, has_default: bool, current_value: string, has_value: bool) -> bool {
	if !has_default || !strings.equal_fold(current_default, op.owner) {
		return false
	}
	return has_value && strings.equal_fold(current_value, op.str_value)
}

Shortcut_Spec :: struct {
	create:            bool,
	remove:            bool,
	lnk_path:          string, // %APPDATA%\Microsoft\Windows\Start Menu\Programs\<Name>.lnk
	target_path:       string, // <install_dir>\<executable>
	working_dir:       string, // <install_dir>
	icon_path:         string, // <install_dir>\<icon>
	description:       string, // <name>
	app_user_model_id: string, // <id>
}

Plan :: struct {
	mode:                Plan_Mode,
	install_dir:         string,
	previous_version:    string,
	new_version:         string,
	obsolete_files:      []string, // relative Windows paths to remove on upgrade
	remove_files:        []string, // relative Windows paths to remove on uninstall
	reg_ops:             []Reg_Op,
	shortcut:            Shortcut_Spec,
	notify_associations: bool,
	// Inno Setup takeover (#428), appended last. inno_takeover: a per-user
	// Inno install is upgraded in place. after_success_files (relative to
	// install_dir) and after_success_reg_ops run only once everything else
	// succeeded, since they cannot be rolled back. machine_wide_copy: a
	// machine-wide Inno install stays, and this installs per user beside it.
	inno_takeover:         bool,
	after_success_files:   []string,
	after_success_reg_ops: []Reg_Op,
	machine_wide_copy:     bool,
}

Plan_Env :: struct {
	local_app_data:       string, // %LOCALAPPDATA%
	roaming_app_data:     string, // %APPDATA%
	install_dir_override: string, // from --dir / /DIR=
	allow_downgrade:      bool,
}

plan_destroy :: proc(p: ^Plan, allocator := context.allocator) {
	delete(p.install_dir, allocator)
	delete(p.previous_version, allocator)
	delete(p.new_version, allocator)
	for f in p.obsolete_files {
		delete(f, allocator)
	}
	delete(p.obsolete_files, allocator)
	for f in p.remove_files {
		delete(f, allocator)
	}
	delete(p.remove_files, allocator)
	for op in p.reg_ops {
		delete(op.subkey, allocator)
		delete(op.value_name, allocator)
		delete(op.str_value, allocator)
		delete(op.owner, allocator)
	}
	delete(p.reg_ops, allocator)
	delete(p.shortcut.lnk_path, allocator)
	delete(p.shortcut.target_path, allocator)
	delete(p.shortcut.working_dir, allocator)
	delete(p.shortcut.icon_path, allocator)
	delete(p.shortcut.description, allocator)
	delete(p.shortcut.app_user_model_id, allocator)
	for f in p.after_success_files {
		delete(f, allocator)
	}
	delete(p.after_success_files, allocator)
	for op in p.after_success_reg_ops {
		delete(op.subkey, allocator)
		delete(op.value_name, allocator)
		delete(op.str_value, allocator)
		delete(op.owner, allocator)
	}
	delete(p.after_success_reg_ops, allocator)
	p^ = {}
}

// parse_owned_files_text splits .dagda-installed-files content into trimmed lines.
parse_owned_files_text :: proc(text: string, allocator := context.allocator) -> []string {
	lines := make([dynamic]string, 0, 16, allocator)
	rest := text
	for len(rest) > 0 {
		line: string
		if nl := strings.index_byte(rest, '\n'); nl >= 0 {
			line = rest[:nl]
			rest = rest[nl + 1:]
		} else {
			line = rest
			rest = ""
		}
		trimmed := strings.trim_space(line)
		if len(trimmed) > 0 {
			append(&lines, strings.clone(trimmed, allocator))
		}
	}
	return lines[:]
}

// compute_obsolete_files returns every safe relative path present in
// previous_owned that is not shipped by new_owned (case-insensitive, Windows).
compute_obsolete_files :: proc(previous_owned: []string, new_owned: []string, allocator := context.allocator) -> []string {
	result := make([dynamic]string, 0, 4, allocator)
	for raw in previous_owned {
		f := strings.trim_space(raw)
		if !safe_relative_path(f) {
			continue
		}
		shipped := false
		for n in new_owned {
			if strings.equal_fold(f, n) {
				shipped = true
				break
			}
		}
		if !shipped {
			append(&result, strings.clone(f, allocator))
		}
	}
	return result[:]
}

@(private)
win_join :: proc(a, b: string, allocator := context.allocator) -> string {
	a_trim := strings.trim_right(a, "\\/")
	if len(a_trim) == 0 {
		return strings.clone(b, allocator)
	}
	return fmt.aprintf("%s\\%s", a_trim, b, allocator = allocator)
}

@(private)
default_install_dir :: proc(local_app_data, app_name: string, allocator := context.allocator) -> string {
	base := strings.trim_right(local_app_data, "\\/")
	return fmt.aprintf("%s\\Programs\\%s", base, app_name, allocator = allocator)
}

@(private)
start_menu_lnk_path :: proc(roaming_app_data, app_name: string, allocator := context.allocator) -> string {
	base := strings.trim_right(roaming_app_data, "\\/")
	return fmt.aprintf("%s\\Microsoft\\Windows\\Start Menu\\Programs\\%s.lnk", base, app_name, allocator = allocator)
}

@(private)
del_if_owned :: proc(reg: ^[dynamic]Reg_Op, subkey, name, expected, owner: string, allocator: runtime.Allocator) {
	append(reg, Reg_Op{
		kind       = .Delete_Value_If_Owned,
		subkey     = strings.clone(subkey, allocator),
		value_name = strings.clone(name, allocator),
		str_value  = strings.clone(expected, allocator),
		owner      = strings.clone(owner, allocator),
	})
}

// plan_install computes the complete install or upgrade plan from the payload
// manifest, the currently installed state, and the user's environment.
plan_install :: proc(m: Install_Manifest, installed_in: Installed_State, env: Plan_Env, allocator := context.allocator) -> Plan {
	p: Plan
	p.new_version = strings.clone(m.version, allocator)

	// Inno Setup takeover (#428). With no Dagda install, a per-user Inno
	// install is the installed copy: same folder, version and owned-files
	// list, so the upgrade replaces it in place. A machine-wide one cannot
	// be changed without elevation, so this installs per user beside it.
	installed := installed_in
	inno := installed_in.inno
	inno_dir := strings.trim_right(inno.install_dir, "\\/")
	if !installed.present && inno.present {
		installed.present = true
		installed.version = inno.version
		installed.install_dir = inno.install_dir
		installed.previous_owned_files = inno.previous_owned_files
		p.inno_takeover = true
	} else if installed.present && inno.present && len(inno_dir) > 0 &&
	   strings.equal_fold(strings.trim_right(installed.install_dir, "\\/"), inno_dir) {
		// An earlier takeover left the Inno entry behind: finish it.
		p.inno_takeover = true
	}
	if !installed.present && !inno.present && inno.machine_wide {
		p.machine_wide_copy = true
	}

	if installed.present {
		p.previous_version = strings.clone(installed.version, allocator)
		cmp, ok := compare_versions(m.version, installed.version)
		if !ok || cmp > 0 {
			p.mode = .Upgrade
		} else if cmp == 0 {
			p.mode = .Reinstall
		} else {
			p.mode = env.allow_downgrade ? .Upgrade : .Downgrade_Refused
		}
		if len(installed.install_dir) > 0 {
			p.install_dir = strings.clone(strings.trim_right(installed.install_dir, "\\/"), allocator)
		} else if len(env.install_dir_override) > 0 {
			p.install_dir = strings.clone(strings.trim_right(env.install_dir_override, "\\/"), allocator)
		} else {
			p.install_dir = default_install_dir(env.local_app_data, m.name, allocator)
		}
	} else {
		p.mode = .Install
		if len(env.install_dir_override) > 0 {
			p.install_dir = strings.clone(strings.trim_right(env.install_dir_override, "\\/"), allocator)
		} else {
			p.install_dir = default_install_dir(env.local_app_data, m.name, allocator)
		}
	}

	if p.mode == .Downgrade_Refused {
		return p
	}

	if p.inno_takeover {
		files := make([dynamic]string, 0, len(INNO_UNINSTALLER_FILES), allocator)
		for f in INNO_UNINSTALLER_FILES {
			append(&files, strings.clone(f, allocator))
		}
		p.after_success_files = files[:]
		ops := make([dynamic]Reg_Op, 0, 1, allocator)
		append(&ops, Reg_Op{kind = .Delete_Key_Tree, subkey = inno_uninstall_key(m.app_id, allocator)})
		p.after_success_reg_ops = ops[:]
	}

	// Obsolete files from the previous version's owned list.
	if len(installed.previous_owned_files) > 0 {
		p.obsolete_files = compute_obsolete_files(installed.previous_owned_files, m.owned_files, allocator)
	}

	exe_path := win_join(p.install_dir, m.executable, allocator)
	defer delete(exe_path, allocator)
	icon_rel := len(m.icon) > 0 ? m.icon : m.executable
	icon_path := win_join(p.install_dir, icon_rel, allocator)
	defer delete(icon_path, allocator)
	uninst_path := win_join(p.install_dir, "uninstall.exe", allocator)
	defer delete(uninst_path, allocator)

	reg := make([dynamic]Reg_Op, 0, 24, allocator)
	add_str :: proc(reg: ^[dynamic]Reg_Op, subkey, name, val: string, allocator: runtime.Allocator) {
		append(reg, Reg_Op{
			kind       = .Set_String,
			subkey     = strings.clone(subkey, allocator),
			value_name = strings.clone(name, allocator),
			str_value  = strings.clone(val, allocator),
		})
	}
	add_dword :: proc(reg: ^[dynamic]Reg_Op, subkey, name: string, val: u32, allocator: runtime.Allocator) {
		append(reg, Reg_Op{
			kind        = .Set_Dword,
			subkey      = strings.clone(subkey, allocator),
			value_name  = strings.clone(name, allocator),
			dword_value = val,
		})
	}

	// 1. Apps & features Uninstall entry.
	uninst_key := fmt.aprintf("Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\%s", m.app_id, allocator = allocator)
	defer delete(uninst_key, allocator)
	uninst_cmd := fmt.aprintf("\"%s\" --uninstall", uninst_path, allocator = allocator)
	defer delete(uninst_cmd, allocator)
	quiet_uninst_cmd := fmt.aprintf("\"%s\" --uninstall --silent", uninst_path, allocator = allocator)
	defer delete(quiet_uninst_cmd, allocator)

	add_str(&reg, uninst_key, "DisplayName", m.name, allocator)
	add_str(&reg, uninst_key, "DisplayVersion", m.version, allocator)
	if len(m.publisher) > 0 {
		add_str(&reg, uninst_key, "Publisher", m.publisher, allocator)
	}
	add_str(&reg, uninst_key, "InstallLocation", p.install_dir, allocator)
	add_str(&reg, uninst_key, "DisplayIcon", icon_path, allocator)
	add_str(&reg, uninst_key, "UninstallString", uninst_cmd, allocator)
	add_str(&reg, uninst_key, "QuietUninstallString", quiet_uninst_cmd, allocator)
	add_dword(&reg, uninst_key, "EstimatedSize", m.estimated_size_kb, allocator)
	add_dword(&reg, uninst_key, "NoModify", 1, allocator)
	add_dword(&reg, uninst_key, "NoRepair", 1, allocator)

	// 2. Document types: the same keys the Inno Setup installers of
	//    v0.29.0 and earlier wrote, so a takeover (#428) rewrites them in place.
	if len(m.document_types) > 0 {
		p.notify_associations = true
		open_cmd := m.opens_files \
			? fmt.aprintf("\"%s\" \"%%1\"", exe_path, allocator = allocator) \
			: fmt.aprintf("\"%s\"", exe_path, allocator = allocator)
		defer delete(open_cmd, allocator)
		icon_idx := fmt.aprintf("%s,0", icon_path, allocator = allocator)
		defer delete(icon_idx, allocator)

		for d in m.document_types {
			for ext in d.extensions {
				progid := fmt.aprintf("%s.%s", m.id, ext, allocator = allocator)
				defer delete(progid, allocator)
				ext_key := fmt.aprintf("Software\\Classes\\.%s", ext, allocator = allocator)
				defer delete(ext_key, allocator)
				owp_key := fmt.aprintf("Software\\Classes\\.%s\\OpenWithProgids", ext, allocator = allocator)
				defer delete(owp_key, allocator)
				prog_key := fmt.aprintf("Software\\Classes\\%s", progid, allocator = allocator)
				defer delete(prog_key, allocator)
				prog_icon := fmt.aprintf("Software\\Classes\\%s\\DefaultIcon", progid, allocator = allocator)
				defer delete(prog_icon, allocator)
				prog_cmd := fmt.aprintf("Software\\Classes\\%s\\shell\\open\\command", progid, allocator = allocator)
				defer delete(prog_cmd, allocator)

				add_str(&reg, owp_key, progid, "", allocator)
				if d.open_with_only {
					// Listed under "Open with" only: never claim .ext's default
					// or Content Type. If an earlier version made this app the
					// default and it still is, give that up (Content Type first:
					// its check reads the default).
					del_if_owned(&reg, ext_key, "Content Type", d.mime, progid, allocator)
					del_if_owned(&reg, ext_key, "", progid, progid, allocator)
				} else {
					add_str(&reg, ext_key, "", progid, allocator)
					add_str(&reg, ext_key, "Content Type", d.mime, allocator)
				}
				add_str(&reg, prog_key, "", d.name, allocator)
				add_str(&reg, prog_icon, "", icon_idx, allocator)
				add_str(&reg, prog_cmd, "", open_cmd, allocator)
			}
		}
	}

	// 3. URL schemes: also the keys the Inno Setup installers wrote.
	if len(m.url_schemes) > 0 {
		p.notify_associations = true
		url_cmd := fmt.aprintf("\"%s\" \"%%1\"", exe_path, allocator = allocator)
		defer delete(url_cmd, allocator)
		icon_idx := fmt.aprintf("%s,0", icon_path, allocator = allocator)
		defer delete(icon_idx, allocator)

		for u in m.url_schemes {
			scheme_key := fmt.aprintf("Software\\Classes\\%s", u.scheme, allocator = allocator)
			defer delete(scheme_key, allocator)
			scheme_icon := fmt.aprintf("Software\\Classes\\%s\\DefaultIcon", u.scheme, allocator = allocator)
			defer delete(scheme_icon, allocator)
			scheme_cmd := fmt.aprintf("Software\\Classes\\%s\\shell\\open\\command", u.scheme, allocator = allocator)
			defer delete(scheme_cmd, allocator)
			url_desc := fmt.aprintf("URL:%s", u.name, allocator = allocator)
			defer delete(url_desc, allocator)

			add_str(&reg, scheme_key, "", url_desc, allocator)
			add_str(&reg, scheme_key, "URL Protocol", "", allocator)
			add_str(&reg, scheme_icon, "", icon_idx, allocator)
			add_str(&reg, scheme_cmd, "", url_cmd, allocator)
		}
	}

	// 4. Toast AUMID registration.
	aumid_key := fmt.aprintf("Software\\Classes\\AppUserModelId\\%s", m.id, allocator = allocator)
	defer delete(aumid_key, allocator)
	add_str(&reg, aumid_key, "DisplayName", m.name, allocator)
	add_str(&reg, aumid_key, "IconUri", icon_path, allocator)

	p.reg_ops = reg[:]

	// 5. Start Menu shortcut.
	p.shortcut = Shortcut_Spec{
		create            = true,
		lnk_path          = start_menu_lnk_path(env.roaming_app_data, m.name, allocator),
		target_path       = strings.clone(exe_path, allocator),
		working_dir       = strings.clone(p.install_dir, allocator),
		icon_path         = strings.clone(icon_path, allocator),
		description       = strings.clone(m.name, allocator),
		app_user_model_id = strings.clone(m.id, allocator),
	}

	return p
}

// plan_uninstall computes the files, registry entries, and shortcut to remove.
// Only safe relative paths from owned_files (from .dagda-installed-files, plus
// the installer's own metadata files) are scheduled for deletion; unrelated
// files in install_dir are never touched.
plan_uninstall :: proc(m: Install_Manifest, install_dir: string, owned_lines: []string, env: Plan_Env, allocator := context.allocator) -> Plan {
	p: Plan
	p.mode = .Uninstall
	p.install_dir = strings.clone(strings.trim_right(install_dir, "\\/"), allocator)
	p.previous_version = strings.clone(m.version, allocator)

	files := make([dynamic]string, 0, len(owned_lines) + 3, allocator)
	add_unique_file :: proc(files: ^[dynamic]string, rel: string, allocator: runtime.Allocator) {
		f := strings.trim_space(rel)
		if !safe_relative_path(f) {
			return
		}
		for existing in files^ {
			if strings.equal_fold(existing, f) {
				return
			}
		}
		append(files, strings.clone(f, allocator))
	}
	for line in owned_lines {
		add_unique_file(&files, line, allocator)
	}
	for f in m.owned_files {
		add_unique_file(&files, f, allocator)
	}
	add_unique_file(&files, OWNED_FILES_LIST, allocator)
	add_unique_file(&files, INSTALLED_MANIFEST_FILE, allocator)
	add_unique_file(&files, "uninstall.exe", allocator)
	p.remove_files = files[:]

	reg := make([dynamic]Reg_Op, 0, 16, allocator)
	del_val :: proc(reg: ^[dynamic]Reg_Op, subkey, name: string, allocator: runtime.Allocator) {
		append(reg, Reg_Op{
			kind       = .Delete_Value,
			subkey     = strings.clone(subkey, allocator),
			value_name = strings.clone(name, allocator),
		})
	}
	del_tree :: proc(reg: ^[dynamic]Reg_Op, subkey: string, allocator: runtime.Allocator) {
		append(reg, Reg_Op{
			kind   = .Delete_Key_Tree,
			subkey = strings.clone(subkey, allocator),
		})
	}

	if len(m.document_types) > 0 {
		p.notify_associations = true
		for d in m.document_types {
			for ext in d.extensions {
				progid := fmt.aprintf("%s.%s", m.id, ext, allocator = allocator)
				defer delete(progid, allocator)
				ext_key := fmt.aprintf("Software\\Classes\\.%s", ext, allocator = allocator)
				defer delete(ext_key, allocator)
				owp_key := fmt.aprintf("Software\\Classes\\.%s\\OpenWithProgids", ext, allocator = allocator)
				defer delete(owp_key, allocator)
				prog_key := fmt.aprintf("Software\\Classes\\%s", progid, allocator = allocator)
				defer delete(prog_key, allocator)

				del_val(&reg, owp_key, progid, allocator)
				if !d.open_with_only {
					// Only while .ext still points at this app: another app
					// that took the type over since keeps its association.
					// Content Type first, while the default still says ours.
					del_if_owned(&reg, ext_key, "Content Type", d.mime, progid, allocator)
					del_if_owned(&reg, ext_key, "", progid, progid, allocator)
				}
				del_tree(&reg, prog_key, allocator)
			}
		}
	}

	if len(m.url_schemes) > 0 {
		p.notify_associations = true
		for u in m.url_schemes {
			scheme_key := fmt.aprintf("Software\\Classes\\%s", u.scheme, allocator = allocator)
			defer delete(scheme_key, allocator)
			del_tree(&reg, scheme_key, allocator)
		}
	}

	aumid_key := fmt.aprintf("Software\\Classes\\AppUserModelId\\%s", m.id, allocator = allocator)
	defer delete(aumid_key, allocator)
	del_tree(&reg, aumid_key, allocator)

	// Remove any per-user launch-at-login Run entry (#432).
	del_val(&reg, "Software\\Microsoft\\Windows\\CurrentVersion\\Run", m.id, allocator)
	del_val(&reg, "Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\StartupApproved\\Run", m.id, allocator)

	uninst_key := fmt.aprintf("Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\%s", m.app_id, allocator = allocator)
	defer delete(uninst_key, allocator)
	del_tree(&reg, uninst_key, allocator)

	p.reg_ops = reg[:]

	p.shortcut = Shortcut_Spec{
		remove   = true,
		lnk_path = start_menu_lnk_path(env.roaming_app_data, m.name, allocator),
	}

	return p
}

import "base:runtime"
