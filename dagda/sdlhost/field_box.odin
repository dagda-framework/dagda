package sdlhost

import "core:c"
import "core:math"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Rounded corners and borderless box mode for editable text fields (#397).
//
// Fields that omit corner_radius and box (or set corner_radius = 0 with
// box = .Box) take the legacy sharp-rectangle path byte-identically. Positive
// corner_radius reuses draw_contour (anti-aliased filled/stroked rounded
// rectangles matching Button_Style and Graphic) and draw_gradient_fill, clips
// selection/preedit/caret against the concentric inner rounded contour with
// matching 16-subrow anti-aliasing, and clips text/glyphs via pairwise-disjoint
// scissor strips only when content reaches one of the four corner caps.
//
// box = .None suppresses the background fill, resting border, and focus border
// (including the default sharp focus rectangle) so apps can place an editable
// field inside their own rounded container; focus remains visible through the
// caret, active selection highlight, and IME preedit decoration.

@(private = "package")
Rounded_Clip :: struct {
	active:       bool,
	inner:        sdl.FRect,          // rounded inner clip box in device pixels
	rx, ry:       f32,                // inner corner radii in device pixels
	corner_style: dagda.Corner_Style, // corner curve style (#441)
}

// field_box_style returns the resolved box mode, corner radius (in logical
// points, 0 when omitted), and corner style for id in frame. Fast-paths with
// zero work when frame.field_styles is empty.
@(private = "package")
field_box_style :: proc(frame: dagda.Frame, id: dagda.Object_Id) -> (box: dagda.Field_Box, radius: f32, corner_style: dagda.Corner_Style) {
	if len(frame.field_styles) == 0 {
		return .Box, 0, .Circular
	}
	fs, ok := dagda.field_style_of(frame, id)
	if !ok {
		return .Box, 0, .Circular
	}
	box = fs.box.? or_else .Box
	if r, has_r := dagda.field_style_corner_radius(fs); has_r {
		radius = r
	}
	return box, radius, fs.corner_style
}

// field_draw_box paints an editable field's background fill, resting border,
// and focus border according to Field_Style.box and Field_Style.corner_radius.
// Returns the inner Rounded_Clip (active only when the inner box has positive
// corner radii) and any custom interior clip inset in device pixels.
@(private = "package")
field_draw_box :: proc(
	h: ^Host,
	id: dagda.Object_Id,
	box: sdl.FRect,
	box_px: sdl.FRect,
	zoomed: bool,
	focused: bool,
	palette: Editing_Draw_Palette,
	scale_x, scale_y: f32,
	skip_gradient: bool,
	box_mode: dagda.Field_Box,
	radius: f32,
	corner_style: dagda.Corner_Style = .Circular,
) -> (rclip: Rounded_Clip, inset_x, inset_y: f32, has_custom_inset: bool) {
	r := h.renderer

	// Borderless / transparent box mode: paint no fill, no resting border,
	// and no focus border. If corner_radius is set, still clip interior
	// content (selection, caret, text) to the rounded bounds.
	if box_mode == .None {
		if radius > 0 && box_px.w > 0 && box_px.h > 0 {
			cs := frame_canvas_scale(h.frame, zoomed)
			sx, sy := cs * scale_x, cs * scale_y
			rx := clamp(radius * sx, 0, box_px.w * 0.5)
			ry := clamp(radius * sy, 0, box_px.h * 0.5)
			if rx > 0 && ry > 0 {
				// Keep the same text clip inset as a borderless field without a
				// radius (TEXT_BOX_CLIP_INSET), so adding a radius never lets
				// text run closer to the edge.
				return {active = true, inner = box_px, rx = rx, ry = ry, corner_style = corner_style}, TEXT_BOX_CLIP_INSET * scale_x, TEXT_BOX_CLIP_INSET * scale_y, true
			}
		}
		return {}, 0, 0, false
	}

	// Default sharp box path: byte-identical to pre-#397 behavior.
	if !(radius > 0) {
		b := box_px
		if grad, has_grad := dagda.gradient_of(h.frame, id); has_grad {
			if !skip_gradient {
				bg_clip := canvas_clip_rect(b)
				prev_clip: sdl.Rect
				if sdl.RenderClipEnabled(r) {
					sdl.GetRenderClipRect(r, &prev_clip)
					bg_clip = intersect_sdl_rect(bg_clip, prev_clip)
				}
				if bg_clip.w > 0 && bg_clip.h > 0 {
					el_proxy := dagda.Resolved_Element{info = {id = id}, kind = .Label}
					_ = draw_gradient_fill(h, el_proxy, b, grad, 0, nil, scale_x, scale_y, 0, 1, bg_clip)
				}
			}
		} else {
			fill_rect_with_alpha(r, &b, palette.background)
		}
		if !focused {
			stroke_rect_with_alpha(r, &b, palette.border)
		} else {
			set_edit_color(r, palette.focus_border)
			stroke_rect_snapped(r, b)
			inner_px := scale_frect(sdl.FRect{x = box.x + 1, y = box.y + 1, w = max(box.w - 2, 0), h = max(box.h - 2, 0)}, scale_x, scale_y)
			stroke_rect_snapped(r, inner_px)
		}
		return {}, 0, 0, false
	}

	// Rounded box path (radius > 0, box_mode == .Box).
	cs := frame_canvas_scale(h.frame, zoomed)
	sx, sy := cs * scale_x, cs * scale_y
	border_col := focused ? palette.focus_border : palette.border
	if hb, ok := palette.hover_border.?; ok && !focused && h.has_hovered && h.hovered_id == id {
		border_col = hb
	}
	stroke_w: f32 = focused ? 2 : 1

	draw_rounded_contour :: proc(r: ^sdl.Renderer, box_px: sdl.FRect, g: Graphic, sx, sy: f32) {
		if g.fill.a == 0 && g.stroke.a == 0 {
			return
		}
		clip := canvas_outer_rect(box_px)
		previous: sdl.Rect
		had_clip := sdl.RenderClipEnabled(r)
		if had_clip {
			_ = sdl.GetRenderClipRect(r, &previous)
			clip = intersect_sdl_rect(clip, previous)
		}
		if clip.w <= 0 || clip.h <= 0 {
			return
		}
		_ = sdl.SetRenderClipRect(r, &clip)
		old_blend: sdl.BlendMode
		if !sdl.GetRenderDrawBlendMode(r, &old_blend) {
			old_blend = {}
		}
		_ = sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)
		draw_contour(r, box_px, g, false, sx, sy, clip)
		_ = sdl.SetRenderDrawBlendMode(r, old_blend)
		text_box_pop_clip(r, previous, had_clip)
	}

	if grad, has_grad := dagda.gradient_of(h.frame, id); has_grad {
		if !skip_gradient {
			bg_clip := canvas_clip_rect(box_px)
			prev_clip: sdl.Rect
			if sdl.RenderClipEnabled(r) {
				_ = sdl.GetRenderClipRect(r, &prev_clip)
				bg_clip = intersect_sdl_rect(bg_clip, prev_clip)
			}
			if bg_clip.w > 0 && bg_clip.h > 0 {
				el_proxy := dagda.Resolved_Element{info = {id = id}, kind = .Label}
				_ = draw_gradient_fill(h, el_proxy, box_px, grad, radius, nil, sx, sy, 0, 1, bg_clip, corner_style)
			}
		}
		if border_col.a > 0 {
			g := Graphic{
				stroke        = {border_col.r, border_col.g, border_col.b, border_col.a},
				stroke_width  = stroke_w,
				corner_radius = radius,
				corner_style  = corner_style,
			}
			draw_rounded_contour(r, box_px, g, sx, sy)
		}
	} else {
		g := Graphic{
			fill          = {palette.background.r, palette.background.g, palette.background.b, palette.background.a},
			stroke        = {border_col.r, border_col.g, border_col.b, border_col.a},
			stroke_width  = border_col.a > 0 ? stroke_w : 0,
			corner_radius = radius,
			corner_style  = corner_style,
		}
		draw_rounded_contour(r, box_px, g, sx, sy)
	}

	rx := clamp(radius * sx, 0, box_px.w * 0.5)
	ry := clamp(radius * sy, 0, box_px.h * 0.5)
	dx := border_col.a > 0 ? min(box_px.w * 0.5, stroke_w * sx) : 0
	dy := border_col.a > 0 ? min(box_px.h * 0.5, stroke_w * sy) : 0
	ix := max(dx, TEXT_BOX_CLIP_INSET * scale_x)
	iy := max(dy, TEXT_BOX_CLIP_INSET * scale_y)
	ib := sdl.FRect{
		x = box_px.x + ix,
		y = box_px.y + iy,
		w = max(0, box_px.w - 2 * ix),
		h = max(0, box_px.h - 2 * iy),
	}
	irx := max(0, rx - ix)
	iry := max(0, ry - iy)
	if irx > 0 && iry > 0 && ib.w > 0 && ib.h > 0 {
		rclip = {active = true, inner = ib, rx = irx, ry = iry, corner_style = corner_style}
	}
	return rclip, ix, iy, true
}

