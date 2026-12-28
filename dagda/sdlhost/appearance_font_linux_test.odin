#+test
#+build linux
package sdlhost

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// The desktop interface font on Linux (#307). Every test injects its sources
// (a fake font-name and Omarchy fontconfig files in a temporary directory),
// so none reads or changes this machine's real settings.

// What `omarchy font set "Liberation Mono"` writes to fonts.conf.
OMARCHY_USER_CONF_TEMPLATE :: `<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "fonts.dtd">
<fontconfig>
  <match target="pattern">
    <test name="family" qual="any">
      <string>monospace</string>
    </test>
    <edit name="family" mode="prepend_first" binding="strong">
      <string>%s</string>
    </edit>
  </match>
</fontconfig>
`

// The shape of Omarchy's package default, 50-omarchy.conf: CJK fallbacks
// appended to monospace (which must be skipped) before the assignment.
OMARCHY_DEFAULT_CONF :: `<?xml version="1.0"?>
<fontconfig>
  <!-- <match><test name="family"><string>monospace</string></test><edit name="family"><string>Commented Out</string></edit></match> -->
  <match target="pattern">
    <test name="omarchy_cjk_lang" qual="first" compare="contains">
      <string>zh-cn</string>
    </test>
    <test name="family">
      <string>monospace</string>
    </test>
    <edit name="family" mode="append" binding="strong">
      <string>Noto Sans Mono CJK SC</string>
    </edit>
  </match>
  <match target="pattern">
    <test name="family" qual="any">
      <string>sans-serif</string>
    </test>
    <edit name="family" mode="assign" binding="strong">
      <string>Liberation Sans</string>
    </edit>
  </match>
  <match target="pattern">
    <test name="family" qual="any">
      <string>monospace</string>
    </test>
    <edit name="family" mode="assign" binding="strong">
      <string>JetBrainsMono Nerd Font</string>
    </edit>
  </match>
</fontconfig>
`

@(private = "file")
fake_font_name: string
@(private = "file")
fake_font_name_set: bool

@(private = "file")
fake_font_name_source :: proc(allocator := context.allocator) -> (string, bool) {
	if !fake_font_name_set {
		return "", false
	}
	return strings.clone(fake_font_name, allocator), true
}

// Fake_Desktop is a temporary directory holding Omarchy's two fontconfig
// files, and the sources pointing at them.
@(private = "file")
Fake_Desktop :: struct {
	dir:     string,
	sources: Linux_Font_Sources,
}

@(private = "file")
fake_desktop_make :: proc(t: ^testing.T, d: ^Fake_Desktop, omarchy: bool, omarchy_user_family := "", font_name := "") -> (ok: bool) {
	dir, err := os.make_directory_temp("", "dagda-desktop-font-*", context.allocator)
	if !testing.expect(t, err == nil) {
		return false
	}
	d.dir = dir
	d.sources.font_name = fake_font_name_source
	fake_font_name = font_name
	fake_font_name_set = len(font_name) > 0
	if omarchy {
		d.sources.omarchy_default_conf = strings.concatenate({dir, "/50-omarchy.conf"})
		_ = os.write_entire_file(d.sources.omarchy_default_conf, transmute([]u8)string(OMARCHY_DEFAULT_CONF))
		d.sources.omarchy_user_conf = strings.concatenate({dir, "/fonts.conf"})
		if len(omarchy_user_family) > 0 {
			xml := fmt.tprintf(OMARCHY_USER_CONF_TEMPLATE, omarchy_user_family)
			_ = os.write_entire_file(d.sources.omarchy_user_conf, transmute([]u8)xml)
		}
	}
	// The caller's Fake_Desktop outlives the test; fake_desktop_destroy clears it.
	linux_font_sources_override = (^Linux_Font_Sources)(rawptr(&d.sources))
	return true
}

@(private = "file")
fake_desktop_destroy :: proc(d: ^Fake_Desktop) {
	linux_font_sources_override = nil
	fake_font_name_set = false
	_ = os.remove_all(d.dir)
	delete(d.dir)
	delete(d.sources.omarchy_default_conf)
	delete(d.sources.omarchy_user_conf)
}

