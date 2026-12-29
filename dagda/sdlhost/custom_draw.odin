package sdlhost

import "core:c"
import "core:math"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Bump revision when any callback input changes, then request a rebuild.
// The callback gets element-local canvas units and runs only on the host thread.
Custom_Drawing :: struct {
	id: dagda.Object_Id,
	revision: u64,
	corner_radius: f32,
	paint: proc(user_data: rawptr, id: dagda.Object_Id, ctx: ^Draw_Context),
	corner_style: dagda.Corner_Style,
}

Draw_Context :: struct {
	size: dagda.Size,
	host: ^Host,
	sx, sy: f32,
	failed: bool,
}

draw_fill_rect :: proc(ctx: ^Draw_Context, box: dagda.Rect, color: dagda.Color) {
	r := ctx.host.renderer
	sdl.SetRenderDrawColor(r, color.r, color.g, color.b, color.a)
	fill_rect_snapped(r, scale_frect({box.x, box.y, box.width, box.height}, ctx.sx, ctx.sy))
}

draw_stroke_rect :: proc(ctx: ^Draw_Context, box: dagda.Rect, width: f32, color: dagda.Color) {
	if width <= 0 || box.width <= 0 || box.height <= 0 { return }
	if 2*width >= min(box.width, box.height) {
		draw_fill_rect(ctx, box, color)
		return
	}
	draw_fill_rect(ctx, {box.x, box.y, box.width, width}, color)
	draw_fill_rect(ctx, {box.x, box.y+box.height-width, box.width, width}, color)
	draw_fill_rect(ctx, {box.x, box.y+width, width, box.height-2*width}, color)
	draw_fill_rect(ctx, {box.x+box.width-width, box.y+width, width, box.height-2*width}, color)
}

draw_segment :: proc(ctx: ^Draw_Context, a, b: dagda.Point, width: f32, color: dagda.Color) {
	if width <= 0 { return }
	draw_line_segment_pub(ctx.host.renderer, {a.x*ctx.sx, a.y*ctx.sy}, {b.x*ctx.sx, b.y*ctx.sy},
		{stroke=color, stroke_width=width}, ctx.sx, ctx.sy, true, true)
}

// Fill a closed path using the canvas path painter's even-odd rule.
draw_polygon :: proc(ctx: ^Draw_Context, points: []dagda.Point, color: dagda.Color) {
	w, h: c.int
	r := ctx.host.renderer
	if !sdl.GetCurrentRenderOutputSize(r, &w, &h) { return }
	// The path painter maps each point through its supplied box. A box
	// one logical unit wide and high scales local coordinates directly.
	draw_path_solid(r, {0,0,ctx.sx,ctx.sy}, color, points, 0, {0,0,w,h})
}

draw_string :: proc(ctx: ^Draw_Context, at: dagda.Point, text: string, height: f32, color: dagda.Color) {
	if height <= 0 { return }
	font_draw_text(&ctx.host.font, ctx.host.renderer, text, at.x, at.y, height,
		{color.r, color.g, color.b, color.a}, ctx.sx, ctx.sy)
}

// Tightly packed straight-alpha RGBA8. The pixels are borrowed for this call.
draw_rgba :: proc(ctx: ^Draw_Context, box: dagda.Rect, w, h: int, pixels: []u8) {
	if w <= 0 || h <= 0 || w > 16384 || h > 16384 || len(pixels) != w*h*4 { return }
	r := ctx.host.renderer
	tex := sdl.CreateTexture(r, .RGBA32, .STATIC, c.int(w), c.int(h))
	if tex == nil { ctx.failed = true; return }
	defer sdl.DestroyTexture(tex)
	dst := scale_frect({box.x, box.y, box.width, box.height}, ctx.sx, ctx.sy)
	if !sdl.UpdateTexture(tex, nil, raw_data(pixels), c.int(w*4)) ||
	   !sdl.SetTextureBlendMode(tex, sdl.BLENDMODE_BLEND) || !sdl.RenderTexture(r, tex, nil, &dst) {
		ctx.failed = true
	}
}

@(private="package")
Custom_Layer :: struct {
	drawing: Custom_Drawing,
	size: dagda.Size,
	image: Cached_Image,
	serial: u64,
}

@(private="package")
custom_layer_of :: proc(h: ^Host, id: dagda.Object_Id) -> ^Custom_Layer {
	for &layer in h.custom_layers {
		if layer.image.pixels != nil && layer.drawing.id == id { return &layer }
	}
	return nil
}

@(private="file")
custom_discard :: proc(h: ^Host, layer: ^Custom_Layer) {
	if layer.image.pixels == nil { return }
	image_fill_cache_evict_id(&h.image_fill_cache, layer.drawing.id)
	delete(layer.image.pixels)
	layer^ = {}
}

