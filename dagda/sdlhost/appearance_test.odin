package sdlhost

import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"

@(test)
test_appearance_parse_hex_color :: proc(t: ^testing.T) {
	c, ok := appearance_parse_hex_color("#346cc2")
	testing.expect(t, ok, "#346cc2 should parse")
	testing.expect_value(t, c, dagda.Color{0x34, 0x6c, 0xc2, 0xff})

	c2, ok2 := appearance_parse_hex_color("  #ff660080 ")
	testing.expect(t, ok2, "#ff660080 should parse")
	testing.expect_value(t, c2, dagda.Color{0xff, 0x66, 0x00, 0x80})

	c3, ok3 := appearance_parse_hex_color("112233")
	testing.expect(t, ok3, "112233 without # should parse")
	testing.expect_value(t, c3, dagda.Color{0x11, 0x22, 0x33, 0xff})

	_, bad1 := appearance_parse_hex_color("#12345")
	testing.expect(t, !bad1, "5-digit hex should fail")
	_, bad2 := appearance_parse_hex_color("#gggggg")
	testing.expect(t, !bad2, "non-hex chars should fail")
	_, bad3 := appearance_parse_hex_color("")
	testing.expect(t, !bad3, "empty string should fail")
}

@(test)
test_appearance_parse_bool :: proc(t: ^testing.T) {
	for s in ([?]string{"1", "true", "TRUE", "True", "yes", "on", " 1 "}) {
		v, ok := appearance_parse_bool(s)
		testing.expect(t, ok && v, "expected true")
	}
	for s in ([?]string{"0", "false", "FALSE", "False", "no", "off", " 0 "}) {
		v, ok := appearance_parse_bool(s)
		testing.expect(t, ok && !v, "expected false")
	}
	for s in ([?]string{"", "maybe", "2"}) {
		_, ok := appearance_parse_bool(s)
		testing.expect(t, !ok, "expected invalid bool")
	}
}

@(test)
test_appearance_control_line_and_callback :: proc(t: ^testing.T) {
	Callback_Rec :: struct {
		count: int,
		last:  dagda.System_Appearance,
	}
	rec: Callback_Rec
	h: Host
	h.appearance = {
		initialized = true,
		headless    = true,
		current     = dagda.appearance_default(),
	}
	h.app.user_data = &rec
	h.app.on_appearance = proc(ud: rawptr, ap: dagda.System_Appearance) {
		r := (^Callback_Rec)(ud)
		r.count += 1
		r.last = ap
	}

	prev_host := dispatch_host
	dispatch_host = &h
	defer dispatch_host = prev_host

	testing.expect(t, !reduced_motion(), "default reduced_motion should be false")

	changed, ok := appearance_apply_control_line(&h, "scheme=light contrast=high reduced_motion=1 text_scale=1.5 accent=#ff6600")
	testing.expect(t, ok, "valid control line should succeed")
	testing.expect(t, changed, "initial override should report changed")
	testing.expect_value(t, rec.count, 1)
	testing.expect_value(t, rec.last.color_scheme, dagda.Color_Scheme.Light)
	testing.expect_value(t, rec.last.contrast, dagda.Contrast_Mode.High)
	testing.expect(t, rec.last.reduced_motion, "reduced_motion should be true")
	testing.expect(t, reduced_motion(), "reduced_motion() accessor should reflect updated host state")
	testing.expect_value(t, rec.last.text_scale, f32(1.5))
	testing.expect(t, rec.last.has_accent, "has_accent should be true")
	testing.expect_value(t, rec.last.accent, dagda.Color{0xff, 0x66, 0x00, 0xff})

	// No-op re-application must not fire on_appearance again.
	changed2, ok2 := appearance_apply_control_line(&h, "scheme=light contrast=high reduced_motion=1 text_scale=1.5 accent=#ff6600")
	testing.expect(t, ok2, "identical control line should succeed")
	testing.expect(t, !changed2, "identical control line must not report changed")
	testing.expect_value(t, rec.count, 1)

	// Invalid token in a multi-field command must fail atomically without mutating state.
	changed3, ok3 := appearance_apply_control_line(&h, "scheme=dark bogus=123")
	testing.expect(t, !ok3, "invalid control line should fail")
	testing.expect(t, !changed3, "invalid control line must not report changed")
	testing.expect_value(t, h.appearance.current.color_scheme, dagda.Color_Scheme.Light)
	testing.expect_value(t, rec.count, 1)

	// accent=none clears explicit accent back to default.
	changed4, ok4 := appearance_apply_control_line(&h, "accent=none")
	testing.expect(t, ok4 && changed4, "accent=none should clear accent")
	testing.expect(t, !h.appearance.current.has_accent, "has_accent should be false")
	testing.expect_value(t, h.appearance.current.accent, dagda.APPEARANCE_DEFAULT_ACCENT)
	testing.expect_value(t, rec.count, 2)

	// reset restores baseline.
	changed5, ok5 := appearance_apply_control_line(&h, "reset")
	testing.expect(t, ok5 && changed5, "reset should restore default")
	testing.expect(t, !reduced_motion(), "reset should restore reduced_motion=false")
	testing.expect_value(t, rec.count, 3)
}

