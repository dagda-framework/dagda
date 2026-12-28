#+build linux
package sdlhost

import "core:c"
import "core:dynlib"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"

// The Linux desktop's interface font (#307): the family and size reported in
// System_Appearance.ui_font_family / ui_font_size, and the face a live host
// loads as its UI font. Sources, first that answers wins:
//
//   1. Omarchy: the family `omarchy font set` chooses. `omarchy font current`
//      asks fontconfig for `monospace`; that answer comes from the
//      prepend_first edit `omarchy font set` writes to
//      $XDG_CONFIG_HOME/fontconfig/fonts.conf (~/.config by default), else
//      from the package default /etc/fonts/conf.d/50-omarchy.conf, whose
//      presence is what marks the desktop as Omarchy. Both files are read
//      directly; no command is run. Omarchy has no size of its own, so the
//      size comes from font-name below when it has one.
//   2. GNOME's org.gnome.desktop.interface font-name ("Adwaita Sans 11"), the
//      font GTK apps on this desktop use: through the Settings portal
//      (org.freedesktop.portal.Settings ReadOne) inside a Flatpak or Snap
//      sandbox, else straight from GSettings.
//   3. fontconfig's sans-serif match, with no size.
//
// Tests replace the sources with linux_font_sources_override, so they never
// depend on (or touch) the machine's real settings.

// Linux_Font_Sources names where the desktop font is read from.
@(private = "package")
Linux_Font_Sources :: struct {
	// Returns the font-name description; nil reads the portal or GSettings.
	font_name:            proc(allocator := context.allocator) -> (desc: string, ok: bool),
	// The fontconfig file `omarchy font set` writes; "" uses the user's.
	omarchy_user_conf:    string,
	// Omarchy's package default; "" uses /etc/fonts/conf.d/50-omarchy.conf.
	omarchy_default_conf: string,
	// Whether this is a GNOME desktop, for the face loaded without
	// App.follow_desktop_font (with the override set; else the environment).
	gnome_desktop:        bool,
}

// linux_font_sources_override, when set, replaces the real sources (tests).
@(private = "package")
linux_font_sources_override: ^Linux_Font_Sources

OMARCHY_DEFAULT_FONTCONF :: "/etc/fonts/conf.d/50-omarchy.conf"

@(private = "package")
Linux_Desktop_Font_Source :: enum u8 {
	None,
	Omarchy,
	Font_Name,
	Fontconfig,
}

@(private = "package")
Linux_Desktop_Font :: struct {
	source: Linux_Desktop_Font_Source,
	family: string, // allocated with the caller's allocator
	size:   f32,    // points, 0 when unknown
	desc:   string, // the font-name description when it was read
}

// linux_desktop_font resolves the desktop interface font from the sources
// (or the override). Strings are allocated with allocator. fc_fallback
// controls whether fontconfig's sans-serif family is looked up when neither
// desktop source answers.
@(private = "package")
linux_desktop_font :: proc(allocator := context.temp_allocator, fc_fallback := true) -> (out: Linux_Desktop_Font) {
	src := linux_font_sources_override != nil ? linux_font_sources_override^ : Linux_Font_Sources{}

	desc, has_desc := linux_font_sources_font_name(src, allocator)
	gnome_family: string
	gnome_size: f32
	if has_desc {
		if fam, size, ok := appearance_parse_font_desc(desc, allocator); ok {
			gnome_family, gnome_size = fam, size
			out.desc = desc
		}
	}
	if fam, ok := linux_omarchy_font_family(src, allocator); ok {
		out.source = .Omarchy
		out.family = fam
		out.size = gnome_size
		return
	}
	if len(gnome_family) > 0 {
		out.source = .Font_Name
		out.family = gnome_family
		out.size = gnome_size
		return
	}
	out.desc = ""
	if fc_fallback {
		if fam, ok := linux_fontconfig_sans_family(); ok {
			out.source = .Fontconfig
			out.family = strings.clone(fam, allocator)
		}
	}
	return
}