@(private="package")
custom_rebuild :: proc(h: ^Host) -> bool {
	count := len(h.app.custom_drawings)
	for i in count ..< len(h.custom_layers) { custom_discard(h, &h.custom_layers[i]) }
	if err := resize(&h.custom_layers, count); err != nil { return false }
	sx, sy := host_render_scale(h)
	for drawing, i in h.app.custom_drawings {
		layer := &h.custom_layers[i]
		el, found := host_find_element(h, drawing.id)
		if !found || el.kind != .Custom || drawing.paint == nil || !(el.bounds.width > 0 && el.bounds.height > 0) {
			custom_discard(h, layer)
			continue
		}
		size := dagda.Size{el.canvas_bounds.width, el.canvas_bounds.height}
		pw, ph := math.ceil(el.bounds.width*sx), math.ceil(el.bounds.height*sy)
		if !(pw > 0 && ph > 0) {
			custom_discard(h, layer)
			continue
		}
		// A layer larger than one texture (a maximised chart on a large 2x
		// display, a tall element in a scroll container, a zoomed canvas)
		// rasterises at a reduced size and is stretched to its bounds.
		fit := min(f32(1), 16384/pw, 16384/ph, math.sqrt(16777216/(pw*ph)))
		if fit < 1 { pw, ph = max(1, math.floor(pw*fit)), max(1, math.floor(ph*fit)) }
		w, ht := int(pw), int(ph)
		if layer.drawing == drawing && layer.size == size && layer.image.width == w && layer.image.height == ht { continue }
		custom_discard(h, layer)
		image, ok := custom_raster(h, drawing, size, w, ht)
		// A failed paint (texture creation, readback, ctx.failed) leaves this
		// element blank for the frame; it must not end the app.
		if !ok { continue }
		layer^ = {drawing, size, image, h.frame_serial+1}
	}
	return true
}

@(private="file")
custom_raster :: proc(h: ^Host, drawing: Custom_Drawing, size: dagda.Size, w, ht: int) -> (Cached_Image, bool) {
	r := h.renderer
	tex := label_render_target(r, c.int(w), c.int(ht))
	if tex == nil { return {}, false }
	defer sdl.DestroyTexture(tex)
	prev := sdl.GetRenderTarget(r)
	blend: sdl.BlendMode
	sdl.GetRenderDrawBlendMode(r, &blend)
	defer sdl.SetRenderDrawBlendMode(r, blend)
	color: sdl.Color
	sdl.GetRenderDrawColor(r, &color.r, &color.g, &color.b, &color.a)
	defer sdl.SetRenderDrawColor(r, color.r, color.g, color.b, color.a)
	if !sdl.SetRenderTarget(r, tex) { return {}, false }
	defer sdl.SetRenderTarget(r, prev)
	sdl.SetRenderDrawColor(r, 0, 0, 0, 0)
	sdl.RenderClear(r)
	sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)
	order := h.font.lcd_order
	h.font.lcd_order = .Gray
	defer h.font.lcd_order = order
	ctx := Draw_Context{size=size, host=h, sx=f32(w)/size.width, sy=f32(ht)/size.height}
	drawing.paint(h.app.user_data, drawing.id, &ctx)
	if ctx.failed { return {}, false }
	surface := damage_read_target_rgba(r, tex)
	if surface == nil { return {}, false }
	defer sdl.DestroySurface(surface)
	pixels, err := make([]u8, w*ht*4)
	if err != nil { return {}, false }
	src := ([^]u8)(surface.pixels)
	// SDL source-over accumulated premultiplied colour on transparent black.
	// The image compositor expects straight alpha. Honour readback row pitch.
	has_clear, has_ink := false, false
	for y in 0 ..< ht {
		for x in 0 ..< w {
			i, j := y*int(surface.pitch)+4*x, (y*w+x)*4
			a := int(src[i+3])
			pixels[j+3] = u8(a)
			has_clear = has_clear || a < 255
			has_ink = has_ink || a > 0
			if a > 0 {
				for ch in 0 ..< 3 { pixels[j+ch] = u8(min(255, (int(src[i+ch])*255+a/2)/a)) }
			}
		}
	}
	return {width=w, height=ht, pixels=pixels, smooth=true, has_alpha_above_0=has_ink, has_alpha_below_255=has_clear}, true
}

@(private="package")
custom_paint :: proc(h: ^Host, el: dagda.Resolved_Element, b: sdl.FRect, sx, sy, opacity: f32) {
	if layer := custom_layer_of(h, el.info.id); layer != nil {
		g := Graphic{id=el.info.id, corner_radius=layer.drawing.corner_radius, corner_style=layer.drawing.corner_style}
		draw_image_fill_item(h, layer.image, g, b, sx, sy, frame_canvas_scale(h.frame, el.zoomed),
			dagda.rotation_of(h.frame, el.info.id), opacity)
	}
}