// loaded_family loads the host UI font from the system fonts (as a live host
// with App.ui_font = .System does, following the desktop font or not) and
// returns its FreeType family.
@(private = "file")
loaded_family :: proc(t: ^testing.T, follow_desktop := true) -> string {
	f: Font
	if !testing.expect(t, font_init_ex(&f, true, follow_desktop, ui_font = .System), "system UI font loads") {
		return ""
	}
	defer font_destroy(&f)
	if f.face == nil || f.face.family_name == nil {
		return ""
	}
	return strings.clone(string(f.face.family_name), context.temp_allocator)
}

@(private = "file")
have_family :: proc(name: string) -> bool {
	lib: FT_Library
	if FT_Init_FreeType(&lib) != 0 {
		return false
	}
	defer FT_Done_FreeType(lib)
	refs, ok := platform_find_family(lib, name)
	family_face_refs_destroy(&refs)
	return ok
}

@(private = "file")
require_families :: proc(t: ^testing.T, names: ..string) -> bool {
	for n in names {
		if !have_family(n) {
			testing.expect(t, os.get_env("DAGDA_REQUIRE_FAMILY_FONTS", context.temp_allocator) != "1", fmt.tprintf("%s is required", n))
			return false
		}
	}
	return true
}

@(test)
test_desktop_font_desc_parsing :: proc(t: ^testing.T) {
	Case :: struct {
		desc:   string,
		family: string,
		size:   f32,
	}
	cases := [?]Case{
		{"Adwaita Sans 11", "Adwaita Sans", 11},
		{"Cantarell 11", "Cantarell", 11},
		{"Noto Sans CJK JP Bold Italic 10.5", "Noto Sans CJK JP", 10.5},
		{"Cantarell, Sans 11", "Cantarell", 11},
		{"Inter 16px", "Inter", 12},
		{"JetBrainsMono Nerd Font", "JetBrainsMono Nerd Font", 0},
		{"  Ubuntu   Medium  12 ", "Ubuntu", 12},
	}
	for c in cases {
		fam, size, ok := appearance_parse_font_desc(c.desc)
		testing.expect(t, ok, c.desc)
		testing.expect_value(t, fam, c.family)
		testing.expect_value(t, size, c.size)
	}
	_, _, ok := appearance_parse_font_desc("   ")
	testing.expect(t, !ok)
}

@(test)
test_desktop_font_omarchy_fontconfig_files :: proc(t: ^testing.T) {
	fam, ok := fontconfig_monospace_family(OMARCHY_DEFAULT_CONF, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, fam, "JetBrainsMono Nerd Font")

	user, uok := fontconfig_monospace_family(fmt.tprintf(OMARCHY_USER_CONF_TEMPLATE, "Caskaydia &amp; Mono"), context.temp_allocator)
	testing.expect(t, uok)
	testing.expect_value(t, user, "Caskaydia & Mono")

	_, none := fontconfig_monospace_family(`<fontconfig><match><test name="family"><string>sans-serif</string></test><edit name="family"><string>X</string></edit></match></fontconfig>`, context.temp_allocator)
	testing.expect(t, !none, "a sans-serif rule is not the Omarchy font")
}