// field_push_interior_clip pushes the rectangular interior clip for an editable
// field and also returns the active device-pixel clip rect. When
// has_custom_inset is false, it delegates verbatim to
// text_box_push_interior_clip.
@(private = "package")
field_push_interior_clip :: proc(
	r: ^sdl.Renderer,
	bounds: dagda.Rect,
	box_px: sdl.FRect,
	scale_x, scale_y: f32,
	inset_x, inset_y: f32,
	has_custom_inset: bool,
) -> (prev_clip: sdl.Rect, prev_enabled: bool, active_clip: sdl.Rect) {
	if !has_custom_inset {
		prev_clip, prev_enabled = text_box_push_interior_clip(r, bounds, scale_x, scale_y)
		_ = sdl.GetRenderClipRect(r, &active_clip)
		return
	}
	prev_enabled = sdl.RenderClipEnabled(r)
	if prev_enabled {
		_ = sdl.GetRenderClipRect(r, &prev_clip)
	}
	cx0 := c.int(math.floor(box_px.x + inset_x))
	cy0 := c.int(math.floor(box_px.y + inset_y))
	cx1 := c.int(math.ceil(box_px.x + box_px.w - inset_x))
	cy1 := c.int(math.ceil(box_px.y + box_px.h - inset_y))
	active_clip = sdl.Rect{x = cx0, y = cy0, w = max(cx1 - cx0, 0), h = max(cy1 - cy0, 0)}
	if prev_enabled {
		active_clip = intersect_sdl_rect(prev_clip, active_clip)
	}
	_ = sdl.SetRenderClipRect(r, &active_clip)
	return
}

