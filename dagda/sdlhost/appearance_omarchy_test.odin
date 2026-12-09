#+test
package sdlhost

import "core:os"
import "core:strings"
import "core:fmt"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

when ODIN_OS == .Linux {
	@(private = "file")
	OMARCHY_A :: "mode = \"dark\"\nbackground = \"#101010\"\nforeground = \"#f0f0f0\"\naccent = \"#ff0000\"\n"
	@(private = "file")
	OMARCHY_B :: "mode = \"light\"\nbackground = \"#f8f8f8\"\nforeground = \"#080808\"\naccent = \"#0000ff\"\n"
	@(private = "file")
	OMARCHY_C :: "mode = \"dark\"\nbackground = \"#001800\"\nforeground = \"#e8ffe8\"\naccent = \"#00ff00\"\n"

	@(test)
	test_omarchy_generation_watcher_debounces_and_keeps_valid :: proc(t: ^testing.T) {
		dir, derr := os.make_directory_temp("", "dagda-omarchy-*", context.temp_allocator)
		testing.expect(t, derr == nil, "make_directory_temp failed")
		theme_dir := strings.concatenate({dir, "/omarchy/current/theme"}, context.temp_allocator)
		_ = os.make_directory(strings.concatenate({dir, "/omarchy"}, context.temp_allocator))
		_ = os.make_directory(strings.concatenate({dir, "/omarchy/current"}, context.temp_allocator))
		_ = os.make_directory(theme_dir)
		colors_path := strings.concatenate({theme_dir, "/colors.toml"}, context.temp_allocator)
		gen_path := strings.concatenate({theme_dir, "/generation"}, context.temp_allocator)
		// theme.generation lives beside the theme directory.
		gen_path = strings.concatenate({dir, "/omarchy/current/theme.generation"}, context.temp_allocator)
		_ = os.write_entire_file(colors_path, transmute([]u8)string(OMARCHY_A))
		_ = os.write_entire_file(gen_path, transmute([]u8)string("1\n"))

		Rec :: struct { count: int }
		rec: Rec
		h: Host
		h.appearance.initialized = true
		h.appearance.headless = false
		h.appearance.current = dagda.appearance_default()
		h.appearance.omarchy_root_len = omarchy_store(h.appearance.omarchy_root_buf[:], dir)
		h.appearance.omarchy_forced = true
		h.app.user_data = &rec
		h.app.on_appearance = proc(ud: rawptr, ap: dagda.System_Appearance) {
			_ = ap
			(^Rec)(ud).count += 1
		}
		// The generation file the watcher reads is theme.generation next
		// to the theme directory; seed from it.
		h.appearance.current = appearance_query_effective(&h.appearance)
		pal, has := h.appearance.current.desktop_palette.?
		testing.expect(t, has && pal.window == dagda.Color{0x10, 0x10, 0x10, 255}, "initial Omarchy palette should load")
		testing.expect_value(t, h.appearance.current.palette_source, dagda.Palette_Source.Omarchy)
		omarchy_watch_seed(&h.appearance)

		// Two generation bumps inside the debounce window, one callback.
		_ = os.write_entire_file(colors_path, transmute([]u8)string(OMARCHY_B))
		_ = os.write_entire_file(gen_path, transmute([]u8)string("2\n"))
		testing.expect(t, !omarchy_poll_generation(&h, 1000))
		_ = os.write_entire_file(gen_path, transmute([]u8)string("3\n"))
		testing.expect(t, !omarchy_poll_generation(&h, 1050))
		testing.expect(t, !omarchy_poll_generation(&h, 1100), "unstable generation must not fire yet")
		testing.expect(t, omarchy_poll_generation(&h, 1300), "stable generation should fire")
		testing.expect_value(t, rec.count, 1)
		pal_b, _ := h.appearance.current.desktop_palette.?
		testing.expect_value(t, pal_b.window, dagda.Color{0xf8, 0xf8, 0xf8, 255})
		testing.expect_value(t, h.appearance.current.color_scheme, dagda.Color_Scheme.Light)

		// A half-written colors.toml keeps the last valid palette.
		_ = os.write_entire_file(colors_path, transmute([]u8)string("mode = \"dark\"\nbackground = \"#00"))
		_ = os.write_entire_file(gen_path, transmute([]u8)string("4\n"))
		_ = omarchy_poll_generation(&h, 2000)
		testing.expect(t, !omarchy_poll_generation(&h, 2300))
		testing.expect_value(t, rec.count, 1)
		pal_keep, _ := h.appearance.current.desktop_palette.?
		testing.expect_value(t, pal_keep.window, dagda.Color{0xf8, 0xf8, 0xf8, 255})

		// Once the file is valid again the pending generation applies.
		_ = os.write_entire_file(colors_path, transmute([]u8)string(OMARCHY_C))
		testing.expect(t, omarchy_poll_generation(&h, 2400))
		testing.expect_value(t, rec.count, 2)
		pal_c, _ := h.appearance.current.desktop_palette.?
		testing.expect_value(t, pal_c.window, dagda.Color{0x00, 0x18, 0x00, 255})
	}
}