@(private = "file")
linux_font_sources_font_name :: proc(src: Linux_Font_Sources, allocator := context.allocator) -> (string, bool) {
	if src.font_name != nil {
		return src.font_name(allocator)
	}
	if linux_font_sources_override != nil {
		// An override without a font_name source means "no setting".
		return "", false
	}
	if linux_is_sandboxed() {
		if d, ok := linux_portal_font_name(allocator); ok {
			return d, true
		}
	}
	return linux_gsettings_font_name(allocator)
}

// linux_gnome_desktop_font_name is the font-name the host has loaded since
// before #307 when the app does not follow the desktop font: GSettings,
// on a GNOME desktop only.
@(private = "package")
linux_gnome_desktop_font_name :: proc(allocator := context.allocator) -> (string, bool) {
	if src := linux_font_sources_override; src != nil {
		if !src.gnome_desktop || src.font_name == nil { return "", false }
		return src.font_name(allocator)
	}
	if !linux_is_gnome_desktop() { return "", false }
	return linux_gsettings_font_name(allocator)
}

@(private = "file")
linux_is_sandboxed :: proc() -> bool {
	if os.exists("/.flatpak-info") {
		return true
	}
	for name in ([?]string{"FLATPAK_ID", "SNAP"}) {
		if v, ok := os.lookup_env(name, context.allocator); ok {
			delete(v)
			return true
		}
	}
	return false
}

// --- Omarchy ---------------------------------------------------------------

@(private = "file")
linux_omarchy_user_conf_path :: proc(allocator := context.temp_allocator) -> string {
	if v, ok := os.lookup_env("XDG_CONFIG_HOME", context.allocator); ok {
		defer delete(v)
		if len(v) > 0 && v[0] == '/' {
			return strings.concatenate({v, "/fontconfig/fonts.conf"}, allocator)
		}
	}
	if home, ok := os.lookup_env("HOME", context.allocator); ok {
		defer delete(home)
		if len(home) > 0 {
			return strings.concatenate({home, "/.config/fontconfig/fonts.conf"}, allocator)
		}
	}
	return ""
}

// linux_omarchy_font_family is the family `omarchy font current` reports,
// read from the fontconfig files Omarchy writes, or ok = false when the
// desktop is not Omarchy (no package default) or neither file names one.
@(private = "package")
linux_omarchy_font_family :: proc(src: Linux_Font_Sources, allocator := context.allocator) -> (family: string, ok: bool) {
	if linux_font_sources_override != nil {
		return linux_omarchy_font_family_read(src, allocator)
	}
	return linux_omarchy_font_family_cached(OMARCHY_DEFAULT_FONTCONF, linux_omarchy_user_conf_path(), allocator)
}

// The appearance poll asks for the Omarchy font once a second; reading and
// parsing both fontconfig files each time cost more than the rest of an
// idle second. The answer is kept until either file's size or modification
// time changes (or one appears or disappears).
@(private = "file")
Linux_File_Key :: struct {
	exists: bool,
	size:   i64,
	mtime:  time.Time,
}

@(private = "file")
linux_file_key :: proc(path: string) -> Linux_File_Key {
	if len(path) == 0 { return {} }
	fi, err := os.stat(path, context.temp_allocator)
	if err != nil { return {} }
	defer os.file_info_delete(fi, context.temp_allocator)
	return {exists = true, size = fi.size, mtime = fi.modification_time}
}

@(private = "file")
Linux_Omarchy_Font_Cache :: struct {
	mutex:       sync.Mutex,
	valid:       bool,
	default_path: [512]u8,
	default_len: int,
	default_key: Linux_File_Key,
	user_key:    Linux_File_Key,
	user_path:   [512]u8,
	user_len:    int,
	ok:          bool,
	family:      [256]u8,
	family_len:  int,
}

@(private = "file")
linux_omarchy_font_cache: Linux_Omarchy_Font_Cache

