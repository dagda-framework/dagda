#+private
package sdlhost

import "core:c"
import "core:math"
import sdl "vendor:sdl3"

COLOR_FONT_PATHS :: [?]string{
	"/System/Library/Fonts/Apple Color Emoji.ttc",
	"C:/Windows/Fonts/seguiemj.ttf",
	"/usr/share/fonts/truetype/noto/NotoColorEmoji.ttf",
	"/usr/share/fonts/noto/NotoColorEmoji.ttf",
	"/usr/share/fonts/google-noto-color-emoji-fonts/NotoColorEmoji.ttf",
}

FT_Bitmap_Size :: struct {
	height, width: i16,
	size, x_ppem, y_ppem: FT_Pos,
}

// A strike may omit a glyph even when FT_Load_Glyph succeeds (Apple sbix).
// Try strikes in increasing distance from the requested ppem. Ties favour
// downsampling. The same scale applies to bearings, pixels and advance.
load_color_strike :: proc(face: FT_Face, id, px: u32, flags: i32) -> (f32, bool) {
	sizes := ([^]FT_Bitmap_Size)(face.available_sizes)[:face.num_fixed_sizes]
	target := i64(px) * 64
	last := i64(-1)
	for _ in sizes {
		best, rank := -1, max(i64)
		for size, i in sizes {
			ppem := i64(size.y_ppem)
			if ppem <= 0 { continue }
			priority := abs(ppem - target)*2 + (ppem < target ? 1 : 0)
			if priority > last && priority < rank { best, rank = i, priority }
		}
		if best < 0 { break }
		if FT_Select_Size(face, c.int(best)) == 0 && FT_Load_Glyph(face, id, flags) == 0 &&
		   face.glyph.bitmap.pixel_mode == FT_PIXEL_MODE_BGRA && face.glyph.bitmap.width > 0 {
			return f32(target) / f32(sizes[best].y_ppem), true
		}
		last = rank
	}
	return 1, false
}

font_raster_glyph :: proc(face: FT_Face, id, px: u32) -> (Cached_Glyph, bool) {
	if face == nil { return {}, false }
	flags := i32(FT_LOAD_RENDER)
	scale := f32(1)
	loaded := false
	if font_is_color(face) {
		flags |= 1 << 20 // FT_LOAD_COLOR also composites FreeType's COLR layers
		if face.num_fixed_sizes > 0 {
			scale, loaded = load_color_strike(face, id, px, flags)
		}
	}
	if !loaded {
		if font_is_color(face) && face.num_fixed_sizes > 0 && FT_Set_Pixel_Sizes(face, 0, px) != 0 { return {}, false }
		if FT_Load_Glyph(face, id, flags) != 0 { return {}, false }
	}
	slot := face.glyph
	bmp := slot.bitmap
	g := Cached_Glyph{
		advance_x = f32(slot.advance.x) * scale / 64,
		bearing_x = int(math.round(f32(slot.bitmap_left) * scale)),
		bearing_y = int(math.round(f32(slot.bitmap_top) * scale)),
	}
	if bmp.pixel_mode != FT_PIXEL_MODE_BGRA {
		g.alpha, _ = copy_ft_bitmap_alpha(bmp)
		if len(g.alpha) > 0 { g.width, g.height = int(bmp.width), int(bmp.rows) }
		return g, true
	}
	w, h := int(bmp.width), int(bmp.rows)
	if bmp.buffer == nil || w == 0 || h == 0 || abs(int(bmp.pitch)) < 4 * w { return g, true }
	dw := max(1, int(math.round(f32(w) * scale)))
	dh := max(1, int(math.round(f32(h) * scale)))
	if dw > max(int) / 4 / dh { return g, false }
	n := dw * dh * 4
	pixels, err := make([]u8, n)
	if err != nil || len(pixels) != n { return g, false }
	for y in 0 ..< dh {
		sy := (2*y + 1) * h / (2*dh)
		row := sy * int(bmp.pitch)
		for x in 0 ..< dw {
			sx := (2*x + 1) * w / (2*dw)
			src := bmp.buffer[row+sx*4:][:4]
			dst := pixels[(y*dw+x)*4:][:4]
			a := int(src[3])
			if a == 0 { continue }
			// FreeType supplies premultiplied BGRA; the exact compositor
			// takes straight RGBA.
			for channel in 0 ..< 3 {
				dst[channel] = u8(min(255, (int(src[2-channel]) * 255 + a/2) / a))
			}
			dst[3] = src[3]
		}
	}
	g.width, g.height, g.rgba = dw, dh, pixels
	return g, true
}

