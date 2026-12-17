#+private
package sdlhost

import "core:math"
import "core:slice"
import sdl "vendor:sdl3"

// A generation distinguishes a cached slot from its evicted page.
ATLAS_PAGE_LIMIT :: 8
ATLAS_EDGE :: 256
GLYPH_CACHE_LIMIT :: 8192
GLYPH_CACHE_STALE_FRAMES :: u64(60)
Atlas_Slot :: struct { page: int, rect: sdl.Rect, generation: u64 }
Atlas_Page :: struct {
	pixels: []u8,
	width, height, channels: int,
	x, y, shelf: int,
	version: int,
	generation, last_used: u64,
	material: Atlas_Material,
}
Atlas_Draw :: struct {
	dst: sdl.Rect,
	tint: sdl.Color,
	// Glyph cache owns the immutable bitmap. A long run can outlive a page.
	glyph: Cached_Glyph,
}
Glyph_Atlas :: struct {
	pages: [dynamic]Atlas_Page,
	draws: [dynamic]Atlas_Draw,
	renderer: ^sdl.Renderer,
	backend: enum {SDL, Metal, OpenGL},
	metal: Metal_Atlas,
	gl: GL_Atlas,
	upload: ^sdl.Texture,
	clock: u64,
	trace_quads, trace_reads: int,
	current: [3]int, // one-based writable shelf per format
	frame_start: u64,
	in_frame: bool,
	shader_attempts, trace_created, trace_evicted, trace_rasters: int,
	frame, next_trim_frame: u64,
	lcd_unavailable: bool, // renderer could not read or replace the destination
}
Atlas_Batch :: struct {
	font: ^Font,
	renderer: ^sdl.Renderer,
	clip, area: sdl.Rect,
	composite: bool,
}

atlas_page_destroy :: proc(p: ^Atlas_Page, font: ^Font) {
	atlas_material_destroy(&p.material,&font.atlas.gl)
	delete(p.pixels, font.allocator)
}

// Keep programs and dispatch state for the renderer's lifetime. Evicting a
// coverage page only releases its texture.
atlas_release_renderer :: proc(a: ^Glyph_Atlas) {
	for &page in a.pages { atlas_material_destroy(&page.material,&a.gl) }
	atlas_metal_release(&a.metal)
	atlas_gl_release(&a.gl)
	if a.upload != nil { sdl.DestroyTexture(a.upload); a.upload = nil }
	a.renderer = nil
	a.lcd_unavailable = false
}

// Changing font faces invalidates slots, but the same renderer still owns
// its shader programs (including a cached initialization failure).
atlas_clear_pages :: proc(font: ^Font) {
	a := &font.atlas
	for &page in a.pages { atlas_page_destroy(&page,font) }
	delete(a.pages)
	delete(a.draws)
	a.pages, a.draws, a.current = nil, nil, {}

	for _, &g in font.glyphs { g.atlas = {} }
	if font.shaper != nil {
		for _, &g in font.shaper.glyphs { g.atlas = {} }
	}
}

atlas_destroy :: proc(font: ^Font) {
	atlas_clear_pages(font)
	atlas_release_renderer(&font.atlas)
	font.atlas = {}
}

glyph_has_valid_slot :: proc(a: ^Glyph_Atlas, g: Cached_Glyph) -> bool {
	if g.atlas.page <= 0 || g.atlas.page > len(a.pages) {
		return false
	}
	p := a.pages[g.atlas.page - 1]
	return p.pixels != nil && p.generation == g.atlas.generation
}

