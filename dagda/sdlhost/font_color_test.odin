#+test
package sdlhost

import "core:os"
import "core:fmt"
import "core:strings"
import "core:testing"

// Set -define:DAGDA_ALLOW_WINDOWS_SPLIT_ZWJ=true to re-enable the legacy
// Windows exception that accepted 👨‍👩‍👧‍👦 as separate glyphs (#362).
// Default is false so Windows CI verifies the OpenType GSUB ZWJ fix directly.
DAGDA_ALLOW_WINDOWS_SPLIT_ZWJ :: #config(DAGDA_ALLOW_WINDOWS_SPLIT_ZWJ, false)

@(test)
test_color_emoji_clusters :: proc(t: ^testing.T) {
	font: Font
	if path, supplied := os.lookup_env("DAGDA_TEST_EMOJI_FONT", context.allocator); supplied {
		defer delete(path)
		fallbacks := [?]string{path}
		if !testing.expect(t, font_init_with_paths(&font, #directory + "/../../tests/fonts/dejavu/DejaVuSans.ttf", fallbacks[:])) { return }
	} else if !testing.expect(t, font_init(&font)) { return }
	defer font_destroy(&font)
	color_fb := -1
	for face, i in font.fallbacks {
		if font_is_color(face.face) { color_fb = i; break }
	}
	if color_fb < 0 {
		fmt.println("SKIP: No colour emoji fallback installed (Apple Color Emoji, Segoe UI Emoji or Noto Color Emoji)")
		return
	}
	single := font_get_glyph(&font, '😀', 24)
	testing.expect(t, len(single.rgba) > 0)
	text := shape_line(&font, "❤\ufe0e", 24, {})
	if !testing.expect(t, text != nil) { return }
	testing.expect_value(t, len(text.clusters), 1)
	for sg in text.glyphs {
		testing.expect_value(t, len(shaped_glyph_get(&font, font.shaper, sg.face, sg.id, text.px).rgba), 0)
	}
	diag_env, has_diag_env := os.lookup_env("DAGDA_EMOJI_DIAG", context.allocator)
	defer if has_diag_env { delete(diag_env) }
	dumped_diag := false
	for size in ([?]f32{16, 24, 32, 48, 64}) {
		single_sz := font_get_glyph(&font, '😀', size)
		for sample in ([?]string{"😀", "👨‍👩‍👧‍👦", "👍🏽", "🇯🇵", "❤️"}) {
			line := shape_line(&font, sample, size, {})
			if !testing.expect(t, line != nil) { return }
			testing.expect_value(t, len(line.clusters), 1)
			// Segoe UI Emoji versions without country artwork show two
			// regional indicators in the same grapheme.
			if sample == "🇯🇵" && len(line.glyphs) == 2 && ODIN_OS == .Windows { continue }
			if sample == "👨‍👩‍👧‍👦" && !dumped_diag && (has_diag_env || len(line.glyphs) != 1) {
				dumped_diag = true
				fb := font.fallbacks[color_fb]
				if font.shaper != nil && font.shaper.emoji.ot.loaded {
					emoji_ot_diag_dump(&font.shaper.emoji.ot, fb.face, fb.path, sample)
				}
				fmt.printf("[emoji-diag] shaped %q at %vpx: %d glyphs, total_width=%v (single_adv=%v):",
					sample, size, len(line.glyphs), line.width, single_sz.advance_x)
				for sg in line.glyphs {
					pg := shaped_glyph_get(&font, font.shaper, sg.face, sg.id, line.px)
					fmt.printf(" (id=%d x=%v y=%v bx=%d w=%d)", sg.id, sg.x, sg.y, pg.bearing_x, pg.width)
				}
				fmt.println()
			}
			when DAGDA_ALLOW_WINDOWS_SPLIT_ZWJ && ODIN_OS == .Windows {
				if sample == "👨‍👩‍👧‍👦" && len(line.glyphs) > 1 {
					for part in line.glyphs {
						pg := shaped_glyph_get(&font, font.shaper, part.face, part.id, line.px)
						testing.expectf(t, len(pg.rgba) > 0, "%s part at %vpx must be colour", sample, size)
					}
					continue
				}
			}
			// Real-font proof runs in CI: Noto Color Emoji on Linux (and Apple
			// Color Emoji on macOS) emit 1 ligature glyph, whereas Segoe UI
			// Emoji on Windows composes 👨‍👩‍👧‍👦 via GSUB/GPOS as 4 layered
			// family-slot glyphs (substituted away from standalone cmap GIDs)
			// whose combined advance spans ~1 single emoji width rather than 4
			// standalone people. Below we also assert non-zero GPOS offsets and
			// that every layer's ink box stays within the cluster's [x0, x1].
			if sample == "👨‍👩‍👧‍👦" && len(line.glyphs) > 1 && ODIN_OS == .Windows {
				fb := font.fallbacks[color_fb]
				standalone := [4]u16{
					u16(FT_Get_Char_Index(fb.face, 0x1F468)),
					u16(FT_Get_Char_Index(fb.face, 0x1F469)),
					u16(FT_Get_Char_Index(fb.face, 0x1F467)),
					u16(FT_Get_Char_Index(fb.face, 0x1F466)),
				}
				has_gpos_offset := false
				if font.shaper != nil && font.shaper.emoji.ot.loaded {
					if st, ok_ot := emoji_ot_shape_cluster(&font.shaper.emoji.ot, fb.face, sample); ok_ot {
						for k in 0 ..< st.count {
							if st.buf[k].x_offset != 0 || st.buf[k].y_offset != 0 {
								has_gpos_offset = true
								break
							}
						}
					}
				}
				testing.expectf(t, has_gpos_offset, "%s at %vpx must apply non-zero GPOS offset to at least one family layer", sample, size)
				cl := line.clusters[0]
				ink_pad: f32 = 1.5
				substituted_all := true
				for part in line.glyphs {
					pg := shaped_glyph_get(&font, font.shaper, part.face, part.id, line.px)
					testing.expectf(t, len(pg.rgba) > 0, "%s layer at %vpx must be colour", sample, size)
					testing.expect(t, pg.width <= int(size)*2 && pg.height <= int(size)*2)
					ink_x0 := part.x + f32(pg.bearing_x)
					ink_x1 := ink_x0 + f32(pg.width)
					testing.expectf(t, ink_x0 >= cl.x0 - ink_pad && ink_x1 <= cl.x1 + ink_pad,
						"%s layer gid=%d at %vpx ink [%v, %v] outside cluster [%v, %v] +/- %v",
						sample, part.id, size, ink_x0, ink_x1, cl.x0, cl.x1, ink_pad)
					for raw_gid in standalone {
						if raw_gid != 0 && part.id == raw_gid {
							substituted_all = false
						}
					}
				}
				testing.expectf(t, substituted_all, "%s at %vpx must use GSUB family-slot glyphs, not standalone people", sample, size)
				testing.expectf(t, line.width > 0 && line.width <= single_sz.advance_x * 1.5,
					"%s at %vpx composed advance width %v must be ~1 emoji (single_adv=%v), not 4 standalone people",
					sample, size, line.width, single_sz.advance_x)
				continue
			}
			if !testing.expectf(t, len(line.glyphs) == 1, "%s at %v: %d glyphs", sample, size, len(line.glyphs)) { continue }
			sg := line.glyphs[0]
			g := shaped_glyph_get(&font, font.shaper, sg.face, sg.id, line.px)
			testing.expectf(t, len(g.rgba) > 0 && g.advance_x > 0, "%s at %vpx must be colour", sample, size)
			testing.expect(t, g.width <= int(size)*2 && g.height <= int(size)*2)
		}
	}
}

// Machine-readable font-unit shaping dump for tests/fonts/emoji_oracle.py (#362).
// Inactive unless DAGDA_EMOJI_ORACLE_FONT points to a font file.
@(test)
test_color_emoji_oracle_dump :: proc(t: ^testing.T) {
	font_path, supplied := os.lookup_env("DAGDA_EMOJI_ORACLE_FONT", context.allocator)
	if !supplied || len(font_path) == 0 {
		if supplied { delete(font_path) }
		return
	}
	defer delete(font_path)

	font: Font
	fallbacks := [?]string{font_path}
	if !testing.expectf(t, font_init_with_paths(&font, #directory + "/../../tests/fonts/dejavu/DejaVuSans.ttf", fallbacks[:]),
		"failed to load oracle font %q", font_path) {
		return
	}
	defer font_destroy(&font)
	if !testing.expectf(t, len(font.fallbacks) > 0, "no fallback face loaded for %q", font_path) { return }
	fb := font.fallbacks[0]

	ot: Emoji_OT_Face
	defer emoji_ot_face_free(&ot, context.allocator)
	if !testing.expectf(t, emoji_ot_face_load(&ot, fb.path, int(fb.face.face_index), context.allocator),
		"emoji_ot_face_load failed for %q", font_path) {
		return
	}

	Oracle_Sample :: struct {
		key:  string,
		text: string,
	}
	samples := [?]Oracle_Sample{
		{"1F468,200D,1F469,200D,1F467,200D,1F466", "\U0001F468\u200D\U0001F469\u200D\U0001F467\u200D\U0001F466"},
		{"1F44D,1F3FD", "\U0001F44D\U0001F3FD"},
		{"1F3F3,FE0F,200D,1F308", "\U0001F3F3\uFE0F\u200D\U0001F308"},
	}
	for s in samples {
		st, ok := emoji_ot_shape_cluster(&ot, fb.face, s.text)
		b := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&b)
		fmt.sbprintf(&b, "[emoji-oracle] {{\"sample\":%q,\"upem\":%d,\"ok\":%v,\"glyphs\":[",
			s.key, int(ot.upem), ok)
		for k in 0 ..< st.count {
			g := st.buf[k]
			if k > 0 { strings.write_byte(&b, ',') }
			fmt.sbprintf(&b, "{{\"gid\":%d,\"cluster\":%d,\"x_offset\":%d,\"y_offset\":%d,\"x_advance\":%d}}",
				g.id, g.cluster, g.x_offset, g.y_offset, g.x_advance)
		}
		strings.write_string(&b, "]}")
		fmt.println(strings.to_string(b))
	}
}
