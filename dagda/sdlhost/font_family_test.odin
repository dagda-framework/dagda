#+test
package sdlhost

// Per-run and default font families (#219), on the vendored DejaVu fonts in
// tests/fonts/dejavu so every machine measures the same glyphs.

import "core:c"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:testing"
import "dagda:dagda"

@(private = "file")
FF_DIR :: #directory + "/../../tests/fonts/dejavu/"
@(private = "file")
FF_SANS :: FF_DIR + "DejaVuSans.ttf"
@(private = "file")
FF_SERIF :: FF_DIR + "DejaVuSerif.ttf"
@(private = "file")
FF_SERIF_BOLD :: FF_DIR + "DejaVuSerif-Bold.ttf"

// The UI font is DejaVu Sans; "DejaVu Serif" is registered with a bold face
// and no italic, and "Brand Sans" names the UI font's own file.
@(private = "file")
FF_FAMILIES := [?]Font_Family{
	{name = "DejaVu Serif", regular = FF_SERIF, bold = FF_SERIF_BOLD},
	{name = "Brand Sans", regular = FF_SANS},
	{name = "Broken", regular = FF_DIR + "no-such-file.ttf"},
}

@(private = "file")
ff_font :: proc(t: ^testing.T, font: ^Font) -> bool {
	if !font_init_with_paths(font, FF_SANS) {
		testing.fail_now(t, "vendored DejaVu Sans did not load")
	}
	font.registered = FF_FAMILIES[:]
	return true
}

@(test)
test_font_family_resolves_registered_names :: proc(t: ^testing.T) {
	font: Font
	if !ff_font(t, &font) { return }
	defer font_destroy(&font)

	serif := font_family_index(&font, "DejaVu Serif")
	testing.expect(t, serif > 0)
	// Case and surrounding spaces do not matter; the index is stable.
	testing.expect_value(t, font_family_index(&font, "  dejavu SERIF\t"), serif)
	testing.expect_value(t, font_family_name(&font, serif), "DejaVu Serif")
	brand := font_family_index(&font, "Brand Sans")
	testing.expect(t, brand > 0 && brand != serif)
	// Blank, unknown and unopenable families are the UI font (0).
	testing.expect_value(t, font_family_index(&font, ""), u8(0))
	testing.expect_value(t, font_family_index(&font, "   "), u8(0))
	testing.expect_value(t, font_family_index(&font, "No Such Family"), u8(0))
	testing.expect_value(t, font_family_index(&font, "Broken"), u8(0))
	testing.expect_value(t, len(font.families), 2)
	testing.expect_value(t, len(font.family_misses), 2)
}

// Names that were never found must not use up the families' slots: an
// installed (here registered) family still resolves after many misses.
@(test)
test_font_family_misses_do_not_exhaust_lookup :: proc(t: ^testing.T) {
	font: Font
	if !ff_font(t, &font) { return }
	defer font_destroy(&font)

	for i in 0 ..< 300 {
		name := fmt.tprintf("Missing Family %d", i)
		testing.expect_value(t, font_family_index(&font, name), u8(0))
	}
	testing.expect(t, len(font.family_misses) <= FONT_FAMILY_MISSES_MAX)
	testing.expect_value(t, len(font.families), 0)
	serif := font_family_index(&font, "DejaVu Serif")
	testing.expect_value(t, serif, u8(1))
	// A remembered miss answers without opening anything.
	testing.expect_value(t, font_family_index(&font, "Missing Family 299"), u8(0))
}

// One collection file can hold the regular face at index 0 and the bold at
// index 1: they are different faces.
@(test)
test_font_family_collection_faces_are_distinct :: proc(t: ^testing.T) {
	paths := [4]string{"/fonts/QA.ttc", "", "", ""}
	indices := [4]c.long{0, 0, 0, 0}
	testing.expect(t, family_face_is_new(paths, indices, "/fonts/QA.ttc", 1))
	testing.expect(t, !family_face_is_new(paths, indices, "/fonts/QA.ttc", 0))
	testing.expect(t, family_face_is_new(paths, indices, "/fonts/Other.ttf", 0))
}

