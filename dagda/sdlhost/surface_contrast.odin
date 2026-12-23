package sdlhost

import "core:math"
import "dagda:dagda"
import sdl "vendor:sdl3"

// surface_text_contrast measures text on a surface the way dagda verify
// checks it (#313, and #314 for skins).
//
// It rasterizes surf as a rectangle of size (logical points) with the
// painter draw_surface_fill uses (surface_raster_pixels: colour or
// gradient, then the image in its fit mode, then the bevel) at scale
// physical pixels per point, and returns the worst WCAG 2 contrast ratio
// between text and any surface pixel whose centre lies inside text_bounds
// (logical points from the rectangle's top-left; the caller passes the
// laid-out text box). A surface pixel that is not opaque is composited over
// backdrop first, and a translucent text colour over that pixel, so the
// pair is what the screen shows. worst_pixel is that composited surface
// pixel.
//
// ok is false when size or the part of text_bounds inside it is empty,
// scale is not positive, or the raster is larger than 16384 pixels on a
// side. An image whose id names no loaded image is left out, as when it is
// painted. h supplies the images (App.images); its renderer must exist
// for an image to be read.
//
// Compare the result with 4.5 (3 for large text: 24 points, or 18.66 bold).
surface_text_contrast :: proc(
	h: ^Host,
	surf: dagda.Surface,
	text: dagda.Color,
	size: dagda.Size,
	text_bounds: dagda.Rect,
	backdrop: dagda.Color = {0, 0, 0, 255},
	scale: f32 = 1,
) -> (worst: f64, worst_pixel: dagda.Color, ok: bool) {
	if !(scale > 0) || !(size.width > 0) || !(size.height > 0) {
		return 0, {}, false
	}
	bw := size.width * scale
	bh := size.height * scale
	full_w := i32(math.ceil(bw))
	full_h := i32(math.ceil(bh))
	if full_w <= 0 || full_h <= 0 || full_w > 16384 || full_h > 16384 {
		return 0, {}, false
	}
	// Pixels whose centres lie inside the text box (and the rectangle).
	x0 := clamp(i32(math.ceil(text_bounds.x * scale - 0.5)), 0, full_w)
	y0 := clamp(i32(math.ceil(text_bounds.y * scale - 0.5)), 0, full_h)
	x1 := clamp(i32(math.ceil((text_bounds.x + text_bounds.width) * scale - 0.5)), 0, full_w)
	y1 := clamp(i32(math.ceil((text_bounds.y + text_bounds.height) * scale - 0.5)), 0, full_h)
	if x1 <= x0 || y1 <= y0 {
		return 0, {}, false
	}
	area := sdl.Rect{x0, y0, x1 - x0, y1 - y0}

	stops_buf: [dagda.SURFACE_MAX_STOPS]dagda.Gradient_Stop
	grad: dagda.Gradient
	has_grad := false
	if g, has := surf.gradient.?; has {
		grad, has_grad = dagda.gradient_normalize(g, stops_buf[:])
	}
	bev, has_bev := dagda.surface_bevel(surf)
	ras := Surface_Raster{
		kind = .Rectangle, b = {0, 0, bw, bh}, surf = surf,
		grad = grad, has_grad = has_grad, bev = bev, has_bev = has_bev,
		img = surface_image_lookup(h, surf),
		sx = scale, sy = scale, opacity = 1,
	}
	pixels, err := make([]u8, int(area.w) * int(area.h) * 4, context.temp_allocator)
	if err != nil || len(pixels) != int(area.w) * int(area.h) * 4 {
		return 0, {}, false
	}
	surface_raster_pixels(&ras, pixels, area)

	under := to_sdl_color(backdrop)
	under.a = 255
	if bb, has_bb := dagda.surface_backdrop_blur(surf); has_bb {
		fb := dagda.backdrop_blur_fallback_color(bb)
		if fb.a > 0 {
			under = composite_over(to_sdl_color(fb), under)
		}
	}
	fg_src := to_sdl_color(text)
	worst = math.INF_F64
	for i := 0; i < len(pixels); i += 4 {
		p := sdl.Color{pixels[i], pixels[i + 1], pixels[i + 2], pixels[i + 3]}
		bg := composite_over(p, under)
		fg := composite_over(fg_src, bg)
		c := contrast_ratio(fg, bg)
		if c < worst {
			worst = c
			worst_pixel = {bg.r, bg.g, bg.b, 255}
		}
	}
	return worst, worst_pixel, true
}