@(test)
test_desktop_font_omarchy_and_font_name :: proc(t: ^testing.T) {
	sync.mutex_lock(&sdl_test_mu)
	defer sync.mutex_unlock(&sdl_test_mu)
	if !require_families(t, "Liberation Mono", "Liberation Serif") {
		return
	}

	// Omarchy's chosen font, at font-name's size.
	{
		d: Fake_Desktop
		ok := fake_desktop_make(t, &d, omarchy = true, omarchy_user_family = "Liberation Mono", font_name = "Liberation Serif 13")
		if !ok { return }
		defer fake_desktop_destroy(&d)
		df := linux_desktop_font()
		testing.expect_value(t, df.source, Linux_Desktop_Font_Source.Omarchy)
		ap := platform_query_appearance()
		testing.expect_value(t, ap.ui_font_family, "Liberation Mono")
		testing.expect_value(t, ap.ui_font_size, f32(13))
		testing.expect_value(t, dagda.appearance_ui_font_px(ap), f32(13) * 96 / 72)
		testing.expect_value(t, loaded_family(t), "Liberation Mono")
	}
	// No `omarchy font set` yet: the package default names the font.
	{
		d: Fake_Desktop
		ok := fake_desktop_make(t, &d, omarchy = true, font_name = "Liberation Serif 13")
		if !ok { return }
		defer fake_desktop_destroy(&d)
		ap := platform_query_appearance()
		testing.expect_value(t, ap.ui_font_family, "JetBrainsMono Nerd Font")
	}
	// Not Omarchy: GNOME's font-name, family and size.
	{
		d: Fake_Desktop
		ok := fake_desktop_make(t, &d, omarchy = false, font_name = "Liberation Serif 12")
		if !ok { return }
		defer fake_desktop_destroy(&d)
		ap := platform_query_appearance()
		testing.expect_value(t, ap.ui_font_family, "Liberation Serif")
		testing.expect_value(t, ap.ui_font_size, f32(12))
		testing.expect_value(t, loaded_family(t), "Liberation Serif")
	}
}

@(test)
test_desktop_font_neither_reports_fontconfig_sans_serif :: proc(t: ^testing.T) {
	sync.mutex_lock(&sdl_test_mu)
	defer sync.mutex_unlock(&sdl_test_mu)
	d: Fake_Desktop
	ok := fake_desktop_make(t, &d, omarchy = false)
	if !ok { return }
	defer fake_desktop_destroy(&d)

	sans, has_sans := linux_fontconfig_sans_family()
	if !has_sans {
		return // no fontconfig: nothing to report, as before
	}
	ap := platform_query_appearance()
	testing.expect_value(t, ap.ui_font_family, sans)
	testing.expect_value(t, ap.ui_font_size, f32(0))
	// The face the host loads is that same fontconfig sans-serif match.
	testing.expect_value(t, loaded_family(t), sans)
}

@(private = "file")
Font_Change_State :: struct {
	calls:  int,
	family: [64]u8,
	n:      int,
}

@(test)
test_desktop_font_change_fires_appearance_change_and_reloads_font :: proc(t: ^testing.T) {
	sync.mutex_lock(&sdl_test_mu)
	defer sync.mutex_unlock(&sdl_test_mu)
	if !require_families(t, "Liberation Mono", "Liberation Serif") {
		return
	}
	d: Fake_Desktop
	ok := fake_desktop_make(t, &d, omarchy = true, omarchy_user_family = "Liberation Mono", font_name = "Liberation Serif 11")
	if !ok { return }
	defer fake_desktop_destroy(&d)

	st: Font_Change_State
	h: Host
	h.app.user_data = &st
	h.app.on_appearance = proc(ud: rawptr, ap: dagda.System_Appearance) {
		s := (^Font_Change_State)(ud)
		s.calls += 1
		s.n = copy(s.family[:], ap.ui_font_family)
	}
	if !testing.expect(t, font_init_ex(&h.font, true, follow_desktop = true)) { return }
	defer font_destroy(&h.font)
	appearance_init(&h, false)
	testing.expect_value(t, h.appearance.current.ui_font_family, "Liberation Mono")
	testing.expect_value(t, string(h.font.face.family_name), "Liberation Mono")

	// Nothing changed: no event.
	testing.expect(t, !appearance_refresh(&h))
	testing.expect_value(t, st.calls, 0)

	// `omarchy font set "Liberation Serif"` rewrites fonts.conf.
	xml := fmt.tprintf(OMARCHY_USER_CONF_TEMPLATE, "Liberation Serif")
	_ = os.write_entire_file(d.sources.omarchy_user_conf, transmute([]u8)xml)
	testing.expect(t, appearance_refresh(&h), "a new desktop font is an appearance change")
	testing.expect_value(t, st.calls, 1)
	testing.expect_value(t, string(st.family[:st.n]), "Liberation Serif")
	testing.expect_value(t, h.appearance.current.ui_font_family, "Liberation Serif")
	testing.expect_value(t, string(h.font.face.family_name), "Liberation Serif")

	// A new size alone (font-name 11 -> 14) is a change too.
	fake_font_name = "Liberation Serif 14"
	testing.expect(t, appearance_refresh(&h))
	testing.expect_value(t, st.calls, 2)
	testing.expect_value(t, h.appearance.current.ui_font_size, f32(14))

	// The appearance poll is what notices it in a live window.
	_ = os.remove(d.sources.omarchy_user_conf)
	h.appearance.last_poll_ms = 0
	testing.expect(t, appearance_poll_periodic(&h, APPEARANCE_POLL_INTERVAL_MS + 1, "x11"))
	testing.expect_value(t, h.appearance.current.ui_font_family, "JetBrainsMono Nerd Font")
	_ = sdl.GetCurrentVideoDriver
}

