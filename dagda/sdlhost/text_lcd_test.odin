#+test
package sdlhost

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import sdl "vendor:sdl3"

@(test)
test_lcd_text_stem :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO})) { return }
	defer sdl.Quit()
	surface := sdl.CreateSurface(260, 40, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	r := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)
	font: Font
	if !testing.expect(t, font_init_with_paths(&font, #directory + "/../../tests/fonts/dejavu/DejaVuSans.ttf")) { return }
	defer font_destroy(&font)
	for order in ([?]LCD_Order{.Gray, .RGB, .BGR}) {
		font.lcd_order = order // Synthetic output geometry, outside host capture.
		_ = sdl.SetRenderDrawColor(r, 255, 255, 255, 255)
		_ = sdl.RenderClear(r)
		_ = font_draw_text(&font, r, "l   No messages   Workspace", 4.25, 10, 15, {0,0,0,255})
		_ = sdl.FlushRenderer(r)
		found := false
		for x in i32(0)..<12 {
			p: [4]u8
			_ = sdl.ReadSurfacePixel(surface, x, 20, &p[0], &p[1], &p[2], &p[3])
			if p != {255,255,255,255} {
				switch order {
				case .Gray: testing.expect(t, p[0] == p[1] && p[1] == p[2])
				case .RGB:  testing.expectf(t, p[0] > p[2], "RGB left stem edge: %v", p)
				case .BGR:  testing.expectf(t, p[0] < p[2], "BGR left stem edge: %v", p)
				}
				found = true
				break
			}
		}
		testing.expect(t, found)
		if dir := os.get_env("DAGDA_LCD_EVIDENCE", context.temp_allocator); dir != "" {
			path := fmt.tprintf("%s/%v-1x.png", dir, order)
			testing.expect(t, sdl.SavePNG(surface, strings.clone_to_cstring(path, context.temp_allocator)))
		}
	}
	// Changing stripe order at 2x must reuse the normal mask and paint
	// identical pixels. Compare to the current font's grayscale render.
	render_high_density :: proc(font: ^Font, renderer: ^sdl.Renderer, surface: ^sdl.Surface, order: LCD_Order) -> ([]u8, bool) {
		font.lcd_order = order
		_ = sdl.SetRenderDrawColor(renderer, 210, 210, 210, 255)
		_ = sdl.RenderClear(renderer)
		_ = font_draw_text(font, renderer, "Find", 2.25, 2, 12, {0,0,0,255}, 2, 2)
		_ = sdl.FlushRenderer(renderer)
		return surface_png(surface)
	}
	gray, ok := render_high_density(&font, r, surface, .Gray)
	if !testing.expect(t, ok) { return }
	defer delete(gray)
	rgb, captured := render_high_density(&font, r, surface, .RGB)
	if !testing.expect(t, captured) { return }
	defer delete(rgb)
	testing.expect(t, string(gray) == string(rgb))
	testing.expect(t, lcd_text_enabled(&font, 1, 1))
	testing.expect(t, !lcd_text_enabled(&font, 1.75, 1.75))
	testing.expect(t, !lcd_text_enabled(&font, 1, 2))
	font.atlas.lcd_unavailable = true
	testing.expect(t, !lcd_text_enabled(&font, 1, 1))
	font.atlas.lcd_unavailable = false
	font.legacy_text = true
	testing.expect(t, !lcd_text_enabled(&font, 1, 1))
}