// field_fill_rect_clipped fills a device-pixel rectangle (selection highlight,
// preedit background/underline, or caret) clipped against rclip's inner rounded
// contour with 16-subrow anti-aliasing matching draw_contour. When rclip is
// inactive, it runs the exact legacy set_edit_color + fill_rect_snapped path.
@(private = "package")
field_fill_rect_clipped :: proc(r: ^sdl.Renderer, rect: sdl.FRect, color: sdl.Color, rclip: Rounded_Clip) {
	if !rclip.active {
		set_edit_color(r, color)
		fill_rect_snapped(r, rect)
		return
	}
	if color.a == 0 {
		return
	}
	snapped, ok := snap_fill_rect(rect)
	if !ok {
		return
	}
	ib := rclip.inner
	sx0 := max(snapped.x, ib.x)
	sy0 := max(snapped.y, ib.y)
	sx1 := min(snapped.x + snapped.w, ib.x + ib.w)
	sy1 := min(snapped.y + snapped.h, ib.y + ib.h)
	if sx1 <= sx0 || sy1 <= sy0 {
		return
	}

	// Fast path: clear of all four corner caps.
	reach_x := dagda.corner_style_reach(rclip.rx, ib.w, rclip.corner_style)
	reach_y := dagda.corner_style_reach(rclip.ry, ib.h, rclip.corner_style)
	in_vert_cap := sy0 < ib.y + reach_y || sy1 > ib.y + ib.h - reach_y
	in_horiz_cap := sx0 < ib.x + reach_x || sx1 > ib.x + ib.w - reach_x
	if !in_vert_cap || !in_horiz_cap {
		s := sdl.FRect{x = sx0, y = sy0, w = sx1 - sx0, h = sy1 - sy0}
		fill_rect_with_alpha(r, &s, color)
		return
	}

	row_y0 := c.int(math.floor(sy0))
	row_y1 := c.int(math.ceil(sy1))
	col_x0 := c.int(math.floor(sx0))
	col_x1 := c.int(math.ceil(sx1))
	if sdl.RenderClipEnabled(r) {
		clip: sdl.Rect
		_ = sdl.GetRenderClipRect(r, &clip)
		row_y0 = max(row_y0, clip.y)
		row_y1 = min(row_y1, clip.y + clip.h)
		col_x0 = max(col_x0, clip.x)
		col_x1 = min(col_x1, clip.x + clip.w)
	}
	if row_y1 <= row_y0 || col_x1 <= col_x0 {
		return
	}

	old_blend: sdl.BlendMode
	if !sdl.GetRenderDrawBlendMode(r, &old_blend) {
		old_blend = {}
	}
	_ = sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)
	defer _ = sdl.SetRenderDrawBlendMode(r, old_blend)

	// Merge contiguous rows that lie completely on the straight middle band
	// into one solid rectangle.
	mid_y0 := max(row_y0, c.int(math.ceil(ib.y + reach_y)))
	mid_y1 := min(row_y1, c.int(math.floor(ib.y + ib.h - reach_y)))
	mid_y0 = max(mid_y0, c.int(math.ceil(sy0)))
	mid_y1 = min(mid_y1, c.int(math.floor(sy1)))

	paint_cap_rows :: proc(
		r: ^sdl.Renderer,
		y_start, y_end: c.int,
		col_x0, col_x1: c.int,
		sx0, sy0, sx1, sy1: f32,
		ib: sdl.FRect,
		irx, iry: f32,
		corner_style: dagda.Corner_Style,
		color: sdl.Color,
	) {
		for iy in y_start ..< y_end {
			y := f32(iy)
			sub_l, sub_r: [CONTOUR_SUBROWS]f32
			sub_ok: [CONTOUR_SUBROWS]bool
			any_ok := false
			lmin, rmax := f32(math.F32_MAX), f32(-math.F32_MAX)
			for k in 0 ..< CONTOUR_SUBROWS {
				sy := y + (f32(k) + 0.5) / CONTOUR_SUBROWS
				if sy < sy0 || sy >= sy1 {
					continue
				}
				cl, cr, cok := contour_extent(sy - ib.y, ib.x, ib.w, ib.h, irx, iry, corner_style)
				if !cok {
					continue
				}
				l := max(cl, sx0)
				rr := min(cr, sx1)
				if rr > l {
					sub_l[k], sub_r[k], sub_ok[k] = l, rr, true
					any_ok = true
					lmin = min(lmin, l)
					rmax = max(rmax, rr)
				}
			}
			if !any_ok {
				continue
			}
			x0 := max(col_x0, c.int(math.floor(lmin)))
			x1 := min(col_x1, c.int(math.ceil(rmax)))
			run_x := x0
			run_a: u8 = 0
			for ix in x0 ..< x1 {
				px := f32(ix)
				cov: f32 = 0
				for k in 0 ..< CONTOUR_SUBROWS {
					if sub_ok[k] {
						cov += max(0, min(sub_r[k], px + 1) - max(sub_l[k], px))
					}
				}
				cov /= CONTOUR_SUBROWS
				a := u8(clamp(math.round(cov * f32(color.a)), 0, 255))
				if a != run_a {
					if run_a > 0 {
						sdl.SetRenderDrawColor(r, color.r, color.g, color.b, run_a)
						span := sdl.FRect{x = f32(run_x), y = y, w = f32(ix - run_x), h = 1}
						sdl.RenderFillRect(r, &span)
					}
					run_x = ix
					run_a = a
				}
			}
			if run_a > 0 {
				sdl.SetRenderDrawColor(r, color.r, color.g, color.b, run_a)
				span := sdl.FRect{x = f32(run_x), y = y, w = f32(x1 - run_x), h = 1}
				sdl.RenderFillRect(r, &span)
			}
		}
	}

	if mid_y1 > mid_y0 {
		paint_cap_rows(r, row_y0, mid_y0, col_x0, col_x1, sx0, sy0, sx1, sy1, ib, rclip.rx, rclip.ry, rclip.corner_style, color)
		mx0 := max(f32(col_x0), math.ceil(sx0 - 0.5))
		mx1 := min(f32(col_x1), math.ceil(sx1 - 0.5))
		if mx1 > mx0 {
			sdl.SetRenderDrawColor(r, color.r, color.g, color.b, color.a)
			mid := sdl.FRect{x = mx0, y = f32(mid_y0), w = mx1 - mx0, h = f32(mid_y1 - mid_y0)}
			sdl.RenderFillRect(r, &mid)
		}
		paint_cap_rows(r, mid_y1, row_y1, col_x0, col_x1, sx0, sy0, sx1, sy1, ib, rclip.rx, rclip.ry, rclip.corner_style, color)
	} else {
		paint_cap_rows(r, row_y0, row_y1, col_x0, col_x1, sx0, sy0, sx1, sy1, ib, rclip.rx, rclip.ry, rclip.corner_style, color)
	}
}

