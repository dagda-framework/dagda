#+private
package sdlhost

import "core:math"
import sdl "vendor:sdl3"

// The two CPU page formats feed textured quads on a known background or
// one exact run composite when native texture blending would differ.
// Slots are indices: growing a page table or glyph map cannot invalidate a
// queued draw. Glyphs larger than the normal shelf get a dedicated page.
Atlas_Slot :: struct { page: int, rect: sdl.Rect } // one-based page
Atlas_Page :: struct {
	pixels: []u8,
	width, height, channels: int,
	x, y, shelf: int,
	version: int,
	material: Atlas_Material,
}
Atlas_Draw :: struct { slot: Atlas_Slot, dst: sdl.Rect, tint: sdl.Color }
Glyph_Atlas :: struct {
	pages: [dynamic]Atlas_Page,
	draws: [dynamic]Atlas_Draw,
	renderer: ^sdl.Renderer,
	upload: ^sdl.Texture,
	ink: map[Ink_Key]Line_Ink,
	backdrop: Atlas_Backdrop,
}
Atlas_Batch :: struct {
	font: ^Font,
	renderer: ^sdl.Renderer,
	clip, area: sdl.Rect,
}

atlas_destroy :: proc(font: ^Font) {
	a := &font.atlas
	ink_cache_clear(font)
	if a.upload != nil { sdl.DestroyTexture(a.upload) }
	for page in a.pages {
		if page.material.texture != nil { sdl.DestroyTexture(page.material.texture) }
		delete(page.pixels, font.allocator)
	}
	delete(a.pages)
	delete(a.draws)
	a^ = {}
	for _, &g in font.glyphs { g.atlas = {} }
	if font.shaper != nil {
		for _, &g in font.shaper.glyphs { g.atlas = {} }
	}
}

atlas_store :: proc(font: ^Font, g: ^Cached_Glyph) -> Atlas_Slot {
	if g.atlas.page > 0 { return g.atlas }
	context.allocator = font.allocator
	src, channels := g.alpha, 1
	if len(g.rgba) > 0 { src, channels = g.rgba, 4 }
	if len(src) == 0 { return {} }
	a := &font.atlas
	index := -1
	for &p, i in a.pages {
		if p.channels != channels || g.width > p.width { continue }
		if p.x + g.width > p.width {
			if p.y + p.shelf + g.height > p.height { continue }
			p.x, p.y, p.shelf = 0, p.y + p.shelf, 0
		}
		if p.y + g.height <= p.height { index = i; break }
	}
	if index < 0 {
		w, h := max(256, g.width), max(256, g.height)
		pixels, err := make([]u8, w*h*channels)
		if err != nil { return {} }
		index = len(a.pages)
		if _, e := append(&a.pages, Atlas_Page{pixels = pixels, width = w, height = h, channels = channels}); e != nil {
			delete(pixels)
			return {}
		}
	}
	p := &a.pages[index]
	rect := sdl.Rect{i32(p.x), i32(p.y), i32(g.width), i32(g.height)}
	for row in 0..<g.height {
		at := ((p.y+row)*p.width+p.x)*channels
		copy(p.pixels[at:], src[row*g.width*channels:][:g.width*channels])
	}
	p.version += 1
	p.x += g.width
	p.shelf = max(p.shelf, g.height)
	g.atlas = {index+1, rect}
	return g.atlas
}

atlas_batch_begin :: proc(font: ^Font, renderer: ^sdl.Renderer) -> Atlas_Batch {
	b := Atlas_Batch{font = font, renderer = renderer}
	_ = sdl.GetCurrentRenderOutputSize(renderer, &b.clip.w, &b.clip.h)
	if sdl.RenderClipEnabled(renderer) {
		clip: sdl.Rect
		_ = sdl.GetRenderClipRect(renderer, &clip)
		b.clip = intersect_sdl_rect(b.clip, clip)
	}
	clear(&font.atlas.draws)
	return b
}