// Glyphs, widths and ascenders come from the run's family, its bold face
// for bold, its regular face for a style it lacks, and the UI font's chain
// for characters the family cannot draw.
@(test)
test_font_family_glyphs_measure_and_fall_back :: proc(t: ^testing.T) {
	font: Font
	if !ff_font(t, &font) { return }
	defer font_destroy(&font)
	serif := font_family_index(&font, "DejaVu Serif")
	fam := font.families[serif - 1]

	face, idx := font_resolve_glyph_face(&font, 'C', 32, {family = serif})
	testing.expect(t, face == fam.faces[.Regular].face && idx != 0)
	face, idx = font_resolve_glyph_face(&font, 'C', 32, {style = .Bold, family = serif})
	testing.expect(t, face == fam.faces[.Bold].face && idx != 0)
	// No italic registered: the family's regular face, not the UI italic.
	face, idx = font_resolve_glyph_face(&font, 'C', 32, {style = .Italic, family = serif})
	testing.expect(t, face == fam.faces[.Regular].face && idx != 0)
	// DejaVu Serif has no Arabic; DejaVu Sans (the UI font) does.
	face, idx = font_resolve_glyph_face(&font, 'ب', 32, {family = serif})
	testing.expect(t, face == font.face && idx != 0)
	face, _ = font_resolve_glyph_face(&font, 'C', 32, {})
	testing.expect(t, face == font.face)

	sans_w := font_measure_width_face(&font, "Caption", 32, {})
	serif_w := font_measure_width_face(&font, "Caption", 32, {family = serif})
	bold_w := font_measure_width_face(&font, "Caption", 32, {style = .Bold, family = serif})
	testing.expectf(t, math.abs(sans_w - serif_w) > 1, "serif %v vs sans %v", serif_w, sans_w)
	testing.expectf(t, bold_w > serif_w + 1, "bold serif %v vs serif %v", bold_w, serif_w)
	// The same file registered under another name measures like the UI font.
	brand := font_family_index(&font, "Brand Sans")
	testing.expect_value(t, font_measure_width_face(&font, "Caption", 32, {family = brand}), sans_w)
	// Cached glyph and shaped line keys keep families apart.
	g_sans := font_get_glyph_face(&font, 'a', 32, {})
	g_serif := font_get_glyph_face(&font, 'a', 32, {family = serif})
	testing.expect(t, g_sans != g_serif && g_sans.advance_x != g_serif.advance_x)
	testing.expect(t, font_ascender_face(&font, 32, {family = serif}) > 0)
	// Mixed scripts in a family run shape into one line that still covers
	// every character (the Arabic from the UI font).
	line := shape_line(&font, "Cab بيت", 32, {family = serif})
	testing.expect(t, line != nil && len(line.clusters) == 7 && line.width > serif_w * 0.5)
}

@(private = "file")
FF_TEXT :: "Caption credit" // "Caption " is bytes [0, 8), "credit" [8, 14)

@(private = "file")
FF_Fixture :: struct {
	text:     string,
	ids:      [1]dagda.Object_Id,
	spans:    [1]dagda.Text_Style_Span,
	styled:   [1]dagda.Styled_Text_Entry,
	defaults: [1]Text_Family_Entry,
	typing:   [1]Typing_Style_Entry,
	elements: [1]dagda.Canvas_Element,
}

@(private = "file")
ff_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	f := (^FF_Fixture)(user_data)
	f.elements[0] = {info = {id = 1, role = "slide.caption"}, kind = .Label, text = f.text, bounds = {x = 20, y = 20, width = 600, height = 120}}
	return {size = {width = 640, height = 160}, elements = f.elements[:]}
}

@(private = "file")
ff_host :: proc(t: ^testing.T, h: ^Host, f: ^FF_Fixture) -> bool {
	h^ = Host{
		app = App{
			title                 = "Font families",
			width                 = 640,
			height                = 160,
			user_data             = f,
			canvas                = ff_canvas,
			text_edit             = {enabled = true},
			editable_text_targets = f.ids[:],
			styled_texts          = f.styled[:],
			text_families         = f.defaults[:],
			typing_styles         = f.typing[:],
			font_families         = FF_FAMILIES[:],
		},
		viewport = {width = 640, height = 160},
	}
	if !font_init_with_paths(&h.font, FF_SANS) {
		testing.fail_now(t, "vendored DejaVu Sans did not load")
	}
	return host_rebuild_frame(h)
}

