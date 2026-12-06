package sdlhost

import "core:c"
import "core:math"
import "dagda:dagda"
import sdl "vendor:sdl3"

// An entry styles the element with this ID. Colors are straight-alpha RGBA;
// a zero-alpha color omits that paint. Width and radius are in canvas units.
// For lines, endpoints are fractions of the element's bounds (0..1), so a
// resize moves the endpoints with the box. The stroke supplies the line color.
Graphic :: struct {
	id: dagda.Object_Id,
	fill, stroke: dagda.Color,
	stroke_width, corner_radius: f32,
	start, end: dagda.Point,
	image_id: u64,
	image_fit: enum {Stretch, Fit},
}

// Horizontal inset of one side of an elliptical corner at a pixel center.
// A full ellipse is the same contour with radii equal to half the bounds.
corner_inset :: proc(y, height, rx, ry: f32) -> f32 {
	if rx <= 0 || ry <= 0 { return 0 }
	dy := max(0, ry - min(y, height-y)) / ry
	return rx * (1 - math.sqrt(max(0, 1 - dy*dy)))
}

paint_span :: proc(r: ^sdl.Renderer, y, left, right: f32, color: dagda.Color) {
	x0 := math.ceil(left - 0.5)
	x1 := math.ceil(right - 0.5)
	if x1 <= x0 || color.a == 0 { return }
	sdl.SetRenderDrawColor(r, color.r, color.g, color.b, color.a)
	row := sdl.FRect{x0, y, x1-x0, 1}
	sdl.RenderFillRect(r, &row)
}

draw_contour :: proc(r: ^sdl.Renderer, bounds: sdl.FRect, g: Graphic, ellipse: bool, sx, sy: f32, clip: sdl.Rect) {
	b := bounds
	rows := clip
	if g.stroke.a == 0 && g.fill.a == 0 { return }
	if !ellipse && !(g.corner_radius > 0) && (g.stroke.a == 0 || !(g.stroke_width > 0)) {
		sdl.SetRenderDrawColor(r, g.fill.r, g.fill.g, g.fill.b, g.fill.a)
		sdl.RenderFillRect(r, &b)
		return
	}
	if ellipse && g.corner_radius > 0 {
		// A positive radius caps the minor semi-axis, keeping the aspect ratio.
		factor := min(1, 2*g.corner_radius / min(b.w/sx, b.h/sy))
		b.w *= factor
		b.h *= factor
		b.x += (bounds.w-b.w)/2
		b.y += (bounds.h-b.h)/2
		rows = intersect_sdl_rect(rows, canvas_clip_rect(b))
	}
	rx := clamp(g.corner_radius*sx, 0, b.w/2)
	ry := clamp(g.corner_radius*sy, 0, b.h/2)
	if ellipse { rx, ry = b.w/2, b.h/2 }
	stroke := g.stroke.a > 0 ? max(0, g.stroke_width) : 0
	dx, dy := min(b.w/2, stroke*sx), min(b.h/2, stroke*sy)
	for iy in rows.y ..< rows.y + rows.h {
		y := f32(iy)
		local_y := y + 0.5 - b.y
		inset := corner_inset(local_y, b.h, rx, ry)
		left, right := b.x + inset, b.x + b.w - inset
		if dx >= b.w/2 || local_y < dy || local_y >= b.h-dy {
			paint_span(r, y, left, right, g.stroke)
			continue
		}
		inner := dx + corner_inset(local_y-dy, b.h-2*dy, max(0,rx-dx), max(0,ry-dy))
		inner_left, inner_right := b.x + inner, b.x + b.w - inner
		paint_span(r, y, left, inner_left, g.stroke)
		paint_span(r, y, inner_left, inner_right, g.fill)
		paint_span(r, y, inner_right, right, g.stroke)
	}
}

draw_line :: proc(r: ^sdl.Renderer, b: sdl.FRect, g: Graphic, sx, sy: f32) {
	if g.stroke.a == 0 || !(g.stroke_width > 0) { return }
	a := sdl.FPoint{b.x+b.w*g.start.x, b.y+b.h*g.start.y}
	z := sdl.FPoint{b.x+b.w*g.end.x, b.y+b.h*g.end.y}
	vx, vy := (z.x-a.x)/sx, (z.y-a.y)/sy
	length := math.sqrt(vx*vx + vy*vy)
	// Square caps include the endpoints, including a zero-length segment.
	ux, uy: f32 = 1, 0
	if length > 0 { ux, uy = vx/length, vy/length }
	half := g.stroke_width / 2
	nx, ny := -uy*half*sx, ux*half*sy
	a.x -= ux*half*sx; a.y -= uy*half*sy
	z.x += ux*half*sx; z.y += uy*half*sy
	color := sdl.FColor{f32(g.stroke.r)/255, f32(g.stroke.g)/255, f32(g.stroke.b)/255, f32(g.stroke.a)/255}
	verts := [?]sdl.Vertex{
		{position={a.x+nx,a.y+ny}, color=color}, {position={z.x+nx,z.y+ny}, color=color},
		{position={z.x-nx,z.y-ny}, color=color}, {position={a.x-nx,a.y-ny}, color=color},
	}
	indices := [?]c.int{0,1,2, 0,2,3}
	sdl.RenderGeometry(r, nil, raw_data(verts[:]), len(verts), raw_data(indices[:]), len(indices))
}

graphic_draw :: proc(h: ^Host, el: dagda.Resolved_Element, b: sdl.FRect, sx, sy: f32) {
	if !(b.w > 0 && b.h > 0) { return }
	for g in h.app.graphics {
		if g.id != el.info.id { continue }
		r := h.renderer
		if el.kind == .Image {
			draw_image(h, g, b, sx, sy)
			return
		}
		// Bound raster work to visible pixels and keep thick line caps inside the element.
		clip := intersect_sdl_rect(canvas_clip_rect(b), canvas_clip_rect({0,0,h.viewport.width*sx,h.viewport.height*sy}))
		previous: sdl.Rect
		had_clip := sdl.RenderClipEnabled(r)
		if had_clip {
			sdl.GetRenderClipRect(r, &previous)
			clip = intersect_sdl_rect(clip, previous)
		}
		if clip.w <= 0 || clip.h <= 0 { return }
		sdl.SetRenderClipRect(r, &clip)
		defer text_box_pop_clip(r, previous, had_clip)
		old_blend: sdl.BlendMode
		sdl.GetRenderDrawBlendMode(r, &old_blend)
		sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)
		defer sdl.SetRenderDrawBlendMode(r, old_blend)
		scale := h.frame.has_canvas ? h.frame.transform.scale : 1
		if el.kind == .Line {
			draw_line(r, b, g, scale*sx, scale*sy)
		} else {
			draw_contour(r, b, g, el.kind == .Ellipse, scale*sx, scale*sy, clip)
		}
		return
	}
}