// linux_omarchy_font_family_cached is linux_omarchy_font_family for these
// two files, read again only when either changes.
@(private = "package")
linux_omarchy_font_family_cached :: proc(default_path, user_path: string, allocator := context.allocator) -> (family: string, ok: bool) {
	c := &linux_omarchy_font_cache
	default_key := linux_file_key(default_path)
	user_key := linux_file_key(user_path)
	sync.mutex_lock(&c.mutex)
	defer sync.mutex_unlock(&c.mutex)
	if c.valid && c.default_key == default_key && c.user_key == user_key &&
	   string(c.default_path[:c.default_len]) == default_path && string(c.user_path[:c.user_len]) == user_path {
		if !c.ok { return "", false }
		return strings.clone(string(c.family[:c.family_len]), allocator), true
	}
	if !default_key.exists {
		c.valid = false
		return "", false // not Omarchy
	}
	family, ok = linux_omarchy_font_family_read({omarchy_default_conf = default_path, omarchy_user_conf = user_path}, allocator)
	c.valid = len(default_path) <= len(c.default_path) && len(user_path) <= len(c.user_path) &&
		(!ok || len(family) <= len(c.family))
	if c.valid {
		c.default_key, c.user_key, c.ok = default_key, user_key, ok
		c.default_len = copy(c.default_path[:], default_path)
		c.user_len = copy(c.user_path[:], user_path)
		c.family_len = ok ? copy(c.family[:], family) : 0
	}
	return
}

@(private = "file")
linux_omarchy_font_family_read :: proc(src: Linux_Font_Sources, allocator := context.allocator) -> (family: string, ok: bool) {
	default_path := len(src.omarchy_default_conf) > 0 ? src.omarchy_default_conf : OMARCHY_DEFAULT_FONTCONF
	if linux_font_sources_override != nil && len(src.omarchy_default_conf) == 0 {
		return "", false // an override without Omarchy state: not Omarchy
	}
	default_xml, derr := os.read_entire_file_from_path(default_path, context.temp_allocator)
	if derr != nil {
		return "", false
	}
	user_path := src.omarchy_user_conf
	if len(user_path) == 0 && linux_font_sources_override == nil {
		user_path = linux_omarchy_user_conf_path()
	}
	if len(user_path) > 0 {
		if user_xml, uerr := os.read_entire_file_from_path(user_path, context.temp_allocator); uerr == nil {
			if fam, fok := fontconfig_monospace_family(string(user_xml), allocator); fok {
				return fam, true
			}
		}
	}
	return fontconfig_monospace_family(string(default_xml), allocator)
}

// fontconfig_monospace_family finds the family a fontconfig file puts first
// for `monospace`: the first <match> whose only <test> is family = monospace
// and whose <edit name="family"> assigns or prepends a <string>. Edits that
// append (fallbacks such as CJK faces) and matches with other tests are
// skipped. Comments are ignored and XML entities decoded.
@(private = "package")
fontconfig_monospace_family :: proc(xml: string, allocator := context.allocator) -> (family: string, ok: bool) {
	rest := xml_strip_comments(xml)
	for {
		start := strings.index(rest, "<match")
		if start < 0 {
			return "", false
		}
		rest = rest[start:]
		end := strings.index(rest, "</match>")
		if end < 0 {
			return "", false
		}
		block := rest[:end]
		rest = rest[end + len("</match>"):]

		if strings.count(block, "<test") != 1 {
			continue
		}
		test, test_tag, has_test := xml_element(block, "test")
		if !has_test || xml_attr(test_tag, "name") != "family" {
			continue
		}
		if s, sok := xml_first_string(test); !sok || strings.trim_space(s) != "monospace" {
			continue
		}
		edit, edit_tag, has_edit := xml_element(block, "edit")
		if !has_edit || xml_attr(edit_tag, "name") != "family" {
			continue
		}
		mode := xml_attr(edit_tag, "mode")
		switch mode {
		case "", "assign", "assign_replace", "prepend", "prepend_first":
		case:
			continue
		}
		raw, sok := xml_first_string(edit)
		if !sok {
			continue
		}
		name := strings.trim_space(xml_unescape(raw))
		if len(name) == 0 {
			continue
		}
		return strings.clone(name, allocator), true
	}
}