atlas_batch_glyph :: proc(b: ^Atlas_Batch, g: ^Cached_Glyph, x, baseline, sx, sy: f32, tint: sdl.Color) {
	if tint.a == 0 || g.width <= 0 || g.height <= 0 || sy <= 0 { return }
	aspect := sx/sy
	// Keep the original logical pen and baseline snap. Only bearings
	// and masks come from the native-resolution raster.
	dst := sdl.Rect{
		x = i32(math.round(math.floor(x)*sx) + math.round(f32(g.bearing_x)*aspect)),
		y = i32(math.round(math.floor(baseline)*sy)) - i32(g.bearing_y),
		w = i32(math.round(f32(g.width)*aspect)), h = i32(g.height),
	}
	visible := intersect_sdl_rect(dst, b.clip)
	if visible.w <= 0 || visible.h <= 0 { return }
	slot := atlas_store(b.font, g)
	if slot.page == 0 { return }
	context.allocator = b.font.allocator
	if _, err := append(&b.font.atlas.draws, Atlas_Draw{slot, dst, tint}); err != nil { return }
	if b.area.w == 0 { b.area = visible } else {
		_ = sdl.GetRectUnion(b.area, visible, &b.area)
	}
}

// Opaque uploads preserve painter order and the exact intermediate result
// when combining marks, emoji or differently tinted selection spans overlap.
atlas_batch_draw :: proc(b: ^Atlas_Batch) {
	if b.area.w <= 0 || atlas_draw_quads(b) { return }
	r := b.renderer
	a := &b.font.atlas
	surface: ^sdl.Surface
	bg := a.backdrop
	if bg.color.a == 255 && intersect_sdl_rect(bg.interior, b.area) == b.area {
		surface = sdl.CreateSurface(b.area.w, b.area.h, .RGBA32)
		if surface != nil {
			_ = sdl.FillSurfaceRect(surface, nil, sdl.MapSurfaceRGBA(surface, bg.color.r, bg.color.g, bg.color.b, 255))
		}
	} else {
		surface = sdl.RenderReadPixels(r, &b.area)
	}
	if surface == nil { return }
	defer sdl.DestroySurface(surface)
	if surface.w != b.area.w || surface.h != b.area.h { return }
	dst := surface
	if surface.format != .RGBA32 {
		dst = sdl.ConvertSurface(surface, .RGBA32)
		if dst == nil { return }
	}
	defer if dst != surface { sdl.DestroySurface(dst) }
	for cmd in a.draws {
		page := &a.pages[cmd.slot.page-1]
		visible := intersect_sdl_rect(cmd.dst, b.area)
		for y in visible.y..<visible.y+visible.h {
			src_y := cmd.slot.rect.y + y-cmd.dst.y
			dst_row := ([^]u8)(dst.pixels)[int(y-b.area.y)*int(dst.pitch):]
			for x in visible.x..<visible.x+visible.w {
				src_x := cmd.slot.rect.x + i32((2*i64(x-cmd.dst.x)+1)*i64(cmd.slot.rect.w)/(2*i64(cmd.dst.w)))
				i := (int(src_y)*page.width + int(src_x))*page.channels
				out := dst_row[int(x-b.area.x)*4:][:4]
				if page.channels == 1 {
					atlas_tint((^[4]u8)(raw_data(out)), cmd.tint, page.pixels[i])
				} else {
					alpha := (int(page.pixels[i+3])*int(cmd.tint.a)+127)/255
					for c in 0..<3 {
						out[c] = u8((int(page.pixels[i+c])*alpha + int(out[c])*(255-alpha)+127)/255)
					}
					out[3] = u8(alpha + (int(out[3])*(255-alpha)+127)/255)
				}
			}
		}
	}
	if a.upload != nil && (a.renderer != r || a.upload.w < b.area.w || a.upload.h < b.area.h) {
		sdl.DestroyTexture(a.upload)
		a.upload = nil
	}
	if a.upload == nil {
		a.upload = sdl.CreateTexture(r, .RGBA32, .STREAMING, b.area.w, b.area.h)
		if a.upload == nil { return }
		a.renderer = r
		_ = sdl.SetTextureScaleMode(a.upload, .NEAREST)
		_ = sdl.SetTextureBlendMode(a.upload, sdl.BLENDMODE_NONE)
	}
	src := sdl.Rect{0,0,b.area.w,b.area.h}
	if sdl.UpdateTexture(a.upload, &src, dst.pixels, dst.pitch) {
		from := sdl.FRect{0,0,f32(src.w),f32(src.h)}
		to := sdl.FRect{f32(b.area.x),f32(b.area.y),from.w,from.h}
		_ = sdl.RenderTexture(r, a.upload, &from, &to)
	}
}