// Trim stale CPU glyph masks once a cache exceeds limit. Called at frame end,
// after every Atlas_Batch has finished drawing, so no Cached_Glyph pointers or
// Atlas_Draw slices are live. Entries whose atlas slot is still valid (matching
// page generation) are never trimmed, so dirty-region partial repaints such as
// caret blinks cannot thrash resident glyphs. Only entries on evicted pages or
// with no atlas slot that have gone unused for at least min_age frames are
// eligible, trimmed oldest-first down to limit/2 (hysteresis).
glyph_cache_trim :: proc(font: ^Font, limit: int = GLYPH_CACHE_LIMIT, min_age: u64 = GLYPH_CACHE_STALE_FRAMES) {
	a := &font.atlas
	target := limit / 2
	is_evictable :: proc(a: ^Glyph_Atlas, g: Cached_Glyph, min_age: u64) -> bool {
		if glyph_has_valid_slot(a, g) {
			return false
		}
		age := a.frame >= g.last_frame ? a.frame - g.last_frame : 0
		return age >= min_age
	}
	if len(font.glyphs) > limit {
		Candidate :: struct {
			key:        Glyph_Key,
			last_frame: u64,
		}
		stale := make([dynamic]Candidate, 0, len(font.glyphs), font.allocator)
		defer delete(stale)
		for k, g in font.glyphs {
			if is_evictable(a, g, min_age) {
				append(&stale, Candidate{k, g.last_frame})
			}
		}
		need := len(font.glyphs) - target
		if len(stale) > need {
			slice.sort_by(stale[:], proc(x, y: Candidate) -> bool { return x.last_frame < y.last_frame })
			resize(&stale, need)
		}
		for c in stale {
			if g, ok := font.glyphs[c.key]; ok {
				delete(g.alpha, font.allocator)
				delete(g.rgba, font.allocator)
				if g.texture != nil { sdl.DestroyTexture(g.texture) }
				delete_key(&font.glyphs, c.key)
			}
		}
	}
	if s := font.shaper; s != nil && len(s.glyphs) > limit {
		Candidate :: struct {
			key:        Shaped_Glyph_Key,
			last_frame: u64,
		}
		stale := make([dynamic]Candidate, 0, len(s.glyphs), s.allocator)
		defer delete(stale)
		for k, g in s.glyphs {
			if is_evictable(a, g, min_age) {
				append(&stale, Candidate{k, g.last_frame})
			}
		}
		need := len(s.glyphs) - target
		if len(stale) > need {
			slice.sort_by(stale[:], proc(x, y: Candidate) -> bool { return x.last_frame < y.last_frame })
			resize(&stale, need)
		}
		for c in stale {
			if g, ok := s.glyphs[c.key]; ok {
				delete(g.alpha, s.allocator)
				delete(g.rgba, s.allocator)
				delete_key(&s.glyphs, c.key)
			}
		}
	}
}

atlas_frame_end :: proc(font: ^Font) {
	a := &font.atlas
	a.in_frame = false
	if len(a.pages) > ATLAS_PAGE_LIMIT {
		// Keep eight warm pages or the current working set, whichever is larger.
		// Leave holes so live glyphs keep their slot indices.
		resident := 0
		for p in a.pages { if p.pixels != nil { resident += 1 } }
		for i := len(a.pages)-1; i >= 0 && resident > ATLAS_PAGE_LIMIT; i -= 1 {
			p := &a.pages[i]
			if p.pixels == nil || p.last_used > a.frame_start { continue }
			for &active in a.current { if active == i+1 { active = 0 } }
			atlas_page_destroy(p, font)
			p^ = {}
			resident -= 1
			a.trace_evicted += 1
		}
		for len(a.pages) > 0 && a.pages[len(a.pages)-1].pixels == nil { pop(&a.pages) }
	}
	over_cap := len(font.glyphs) > GLYPH_CACHE_LIMIT || (font.shaper != nil && len(font.shaper.glyphs) > GLYPH_CACHE_LIMIT)
	if over_cap && a.frame >= a.next_trim_frame {
		glyph_cache_trim(font, GLYPH_CACHE_LIMIT, GLYPH_CACHE_STALE_FRAMES)
		a.next_trim_frame = a.frame + GLYPH_CACHE_STALE_FRAMES
	}
	a.frame += 1
}