@(test)
test_appearance_driver_op :: proc(t: ^testing.T) {
	h: Host
	h.appearance = {
		initialized = true,
		headless    = true,
		current     = dagda.appearance_normalize({
			color_scheme   = .Light,
			accent         = {0x22, 0x88, 0xee, 0xff},
			has_accent     = true,
			text_scale     = 1.25,
			contrast       = .High,
			reduced_motion = true,
		}),
	}

	srv: driver.Server
	testing.expect_value(t, appearance_register_ops(&srv, &h), driver.Host_Op_Error.None)
	access, found := driver.op_access(&srv, "appearance")
	testing.expect(t, found, "appearance op should be registered")
	testing.expect_value(t, access, driver.Op_Access.Read)

	reply, applied := host_driver_appearance_op(&h, {}, {})
	defer delete(reply)
	testing.expect(t, !applied, "read-only appearance op must not mark applied")
	testing.expect(t, strings.contains(reply, `"ok":true`), "reply should have ok:true")
	testing.expect(t, strings.contains(reply, `"color_scheme":"light"`), "reply should report light scheme")
	testing.expect(t, strings.contains(reply, `"contrast":"high"`), "reply should report high contrast")
	testing.expect(t, strings.contains(reply, `"reduced_motion":true`), "reply should report reduced_motion:true")
	testing.expect(t, strings.contains(reply, `"has_accent":true`), "reply should report has_accent:true")
	testing.expect(t, strings.contains(reply, `"accent":"#2288eeff"`), "reply should report accent hex")
}

when ODIN_OS == .Linux {
	@(test)
	test_platform_system_fonts_linux :: proc(t: ^testing.T) {
		list, ok := platform_system_fonts()
		defer platform_font_list_destroy(&list)
		testing.expect(t, ok, "Linux fontconfig should resolve a system UI font")
		testing.expect(t, len(list.primary.path) > 0, "primary font path should be non-empty")
		testing.expect(t, os.exists(list.primary.path), "resolved primary font path should exist on disk")
		testing.expect(t, list.primary.face_index >= 0, "fontconfig face_index should be non-negative")
	}
}

@(test)
test_platform_font_list_add_fallback_oom :: proc(t: ^testing.T) {
	fail_proc :: proc(
		allocator_data: rawptr,
		mode: mem.Allocator_Mode,
		size, alignment: int,
		old_memory: rawptr,
		old_size: int,
		location := #caller_location,
	) -> ([]byte, mem.Allocator_Error) {
		_ = allocator_data; _ = size; _ = alignment; _ = old_memory; _ = old_size; _ = location
		if mode == .Free || mode == .Free_All {
			return nil, nil
		}
		return nil, .Out_Of_Memory
	}

	list: Platform_Font_List
	defer platform_font_list_destroy(&list)
	// Force append(&list.fallbacks, ...) to fail while path/hint clones succeed
	// on the test's tracking allocator, verifying both clones are freed with zero leaks.
	list.fallbacks.allocator = mem.Allocator{procedure = fail_proc}

	ok := platform_font_list_add_fallback(&list, "/usr/share/fonts/example.ttc", -1, "ExampleHint")
	testing.expect(t, !ok, "platform_font_list_add_fallback must return false on append OOM")
	testing.expect_value(t, len(list.fallbacks), 0)
}