@(private = "file")
ff_host_destroy :: proc(h: ^Host) {
	delete(h.styled_texts)
	delete(h.styled_text_spans)
	delete(h.styled_text_aligns)
	delete(h.text_families)
	delete(h.toggle_buttons)
	delete(h.label_styles)
	text_edit_destroy(&h.text_edit)
	dagda.frame_destroy(&h.driver_frame)
	dagda.frame_destroy(&h.frame)
	font_destroy(&h.font)
}

@(private = "file")
ff_layout :: proc(h: ^Host, composing := false, preedit := "", sel_s := 0, sel_e := 0) -> Styled_Text_Layout {
	el, _ := dagda.find(h.frame, 1)
	rich, _ := dagda.styled_text_of(h.frame, 1)
	ts := typing_style_of(h.text_edit.typing_styles[:], 1)
	return styled_text_layout_build(&h.font, h.frame, el.bounds, el.text, rich, LABEL_TEXT_COLOR, composing, preedit, sel_s, sel_e, len(preedit), typing_style = ts)
}

// The #219 example: the element's default family is DejaVu Serif and the
// span over "credit" picks Brand Sans. Every path (runs, widths, caret,
// hit testing, selection and preedit) uses the same faces.
@(test)
test_font_family_mixed_caption_editing :: proc(t: ^testing.T) {
	f := FF_Fixture{text = FF_TEXT, ids = {1}}
	f.spans[0] = {start = 8, end = 14, style = {font_family = "Brand Sans"}}
	f.styled[0] = {id = 1, spans = f.spans[:]}
	f.defaults[0] = {id = 1, family = "DejaVu Serif"}
	h: Host
	ok := ff_host(t, &h, &f)
	defer ff_host_destroy(&h)
	if !testing.expect(t, ok) { return }

	testing.expect_value(t, dagda.text_family_of(h.frame, 1), "DejaVu Serif")
	serif := font_family_index(&h.font, "DejaVu Serif")
	brand := font_family_index(&h.font, "Brand Sans")
	layout := ff_layout(&h)
	defer styled_text_layout_destroy(&layout)
	if !testing.expect_value(t, len(layout.runs), 2) { return }
	r0, r1 := layout.runs[0], layout.runs[1]
	testing.expect(t, r0.byte_start == 0 && r0.byte_end == 8 && r0.style.family == serif)
	testing.expect(t, r1.byte_start == 8 && r1.byte_end == 14 && r1.style.family == brand)
	px := r0.px
	w_caption := font_measure_width_face(&h.font, "Caption ", px, {family = serif})
	w_credit := font_measure_width_face(&h.font, "credit", px, {family = brand})
	testing.expect(t, math.abs(r0.width - w_caption) < 0.01 && math.abs(r1.width - w_credit) < 0.01)
	testing.expect(t, math.abs(r1.x - r0.x - w_caption) < 0.01)

	// Caret stops follow the serif advances, then the sans ones.
	x8, _, _, _, _ := styled_layout_caret(&layout, &h.font, 8)
	x0, _, _, _, _ := styled_layout_caret(&layout, &h.font, 0)
	x14, _, _, _, _ := styled_layout_caret(&layout, &h.font, 14)
	testing.expect(t, math.abs((x8 - x0) - w_caption) < 0.01)
	testing.expect(t, math.abs((x14 - x8) - w_credit) < 0.01)
	// Hit testing inverts the caret: the middle of 'r' in "credit" is
	// offset 9 or 10, never inside "Caption".
	_, y0, _, lh, _ := styled_layout_caret(&layout, &h.font, 0)
	mid_r := layout.text_x + x8 + font_measure_width_face(&h.font, "c", px, {family = brand}) + 0.3 * font_measure_width_face(&h.font, "r", px, {family = brand})
	hit := styled_layout_hit_test(&layout, &h.font, 0, 0, mid_r, layout.first_line_y + y0 + lh * 0.5)
	testing.expect_value(t, hit, 9)

	// A uniform-serif layout puts the same caret at a different x: the
	// span's family is what moved it.
	f.spans[0].style.font_family = nil
	testing.expect(t, host_rebuild_frame(&h))
	plain := ff_layout(&h)
	defer styled_text_layout_destroy(&plain)
	x14s, _, _, _, _ := styled_layout_caret(&plain, &h.font, 14)
	testing.expect(t, math.abs(x14s - x14) > 1)
	f.spans[0].style.font_family = "Brand Sans"
	testing.expect(t, host_rebuild_frame(&h))

	// Preedit at the end inherits the preceding run (sans); at the start of
	// the paragraph it inherits the following one (serif).
	end_pre := ff_layout(&h, true, "WWW", 14, 14)
	defer styled_text_layout_destroy(&end_pre)
	start_pre := ff_layout(&h, true, "WWW", 0, 0)
	defer styled_text_layout_destroy(&start_pre)
	for run in end_pre.runs {
		if run.is_preedit {
			testing.expect_value(t, run.style.family, brand)
			testing.expect(t, math.abs(run.width - font_measure_width_face(&h.font, "WWW", run.px, {family = brand})) < 0.01)
		}
	}
	for run in start_pre.runs {
		if run.is_preedit {
			testing.expect_value(t, run.style.family, serif)
		}
	}
}