// Without App.follow_desktop_font the host loads the face it loaded before
// #307 (fontconfig sans-serif off GNOME, GNOME's font-name on GNOME) and
// keeps it when the desktop font changes, while System_Appearance still
// reports the desktop font and the change still fires on_appearance.
@(test)
test_desktop_font_not_followed_keeps_the_original_face :: proc(t: ^testing.T) {
	sync.mutex_lock(&sdl_test_mu)
	defer sync.mutex_unlock(&sdl_test_mu)
	if !require_families(t, "Liberation Mono", "Liberation Serif") {
		return
	}
	sans, has_sans := linux_fontconfig_sans_family()
	if !testing.expect(t, has_sans, "fontconfig answers sans-serif") {
		return
	}
	testing.expect(t, sans != "Liberation Mono" && sans != "Liberation Serif", "the test needs a sans-serif face of its own")
	d: Fake_Desktop
	ok := fake_desktop_make(t, &d, omarchy = true, omarchy_user_family = "Liberation Mono", font_name = "Liberation Serif 11")
	if !ok { return }
	defer fake_desktop_destroy(&d)

	// Omarchy and font-name both answer; the app does not follow them.
	ap := platform_query_appearance()
	testing.expect_value(t, ap.ui_font_family, "Liberation Mono")
	testing.expect_value(t, ap.ui_font_size, f32(11))
	testing.expect_value(t, loaded_family(t, follow_desktop = false), sans)
	testing.expect_value(t, loaded_family(t, follow_desktop = true), "Liberation Mono")
	off, off_ok := platform_system_fonts(false)
	if testing.expect(t, off_ok) {
		defer platform_font_list_destroy(&off)
		on, on_ok := platform_system_fonts(true)
		if testing.expect(t, on_ok) {
			defer platform_font_list_destroy(&on)
			testing.expect(t, off.primary.path != on.primary.path, "the desktop face is a different file")
		}
	}

	// On GNOME, the face is GNOME's font-name, as it always was.
	d.sources.gnome_desktop = true
	testing.expect_value(t, loaded_family(t, follow_desktop = false), "Liberation Serif")
	d.sources.gnome_desktop = false

	// A live host that does not follow: the change is reported, the face stays.
	st: Font_Change_State
	h: Host
	h.app.user_data = &st
	h.app.on_appearance = proc(ud: rawptr, ap: dagda.System_Appearance) {
		s := (^Font_Change_State)(ud)
		s.calls += 1
		s.n = copy(s.family[:], ap.ui_font_family)
	}
	if !testing.expect(t, font_init_ex(&h.font, true, follow_desktop = false, ui_font = .System)) { return }
	defer font_destroy(&h.font)
	appearance_init(&h, false)
	path_before := strings.clone(h.font.font_path, context.temp_allocator)
	testing.expect_value(t, string(h.font.face.family_name), sans)
	xml := fmt.tprintf(OMARCHY_USER_CONF_TEMPLATE, "Liberation Serif")
	_ = os.write_entire_file(d.sources.omarchy_user_conf, transmute([]u8)xml)
	testing.expect(t, appearance_refresh(&h), "a new desktop font is still an appearance change")
	testing.expect_value(t, st.calls, 1)
	testing.expect_value(t, string(st.family[:st.n]), "Liberation Serif")
	testing.expect_value(t, h.font.font_path, path_before)
	testing.expect_value(t, string(h.font.face.family_name), sans)
}

