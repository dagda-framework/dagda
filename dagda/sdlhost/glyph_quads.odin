#+private
package sdlhost

import sdl "vendor:sdl3"

Atlas_Material :: struct {
	texture: ^sdl.Texture,
	white_texture: ^sdl.Texture, // separate .STATIC texture for white quads to avoid SDL3 software RLE thrashing
	sdl_version, white_version, native_version: int,
	metal_texture: rawptr,
	gl_texture: u32,
	pending: [dynamic]sdl.Rect, // non-overlapping additions since the last Metal upload
}

atlas_material_destroy :: proc(m: ^Atlas_Material, gl: ^GL_Atlas) {
	if m.texture != nil { sdl.DestroyTexture(m.texture) }
	if m.white_texture != nil { sdl.DestroyTexture(m.white_texture) }
	atlas_native_release(m)
	atlas_gl_release_texture(gl,m)
	delete(m.pending)
	m^ = {}
}

atlas_tint :: proc(out: ^[4]u8, tint: sdl.Color, coverage: u8) {
	alpha := int(coverage)*int(tint.a)/255
	if tint == (sdl.Color{255,255,255,255}) && alpha < 255 {
		// The legacy SDL software white RLE blit uses 8-bit fixed point.
		for c in 0..<3 { out[c] += u8((255-int(out[c]))*alpha >> 8) }
	} else {
		for c in 0..<3 {
			out[c] = u8(int(tint[c])*alpha/255 + int(out[c])*(255-alpha)/255)
		}
	}
	out[3] = u8(alpha + int(out[3])*(255-alpha)/255)
}

// SDL software recognizes same-colour, axis-aligned quad pairs and uses
// the same modulated blit as RenderTexture. Keep coverage independent of
// foreground colour and leave the destination intact between glyphs.
atlas_material_slot :: proc(p: ^Atlas_Page, r: ^sdl.Renderer, slot: ^^sdl.Texture, ver: ^int) -> ^sdl.Texture {
	if slot^ == nil {
		slot^ = sdl.CreateTexture(r, .RGBA32, .STATIC, i32(p.width), i32(p.height))
		if slot^ == nil { return nil }
		_ = sdl.SetTextureScaleMode(slot^, .NEAREST)
		_ = sdl.SetTextureBlendMode(slot^, sdl.BLENDMODE_BLEND)
	} else if ver^ == p.version { return slot^ }
	height := p.y+p.shelf
	pixels, err := make([]u32, p.width*height)
	if err != nil || len(pixels) != p.width*height { return nil }
	defer delete(pixels)
	for coverage,i in p.pixels[:len(pixels)] { pixels[i] = 0xffffff | u32(coverage)<<24 }
	rect := sdl.Rect{0,0,i32(p.width),i32(height)}
	if !sdl.UpdateTexture(slot^, &rect, raw_data(pixels), rect.w*4) { return nil }
	ver^ = p.version
	return slot^
}

atlas_material :: proc(p: ^Atlas_Page, r: ^sdl.Renderer, white := false) -> ^sdl.Texture {
	m := &p.material
	if white { return atlas_material_slot(p, r, &m.white_texture, &m.white_version) }
	return atlas_material_slot(p, r, &m.texture, &m.sdl_version)
}

atlas_draw_quads :: proc(b: ^Atlas_Batch) {
	a := &b.font.atlas
	for offset := 0; offset < len(a.draws); {
		first := &a.draws[offset]
		if first.glyph.atlas.page == 0 {
			atlas_draw_large(b, first^)
			offset += 1
			continue
		}
		slot := atlas_store(b.font, &first.glyph)
		if slot.page == 0 { offset += 1; continue }

		end := offset+1
		for end < len(a.draws) && a.draws[end].glyph.atlas.page == slot.page && a.draws[end].glyph.atlas.generation == slot.generation { end += 1 }
		page := &a.pages[slot.page-1]
		atlas_submit_quads(b,page,a.draws[offset:end])
		offset = end
	}
}