// Inheritance: a field with no spans uses its default family; an empty
// field composes in it; a typing style's family overrides it at the caret;
// an unknown default or span family falls back to the UI font.
@(test)
test_font_family_defaults_typing_and_unknown :: proc(t: ^testing.T) {
	f := FF_Fixture{text = FF_TEXT, ids = {1}}
	f.defaults[0] = {id = 1, family = "dejavu serif"}
	h: Host
	ok := ff_host(t, &h, &f)
	defer ff_host_destroy(&h)
	if !testing.expect(t, ok) { return }
	serif := font_family_index(&h.font, "DejaVu Serif")

	// No spans at all: the default family alone puts the field on the
	// styled layout, in one serif run.
	_, has_entry := dagda.styled_text_of(h.frame, 1)
	testing.expect(t, has_entry)
	all := ff_layout(&h)
	defer styled_text_layout_destroy(&all)
	testing.expect(t, len(all.runs) == 1 && all.runs[0].style.family == serif)

	// Empty field: the preedit is in the default family.
	f.text = ""
	testing.expect(t, host_rebuild_frame(&h))
	empty := ff_layout(&h, true, "ab", 0, 0)
	defer styled_text_layout_destroy(&empty)
	testing.expect(t, len(empty.runs) == 1 && empty.runs[0].is_preedit && empty.runs[0].style.family == serif)

	// A typing style with a family wins at the caret (a family picked from a
	// dropdown before typing).
	f.typing[0] = {id = 1, style = {font_family = "Brand Sans"}}
	testing.expect(t, host_rebuild_frame(&h))
	typed := ff_layout(&h, true, "ab", 0, 0)
	defer styled_text_layout_destroy(&typed)
	testing.expect(t, len(typed.runs) == 1 && typed.runs[0].style.family == font_family_index(&h.font, "Brand Sans"))
	f.typing[0] = {}

	// An explicit span family that cannot be found goes to the UI font, not
	// to the element's default family (an omitted family inherits that).
	f.text = FF_TEXT
	f.spans[0] = {start = 0, end = 7, style = {font_family = "Also Missing"}}
	f.styled[0] = {id = 1, spans = f.spans[:]}
	testing.expect(t, host_rebuild_frame(&h))
	explicit_missing := ff_layout(&h)
	defer styled_text_layout_destroy(&explicit_missing)
	if testing.expect_value(t, len(explicit_missing.runs), 2) {
		testing.expect_value(t, explicit_missing.runs[0].style.family, u8(0))
		testing.expect_value(t, explicit_missing.runs[1].style.family, serif)
	}

	// Unknown default and unknown span family: the UI font, exactly.
	f.text = FF_TEXT
	f.defaults[0] = {id = 1, family = "No Such Serif"}
	f.spans[0] = {start = 0, end = 7, style = {font_family = "Also Missing"}}
	f.styled[0] = {id = 1, spans = f.spans[:]}
	testing.expect(t, host_rebuild_frame(&h))
	missing := ff_layout(&h)
	defer styled_text_layout_destroy(&missing)
	f.defaults[0] = {}
	f.spans[0] = {start = 0, end = 7, style = {bold = false}}
	testing.expect(t, host_rebuild_frame(&h))
	ui := ff_layout(&h)
	defer styled_text_layout_destroy(&ui)
	w_missing, w_ui: f32
	for r in missing.runs {
		testing.expect_value(t, r.style.family, u8(0))
		w_missing += r.width
	}
	for r in ui.runs { w_ui += r.width }
	testing.expect_value(t, w_missing, w_ui)

	// A blank family in a span is no style at all (the span is dropped).
	blank := [?]dagda.Text_Style_Span{{start = 0, end = 7, style = {font_family = "  "}}}
	f.styled[0] = {id = 1, spans = blank[:]}
	testing.expect(t, host_rebuild_frame(&h))
	entry, _ := dagda.styled_text_of(h.frame, 1)
	testing.expect_value(t, len(entry.spans), 0)
	testing.expect(t, !strings.contains(FF_TEXT, "\n"))
}

