#+test
package sdlhost

import "core:math"
import "core:sync"
import "core:testing"
import sdl "vendor:sdl3"

// text_ink_overhang pads damage and culling by a run's own ink, not the
// face's bounding box. Every painted pixel must stay inside the padded
// advance box: every weight, italic, colour emoji, stacked combining marks,
// fallback scripts, at 1x and 2x.
@(test)
test_text_ink_overhang_contains_painted_ink :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(1200, 200, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	renderer := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, renderer != nil) { return }
	defer sdl.DestroyRenderer(renderer)
	font: Font
	if !testing.expect(t, font_init(&font)) { return }
	defer {
		font_destroy_textures(&font)
		font_destroy(&font)
	}

	texts := [?]string{
		"Total: 42", "fjord Wave", "jaguar", "Crème brûlée à Noël", "á̧́́", "á́́́́́́́́́",
		"😀 ok 🚀", "👩‍💻", "製品在庫", "नमस्ते", "مرحبا بالعالم", "(f)", "/// ...",
	}
	styles := [?]Font_Style_Face{.Regular, .Medium, .Semibold, .Bold, .Italic, .Bold_Italic}
	measured := 0
	for scale in ([?]f32{1, 2}) {
		for style in styles {
			for text in texts {
				for px in ([?]f32{13, 24}) {
					face := Run_Face{style = style}
					l, r, ok := text_ink_overhang(&font, text, px, face)
					if !ok { continue }
					measured += 1
					pad_l, pad_r := text_ink_pad_x(&font, text, px, scale, face)
					testing.expect(t, abs(pad_l - (l * scale + TEXT_INK_MARGIN)) < 0.001 && abs(pad_r - (r * scale + TEXT_INK_MARGIN)) < 0.001)

					_ = sdl.SetRenderDrawColor(renderer, 0, 0, 0, 0)
					_ = sdl.RenderClear(renderer)
					x := f32(200)
					width := font_measure_width_face(&font, text, px, face)
					font_draw_text_baseline_face(&font, renderer, text, x, 60, px, face, {255, 255, 255, 255}, scale, scale)
					_ = sdl.FlushRenderer(renderer)
					first, last := surface.w, i32(-1)
					for y in 0 ..< int(surface.h) {
						row := ([^]u8)(surface.pixels)[y * int(surface.pitch):][:int(surface.w) * 4]
						for xx in i32(0) ..< surface.w {
							if row[4 * xx + 3] != 0 {
								first, last = min(first, xx), max(last, xx)
							}
						}
					}
					if last < 0 { continue }
					lo := x * scale - pad_l
					hi := (x + width) * scale + pad_r
					testing.expectf(t, f32(first) >= math.floor(lo) && f32(last) < math.ceil(hi),
						"%v %v px=%v x%v: ink columns [%d, %d] outside padded advance [%v, %v] (overhang %v, %v)",
						style, text, px, scale, first, last, lo, hi, l, r)
				}
			}
		}
	}
	testing.expect(t, measured > 100)

	// Latin text overhangs by far less than the face's box (Inter: 2.58 em).
	l, r, ok := text_ink_overhang(&font, "Total: 42", 24)
	testing.expect(t, ok)
	testing.expectf(t, l < 2 && r < 2, "Latin overhang %v, %v", l, r)
}