@(test)
test_shaper_preserves_nonzero_ttc_face_index :: proc(t: ^testing.T) {
	ttc_candidates := [?]string{
		"/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc",
		"/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
		"/usr/share/fonts/google-noto-cjk/NotoSansCJK-Regular.ttc",
		"/usr/share/fonts/google-noto-sans-cjk-fonts/NotoSansCJK-Regular.ttc",
	}
	ttc_path := ""
	for p in ttc_candidates {
		if os.exists(p) {
			ttc_path = p
			break
		}
	}
	if len(ttc_path) == 0 {
		return
	}

	// Primary face 0 (JP) vs face 2 (SC) for '骨' (U+9AA8): distinct glyphs in NotoSansCJK-Regular.ttc.
	f0, f2: Font
	testing.expect(t, FT_Init_FreeType(&f0.lib) == 0, "FT_Init_FreeType f0")
	defer font_destroy(&f0)
	testing.expect(t, FT_Init_FreeType(&f2.lib) == 0, "FT_Init_FreeType f2")
	defer font_destroy(&f2)

	testing.expect(t, font_load_face(&f0, ttc_path, 0), "load TTC face 0")
	testing.expect(t, font_load_face(&f2, ttc_path, 2), "load TTC face 2")
	testing.expect_value(t, f0.face.face_index, 0)
	testing.expect_value(t, f2.face.face_index, 2)

	ft_gid0 := FT_Get_Char_Index(f0.face, '骨')
	ft_gid2 := FT_Get_Char_Index(f2.face, '骨')
	testing.expect(t, ft_gid0 != 0 && ft_gid2 != 0 && ft_gid0 != ft_gid2, "expected distinct FT glyph IDs for JP face 0 vs SC face 2")

	l0 := shape_line(&f0, "骨", 24, .Regular)
	l2 := shape_line(&f2, "骨", 24, .Regular)

	testing.expect(t, l0 != nil && l2 != nil, "expected shaped lines for U+9AA8")
	if l0 != nil && l2 != nil {
		testing.expect(t, len(l0.glyphs) == 1 && len(l2.glyphs) == 1, "expected 1 shaped glyph for U+9AA8")
		if len(l0.glyphs) == 1 && len(l2.glyphs) == 1 {
			testing.expect_value(t, u32(l0.glyphs[0].id), ft_gid0)
			testing.expect_value(t, u32(l2.glyphs[0].id), ft_gid2)
			testing.expect(t, l0.glyphs[0].id != l2.glyphs[0].id, "shaper must preserve nonzero primary TTC face_index")
		}
	}

	// Fallback face with nonzero index (Latin primary + SC face 2 fallback).
	fb_font: Font
	if font_init(&fb_font) {
		defer font_destroy(&fb_font)
		// Clear default fallbacks so our explicit face_index=2 fallback shapes '骨'.
		for fb in fb_font.fallbacks {
			if fb.face != nil { FT_Done_Face(fb.face) }
			delete(fb.path, fb_font.allocator)
		}
		clear(&fb_font.fallbacks)
		font_clear_metrics(&fb_font)
		testing.expect(t, font_add_fallback_face(&fb_font, ttc_path, 2), "add TTC fallback face 2")
		lfb := shape_line(&fb_font, "骨", 24, .Regular)
		testing.expect(t, lfb != nil, "expected fallback shaped line for U+9AA8")
		if lfb != nil {
			testing.expect_value(t, len(lfb.glyphs), 1)
			if len(lfb.glyphs) == 1 {
				testing.expect_value(t, u32(lfb.glyphs[0].id), ft_gid2)
			}
		}
	}
}