// Oversized masks stay in the font cache. Upload only the visible tiles,
// so zoom cannot allocate unbounded atlas pages. Sample at destination
// pixel centres before tiling to preserve nearest sampling at tile seams.
atlas_draw_large :: proc(b: ^Atlas_Batch, cmd: Atlas_Draw) {
	visible := intersect_sdl_rect(cmd.dst,b.clip)
	scratch: [ATLAS_EDGE*ATLAS_EDGE]u8
	page := Atlas_Page{width = ATLAS_EDGE, height = ATLAS_EDGE, channels = 1, pixels = scratch[:]}
	defer atlas_material_destroy(&page.material,&b.font.atlas.gl)
	for y := visible.y; y < visible.y+visible.h; y += ATLAS_EDGE {
		for x := visible.x; x < visible.x+visible.w; x += ATLAS_EDGE {
			w, h := min(ATLAS_EDGE, visible.x+visible.w-x), min(ATLAS_EDGE, visible.y+visible.h-y)
			for j in 0..<h {
				row := int(y+j-cmd.dst.y)*cmd.glyph.width
				for i in 0..<w {
					col := (2*i64(x+i-cmd.dst.x)+1)*i64(cmd.glyph.width)/(2*i64(cmd.dst.w))
					scratch[j*ATLAS_EDGE+i] = cmd.glyph.alpha[row+int(col)]
				}
			}
			page.shelf = int(h)
			// This scratch tile overwrites texels, unlike an append-only atlas page.
			atlas_native_release(&page.material)
			page.material.metal_texture = nil
			page.version += 1
			tile := [1]Atlas_Draw{{dst = {x,y,w,h}, tint = cmd.tint, glyph = {atlas = {rect = {0,0,w,h}}}}}
			atlas_submit_quads(b, &page, tile[:])
		}
	}
}

atlas_submit_quads :: proc(b: ^Atlas_Batch, page: ^Atlas_Page, run: []Atlas_Draw) {
	when #config(DAGDA_ATLAS_TRACE, false) { b.font.atlas.trace_quads += len(run) }
	switch b.font.atlas.backend {
	case .Metal: if atlas_native_quads(b,page,run) { return }
	case .OpenGL: if atlas_gl_quads(b,page,run) { return }
	case .SDL:
	}
	atlas_sdl_quads(b,page,run)
}

atlas_sdl_quads :: proc(b: ^Atlas_Batch, page: ^Atlas_Page, run: []Atlas_Draw) {
	QUADS :: 64
	vertices: [4*QUADS]sdl.Vertex
	indices: [6*QUADS]i32
	for offset := 0; offset < len(run); {
		white := run[offset].tint == (sdl.Color{255, 255, 255, 255})
		end := offset + 1
		for end < len(run) && end - offset < QUADS && (run[end].tint == (sdl.Color{255, 255, 255, 255})) == white {
			end += 1
		}
		tex := atlas_material(page, b.renderer, white)
		if tex == nil { offset = end; continue }
		n := end - offset
		for cmd, i in run[offset:end] {
			for corner in 0..<4 {
				x := i32(corner == 1 || corner == 2)
				y := i32(corner >= 2)
				dst, src := cmd.dst, cmd.glyph.atlas.rect
				vertices[4*i+corner] = {
					position = {f32(dst.x + x*dst.w), f32(dst.y + y*dst.h)},
					color = {f32(cmd.tint.r)/255,f32(cmd.tint.g)/255,f32(cmd.tint.b)/255,f32(cmd.tint.a)/255},
					tex_coord = {f32(src.x+x*src.w)/f32(page.width), f32(src.y+y*src.h)/f32(page.height)},
				}
			}
			for k, j in ([6]i32{0,1,2,0,2,3}) { indices[6*i+j] = i32(4*i)+k }
		}
		_ = sdl.RenderGeometry(b.renderer, tex, &vertices[0], i32(4*n), &indices[0], i32(6*n))
		offset = end
	}
}