@(private = "file")
xml_strip_comments :: proc(xml: string) -> string {
	if !strings.contains(xml, "<!--") {
		return xml
	}
	b := strings.builder_make(context.temp_allocator)
	rest := xml
	for {
		i := strings.index(rest, "<!--")
		if i < 0 {
			strings.write_string(&b, rest)
			break
		}
		strings.write_string(&b, rest[:i])
		j := strings.index(rest[i:], "-->")
		if j < 0 {
			break
		}
		rest = rest[i + j + 3:]
	}
	return strings.to_string(b)
}

// xml_element returns the first <name ...>...</name> element in s: its
// content and its opening tag. A self-closing element has no content.
@(private = "file")
xml_element :: proc(s: string, name: string) -> (content: string, open_tag: string, ok: bool) {
	open := strings.concatenate({"<", name}, context.temp_allocator)
	at := 0
	for {
		i := strings.index(s[at:], open)
		if i < 0 {
			return "", "", false
		}
		i += at
		after := i + len(open)
		// "<test" must not match "<testing".
		if after < len(s) && s[after] != ' ' && s[after] != '>' && s[after] != '\t' && s[after] != '\n' && s[after] != '\r' && s[after] != '/' {
			at = after
			continue
		}
		gt := strings.index_byte(s[i:], '>')
		if gt < 0 {
			return "", "", false
		}
		open_tag = s[i:i + gt + 1]
		if strings.has_suffix(open_tag, "/>") {
			return "", open_tag, true
		}
		body := s[i + gt + 1:]
		close := strings.concatenate({"</", name, ">"}, context.temp_allocator)
		ce := strings.index(body, close)
		if ce < 0 {
			return "", "", false
		}
		return body[:ce], open_tag, true
	}
}

// xml_attr is the value of attribute name in an opening tag, or "".
@(private = "file")
xml_attr :: proc(tag: string, name: string) -> string {
	at := 0
	for {
		i := strings.index(tag[at:], name)
		if i < 0 {
			return ""
		}
		i += at
		at = i + len(name)
		if i == 0 || (tag[i - 1] != ' ' && tag[i - 1] != '\t' && tag[i - 1] != '\n' && tag[i - 1] != '\r') {
			continue
		}
		j := at
		for j < len(tag) && (tag[j] == ' ' || tag[j] == '\t') {
			j += 1
		}
		if j >= len(tag) || tag[j] != '=' {
			continue
		}
		j += 1
		for j < len(tag) && (tag[j] == ' ' || tag[j] == '\t') {
			j += 1
		}
		if j >= len(tag) || (tag[j] != '"' && tag[j] != '\'') {
			continue
		}
		q := tag[j]
		end := strings.index_byte(tag[j + 1:], q)
		if end < 0 {
			return ""
		}
		return tag[j + 1:j + 1 + end]
	}
}

@(private = "file")
xml_first_string :: proc(s: string) -> (string, bool) {
	content, _, ok := xml_element(s, "string")
	return content, ok
}

@(private = "file")
xml_unescape :: proc(s: string) -> string {
	if strings.index_byte(s, '&') < 0 {
		return s
	}
	b := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(s); {
		if s[i] == '&' {
			semi := strings.index_byte(s[i:], ';')
			if semi > 0 {
				switch s[i:i + semi + 1] {
				case "&amp;":  strings.write_byte(&b, '&'); i += semi + 1; continue
				case "&lt;":   strings.write_byte(&b, '<'); i += semi + 1; continue
				case "&gt;":   strings.write_byte(&b, '>'); i += semi + 1; continue
				case "&quot;": strings.write_byte(&b, '"'); i += semi + 1; continue
				case "&apos;": strings.write_byte(&b, '\''); i += semi + 1; continue
				}
			}
		}
		strings.write_byte(&b, s[i])
		i += 1
	}
	return strings.to_string(b)
}

// --- GNOME font-name ---------------------------------------------------------