@(test)
test_desktop_palette_chrome_opt_in :: proc(t: ^testing.T) {
	palette := dagda.Desktop_Palette{
		window = {240, 230, 210, 255}, pane = {250, 244, 230, 255}, hover = {200, 160, 90, 255},
		border = {170, 140, 100, 255}, text = {50, 34, 18, 255}, dim_text = {96, 80, 60, 255},
		accent = {160, 80, 20, 255}, selection = {214, 196, 160, 255}, danger = {198, 40, 40, 255},
	}
	h: Host
	h.appearance.initialized = true
	h.appearance.current = dagda.appearance_default()
	h.appearance.current.desktop_palette = palette
	h.appearance.current.palette_source = .Omarchy

	// Not opted in: the legacy dark chrome, unchanged.
	plain := host_chrome(&h)
	testing.expect_value(t, plain.popup, CHROME_DARK.popup)
	testing.expect_value(t, plain.text, CHROME_DARK.text)

	// Opted in: menus and toggles follow the desktop palette.
	h.app.follow_desktop_palette = true
	followed := host_chrome(&h)
	testing.expect_value(t, followed.popup, sdl.Color{250, 244, 230, 255})
	testing.expect_value(t, followed.bar, sdl.Color{240, 230, 210, 255})
	testing.expect_value(t, followed.text, sdl.Color{50, 34, 18, 255})
	testing.expect_value(t, followed.highlight, sdl.Color{200, 160, 90, 255})
	testing.expect_value(t, followed.popup_border, sdl.Color{170, 140, 100, 255})
	testing.expect_value(t, followed.toggle[.Off].fill, sdl.Color{250, 244, 230, 255})

	// An explicit App.palette colour still wins over the desktop palette.
	custom := dagda.Color{1, 2, 3, 255}
	app_palette: dagda.Palette
	app_palette.chrome_surface = custom
	h.app.palette = &app_palette
	won := host_chrome(&h)
	testing.expect_value(t, won.popup, sdl.Color{1, 2, 3, 255})
	testing.expect_value(t, won.text, sdl.Color{50, 34, 18, 255})
}

@(test)
test_follow_desktop_palette_without_palette_paints_as_unflagged :: proc(t: ^testing.T) {
	// Off Omarchy there is no desktop palette (#308).
	def := dagda.appearance_default()
	_, has_def := def.desktop_palette.?
	testing.expect(t, !has_def, "default appearance must have no desktop palette")
	testing.expect_value(t, def.palette_source, dagda.Palette_Source.None)

	for scheme in ([?]dagda.Color_Scheme{.Dark, .Light}) {
		h: Host
		h.appearance.initialized = true
		h.appearance.current = dagda.appearance_default()
		h.appearance.current.color_scheme = scheme
		_, has := h.appearance.current.desktop_palette.?
		testing.expect(t, !has)
		testing.expect_value(t, h.appearance.current.palette_source, dagda.Palette_Source.None)

		// With no palette available, opting in paints exactly as not opting in.
		h.app.follow_desktop_palette = false
		plain_chrome := host_chrome(&h)
		plain_palette := host_palette(&h)
		h.app.follow_desktop_palette = true
		testing.expect_value(t, host_chrome(&h), plain_chrome)
		// Palette holds surfaces (#313), whose gradient stops are a slice, so
		// it is compared by its printed fields.
		testing.expect_value(t, fmt.tprint(host_palette(&h)), fmt.tprint(plain_palette))
	}
}

@(test)
test_driver_prefer_simulates_desktop_palette_once :: proc(t: ^testing.T) {
	Rec :: struct { count: int }
	rec: Rec
	h: Host
	h.appearance = {initialized = true, headless = true, current = dagda.appearance_default()}
	h.app.user_data = &rec
	h.app.on_appearance = proc(ud: rawptr, ap: dagda.System_Appearance) {
		_ = ap
		(^Rec)(ud).count += 1
	}
	call :: proc(h: ^Host, raw: string) -> string {
		req, ok := driver.parse_request(raw)
		if !ok { return "" }
		defer driver.request_destroy(&req)
		reply, _ := host_driver_prefer_op(h, {}, req)
		return reply
	}
	reply := call(&h, `{"op":"prefer","desktop_palette":{"window":"#142620","pane":"#0f1e19","hover":"#203b31","border":"#64887b","text":"#dfede5","dim_text":"#91ad9f","accent":"#8bcbb1","selection":"#2b5147","danger":"#d88d91"}}`)
	defer delete(reply)
	testing.expect(t, strings.contains(reply, `"palette_source":"omarchy"`), reply)
	testing.expect(t, strings.contains(reply, `"changed":true`), reply)
	testing.expect_value(t, rec.count, 1)
	pal, has := h.appearance.current.desktop_palette.?
	testing.expect(t, has)
	testing.expect_value(t, pal.pane, dagda.Color{0x0f, 0x1e, 0x19, 255})

	// The same simulated switch again fires no second callback.
	reply2 := call(&h, `{"op":"prefer","desktop_palette":{"window":"#142620","pane":"#0f1e19","hover":"#203b31","border":"#64887b","text":"#dfede5","dim_text":"#91ad9f","accent":"#8bcbb1","selection":"#2b5147","danger":"#d88d91"}}`)
	defer delete(reply2)
	testing.expect(t, strings.contains(reply2, `"changed":false`), reply2)
	testing.expect_value(t, rec.count, 1)

	bad := call(&h, `{"op":"prefer","desktop_palette":{"window":"nope"}}`)
	defer delete(bad)
	testing.expect(t, strings.contains(bad, "Invalid_Preference"), bad)
	testing.expect_value(t, rec.count, 1)
}
