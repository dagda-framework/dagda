package dagda

import "core:math"

// Canvas geometry: an app declares a logical canvas size and
// places elements with rectangles in canvas coordinates. The
// canvas is scaled uniformly (aspect preserved) to fit the
// viewport and centered, leaving letterbox margins when the
// aspect ratios differ.

// Opt-in region-scoped zoom and pan for a Canvas (used with resolve_canvas_zoom
// and sdlhost.App.canvas_zoom). Leave scale <= 0 (the zero value) to disable
// zoom and keep the default whole-canvas fit. When active, elements not listed
// in chrome_ids are scaled about region's centre, shifted by -pan in canvas
// coordinates, and clipped to region; elements listed in chrome_ids stay in
// the unzoomed base canvas coordinates and are not clipped to region.
Canvas_Zoom :: struct {
	scale:      f32,         // zoom factor relative to the fitted canvas (e.g. 0.5, 1.0, 2.0)
	pan:        Point,       // camera offset in canvas coordinates relative to region centre
	region:     Rect,        // clip/viewport rect in canvas coordinates; zero-size means full canvas
	chrome_ids: []Object_Id, // optional stable IDs that stay unzoomed and unclipped (Object_Id 0 is valid)
}

// An element placed on a canvas. The app supplies the stable ID,
// semantic role, and its rectangle in canvas coordinates.
Canvas_Focus :: enum {Auto, Composite, Child, Composite_Part}

Canvas_Element :: struct {
	info:   Object_Info,
	kind:   Element_Kind,
	text:   string,
	bounds: Rect, // canvas coordinates
	// disabled: a .Button shown but not usable, exactly as Element.disabled.
	disabled: bool,
	focus: Canvas_Focus,
	focus_owner: Object_Id, // Tab traversal for a Composite_Part resumes from this composite
}

// A logical canvas: its declared size plus its placed elements.
// Views and their strings are borrowed exactly as in View.
Canvas :: struct {
	size:     Size, // logical canvas dimensions
	elements: []Canvas_Element,
}

// The affine map between canvas and window coordinates for one
// viewport: window = offset + canvas * scale.
Canvas_Transform :: struct {
	scale:    f32,
	offset:   Point,
	canvas:   Size,
	viewport: Size,
}

// canvas_transform computes the uniform, centered fit of a
// canvas into a viewport. A zero-sized canvas or viewport is
// safe and yields a zero scale that maps and hits nothing.
canvas_transform :: proc(canvas: Size, viewport: Size) -> Canvas_Transform {
	if canvas.width <= 0 || canvas.height <= 0 || viewport.width <= 0 || viewport.height <= 0 {
		return {canvas = canvas, viewport = viewport}
	}
	scale := min(viewport.width / canvas.width, viewport.height / canvas.height)
	return {
		scale = scale,
		offset = {
			x = (viewport.width - canvas.width * scale) / 2,
			y = (viewport.height - canvas.height * scale) / 2,
		},
		canvas = canvas,
		viewport = viewport,
	}
}

canvas_point_to_window :: proc(t: Canvas_Transform, p: Point) -> Point {
	return {x = t.offset.x + p.x * t.scale, y = t.offset.y + p.y * t.scale}
}

canvas_rect_to_window :: proc(t: Canvas_Transform, r: Rect) -> Rect {
	origin := canvas_point_to_window(t, {x = r.x, y = r.y})
	return {x = origin.x, y = origin.y, width = r.width * t.scale, height = r.height * t.scale}
}

// window_point_to_canvas is the inverse mapping. It reports
// false for points in the letterbox (outside the scaled canvas),
// on the far canvas edge, or when the transform has zero scale,
// so pointer input and inspection always agree.
window_point_to_canvas :: proc(t: Canvas_Transform, p: Point) -> (Point, bool) {
	if t.scale <= 0 {
		return {}, false
	}
	canvas_p := Point{x = (p.x - t.offset.x) / t.scale, y = (p.y - t.offset.y) / t.scale}
	if canvas_p.x < 0 || canvas_p.y < 0 || canvas_p.x >= t.canvas.width || canvas_p.y >= t.canvas.height {
		return {}, false
	}
	return canvas_p, true
}