atlas_store :: proc(font: ^Font, g: ^Cached_Glyph) -> Atlas_Slot {
	if g.width > ATLAS_EDGE || g.height > ATLAS_EDGE { return {} }
	a := &font.atlas
	a.clock += 1
	g.last_frame = a.frame
	if 0 < g.atlas.page && g.atlas.page <= len(a.pages) && g.atlas.generation == a.pages[g.atlas.page-1].generation {
		a.pages[g.atlas.page-1].last_used = a.clock
		return g.atlas
	}
	context.allocator = font.allocator
	src, channels := g.alpha, 1
	if len(g.rgba) > 0 { src, channels = g.rgba, 4 }
	if len(src) == 0 { return {} }
	format := int(channels == 4)
	if g.lcd { channels, format = 3, 2 }
	index := a.current[format]-1
	if index >= 0 {
		p := &a.pages[index]
		if p.x + g.width > p.width {
			p.x, p.y, p.shelf = 0, p.y + p.shelf, 0
		}
		if g.width > p.width || p.y + g.height > p.height { index = -1 }
	}
	if index < 0 {
		w, h := ATLAS_EDGE, ATLAS_EDGE
		pixels, err := make([]u8, w*h*channels)
		if err != nil { return {} }
		page := Atlas_Page{pixels = pixels, width = w, height = h, channels = channels, generation = a.clock}
		// Reuse only slots whose last draw predates this frame. A dense
		// working set stays resident across subsequent identical frames.
		index = -1
		if len(a.pages) >= ATLAS_PAGE_LIMIT {
			for p,i in a.pages {
				if p.pixels == nil { index = i; break }
				if a.in_frame && p.last_used > a.frame_start { continue }
				if index < 0 || p.last_used < a.pages[index].last_used { index = i }
			}
		}
		if index < 0 {
			index = len(a.pages)
			if _, e := append(&a.pages, page); e != nil { delete(pixels); return {} }
		} else {
			for &active in a.current { if active == index+1 { active = 0 } }
			if a.pages[index].pixels != nil {
				atlas_page_destroy(&a.pages[index], font)
				a.trace_evicted += 1
			}
			a.pages[index] = page
		}
		a.trace_created += 1
		a.current[format] = index+1
	}
	p := &a.pages[index]
	rect := sdl.Rect{i32(p.x), i32(p.y), i32(g.width), i32(g.height)}
	for row in 0..<g.height {
		at := ((p.y+row)*p.width+p.x)*channels
		copy(p.pixels[at:], src[row*g.width*channels:][:g.width*channels])
	}
	if p.material.metal_texture != nil {
		if _, err := append(&p.material.pending, rect); err != nil {
			atlas_native_release(&p.material)
			p.material.metal_texture = nil
			clear(&p.material.pending)
		}
	}
	p.version += 1
	p.x += g.width
	p.shelf = max(p.shelf, g.height)
	p.last_used = a.clock
	g.atlas = {index+1, rect, p.generation}
	return g.atlas
}

