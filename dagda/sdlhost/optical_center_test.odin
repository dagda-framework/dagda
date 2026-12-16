#+test
package sdlhost

import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(test)
test_middle_label_ink_center :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(160, 128, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	renderer := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, renderer != nil) { return }
	defer sdl.DestroyRenderer(renderer)
	paths := [?]string{
		#directory + "/../../tests/fonts/adwaita/AdwaitaSans-Subset.ttf",
		#directory + "/../../tests/fonts/dejavu/DejaVuSans.ttf",
	}
	for path in paths {
		h := Host{renderer = renderer}
		if !testing.expect(t, font_init_with_paths(&h.font, path)) { return }
		defer font_destroy(&h.font)
		for size in ([?]f32{12, 16, 18, 24}) {
			for height in ([?]f32{31, 40, 47}) {
				box := dagda.Rect{4, 4, 70, height}
				for scale in ([?]f32{1, 2}) {
					for text in ([?]string{"H", "8"}) {
						sdl.SetRenderDrawColor(renderer, 0, 0, 0, 255)
						sdl.RenderClear(renderer)
						label_draw(&h, box, text, {box = .None, font_size = size, valign = .Middle}, scale, scale)
						sdl.FlushRenderer(renderer)
						center, painted := optical_test_ink_center(surface)
						target := (box.y + height * 0.5) * scale
						testing.expectf(t, painted && abs(center - target) <= 0.5,
							"%s %s at %g pt, box %g, scale %g: ink centre %g, box centre %g",
							path, text, size, height, scale, center, target)
					}
				}
			}
		}
	}
}

@(private = "file")
optical_test_ink_center :: proc(surface: ^sdl.Surface) -> (f32, bool) {
	first, last := surface.h, i32(-1)
	for y in 0..<surface.h {
		for x in 0..<surface.w {
			c: sdl.Color
			if sdl.ReadSurfacePixel(surface, x, y, &c.r, &c.g, &c.b, &c.a) && c.r > 0 {
				first, last = min(first, y), max(last, y)
				break
			}
		}
	}
	// Pixel row y covers [y, y+1).
	return f32(first + last + 1) * 0.5, first <= last
}
