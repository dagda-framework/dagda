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

@(private = "file")
rotate_fpoint :: proc(p, center: sdl.FPoint, cs, sn: f32) -> sdl.FPoint {
	dx := p.x - center.x
	dy := p.y - center.y
	return {center.x + dx * cs - dy * sn, center.y + dx * sn + dy * cs}
}

@(private = "file")
to_fcolor :: proc(col: dagda.Color) -> sdl.FColor {
	return {f32(col.r) / 255, f32(col.g) / 255, f32(col.b) / 255, f32(col.a) / 255}
}

draw_rotated_rect :: proc(r: ^sdl.Renderer, b: sdl.FRect, g: Graphic, sx, sy, angle: f32) {
	rad := angle * (math.PI / 180.0)
	cs := math.cos(rad)
	sn := math.sin(rad)
	center := sdl.FPoint{b.x + b.w * 0.5, b.y + b.h * 0.5}
	outer := [4]sdl.FPoint{
		rotate_fpoint({b.x, b.y}, center, cs, sn),
		rotate_fpoint({b.x + b.w, b.y}, center, cs, sn),
		rotate_fpoint({b.x + b.w, b.y + b.h}, center, cs, sn),
		rotate_fpoint({b.x, b.y + b.h}, center, cs, sn),
	}
	if g.fill.a > 0 {
		fc := to_fcolor(g.fill)
		verts := [4]sdl.Vertex{
			{position = outer[0], color = fc},
			{position = outer[1], color = fc},
			{position = outer[2], color = fc},
			{position = outer[3], color = fc},
		}
		indices := [6]c.int{0, 1, 2, 0, 2, 3}
		sdl.RenderGeometry(r, nil, raw_data(verts[:]), len(verts), raw_data(indices[:]), len(indices))
	}
	if g.stroke.a > 0 && g.stroke_width > 0 {
		dx := min(b.w * 0.5, g.stroke_width * sx)
		dy := min(b.h * 0.5, g.stroke_width * sy)
		inner := [4]sdl.FPoint{
			rotate_fpoint({b.x + dx, b.y + dy}, center, cs, sn),
			rotate_fpoint({b.x + b.w - dx, b.y + dy}, center, cs, sn),
			rotate_fpoint({b.x + b.w - dx, b.y + b.h - dy}, center, cs, sn),
			rotate_fpoint({b.x + dx, b.y + b.h - dy}, center, cs, sn),
		}
		sc := to_fcolor(g.stroke)
		verts := [8]sdl.Vertex{
			{position = outer[0], color = sc}, {position = outer[1], color = sc},
			{position = outer[2], color = sc}, {position = outer[3], color = sc},
			{position = inner[0], color = sc}, {position = inner[1], color = sc},
			{position = inner[2], color = sc}, {position = inner[3], color = sc},
		}
		indices := [24]c.int{
			0, 1, 5, 0, 5, 4,
			1, 2, 6, 1, 6, 5,
			2, 3, 7, 2, 7, 6,
			3, 0, 4, 3, 4, 7,
		}
		sdl.RenderGeometry(r, nil, raw_data(verts[:]), len(verts), raw_data(indices[:]), len(indices))
	}
}