// linux_gsettings_font_name reads org.gnome.desktop.interface font-name from
// GSettings, on any desktop (GTK apps use it everywhere), when the schema is
// installed.
@(private = "package")
linux_gsettings_font_name :: proc(allocator := context.allocator) -> (name: string, ok: bool) {
	// The long-lived settings object (appearance_linux.odin): creating one
	// per call made each once-a-second appearance poll load libgio and
	// resubscribe GLib's dconf watch.
	return linux_gsettings_interface_string("font-name", allocator)
}

// linux_portal_font_name reads org.gnome.desktop.interface font-name through
// the desktop portal's Settings interface, the route a sandboxed app has.
@(private = "package")
linux_portal_font_name :: proc(allocator := context.allocator) -> (name: string, ok: bool) {
	lib, loaded := dynlib.load_library("libgio-2.0.so.0")
	if !loaded { return "", false }
	defer dynlib.unload_library(lib)

	bus_get := cast(proc "c" (c.int, rawptr, ^rawptr) -> rawptr)dynlib.symbol_address(lib, "g_bus_get_sync")
	new_string := cast(proc "c" (cstring) -> rawptr)dynlib.symbol_address(lib, "g_variant_new_string")
	new_tuple := cast(proc "c" ([^]rawptr, c.size_t) -> rawptr)dynlib.symbol_address(lib, "g_variant_new_tuple")
	call_sync := cast(proc "c" (rawptr, cstring, cstring, cstring, cstring, rawptr, rawptr, c.int, c.int, rawptr, ^rawptr) -> rawptr)dynlib.symbol_address(lib, "g_dbus_connection_call_sync")
	child_value := cast(proc "c" (rawptr, c.size_t) -> rawptr)dynlib.symbol_address(lib, "g_variant_get_child_value")
	get_variant := cast(proc "c" (rawptr) -> rawptr)dynlib.symbol_address(lib, "g_variant_get_variant")
	is_of_type := cast(proc "c" (rawptr, cstring) -> c.int)dynlib.symbol_address(lib, "g_variant_is_of_type")
	get_string := cast(proc "c" (rawptr, ^c.size_t) -> cstring)dynlib.symbol_address(lib, "g_variant_get_string")
	variant_unref := cast(proc "c" (rawptr))dynlib.symbol_address(lib, "g_variant_unref")
	error_free := cast(proc "c" (rawptr))dynlib.symbol_address(lib, "g_error_free")
	object_unref := cast(proc "c" (rawptr))dynlib.symbol_address(lib, "g_object_unref")
	if bus_get == nil || new_string == nil || new_tuple == nil || call_sync == nil || child_value == nil ||
	   get_variant == nil || is_of_type == nil || get_string == nil || variant_unref == nil ||
	   error_free == nil || object_unref == nil {
		return "", false
	}

	err: rawptr
	conn := bus_get(2, nil, &err) // G_BUS_TYPE_SESSION
	if conn == nil {
		if err != nil { error_free(err) }
		return "", false
	}
	defer object_unref(conn)
	args := [2]rawptr{new_string("org.gnome.desktop.interface"), new_string("font-name")}
	params := new_tuple(raw_data(args[:]), 2) // takes the floating children
	reply := call_sync(conn, "org.freedesktop.portal.Desktop", "/org/freedesktop/portal/desktop",
		"org.freedesktop.portal.Settings", "ReadOne", params, nil, 0, 500, nil, &err)
	if reply == nil {
		if err != nil { error_free(err) }
		return "", false
	}
	defer variant_unref(reply)
	boxed := child_value(reply, 0)
	if boxed == nil { return "", false }
	defer variant_unref(boxed)
	value := get_variant(boxed)
	if value == nil { return "", false }
	defer variant_unref(value)
	if is_of_type(value, "s") == 0 { return "", false }
	cs := get_string(value, nil)
	if cs == nil { return "", false }
	return linux_clone_nonempty(string(cs), allocator)
}

@(private = "package")
linux_clone_nonempty :: proc(s: string, allocator := context.allocator) -> (string, bool) {
	t := strings.trim_space(s)
	if len(t) == 0 { return "", false }
	out, err := strings.clone(t, allocator)
	if err != nil || len(out) != len(t) {
		delete(out, allocator)
		return "", false
	}
	return out, true
}