@(test)
test_desktop_font_menu_draws_in_desktop_font :: proc(t: ^testing.T) {
	sync.mutex_lock(&sdl_test_mu)
	defer sync.mutex_unlock(&sdl_test_mu)
	if !require_families(t, "Liberation Mono") {
		return
	}
	items := [?]Menu_Item{{info = {id = 100, role = "cmd.i"}, text = "iiiiiiiiiiiiiiiiiiiiiiiiiiiiii", enabled = true}}
	menus := [?]Menu{{text = "File", items = items[:]}}

	popup_width :: proc(t: ^testing.T, menus: []Menu, system: bool) -> (w: f32, family: string) {
		surface := sdl.CreateSurface(640, 360, .RGBA8888)
		defer sdl.DestroySurface(surface)
		renderer := sdl.CreateSoftwareRenderer(surface)
		defer sdl.DestroyRenderer(renderer)
		h: Host
		h.app = App{menus = menus}
		h.viewport = {640, 360}
		h.renderer = renderer
		if !testing.expect(t, font_init_ex(&h.font, system, follow_desktop = system)) { return }
		defer {
			font_destroy_textures(&h.font)
			font_destroy(&h.font)
			dagda.frame_destroy(&h.driver_frame)
		}
		menu_open_bar(&h, 0, false)
		menu_draw(&h, 1, 1)
		return menu_popup_rect(&h).width, strings.clone(string(h.font.face.family_name), context.temp_allocator)
	}

	d: Fake_Desktop
	ok := fake_desktop_make(t, &d, omarchy = true, omarchy_user_family = "Liberation Mono")
	if !ok { return }
	defer fake_desktop_destroy(&d)
	desktop_w, desktop_family := popup_width(t, menus[:], true)
	plain_w, _ := popup_width(t, menus[:], false)
	testing.expect_value(t, desktop_family, "Liberation Mono")
	testing.expect(t, desktop_w > plain_w + 40, fmt.tprintf("the menu is laid out in the desktop font: %v vs %v", desktop_w, plain_w))
}

// The appearance poll asks for the Omarchy font once a second; the answer is
// cached until either fontconfig file changes, appears or disappears.
@(test)
test_omarchy_font_cache_follows_file_changes :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "dagda-omarchy-cache-*", context.allocator)
	if !testing.expect(t, err == nil) { return }
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	default_path := strings.concatenate({dir, "/50-omarchy.conf"}, context.temp_allocator)
	user_path := strings.concatenate({dir, "/fonts.conf"}, context.temp_allocator)
	_ = os.write_entire_file(default_path, transmute([]u8)string(OMARCHY_DEFAULT_CONF))

	expect_family :: proc(t: ^testing.T, default_path, user_path, want: string, loc := #caller_location) {
		fam, ok := linux_omarchy_font_family_cached(default_path, user_path, context.temp_allocator)
		testing.expectf(t, ok && fam == want, "family %q (ok %v), want %q", fam, ok, want, loc = loc)
	}
	expect_family(t, default_path, user_path, "JetBrainsMono Nerd Font")
	expect_family(t, default_path, user_path, "JetBrainsMono Nerd Font") // from the cache

	// `omarchy font set` writes fonts.conf, then changes it again.
	_ = os.write_entire_file(user_path, transmute([]u8)fmt.tprintf(OMARCHY_USER_CONF_TEMPLATE, "Liberation Serif"))
	expect_family(t, default_path, user_path, "Liberation Serif")
	_ = os.write_entire_file(user_path, transmute([]u8)fmt.tprintf(OMARCHY_USER_CONF_TEMPLATE, "Liberation Mono"))
	expect_family(t, default_path, user_path, "Liberation Mono")

	_ = os.remove(user_path)
	expect_family(t, default_path, user_path, "JetBrainsMono Nerd Font")
	_ = os.remove(default_path)
	fam, ok := linux_omarchy_font_family_cached(default_path, user_path, context.temp_allocator)
	testing.expectf(t, !ok, "no package default is not Omarchy, got %q", fam)
}