draw_rotated_ellipse :: proc(r: ^sdl.Renderer, b: sdl.FRect, g: Graphic, sx, sy, angle: f32) {
	SEGS :: 48
	rad := angle * (math.PI / 180.0)
	cs := math.cos(rad)
	sn := math.sin(rad)
	center := sdl.FPoint{b.x + b.w * 0.5, b.y + b.h * 0.5}
	rx := b.w * 0.5
	ry := b.h * 0.5
	outer: [SEGS]sdl.FPoint
	for i in 0 ..< SEGS {
		t := f32(i) * (2.0 * math.PI / f32(SEGS))
		p := sdl.FPoint{center.x + rx * math.cos(t), center.y + ry * math.sin(t)}
		outer[i] = rotate_fpoint(p, center, cs, sn)
	}
	if g.fill.a > 0 {
		fc := to_fcolor(g.fill)
		verts: [SEGS + 1]sdl.Vertex
		verts[0] = {position = center, color = fc}
		for i in 0 ..< SEGS {
			verts[i + 1] = {position = outer[i], color = fc}
		}
		indices: [SEGS * 3]c.int
		for i in 0 ..< SEGS {
			next := (i + 1) % SEGS
			indices[i * 3 + 0] = 0
			indices[i * 3 + 1] = c.int(i + 1)
			indices[i * 3 + 2] = c.int(next + 1)
		}
		sdl.RenderGeometry(r, nil, raw_data(verts[:]), len(verts), raw_data(indices[:]), len(indices))
	}
	if g.stroke.a > 0 && g.stroke_width > 0 {
		dx := min(rx, g.stroke_width * sx)
		dy := min(ry, g.stroke_width * sy)
		irx := max(f32(0), rx - dx)
		iry := max(f32(0), ry - dy)
		sc := to_fcolor(g.stroke)
		verts: [SEGS * 2]sdl.Vertex
		for i in 0 ..< SEGS {
			t := f32(i) * (2.0 * math.PI / f32(SEGS))
			ip := rotate_fpoint({center.x + irx * math.cos(t), center.y + iry * math.sin(t)}, center, cs, sn)
			verts[i] = {position = outer[i], color = sc}
			verts[SEGS + i] = {position = ip, color = sc}
		}
		indices: [SEGS * 6]c.int
		for i in 0 ..< SEGS {
			next := (i + 1) % SEGS
			o0, o1 := c.int(i), c.int(next)
			i0, i1 := c.int(SEGS + i), c.int(SEGS + next)
			indices[i * 6 + 0] = o0
			indices[i * 6 + 1] = o1
			indices[i * 6 + 2] = i1
			indices[i * 6 + 3] = o0
			indices[i * 6 + 4] = i1
			indices[i * 6 + 5] = i0
		}
		sdl.RenderGeometry(r, nil, raw_data(verts[:]), len(verts), raw_data(indices[:]), len(indices))
	}
}

draw_line :: proc(r: ^sdl.Renderer, b: sdl.FRect, g: Graphic, sx, sy: f32, angle: f32 = 0) {
	if g.stroke.a == 0 || !(g.stroke_width > 0) { return }
	a := sdl.FPoint{b.x+b.w*g.start.x, b.y+b.h*g.start.y}
	z := sdl.FPoint{b.x+b.w*g.end.x, b.y+b.h*g.end.y}
	if angle != 0 {
		rad := angle * (math.PI / 180.0)
		cs := math.cos(rad)
		sn := math.sin(rad)
		center := sdl.FPoint{b.x + b.w * 0.5, b.y + b.h * 0.5}
		a = rotate_fpoint(a, center, cs, sn)
		z = rotate_fpoint(z, center, cs, sn)
	}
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

graphic_draw :: proc(h: ^Host, el: dagda.Resolved_Element, b: sdl.FRect, sx, sy: f32, opacity: f32 = 1) {
	if !(b.w > 0 && b.h > 0) || opacity <= 0 { return }
	angle := dagda.rotation_of(h.frame, el.info.id)
	for g_raw in h.app.graphics {
		if g_raw.id != el.info.id { continue }
		g := transition_graphic_of(h, el.info.id, g_raw, opacity)
		r := h.renderer
		if el.kind == .Image {
			draw_image(h, g, b, sx, sy, angle, opacity)
			return
		}
		// Bound raster work to visible pixels; expand clip to rotated AABB when rotated.
		clip_box := b
		if angle != 0 {
			aabb := dagda.rotated_aabb({b.x, b.y, b.w, b.h}, angle)
			clip_box = {aabb.x, aabb.y, aabb.width, aabb.height}
		}
		clip := intersect_sdl_rect(canvas_clip_rect(clip_box), canvas_clip_rect({0,0,h.viewport.width*sx,h.viewport.height*sy}))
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
		scale := frame_canvas_scale(h.frame, el.zoomed)
		if el.kind == .Line {
			draw_line(r, b, g, scale*sx, scale*sy, angle)
		} else if angle != 0 {
			if el.kind == .Ellipse {
				draw_rotated_ellipse(r, b, g, scale*sx, scale*sy, angle)
			} else {
				draw_rotated_rect(r, b, g, scale*sx, scale*sy, angle)
			}
		} else {
			draw_contour(r, b, g, el.kind == .Ellipse, scale*sx, scale*sy, clip)
		}
		return
	}
}