// canvas_zoom_transform derives the effective transform and clip rectangles for
// an opt-in Canvas_Zoom from the fitted base Canvas_Transform. When zoom is
// inactive (scale <= 0 or non-finite, or base has zero scale) active is false.
canvas_zoom_transform :: proc(base: Canvas_Transform, zoom: Canvas_Zoom) -> (zt: Canvas_Transform, clip_win: Rect, clip_canvas: Rect, active: bool) {
	if base.scale <= 0 || !(zoom.scale > 0) || math.is_inf(zoom.scale) || math.is_nan(zoom.pan.x) || math.is_nan(zoom.pan.y) || math.is_inf(zoom.pan.x) || math.is_inf(zoom.pan.y) {
		return base, {}, {}, false
	}
	region := zoom.region
	if region.width <= 0 || region.height <= 0 {
		region = {0, 0, base.canvas.width, base.canvas.height}
	}
	rx0 := clamp(region.x, 0, base.canvas.width)
	ry0 := clamp(region.y, 0, base.canvas.height)
	rx1 := clamp(region.x + region.width, rx0, base.canvas.width)
	ry1 := clamp(region.y + region.height, ry0, base.canvas.height)
	clip_canvas = {x = rx0, y = ry0, width = rx1 - rx0, height = ry1 - ry0}
	clip_win = canvas_rect_to_window(base, clip_canvas)

	cx := region.x + region.width * 0.5
	cy := region.y + region.height * 0.5
	eff_scale := base.scale * zoom.scale
	eff_offset := Point{
		x = base.offset.x + (cx - (cx + zoom.pan.x) * zoom.scale) * base.scale,
		y = base.offset.y + (cy - (cy + zoom.pan.y) * zoom.scale) * base.scale,
	}
	zt = {
		scale    = eff_scale,
		offset   = eff_offset,
		canvas   = base.canvas,
		viewport = base.viewport,
	}
	// Intersect the region viewport with the transformed document sheet so
	// zoomed painting and hit-testing agree with window_point_to_canvas and
	// visible_canvas_bounds (e.g. at 50% zoom, off-sheet elements cannot be
	// hit or painted in the zoomed-out margin outside [0, canvas.size)).
	sheet_win := canvas_rect_to_window(zt, {0, 0, base.canvas.width, base.canvas.height})
	ix0 := max(clip_win.x, sheet_win.x)
	iy0 := max(clip_win.y, sheet_win.y)
	ix1 := min(clip_win.x + clip_win.width, sheet_win.x + sheet_win.width)
	iy1 := min(clip_win.y + clip_win.height, sheet_win.y + sheet_win.height)
	clip_win = {x = ix0, y = iy0, width = max(ix1 - ix0, 0), height = max(iy1 - iy0, 0)}
	return zt, clip_win, clip_canvas, true
}

@(private = "file")
id_in_slice :: proc(ids: []Object_Id, id: Object_Id) -> bool {
	for candidate in ids {
		if candidate == id {
			return true
		}
	}
	return false
}

// resolve_canvas_zoom resolves a canvas with an opt-in region-scoped zoom and
// pan transform. Elements listed in zoom.chrome_ids stay in the unzoomed base
// canvas transform; all other elements use the region zoom transform and clip.
// When zoom.scale <= 0 or non-finite, this behaves identically to resolve_canvas.
resolve_canvas_zoom :: proc(canvas: Canvas, viewport: Size, zoom: Canvas_Zoom, allocator := context.allocator) -> (Frame, bool) {
	elements, err := make([]Resolved_Element, len(canvas.elements), allocator)
	if err != nil || len(elements) != len(canvas.elements) {
		if len(elements) > 0 {
			delete(elements, allocator)
		}
		return {}, false
	}
	transform := canvas_transform(canvas.size, viewport)
	zoom_t, zoom_clip_win, zoom_clip_canvas, has_zoom := canvas_zoom_transform(transform, zoom)
	for element, i in canvas.elements {
		is_zoomed := has_zoom && !id_in_slice(zoom.chrome_ids, element.info.id)
		el_t := is_zoomed ? zoom_t : transform
		elements[i] = {
			info          = element.info,
			kind          = element.kind,
			text          = element.text,
			bounds        = canvas_rect_to_window(el_t, element.bounds),
			canvas_bounds = element.bounds,
			actions       = element_actions(element.kind, element.disabled),
			focus = element.focus,
			focus_owner = element.focus_owner,
			disabled      = element_disabled(element.kind, element.disabled),
			zoomed        = is_zoomed,
		}
	}
	if !resolved_ids_unique(elements, allocator) {
		delete(elements, allocator)
		return {}, false
	}
	return {
		elements         = elements,
		allocator        = allocator,
		transform        = transform,
		has_canvas       = true,
		has_zoom         = has_zoom,
		zoom_transform   = zoom_t,
		zoom_clip_window = zoom_clip_win,
		zoom_clip_canvas = zoom_clip_canvas,
	}, true
}

// resolve_canvas resolves a canvas for a viewport into the same
// Frame the flow layout produces: each Resolved_Element keeps
// its original canvas_bounds and gains resolved window bounds.
// Element IDs must be unique within the canvas, as in resolve.
// A zero-sized viewport resolves safely with empty window bounds.
resolve_canvas :: proc(canvas: Canvas, viewport: Size, allocator := context.allocator) -> (Frame, bool) {
	return resolve_canvas_zoom(canvas, viewport, {}, allocator)
}

// hit_test_canvas hit-tests a window point against a canvas
// frame through the same single path as hit_test and click
// (window-space clipping plus resolved window rectangles), so
// all three always agree. window_point_to_canvas remains
// available separately for document editing.
hit_test_canvas :: proc(frame: Frame, p: Point) -> (Object_Id, bool) {
	return hit_test(frame, p)
}