// field_fill_rounded_rect_clipped fills a device-pixel rounded rectangle
// (radii rx, ry) clipped against rclip's inner rounded contour with 16-subrow
// anti-aliasing matching draw_contour and field_fill_rect_clipped (#460).
@(private = "package")
field_fill_rounded_rect_clipped :: proc(
	r: ^sdl.Renderer,
	phys: sdl.FRect,
	rx, ry: f32,
	color: dagda.Color,
	rclip: Rounded_Clip,
) {
	if color.a == 0 || !(phys.w > 0) || !(phys.h > 0) {
		return
	}
	ib := rclip.inner
	bx0 := max(phys.x, ib.x)
	by0 := max(phys.y, ib.y)
	bx1 := min(phys.x + phys.w, ib.x + ib.w)
	by1 := min(phys.y + phys.h, ib.y + ib.h)
	if bx1 <= bx0 || by1 <= by0 {
		return
	}
	row_y0 := c.int(math.floor(by0))
	row_y1 := c.int(math.ceil(by1))
	col_x0 := c.int(math.floor(bx0))
	col_x1 := c.int(math.ceil(bx1))
	if sdl.RenderClipEnabled(r) {
		clip: sdl.Rect
		_ = sdl.GetRenderClipRect(r, &clip)
		row_y0 = max(row_y0, clip.y)
		row_y1 = min(row_y1, clip.y + clip.h)
		col_x0 = max(col_x0, clip.x)
		col_x1 = min(col_x1, clip.x + clip.w)
	}
	if row_y1 <= row_y0 || col_x1 <= col_x0 {
		return
	}

	old_blend: sdl.BlendMode
	if !sdl.GetRenderDrawBlendMode(r, &old_blend) {
		old_blend = {}
	}
	_ = sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)
	defer _ = sdl.SetRenderDrawBlendMode(r, old_blend)

	for iy in row_y0 ..< row_y1 {
		y := f32(iy)
		sub_l, sub_r: [CONTOUR_SUBROWS]f32
		sub_ok: [CONTOUR_SUBROWS]bool
		any_ok := false
		lmin, rmax := f32(math.F32_MAX), f32(-math.F32_MAX)
		for k in 0 ..< CONTOUR_SUBROWS {
			sy := y + (f32(k) + 0.5) / CONTOUR_SUBROWS
			pl, pr, pok := contour_extent(sy - phys.y, phys.x, phys.w, phys.h, rx, ry)
			if !pok {
				continue
			}
			cl, cr, cok := contour_extent(sy - ib.y, ib.x, ib.w, ib.h, rclip.rx, rclip.ry, rclip.corner_style)
			if !cok {
				continue
			}
			l := max(pl, cl)
			rr := min(pr, cr)
			if rr > l {
				sub_l[k], sub_r[k], sub_ok[k] = l, rr, true
				any_ok = true
				lmin = min(lmin, l)
				rmax = max(rmax, rr)
			}
		}
		if !any_ok {
			continue
		}
		x0 := max(col_x0, c.int(math.floor(lmin)))
		x1 := min(col_x1, c.int(math.ceil(rmax)))
		run_x := x0
		run_a: u8 = 0
		for ix in x0 ..< x1 {
			px := f32(ix)
			cov: f32 = 0
			for k in 0 ..< CONTOUR_SUBROWS {
				if sub_ok[k] {
					cov += max(0, min(sub_r[k], px + 1) - max(sub_l[k], px))
				}
			}
			cov /= CONTOUR_SUBROWS
			a := u8(clamp(math.round(cov * f32(color.a)), 0, 255))
			if a != run_a {
				if run_a > 0 {
					sdl.SetRenderDrawColor(r, color.r, color.g, color.b, run_a)
					span := sdl.FRect{x = f32(run_x), y = y, w = f32(ix - run_x), h = 1}
					sdl.RenderFillRect(r, &span)
				}
				run_x = ix
				run_a = a
			}
		}
		if run_a > 0 {
			sdl.SetRenderDrawColor(r, color.r, color.g, color.b, run_a)
			span := sdl.FRect{x = f32(run_x), y = y, w = f32(x1 - run_x), h = 1}
			sdl.RenderFillRect(r, &span)
		}
	}
}