// The public Font_Style_Face procedures still compile and mean the UI font
// in that style (#219 kept their signatures).
@(test)
test_font_styled_public_signatures_unchanged :: proc(t: ^testing.T) {
	font: Font
	if !ff_font(t, &font) { return }
	defer font_destroy(&font)
	testing.expect_value(t, font_measure_width_styled(&font, "Credit", 16, .Bold), font_measure_width_face(&font, "Credit", 16, {style = .Bold}))
	testing.expect_value(t, font_ascender_styled(&font, 16, .Regular), font_ascender_face(&font, 16, {}))
	face, idx := font_resolve_glyph_styled(&font, 'C', 16, .Italic)
	testing.expect(t, face != nil && idx != 0)
	testing.expect(t, font_get_glyph_styled(&font, 'C', 16, .Bold_Italic) == font_get_glyph_face(&font, 'C', 16, {style = .Bold_Italic}))
	_ = Glyph_Key{codepoint = 'C', px_height = 16, style = .Bold}
}

// A typing style whose font_family is explicitly empty asks for the
// element's default family, or the UI font without one, even at the end of
// a run in another family (choosing "Default" in a family dropdown). nil
// still inherits the run before the caret.
@(test)
test_font_family_typing_style_requests_default :: proc(t: ^testing.T) {
	f := FF_Fixture{text = FF_TEXT, ids = {1}}
	f.spans[0] = {start = 8, end = 14, style = {font_family = "Brand Sans"}}
	f.styled[0] = {id = 1, spans = f.spans[:]}
	h: Host
	ok := ff_host(t, &h, &f)
	defer ff_host_destroy(&h)
	if !testing.expect(t, ok) { return }
	brand := font_family_index(&h.font, "Brand Sans")
	serif := font_family_index(&h.font, "DejaVu Serif")

	pre_family :: proc(h: ^Host) -> (family: u8, width: f32) {
		layout := ff_layout(h, true, "WWW", 14, 14)
		defer styled_text_layout_destroy(&layout)
		for run in layout.runs {
			if run.is_preedit { return run.style.family, run.width }
		}
		return 255, 0
	}
	// nil: inherits the Sans run before the caret.
	fam, w_inherit := pre_family(&h)
	testing.expect_value(t, fam, brand)
	// "": no element default, so the UI font.
	f.typing[0] = {id = 1, style = {font_family = ""}}
	testing.expect(t, host_rebuild_frame(&h))
	ts, has_ts := typing_style_of(h.text_edit.typing_styles[:], 1).?
	testing.expect(t, has_ts)
	_, kept := ts.font_family.?
	testing.expect(t, kept)
	fam, _ = pre_family(&h)
	testing.expect_value(t, fam, u8(0))
	// "  " is the same request; with an element default it picks that.
	f.typing[0] = {id = 1, style = {font_family = "  "}}
	f.defaults[0] = {id = 1, family = "DejaVu Serif"}
	testing.expect(t, host_rebuild_frame(&h))
	w_default: f32
	fam, w_default = pre_family(&h)
	testing.expect_value(t, fam, serif)
	testing.expect(t, math.abs(w_default - w_inherit) > 1)
	// A named family still wins.
	f.typing[0] = {id = 1, style = {font_family = "Brand Sans"}}
	testing.expect(t, host_rebuild_frame(&h))
	fam, _ = pre_family(&h)
	testing.expect_value(t, fam, brand)
}

