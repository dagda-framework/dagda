#+test
package sdlhost

import "core:testing"

@(test)
test_lazy_font_init_defers_and_matches_eager :: proc(t: ^testing.T) {
	lazy_font, eager_font: Font
	if !testing.expect(t, font_init_ex(&lazy_font, false, lazy = true)) {
		return
	}
	defer font_destroy(&lazy_font)
	if !testing.expect(t, font_init_ex(&eager_font, false, lazy = false)) {
		return
	}
	defer font_destroy(&eager_font)

	// Right after lazy init: primary face is loaded, styled and fallbacks are deferred.
	testing.expect(t, lazy_font.loaded)
	testing.expect(t, lazy_font.styled_pending)
	testing.expect(t, lazy_font.fallbacks_pending)
	testing.expect_value(t, len(lazy_font.fallbacks), 0)

	// Regular ASCII measurement and shaping must NOT load styled faces or fallbacks.
	w_lazy := font_measure_width(&lazy_font, "Increment 0", 18)
	w_eager := font_measure_width(&eager_font, "Increment 0", 18)
	testing.expect_value(t, w_lazy, w_eager)
	testing.expect(t, lazy_font.styled_pending)
	testing.expect(t, lazy_font.fallbacks_pending)
	testing.expect_value(t, len(lazy_font.fallbacks), 0)

	// Regular ASCII glyph rasterization must match eager identically and stay lazy.
	g_lazy := font_get_glyph(&lazy_font, 'A', 18)
	g_eager := font_get_glyph(&eager_font, 'A', 18)
	testing.expect(t, glyph_equal(g_lazy, g_eager))
	testing.expect(t, lazy_font.styled_pending)
	testing.expect(t, lazy_font.fallbacks_pending)

	// Requesting a Bold style loads styled faces on demand and matches eager.
	wb_lazy := font_measure_width_face(&lazy_font, "Bold Text", 18, {style = .Bold})
	wb_eager := font_measure_width_face(&eager_font, "Bold Text", 18, {style = .Bold})
	testing.expect_value(t, wb_lazy, wb_eager)
	testing.expect(t, !lazy_font.styled_pending)
	testing.expect(t, lazy_font.fallbacks_pending)

	gb_lazy := font_get_glyph_face(&lazy_font, 'B', 18, {style = .Bold})
	gb_eager := font_get_glyph_face(&eager_font, 'B', 18, {style = .Bold})
	testing.expect(t, glyph_equal(gb_lazy, gb_eager))

	// Requesting a non-primary character loads fallbacks on demand and matches eager.
	wc_lazy := font_measure_width(&lazy_font, "日本語", 18)
	wc_eager := font_measure_width(&eager_font, "日本語", 18)
	testing.expect_value(t, wc_lazy, wc_eager)
	testing.expect(t, !lazy_font.fallbacks_pending)
	testing.expect_value(t, len(lazy_font.fallbacks), len(eager_font.fallbacks))
	testing.expect_value(t, lazy_font.ink_extent_em, eager_font.ink_extent_em)
}
