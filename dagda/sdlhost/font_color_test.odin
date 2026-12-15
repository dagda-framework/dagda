#+test
package sdlhost

import "core:os"
import "core:fmt"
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
					fmt.printf(" (id=%d x=%v y=%v)", sg.id, sg.x, sg.y)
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
			// spanning ~1 single emoji width rather than 4 standalone people.
			if sample == "👨‍👩‍👧‍👦" && len(line.glyphs) > 1 && ODIN_OS == .Windows {
				fb := font.fallbacks[color_fb]
				standalone := [4]u16{
					u16(FT_Get_Char_Index(fb.face, 0x1F468)),
					u16(FT_Get_Char_Index(fb.face, 0x1F469)),
					u16(FT_Get_Char_Index(fb.face, 0x1F467)),
					u16(FT_Get_Char_Index(fb.face, 0x1F466)),
				}
				substituted_all := true
				for part in line.glyphs {
					pg := shaped_glyph_get(&font, font.shaper, part.face, part.id, line.px)
					testing.expectf(t, len(pg.rgba) > 0, "%s layer at %vpx must be colour", sample, size)
					testing.expect(t, pg.width <= int(size)*2 && pg.height <= int(size)*2)
					for raw_gid in standalone {
						if raw_gid != 0 && part.id == raw_gid {
							substituted_all = false
						}
					}
				}
				testing.expectf(t, substituted_all, "%s at %vpx must use GSUB family-slot glyphs, not standalone people", sample, size)
				testing.expectf(t, line.width > 0 && line.width <= single_sz.advance_x * 1.5,
					"%s at %vpx composed width %v must be ~1 emoji (single_adv=%v), not 4 standalone people",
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
