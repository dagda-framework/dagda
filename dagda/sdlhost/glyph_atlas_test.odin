#+test
package sdlhost

import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(test)
test_glyph_atlas_shelves_formats_and_overlap :: proc(t: ^testing.T) {
	font := Font{allocator = context.allocator}
	defer atlas_destroy(&font)
	mask := [200]u8{}
	mask[199] = 201
	g := Cached_Glyph{width = 200, height = 1, alpha = mask[:]}
	first := atlas_store(&font, &g)
	testing.expect_value(t, atlas_store(&font, &g), first)
	g.atlas = {}
	second := atlas_store(&font, &g)
	testing.expect_value(t, first.page, second.page)
	testing.expect_value(t, second.rect, sdl.Rect{0,1,200,1})
	p := font.atlas.pages[first.page-1]
	testing.expect_value(t, p.channels, 1)
	testing.expect_value(t, p.pixels[p.width+199], u8(201))

	surface := sdl.CreateSurface(4, 2, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	r := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)
	defer font_destroy_textures(&font)
	_ = sdl.SetRenderDrawColor(r, 0,0,0,255)
	_ = sdl.RenderClear(r)
	clip := sdl.Rect{1,0,2,2}
	_ = sdl.SetRenderClipRect(r, &clip)
	rgba := [8]u8{255,0,0,128, 255,0,0,128}
	color := Cached_Glyph{width = 2, height = 1, rgba = rgba[:]}
	b := atlas_batch_begin(&font,r)
	atlas_batch_glyph(&b,&color,-3,0,1,1,{0,255,0,255})
	testing.expect_value(t, len(font.atlas.draws), 0)
	atlas_batch_glyph(&b,&color,0,0,1,1,{0,255,0,255})
	atlas_batch_glyph(&b,&color,1,0,1,1,{0,0,255,255})
	testing.expect_value(t, b.area, sdl.Rect{1,0,2,1})
	testing.expect_value(t, font.atlas.pages[color.atlas.page-1].channels, 4)
	atlas_batch_draw(&b)
	_ = sdl.FlushRenderer(r)
	for expected, x in ([3]u8{0,192,128}) {
		color: sdl.Color
		testing.expect(t, sdl.ReadSurfacePixel(surface, i32(x), 0, &color.r, &color.g, &color.b, &color.a))
		testing.expect_value(t, color.r, expected)
	}
}

@(test)
test_glyph_cull_clip_and_legacy_overflow :: proc(t: ^testing.T) {
	h: Host
	if !testing.expect(t, font_init(&h.font)) { return }
	defer font_destroy(&h.font)
	row := dagda.Resolved_Element{info = {id = 1}, kind = .Label, text = "Visible overflow"}
	clip := sdl.Rect{0,0,100,100}
	testing.expect(t, !element_paint_visible(&h,row,{0,400,100,32},1,1,clip))
	testing.expect(t, element_paint_visible(&h,row,{-24,10,8,32},1,1,clip))
	testing.expect(t, !element_paint_visible(&h,row,{0,10,8,32},1,1,{}))
}