atlas_batch_begin :: proc(font: ^Font, renderer: ^sdl.Renderer) -> Atlas_Batch {
	a := &font.atlas
	if a.renderer != renderer {
		atlas_release_renderer(a)
		a.renderer = renderer
		switch string(sdl.GetRendererName(renderer)) {
		case "metal": a.backend = .Metal
		case "opengl": a.backend = .OpenGL
		case: a.backend = .SDL
		}
	}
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

atlas_batch_glyph_at :: proc(b: ^Atlas_Batch, g: ^Cached_Glyph, phys_x: i32, baseline, sx, sy: f32, tint: sdl.Color, device_baseline := false) {
	if tint.a == 0 || g.width <= 0 || g.height <= 0 || sy <= 0 { return }
	aspect := sx/sy
	// Optical baselines are already fitted to device pixels. Paragraphs
	// and top-aligned text retain their logical baseline snap.
	dst := sdl.Rect{
		x = phys_x + i32(math.round(f32(g.bearing_x)*aspect)),
		y = i32(math.round((device_baseline ? baseline : math.floor(baseline))*sy)) - i32(g.bearing_y),
		w = i32(math.round(f32(g.width)*aspect)), h = i32(g.height),
	}
	visible := intersect_sdl_rect(dst, b.clip)
	if visible.w <= 0 || visible.h <= 0 { return }
	slot := atlas_store(b.font, g)
	if slot.page == 0 && g.width <= ATLAS_EDGE && g.height <= ATLAS_EDGE { return }
	context.allocator = b.font.allocator
	if _, err := append(&b.font.atlas.draws, Atlas_Draw{dst, tint, g^}); err != nil { return }
	b.composite = b.composite || len(g.rgba) > 0 || g.lcd
	if b.area.w == 0 { b.area = visible } else {
		_ = sdl.GetRectUnion(b.area, visible, &b.area)
	}
}

atlas_batch_glyph :: proc(b: ^Atlas_Batch, g: ^Cached_Glyph, x, baseline, sx, sy: f32, tint: sdl.Color) {
	phys_x := b.font.legacy_text ? i32(math.round(math.floor(x)*sx)) : i32(math.floor(x*sx + 0.5))
	atlas_batch_glyph_at(b, g, phys_x, baseline, sx, sy, tint)
}

// Opaque uploads preserve painter order and the exact intermediate result
// when combining marks, emoji or differently tinted selection spans overlap.
atlas_batch_draw :: proc(b: ^Atlas_Batch) -> bool {
	if b.area.w <= 0 { return true }
	if !b.composite {
		atlas_draw_quads(b)
		return true
	}
	r := b.renderer
	a := &b.font.atlas
	when #config(DAGDA_ATLAS_TRACE, false) { a.trace_reads += 1 }
	surface := sdl.RenderReadPixels(r, &b.area)
	if surface == nil { return false }
	defer sdl.DestroySurface(surface)
	if surface.w != b.area.w || surface.h != b.area.h { return false }
	dst := surface
	if surface.format != .RGBA32 {
		dst = sdl.ConvertSurface(surface, .RGBA32)
		if dst == nil { return false }
	}
	defer if dst != surface { sdl.DestroySurface(dst) }
	for cmd in a.draws {
		g := cmd.glyph
		src, stride, channels := g.alpha, g.width, 1
		if len(g.rgba) > 0 { src, channels = g.rgba, 4 }
		if g.lcd { channels = 3 }
		slot := g.atlas
		if slot.page != 0 {
			page := &a.pages[slot.page-1]
			if page.generation == slot.generation {
				stride = page.width
				src = page.pixels[(int(slot.rect.y)*stride+int(slot.rect.x))*channels:]
			}
		}
		visible := intersect_sdl_rect(cmd.dst, b.area)
		for y in visible.y..<visible.y+visible.h {
			src_y := y-cmd.dst.y
			dst_row := ([^]u8)(dst.pixels)[int(y-b.area.y)*int(dst.pitch):]
			if channels == 3 {
				// LCD is only drawn at isotropic scale, one texel per pixel.
				start := 3 * (int(src_y)*stride + int(visible.x-cmd.dst.x))
				row := dst_row[int(visible.x-b.area.x)*4:][:4*int(visible.w)]
				lcd_blend_row(row, src[start:][:3*int(visible.w)], cmd.tint, b.font.lcd_order)
				continue
			}
			for x in visible.x..<visible.x+visible.w {
				src_x := i32((2*i64(x-cmd.dst.x)+1)*i64(g.width)/(2*i64(cmd.dst.w)))
				i := int(src_y)*stride + int(src_x)
				out := dst_row[int(x-b.area.x)*4:][:4]
				if channels == 1 {
					atlas_tint((^[4]u8)(raw_data(out)), cmd.tint, src[i])
				} else {
					i *= 4
					alpha := (int(src[i+3])*int(cmd.tint.a)+127)/255
					for c in 0..<3 {
						out[c] = u8((int(src[i+c])*alpha + int(out[c])*(255-alpha)+127)/255)
					}
					out[3] = u8(alpha + (int(out[3])*(255-alpha)+127)/255)
				}
			}
		}
	}
	if a.upload != nil && (a.upload.w < b.area.w || a.upload.h < b.area.h) {
		sdl.DestroyTexture(a.upload)
		a.upload = nil
	}
	if a.upload == nil {
		a.upload = sdl.CreateTexture(r, .RGBA32, .STREAMING, b.area.w, b.area.h)
		if a.upload == nil { return false }
		_ = sdl.SetTextureScaleMode(a.upload, .NEAREST)
		_ = sdl.SetTextureBlendMode(a.upload, sdl.BLENDMODE_NONE)
	}
	src := sdl.Rect{0,0,b.area.w,b.area.h}
	if sdl.UpdateTexture(a.upload, &src, dst.pixels, dst.pitch) {
		from := sdl.FRect{0,0,f32(src.w),f32(src.h)}
		to := sdl.FRect{f32(b.area.x),f32(b.area.y),from.w,from.h}
		return sdl.RenderTexture(r, a.upload, &from, &to)
	}
	return false
}
