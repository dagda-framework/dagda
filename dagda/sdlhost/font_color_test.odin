#+test
package sdlhost

import "core:os"
import "core:fmt"
import "core:testing"

@(test)
test_color_emoji_clusters :: proc(t: ^testing.T) {
	font: Font
	if path, supplied := os.lookup_env("DAGDA_TEST_EMOJI_FONT", context.allocator); supplied {
		defer delete(path)
		fallbacks := [?]string{path}
		if !testing.expect(t, font_init_with_paths(&font, #directory + "/../../tests/fonts/dejavu/DejaVuSans.ttf", fallbacks[:])) { return }
	} else if !testing.expect(t, font_init(&font)) { return }
	defer font_destroy(&font)
	found := false
	for face in font.fallbacks { found = found || font_is_color(face.face) }
	if !found {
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
	for size in ([?]f32{16, 24, 32, 48, 64}) {
		for sample in ([?]string{"😀", "👨‍👩‍👧‍👦", "👍🏽", "🇯🇵", "❤️"}) {
			line := shape_line(&font, sample, size, {})
			if !testing.expect(t, line != nil) { return }
			testing.expect_value(t, len(line.clusters), 1)
			// Segoe UI Emoji versions without country artwork show two
			// regional indicators in the same grapheme.
			if sample == "🇯🇵" && len(line.glyphs) == 2 && ODIN_OS == .Windows { continue }
			// On the Windows CI image the ZWJ family shapes as its four
			// people, still one grapheme cluster (caret and selection are
			// right). Each part must still be a colour glyph. The combined
			// artwork on Windows is #362.
			if sample == "👨‍👩‍👧‍👦" && len(line.glyphs) > 1 && ODIN_OS == .Windows {
				for part in line.glyphs {
					pg := shaped_glyph_get(&font, font.shaper, part.face, part.id, line.px)
					testing.expectf(t, len(pg.rgba) > 0, "%s part at %vpx must be colour", sample, size)
				}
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