// draw_text_background_chip fills one text background chip (for a Text_Link or
// Text_Style highlight with background_radius or background_padding set, #460),
// scaling radius_pt by (sx, sy) and clamping to half the chip width/height.
// Uses draw_contour's 16-subrow anti-aliasing and clips against rclip when
// inside a rounded editable field.
@(private = "package")
draw_text_background_chip :: proc(
	r: ^sdl.Renderer,
	phys: sdl.FRect,
	color: dagda.Color,
	radius_pt: f32,
	sx, sy: f32,
	rclip: Rounded_Clip = {},
) {
	if color.a == 0 || !(phys.w > 0) || !(phys.h > 0) {
		return
	}
	rx := radius_pt > 0 ? clamp(radius_pt * sx, 0, phys.w * 0.5) : 0
	ry := radius_pt > 0 ? clamp(radius_pt * sy, 0, phys.h * 0.5) : 0

	if rx <= 0 || ry <= 0 {
		if rclip.active {
			field_fill_rect_clipped(r, phys, {color.r, color.g, color.b, color.a}, rclip)
		} else if snapped, ok := snap_fill_rect(phys); ok {
			fill_rect_with_alpha(r, &snapped, {color.r, color.g, color.b, color.a})
		}
		return
	}

	if rclip.active {
		ib := rclip.inner
		bx0 := max(phys.x, ib.x)
		by0 := max(phys.y, ib.y)
		bx1 := min(phys.x + phys.w, ib.x + ib.w)
		by1 := min(phys.y + phys.h, ib.y + ib.h)
		if bx1 <= bx0 || by1 <= by0 {
			return
		}
		outside_ib := phys.x < ib.x || phys.y < ib.y || phys.x + phys.w > ib.x + ib.w || phys.y + phys.h > ib.y + ib.h
		reach_x := dagda.corner_style_reach(rclip.rx, ib.w, rclip.corner_style)
		reach_y := dagda.corner_style_reach(rclip.ry, ib.h, rclip.corner_style)
		in_vert_cap := by0 < ib.y + reach_y || by1 > ib.y + ib.h - reach_y
		in_horiz_cap := bx0 < ib.x + reach_x || bx1 > ib.x + ib.w - reach_x
		if outside_ib || (in_vert_cap && in_horiz_cap) {
			field_fill_rounded_rect_clipped(r, phys, rx, ry, color, rclip)
			return
		}
	}

	clip := canvas_outer_rect(phys)
	if sdl.RenderClipEnabled(r) {
		prev: sdl.Rect
		_ = sdl.GetRenderClipRect(r, &prev)
		clip = intersect_sdl_rect(clip, prev)
	}
	if clip.w <= 0 || clip.h <= 0 {
		return
	}
	old_blend: sdl.BlendMode
	if !sdl.GetRenderDrawBlendMode(r, &old_blend) {
		old_blend = {}
	}
	_ = sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)
	g := Graphic{
		fill          = color,
		corner_radius = radius_pt,
	}
	draw_contour(r, phys, g, false, sx, sy, clip)
	_ = sdl.SetRenderDrawBlendMode(r, old_blend)
}