// Installed families by name, through each desktop's own resolver
// (fontconfig, Core Text, the Windows font registry), with no registration:
// two families the platform ships resolve to faces whose own family name is
// the one asked for, bold differs from regular, the two measure differently,
// an unknown name does not resolve, and a registered family of the same name
// still wins. CI sets DAGDA_REQUIRE_FAMILY_FONTS=1 on Linux, macOS and Windows,
// where these families are installed; elsewhere a missing one skips.
@(test)
test_font_family_installed_families_resolve :: proc(t: ^testing.T) {
	when ODIN_OS == .Linux {
		names := [2]string{"Liberation Serif", "Liberation Sans"}
	} else when ODIN_OS == .Darwin {
		names := [2]string{"Georgia", "Helvetica Neue"} // Helvetica Neue is a collection
	} else when ODIN_OS == .Windows {
		names := [2]string{"Times New Roman", "Segoe UI"} // Segoe UI ships Light/Semibold too
	} else {
		return
	}
	required := os.get_env("DAGDA_REQUIRE_FAMILY_FONTS", context.temp_allocator) == "1"
	font: Font
	if !font_init_with_paths(&font, FF_SANS) {
		testing.fail_now(t, "vendored DejaVu Sans did not load")
	}
	defer font_destroy(&font)
	font.system_families = true

	idx: [2]u8
	for name, i in names {
		idx[i] = font_family_index(&font, name)
		if idx[i] == 0 {
			if required {
				testing.expectf(t, false, "installed family %q did not resolve", name)
			} else {
				fmt.printf("skip: %q is not installed here\n", name)
			}
			return
		}
		fam := font.families[idx[i] - 1]
		testing.expect(t, fam.system)
		reg := fam.faces[.Regular].face
		testing.expectf(t, strings.equal_fold(string(reg.family_name), name), "%q regular face is %q", name, string(reg.family_name))
		testing.expectf(t, reg.style_flags & 3 == 0, "%q regular face is %q", name, string(reg.style_name))
		bold := fam.faces[.Bold].face
		if testing.expectf(t, bold != nil, "%q has no bold face", name) {
			testing.expect(t, strings.equal_fold(string(bold.family_name), name) && bold.style_flags & 2 != 0)
			testing.expect(t, fam.faces[.Bold].path != fam.faces[.Regular].path || bold.face_index != reg.face_index)
		}
		fmt.printf("%v: %q -> %s#%d, bold %s#%d\n", ODIN_OS, name, fam.faces[.Regular].path, reg.face_index,
			fam.faces[.Bold].path, bold != nil ? bold.face_index : -1)
	}
	w0 := font_measure_width_face(&font, "Caption credit", 32, {family = idx[0]})
	w1 := font_measure_width_face(&font, "Caption credit", 32, {family = idx[1]})
	testing.expectf(t, math.abs(w0 - w1) > 1, "%v and %v measure alike", w0, w1)
	testing.expect_value(t, font_family_index(&font, "Dagda No Such Family 219"), u8(0))

	// A family registered under an installed name wins over the installed one.
	other: Font
	if !font_init_with_paths(&other, FF_SANS) {
		testing.fail_now(t, "vendored DejaVu Sans did not load")
	}
	defer font_destroy(&other)
	other.system_families = true
	mapped := [?]Font_Family{{name = names[0], regular = FF_SERIF}}
	other.registered = mapped[:]
	m := font_family_index(&other, names[0])
	if testing.expect(t, m > 0) {
		fam := other.families[m - 1]
		testing.expect(t, !fam.system && fam.faces[.Regular].path == FF_SERIF)
	}
}