// The colour texture draw boundary for the atlas. Reuse the exact RGBA
// compositor so even translucent edge pixels agree between renderers.
font_draw_color_glyph :: proc(r: ^sdl.Renderer, g: ^Cached_Glyph, x, baseline, sx, sy: f32, opacity: u8) {
	if opacity == 0 || sx <= 0 || sy <= 0 { return }
	left := int(math.round((math.floor(x) + f32(g.bearing_x)) * sx))
	top := int(math.round((math.floor(baseline) - f32(g.bearing_y)) * sy))
	w, h := int(math.round(f32(g.width) * sx)), int(math.round(f32(g.height) * sy))
	ow, oh: c.int
	if !sdl.GetCurrentRenderOutputSize(r, &ow, &oh) { return }
	x0, y0 := max(left, 0), max(top, 0)
	x1, y1 := min(left + w, int(ow)), min(top + h, int(oh))
	if x1 <= x0 || y1 <= y0 { return }
	area := sdl.Rect{i32(x0), i32(y0), i32(x1 - x0), i32(y1 - y0)}
	// Cache the RGBA upload texture with its owning renderer. Its contents
	// include the current backdrop, so refresh it on every colour draw.
	if g.texture != nil && (g.tex_renderer != r || g.texture.w != area.w || g.texture.h != area.h) {
		sdl.DestroyTexture(g.texture)
		g.texture = nil
	}
	if g.texture == nil {
		g.texture = sdl.CreateTexture(r, .RGBA32, .STREAMING, area.w, area.h)
		if g.texture == nil { return }
		g.tex_renderer = r
		_ = sdl.SetTextureBlendMode(g.texture, sdl.BLENDMODE_NONE)
		_ = sdl.SetTextureScaleMode(g.texture, .NEAREST)
	}
	if opacity == 255 && w == g.width && h == g.height && int(area.w) == w && int(area.h) == h {
		_ = gradient_blend_exact(r, area, g.rgba, g.texture)
		return
	}
	n := int(area.w) * int(area.h) * 4
	pixels, err := make([]u8, n)
	if err != nil || len(pixels) != n { return }
	defer delete(pixels)
	for y in y0 ..< y1 {
		row := ((2*(y-top)+1)*g.height / (2*h))*g.width
		for x in x0 ..< x1 {
			src := (row + (2*(x-left)+1)*g.width / (2*w))*4
			dst := ((y-y0)*int(area.w) + x-x0)*4
			copy(pixels[dst:][:4], g.rgba[src:][:4])
			pixels[dst+3] = u8((int(pixels[dst+3])*int(opacity)+127)/255)
		}
	}
	_ = gradient_blend_exact(r, area, pixels, g.texture)
}

font_is_color :: proc(face: FT_Face) -> bool {
	return face != nil && face.face_flags & (1 << 14) != 0 // FT_FACE_FLAG_COLOR
}

// Unshaped and single-codepoint callers use the same colour fallback even
// when the UI font contains a monochrome version of this emoji.
font_color_fallback :: proc(font: ^Font, ch: rune, px: u32) -> (FT_Face, u32) {
	if font_is_color(font.face) {
		if id := FT_Get_Char_Index(font.face, c.ulong(ch)); id != 0 {
			font_set_size(font, px)
			return font.face, id
		}
	}
	for &fb in font.fallbacks {
		if !font_is_color(fb.face) { continue }
		if id := FT_Get_Char_Index(fb.face, c.ulong(ch)); id != 0 {
			fallback_face_size(&fb, px)
			return fb.face, id
		}
	}
	return nil, 0
}