// --- fontconfig sans-serif ---------------------------------------------------

// The sans-serif family is looked up once per process: fontconfig's config
// load is too slow for the appearance poll, and the desktop sources above are
// what change at run time.
@(private = "file")
linux_fc_sans_family_buf: [APPEARANCE_FONT_FAMILY_MAX_BYTES + 1]u8
@(private = "file")
linux_fc_sans_family_len: int
@(private = "file")
linux_fc_sans_family_state: int // 0 not looked up, 1 found, 2 none

@(private = "package")
linux_fontconfig_sans_family :: proc() -> (family: string, ok: bool) {
	if linux_fc_sans_family_state == 0 {
		linux_fc_sans_family_state = 2
		if fam, fok := linux_fontconfig_match_family("sans-serif:style=Regular"); fok {
			n := min(len(fam), APPEARANCE_FONT_FAMILY_MAX_BYTES)
			for n > 0 && n < len(fam) && (fam[n] & 0xC0) == 0x80 {
				n -= 1
			}
			copy(linux_fc_sans_family_buf[:n], fam[:n])
			linux_fc_sans_family_len = n
			linux_fc_sans_family_state = 1
		}
	}
	if linux_fc_sans_family_state != 1 {
		return "", false
	}
	return string(linux_fc_sans_family_buf[:linux_fc_sans_family_len]), true
}

// linux_fontconfig_match_family is the family name of fontconfig's best
// match for pattern (temp-allocated).
@(private = "file")
linux_fontconfig_match_family :: proc(pattern: cstring) -> (family: string, ok: bool) {
	lib, loaded := dynlib.load_library("libfontconfig.so.1")
	if !loaded { return "", false }
	defer dynlib.unload_library(lib)
	init_load := cast(proc "c" () -> rawptr)dynlib.symbol_address(lib, "FcInitLoadConfigAndFonts")
	name_parse := cast(proc "c" (cstring) -> rawptr)dynlib.symbol_address(lib, "FcNameParse")
	config_sub := cast(proc "c" (rawptr, rawptr, c.int) -> c.int)dynlib.symbol_address(lib, "FcConfigSubstitute")
	default_sub := cast(proc "c" (rawptr))dynlib.symbol_address(lib, "FcDefaultSubstitute")
	font_match := cast(proc "c" (rawptr, rawptr, ^c.int) -> rawptr)dynlib.symbol_address(lib, "FcFontMatch")
	get_str := cast(proc "c" (rawptr, cstring, c.int, ^cstring) -> c.int)dynlib.symbol_address(lib, "FcPatternGetString")
	pat_destroy := cast(proc "c" (rawptr))dynlib.symbol_address(lib, "FcPatternDestroy")
	cfg_destroy := cast(proc "c" (rawptr))dynlib.symbol_address(lib, "FcConfigDestroy")
	if init_load == nil || name_parse == nil || config_sub == nil || default_sub == nil ||
	   font_match == nil || get_str == nil || pat_destroy == nil || cfg_destroy == nil {
		return "", false
	}
	cfg := init_load()
	if cfg == nil { return "", false }
	defer cfg_destroy(cfg)
	pat := name_parse(pattern)
	if pat == nil { return "", false }
	defer pat_destroy(pat)
	_ = config_sub(cfg, pat, 0) // FcMatchPattern
	default_sub(pat)
	result: c.int
	match := font_match(cfg, pat, &result)
	if match == nil { return "", false }
	defer pat_destroy(match)
	cfam: cstring
	if get_str(match, "family", 0, &cfam) != 0 || cfam == nil { return "", false }
	return linux_clone_nonempty(string(cfam), context.temp_allocator)
}

// linux_fc_escape_family escapes a family name for FcNameParse.
@(private = "package")
linux_fc_escape_family :: proc(family: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	for i := 0; i < len(family); i += 1 {
		ch := family[i]
		if ch == '\\' || ch == ':' || ch == '-' || ch == ',' {
			strings.write_byte(&b, '\\')
		}
		strings.write_byte(&b, ch)
	}
	return strings.to_string(b)
}