// ttc_build writes a collection of count faces into a temporary file: faces
// 0 ..< count-1 are DejaVu Sans, the last DejaVu Serif. Each face's table
// directory points into one copy of its font's bytes.
@(private = "file")
ttc_build :: proc(t: ^testing.T, count: int) -> string {
	sans, e1 := os.read_entire_file(FF_SANS, context.temp_allocator)
	serif, e2 := os.read_entire_file(FF_SERIF, context.temp_allocator)
	if e1 != nil || e2 != nil { testing.fail_now(t, "vendored DejaVu fonts did not read") }
	be32 :: proc(b: []u8, at: int) -> u32 { return u32(b[at]) << 24 | u32(b[at + 1]) << 16 | u32(b[at + 2]) << 8 | u32(b[at + 3]) }
	put32 :: proc(b: ^[dynamic]u8, v: u32) { append(b, u8(v >> 24), u8(v >> 16), u8(v >> 8), u8(v)) }
	dir_size :: proc(f: []u8) -> int { return 12 + 16 * (int(f[4]) << 8 | int(f[5])) }
	header := 12 + 4 * count
	dirs := (count - 1) * dir_size(sans) + dir_size(serif)
	sans_at := header + dirs
	serif_at := (sans_at + len(sans) + 3) &~ 3
	out: [dynamic]u8
	out.allocator = context.temp_allocator
	append(&out, 't', 't', 'c', 'f')
	put32(&out, 0x00010000)
	put32(&out, u32(count))
	at := header
	for i in 0 ..< count {
		put32(&out, u32(at))
		at += dir_size(i == count - 1 ? serif : sans)
	}
	for i in 0 ..< count {
		f, base := sans, sans_at
		if i == count - 1 { f, base = serif, serif_at }
		append(&out, ..f[:12])
		for r in 0 ..< (dir_size(f) - 12) / 16 {
			rec := 12 + 16 * r
			append(&out, ..f[rec:rec + 8])
			put32(&out, u32(base) + be32(f, rec + 8))
			append(&out, ..f[rec + 12:rec + 16])
		}
	}
	append(&out, ..sans)
	for len(out) < serif_at { append(&out, 0) }
	append(&out, ..serif)
	dir, _ := os.temp_dir(context.temp_allocator)
	path := fmt.tprintf("%s/dagda-family-%d-%d.ttc", dir, count, os.get_pid())
	if os.write_entire_file(path, out[:]) != nil { testing.fail_now(t, "could not write the test collection") }
	return path
}

// An installed family is found at any index of a collection, past 32 too,
// and a face named by PostScript name is that face or none: an unmatched
// name opens nothing rather than face 0, in a collection or a single file.
@(test)
test_font_family_collection_scan_and_strict_postscript :: proc(t: ^testing.T) {
	font: Font
	if !font_init_with_paths(&font, FF_SANS) { testing.fail_now(t, "vendored DejaVu Sans did not load") }
	defer font_destroy(&font)
	path := ttc_build(t, 33)
	defer os.remove(path)

	cands: [dynamic]Family_Candidate
	defer {
		for c in cands { delete(c.ref.path); delete(c.ref.hint) }
		delete(cands)
	}
	collection_family_faces(font.lib, path, "dejavu serif", &cands)
	if testing.expect_value(t, len(cands), 1) {
		testing.expect_value(t, cands[0].ref.index, c.long(32))
		testing.expect(t, !cands[0].bold && !cands[0].italic && cands[0].score == 0)
	}
	collection_family_faces(font.lib, path, "DejaVu Sans", &cands)
	testing.expect_value(t, len(cands), 33)
	refs, ok := family_pick(cands[:1])
	testing.expect(t, ok && refs[Font_Style_Face.Regular].index == 32)
	family_face_refs_destroy(&refs)

	if f, f_ok := font_open_face_postscript(font.lib, path, context.allocator, "DejaVuSerif"); testing.expect(t, f_ok) {
		testing.expect_value(t, f.face.face_index & 0xffff, c.long(32))
		testing.expect_value(t, string(f.face.family_name), "DejaVu Serif")
		FT_Done_Face(f.face)
		delete(f.path)
	}
	_, miss := font_open_face_postscript(font.lib, path, context.allocator, "Dagda-NoSuchFace")
	testing.expect(t, !miss)
	_, single_miss := font_open_face_postscript(font.lib, FF_SANS, context.allocator, "DejaVuSerif")
	testing.expect(t, !single_miss)
	if f, f_ok := font_open_face_postscript(font.lib, FF_SANS, context.allocator, "DejaVuSans"); testing.expect(t, f_ok) {
		FT_Done_Face(f.face)
		delete(f.path)
	}
}

