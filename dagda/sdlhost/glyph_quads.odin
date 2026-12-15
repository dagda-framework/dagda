#+private
package sdlhost

import "core:math"
import sdl "vendor:sdl3"

// A uniform opaque fill lets us mix the coverage ramp once and draw a
// page of ordinary glyphs in one geometry submission, without a readback.
// Keep the original one-byte coverage page for other foregrounds/backdrops.
Atlas_Backdrop :: struct { interior: sdl.Rect, color: sdl.Color }
Atlas_Material :: struct {
	texture: ^sdl.Texture,
	renderer: ^sdl.Renderer,
	tint, background: sdl.Color,
	version: int,
}

atlas_flat_label :: proc(font: ^Font, box: sdl.FRect, fill: sdl.Color) {
	// Stay clear of both the border and SDL's subpixel fill rounding.
	left, top := i32(math.ceil(box.x))+2, i32(math.ceil(box.y))+2
	right, bottom := i32(math.floor(box.x+box.w))-2, i32(math.floor(box.y+box.h))-2
	font.atlas.backdrop = {{left, top, max(0,right-left), max(0,bottom-top)}, fill}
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

// Portable SDL texture formats include RGBA on every supported renderer.
// This derived texture contains the exact colours of the 256 coverage
// levels for one material. Other colours use the CPU run compositor.
atlas_material :: proc(p: ^Atlas_Page, r: ^sdl.Renderer, tint, bg: sdl.Color) -> ^sdl.Texture {
	m := &p.material
	if m.texture != nil && m.renderer != r {
		sdl.DestroyTexture(m.texture)
		m^ = {}
	}
	if m.texture != nil {
		if m.tint != tint || m.background != bg { return nil }
		if m.version == p.version { return m.texture }
	} else {
		m.texture = sdl.CreateTexture(r, .RGBA32, .STREAMING, i32(p.width), i32(p.height))
		if m.texture == nil { return nil }
		m.renderer, m.tint, m.background = r, tint, bg
		_ = sdl.SetTextureScaleMode(m.texture, .NEAREST)
		_ = sdl.SetTextureBlendMode(m.texture, sdl.BLENDMODE_NONE)
	}
	data: rawptr
	pitch: i32
	if !sdl.LockTexture(m.texture, nil, &data, &pitch) { return nil }
	defer sdl.UnlockTexture(m.texture)
	ramp: [256][4]u8
	for &entry, level in ramp {
		entry = cast([4]u8)bg
		atlas_tint(&entry, tint, u8(level))
	}
	for y in 0..<p.y+p.shelf {
		row := ([^][4]u8)(([^]u8)(data)[y*int(pitch):])
		for x in 0..<p.width { row[x] = ramp[p.pixels[y*p.width+x]] }
	}
	m.version = p.version
	return m.texture
}

atlas_draw_quads :: proc(b: ^Atlas_Batch) -> bool {
	a := &b.font.atlas
	bg := a.backdrop
	if bg.color.a != 255 || intersect_sdl_rect(bg.interior, b.area) != b.area { return false }
	first := a.draws[0]
	page := &a.pages[first.slot.page-1]
	if page.channels != 1 { return false }
	// A pre-blended glyph can overwrite earlier ink where rectangles
	// overlap. Preserve painter order through the general compositor there.
	right := min(i32)
	for cmd in a.draws {
		if cmd.slot.page != first.slot.page || cmd.tint != first.tint || cmd.dst.x < right { return false }
		right = cmd.dst.x + cmd.dst.w
	}
	tex := atlas_material(page, b.renderer, first.tint, bg.color)
	if tex == nil { return false }
	QUADS :: 64
	vertices: [4*QUADS]sdl.Vertex
	indices: [6*QUADS]i32
	for offset := 0; offset < len(a.draws); offset += QUADS {
		n := min(QUADS, len(a.draws)-offset)
		for cmd, i in a.draws[offset:][:n] {
			for corner in 0..<4 {
				x := i32(corner == 1 || corner == 2)
				y := i32(corner >= 2)
				dst, src := cmd.dst, cmd.slot.rect
				vertices[4*i+corner] = {
					position = {f32(dst.x + x*dst.w), f32(dst.y + y*dst.h)},
					color = {1,1,1,1},
					tex_coord = {f32(src.x+x*src.w)/f32(page.width), f32(src.y+y*src.h)/f32(page.height)},
				}
			}
			for k, j in ([6]i32{0,1,2,0,2,3}) { indices[6*i+j] = i32(4*i)+k }
		}
		if !sdl.RenderGeometry(b.renderer, tex, &vertices[0], i32(4*n), &indices[0], i32(6*n)) { return false }
	}
	return true
}