// field_rounded_clip_regions partitions the intersection of base_clip and the
// vertical content band [content_y0, content_y1) into pairwise-disjoint device
// pixel rectangles whose pixel centres lie inside rclip's rounded inner box.
// Returns false when the band stays clear of the four corner caps (so the
// caller can paint once under base_clip without splitting).
@(private = "package")
field_rounded_clip_regions :: proc(
	rclip: Rounded_Clip,
	base_clip: sdl.Rect,
	content_y0, content_y1: c.int,
	out: ^[dynamic]sdl.Rect,
	content_x0: Maybe(c.int) = nil,
	content_x1: Maybe(c.int) = nil,
) -> bool {
	clear(out)
	if !rclip.active || base_clip.w <= 0 || base_clip.h <= 0 {
		return false
	}
	ib := rclip.inner
	irx, iry := rclip.rx, rclip.ry
	cstyle := rclip.corner_style
	reach_x := dagda.corner_style_reach(irx, ib.w, cstyle)
	reach_y := dagda.corner_style_reach(iry, ib.h, cstyle)

	cy0 := max(content_y0, base_clip.y)
	cy1 := min(content_y1, base_clip.y + base_clip.h)
	if cy1 <= cy0 {
		return false
	}

	y_top_in := c.int(math.ceil(ib.y + reach_y))
	y_bot_in := c.int(math.floor(ib.y + ib.h - reach_y))
	if y_top_in > y_bot_in {
		mid_y := c.int(math.round(ib.y + ib.h * 0.5))
		y_top_in = mid_y
		y_bot_in = mid_y
	}
	if cy0 >= y_top_in && cy1 <= y_bot_in {
		return false
	}

	x_left_in := c.int(math.ceil(ib.x + reach_x))
	x_right_in := c.int(math.floor(ib.x + ib.w - reach_x))
	cx0 := content_x0.? or_else base_clip.x
	cx1 := content_x1.? or_else (base_clip.x + base_clip.w)
	cx0 = max(cx0, base_clip.x)
	cx1 = min(cx1, base_clip.x + base_clip.w)
	if cx1 <= cx0 {
		return false
	}
	if x_left_in < x_right_in && cx0 >= x_left_in && cx1 <= x_right_in {
		return false
	}

	append_merged :: proc(out: ^[dynamic]sdl.Rect, rect: sdl.Rect) {
		if rect.w <= 0 || rect.h <= 0 {
			return
		}
		if n := len(out); n > 0 {
			prev := &out[n - 1]
			if prev.x == rect.x && prev.w == rect.w && prev.y + prev.h == rect.y {
				prev.h += rect.h
				return
			}
		}
		append(out, rect)
	}

	emit_cap :: proc(
		out: ^[dynamic]sdl.Rect,
		cap_y0, cap_y1: c.int,
		cx0, cx1, x_left_in, x_right_in: c.int,
		ib: sdl.FRect,
		irx, iry: f32,
		cstyle: dagda.Corner_Style,
	) {
		if cap_y1 <= cap_y0 {
			return
		}
		if x_left_in < x_right_in {
			// Straight center of this cap.
			c0 := max(cx0, x_left_in)
			c1 := min(cx1, x_right_in)
			if c1 > c0 {
				append(out, sdl.Rect{x = c0, y = cap_y0, w = c1 - c0, h = cap_y1 - cap_y0})
			}
			// Left corner strips (only if content reaches left corner).
			if cx0 < x_left_in {
				for y in cap_y0 ..< cap_y1 {
					left, _, ok := contour_extent(f32(y) + 0.5 - ib.y, ib.x, ib.w, ib.h, irx, iry, cstyle)
					if !ok { continue }
					lx0 := max(cx0, c.int(math.ceil(left - 0.5)))
					lx1 := min(cx1, x_left_in)
					if lx1 > lx0 {
						append_merged(out, sdl.Rect{x = lx0, y = y, w = lx1 - lx0, h = 1})
					}
				}
			}
			// Right corner strips (only if content reaches right corner).
			if cx1 > x_right_in {
				for y in cap_y0 ..< cap_y1 {
					_, right, ok := contour_extent(f32(y) + 0.5 - ib.y, ib.x, ib.w, ib.h, irx, iry, cstyle)
					if !ok { continue }
					rx0 := max(cx0, x_right_in)
					rx1 := min(cx1, c.int(math.ceil(right - 0.5)))
					if rx1 > rx0 {
						append_merged(out, sdl.Rect{x = rx0, y = y, w = rx1 - rx0, h = 1})
					}
				}
			}
		} else {
			// Narrow/circular cap where left and right arcs meet: emit one
			// clipped span per row directly.
			for y in cap_y0 ..< cap_y1 {
				left, right, ok := contour_extent(f32(y) + 0.5 - ib.y, ib.x, ib.w, ib.h, irx, iry, cstyle)
				if !ok { continue }
				sx0 := max(cx0, c.int(math.ceil(left - 0.5)))
				sx1 := min(cx1, c.int(math.ceil(right - 0.5)))
				if sx1 > sx0 {
					append_merged(out, sdl.Rect{x = sx0, y = y, w = sx1 - sx0, h = 1})
				}
			}
		}
	}

	// 1. Top cap.
	emit_cap(out, cy0, min(cy1, y_top_in), cx0, cx1, x_left_in, x_right_in, ib, irx, iry, cstyle)
	// 2. Middle straight band.
	my0 := max(cy0, y_top_in)
	my1 := min(cy1, y_bot_in)
	if my1 > my0 {
		append(out, sdl.Rect{x = cx0, y = my0, w = cx1 - cx0, h = my1 - my0})
	}
	// 3. Bottom cap.
	emit_cap(out, max(cy0, y_bot_in), cy1, cx0, cx1, x_left_in, x_right_in, ib, irx, iry, cstyle)
	return true
}