FF_ADWAITA :: #directory + "/../../tests/fonts/adwaita/AdwaitaSans-Subset.ttf"

// A variable font's named instance, as fontconfig opens an installed
// variable family's bold (FreeType face_index 7 << 16 is Adwaita Sans Bold,
// wght 700), shapes with that instance's advances, not the default
// instance's: the caret, hit testing and measured widths agree with the
// glyphs FreeType draws. The widths are the instance's hmtx advances as
// fontTools instantiates them (wght 400 / 700, opsz 14, 2048 units per em).
@(test)
test_font_family_variable_named_instance_shapes_at_its_axes :: proc(t: ^testing.T) {
	font: Font
	if !font_init_with_paths(&font, FF_SANS) { testing.fail_now(t, "vendored DejaVu Sans did not load") }
	defer font_destroy(&font)
	fam := new(Font_Family_Faces, font.allocator)
	fam.name = strings.clone("Adwaita Sans", font.allocator)
	ok_r, ok_b: bool
	fam.faces[.Regular], ok_r = font_open_face(font.lib, FF_ADWAITA, font.allocator, 0)
	fam.faces[.Bold], ok_b = font_open_face(font.lib, FF_ADWAITA, font.allocator, 7 << 16)
	fam.available = ok_r
	append(&font.families, fam)
	if !ok_r || !ok_b { testing.fail_now(t, "Adwaita Sans subset did not open") }
	testing.expect_value(t, string(fam.faces[.Bold].face.style_name), "Bold")
	idx := u8(len(font.families))

	// The installed-family scan and the strict PostScript open both reach
	// the Bold named instance, as Windows and Core Text name it.
	cands: [dynamic]Family_Candidate
	defer {
		for c in cands { delete(c.ref.path); delete(c.ref.hint) }
		delete(cands)
	}
	collection_family_faces(font.lib, FF_ADWAITA, "Adwaita Sans", &cands)
	refs, picked := family_pick(cands[:])
	testing.expect(t, picked)
	testing.expectf(t, refs[Font_Style_Face.Bold].index == 7 << 16, "bold picked at %x", refs[Font_Style_Face.Bold].index)
	testing.expectf(t, refs[Font_Style_Face.Regular].index & 0xffff == 0, "regular picked at %x", refs[Font_Style_Face.Regular].index)
	family_face_refs_destroy(&refs)
	// The subset keeps the instances' PostScript names from Inter.
	if f, f_ok := font_open_face_postscript(font.lib, FF_ADWAITA, context.allocator, "InterVariable-Bold"); testing.expect(t, f_ok) {
		testing.expect_value(t, f.face.face_index, c.long(7 << 16))
		FT_Done_Face(f.face)
		delete(f.path)
	}

	PX :: f32(32)
	units :: proc(u: int) -> f32 { return f32(u) * PX / 2048 }
	regular := font_measure_width_face(&font, "Hlmo", PX, {family = idx})
	bold := font_measure_width_face(&font, "Hlmo", PX, {style = .Bold, family = idx})
	testing.expectf(t, math.abs(regular - units(1522 + 564 + 1794 + 1228)) < 0.5, "regular %v", regular)
	testing.expectf(t, math.abs(bold - units(1530 + 633 + 1869 + 1256)) < 0.5, "bold %v, the default instance gives %v", bold, regular)

	// The caret after each character steps by the bold instance's advances.
	line := shape_line(&font, "Hlmo", PX, {style = .Bold, family = idx})
	if testing.expect(t, line != nil && len(line.glyphs) == 4) {
		testing.expectf(t, math.abs(line.glyphs[2].x - units(1530 + 633)) < 0.5, "third glyph at %v", line.glyphs[2].x)
	}
}
