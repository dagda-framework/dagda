package driver

import "core:encoding/base64"
import "core:encoding/json"
import "core:math"
import "core:strings"
import "dagda:dagda"

// View requests (issue #146) need a host that renders:
//   {"op":"tree"}               -> inspect plus where each element is painted
//   {"op":"capture"}            -> the whole window as PNG
//   {"op":"capture","id":2}     -> PNG cropped to element 2's painted pixels
//   {"op":"capture","id":2,"shadow":true} -> the same, widened to its drop shadow (#310)
// Both are read-only. Without a View_Source (a bare dispatch on a frame, or a
// host that cannot read pixels back) they answer Capture_Unavailable.
//
// Coordinates: "logical" values are window points, the space of inspect
// bounds and hit-test. "pixels" values are render-output pixels, the space of
// the PNG; pixel = logical * scale. At 1x they are equal.

// Pixel_Rect is an integer rectangle in render-output pixels.
Pixel_Rect :: struct {
	x, y, width, height: int,
}

View_Info :: struct {
	window:       dagda.Size, // logical window size, the viewport inspect uses
	pixel_width:  int,        // render output size
	pixel_height: int,
	frame_serial: u64,        // increments on every host frame rebuild
}

// View_Source lets the driver answer tree and capture. info describes the
// current frame; capture paints the current frame with the host renderer,
// reads the pixels inside rect back, and returns them PNG-encoded in memory
// owned by allocator. The zero value leaves both requests unavailable.
View_Source :: struct {
	ctx:     rawptr,
	info:    proc(ctx: rawptr) -> (View_Info, bool),
	capture: proc(ctx: rawptr, rect: Pixel_Rect, allocator := context.allocator) -> (png: []u8, ok: bool),
}

// Element_View is where one element is painted.
Element_View :: struct {
	clip:         dagda.Rect, // logical clip the element is painted under
	drawn:        dagda.Rect, // logical: bounds (rotated AABB) ∩ clip ∩ window
	drawn_pixels: Pixel_Rect, // output pixels containing every painted pixel of drawn
	visible:      bool,       // false when drawn has no area
	clip_pixels:  Pixel_Rect, // output pixels of clip (inside the window), #310
}

@(private = "file")
rect_intersect :: proc(a, b: dagda.Rect) -> dagda.Rect {
	x0 := max(a.x, b.x)
	y0 := max(a.y, b.y)
	x1 := min(a.x + a.width, b.x + b.width)
	y1 := min(a.y + a.height, b.y + b.height)
	return {x = x0, y = y0, width = max(x1 - x0, 0), height = max(y1 - y0, 0)}
}

@(private = "file")
pixel_intersect :: proc(a, b: Pixel_Rect) -> Pixel_Rect {
	x0 := max(a.x, b.x)
	y0 := max(a.y, b.y)
	x1 := min(a.x + a.width, b.x + b.width)
	y1 := min(a.y + a.height, b.y + b.height)
	return {x = x0, y = y0, width = max(x1 - x0, 0), height = max(y1 - y0, 0)}
}

// pixel_centers is the host's clip rule (sdlhost canvas_clip_rect): the
// pixels whose centres lie inside the half-open logical range.
pixel_centers :: proc(r: dagda.Rect, sx, sy: f32) -> Pixel_Rect {
	x0 := int(math.ceil(r.x * sx - 0.5))
	y0 := int(math.ceil(r.y * sy - 0.5))
	x1 := int(math.ceil((r.x + r.width) * sx - 0.5))
	y1 := int(math.ceil((r.y + r.height) * sy - 0.5))
	return {x = x0, y = y0, width = max(x1 - x0, 0), height = max(y1 - y0, 0)}
}

// pixel_outward is every pixel a rectangle touches.
pixel_outward :: proc(r: dagda.Rect, sx, sy: f32) -> Pixel_Rect {
	x0 := int(math.floor(r.x * sx))
	y0 := int(math.floor(r.y * sy))
	x1 := int(math.ceil((r.x + r.width) * sx))
	y1 := int(math.ceil((r.y + r.height) * sy))
	return {x = x0, y = y0, width = max(x1 - x0, 0), height = max(y1 - y0, 0)}
}

view_scale :: proc(info: View_Info) -> (sx, sy: f32) {
	sx, sy = 1, 1
	if info.window.width > 0 && info.pixel_width > 0 {
		sx = f32(info.pixel_width) / info.window.width
	}
	if info.window.height > 0 && info.pixel_height > 0 {
		sy = f32(info.pixel_height) / info.window.height
	}
	return
}

// element_view computes where el is painted: its bounds (the axis-aligned
// box of a rotated element), clipped like the host clips it. Host chrome and
// apps without a canvas are clipped to the window; canvas elements to the
// fitted canvas; zoomed elements also to the zoom region. Focus rings, which
// the host paints up to 3 points outside the bounds, are not included.
element_view :: proc(frame: dagda.Frame, info: View_Info, el: dagda.Resolved_Element) -> Element_View {
	sx, sy := view_scale(info)
	window := dagda.Rect{width = info.window.width, height = info.window.height}
	window_px := Pixel_Rect{width = info.pixel_width, height = info.pixel_height}
	v: Element_View
	v.clip = window
	clip_px := window_px
	if frame.has_canvas && !el.window_overlay {
		t := frame.transform
		fitted := dagda.Rect{x = t.offset.x, y = t.offset.y, width = t.canvas.width * t.scale, height = t.canvas.height * t.scale}
		v.clip = rect_intersect(fitted, window)
		clip_px = pixel_intersect(pixel_centers(fitted, sx, sy), window_px)
		if el.zoomed && frame.has_zoom {
			v.clip = rect_intersect(v.clip, frame.zoom_clip_window)
			clip_px = pixel_intersect(clip_px, pixel_centers(frame.zoom_clip_window, sx, sy))
		}
	}
	if !el.window_overlay && el.has_clip {
		v.clip = rect_intersect(v.clip, el.clip_window)
		clip_px = pixel_intersect(clip_px, pixel_centers(el.clip_window, sx, sy))
	}
	v.clip_pixels = clip_px
	box := dagda.rotated_aabb(dagda.line_extent_bounds(frame, el), dagda.rotation_of(frame, el.info.id))
	v.drawn = rect_intersect(box, v.clip)
	if v.drawn.width > 0 && v.drawn.height > 0 {
		v.drawn_pixels = pixel_intersect(pixel_outward(box, sx, sy), clip_px)
		v.visible = v.drawn_pixels.width > 0 && v.drawn_pixels.height > 0
	}
	if !v.visible {
		v.drawn = {}
		v.drawn_pixels = {}
	}
	return v
}

@(private = "file")
write_rect :: proc(b: ^strings.Builder, r: dagda.Rect) {
	strings.write_string(b, "{\"x\":")
	write_f32_exact(b, r.x)
	strings.write_string(b, ",\"y\":")
	write_f32_exact(b, r.y)
	strings.write_string(b, ",\"width\":")
	write_f32_exact(b, r.width)
	strings.write_string(b, ",\"height\":")
	write_f32_exact(b, r.height)
	strings.write_byte(b, '}')
}

@(private = "file")
write_pixel_rect :: proc(b: ^strings.Builder, r: Pixel_Rect) {
	strings.write_string(b, "{\"x\":")
	strings.write_int(b, r.x)
	strings.write_string(b, ",\"y\":")
	strings.write_int(b, r.y)
	strings.write_string(b, ",\"width\":")
	strings.write_int(b, r.width)
	strings.write_string(b, ",\"height\":")
	strings.write_int(b, r.height)
	strings.write_byte(b, '}')
}

@(private = "file")
write_view_header :: proc(b: ^strings.Builder, info: View_Info) {
	sx, sy := view_scale(info)
	strings.write_string(b, "\"frame_serial\":")
	strings.write_u64(b, info.frame_serial)
	strings.write_string(b, ",\"window\":{\"width\":")
	write_f32_exact(b, info.window.width)
	strings.write_string(b, ",\"height\":")
	write_f32_exact(b, info.window.height)
	strings.write_string(b, "},\"pixels\":{\"width\":")
	strings.write_int(b, info.pixel_width)
	strings.write_string(b, ",\"height\":")
	strings.write_int(b, info.pixel_height)
	strings.write_string(b, "},\"scale\":{\"x\":")
	write_f32_exact(b, sx)
	strings.write_string(b, ",\"y\":")
	write_f32_exact(b, sy)
	strings.write_byte(b, '}')
}

// write_tree writes the tree reply (also the --tree file): the view header and
// every element as inspect reports it plus "clip", "drawn" and
// "drawn_pixels" (null when nothing of the element is painted).
write_tree :: proc(b: ^strings.Builder, frame: dagda.Frame, info: View_Info) {
	strings.write_string(b, "{\"ok\":true,")
	write_view_header(b, info)
	strings.write_string(b, ",\"elements\":[")
	for el, i in frame.elements {
		if i > 0 {
			strings.write_byte(b, ',')
		}
		write_resolved_element(b, frame, el)
		// Reopen the inspect object to append the view keys.
		_ = strings.pop_byte(b)
		v := element_view(frame, info, el)
		strings.write_string(b, ",\"clip\":")
		write_rect(b, v.clip)
		if v.visible {
			strings.write_string(b, ",\"drawn\":")
			write_rect(b, v.drawn)
			strings.write_string(b, ",\"drawn_pixels\":")
			write_pixel_rect(b, v.drawn_pixels)
		} else {
			strings.write_string(b, ",\"drawn\":null,\"drawn_pixels\":null")
		}
		strings.write_byte(b, '}')
	}
	strings.write_string(b, "]}")
}

// server_register_view registers tree (Read) and capture (Capture) on srv,
// answered from view, which must outlive the server.
server_register_view :: proc(srv: ^Server, view: ^View_Source) -> Host_Op_Error {
	if err := server_register_op(srv, {name = "tree", access = .Read, ctx = view, handle = view_op}); err != .None {
		return err
	}
	return server_register_op(srv, {name = "capture", access = .Capture, ctx = view, handle = view_op})
}

@(private = "file")
view_op :: proc(ctx: rawptr, frame: dagda.Frame, req: Request) -> (reply: string, applied: bool) {
	return dispatch_view_request(frame, (^View_Source)(ctx)^, req), false
}

// dispatch_view answers tree and capture. The reply is owned by the caller.
dispatch_view :: proc(frame: dagda.Frame, view: View_Source, line: string) -> (reply: string) {
	req, parsed := parse_request(line)
	if !parsed {
		return reply_error("Malformed_Request")
	}
	defer request_destroy(&req)
	return dispatch_view_request(frame, view, req)
}

// dispatch_view_request answers a validated tree or capture request.
dispatch_view_request :: proc(frame: dagda.Frame, view: View_Source, req: Request) -> (reply: string) {
	op, obj, line := req.op, req.obj, req.line
	if op != "tree" && op != "capture" {
		return reply_error("Malformed_Request")
	}
	if view.info == nil {
		return reply_error("Capture_Unavailable")
	}
	info, ok := view.info(view.ctx)
	if !ok || info.pixel_width <= 0 || info.pixel_height <= 0 {
		return reply_error("Capture_Unavailable")
	}

	if op == "tree" {
		b: strings.Builder
		strings.builder_init(&b)
		write_tree(&b, frame, info)
		return strings.to_string(b)
	}

	// capture
	if view.capture == nil {
		return reply_error("Capture_Unavailable")
	}
	raw_id, has_id, ok_id := extract_top_level_u64(line, "id")
	if _, present := obj["id"]; present && !ok_id {
		return reply_error("Malformed_Request")
	}
	logical := dagda.Rect{width = info.window.width, height = info.window.height}
	px := Pixel_Rect{width = info.pixel_width, height = info.pixel_height}
	if has_id {
		el, found := dagda.find(frame, dagda.Object_Id(raw_id))
		if !found {
			return reply_error("Unknown_Object")
		}
		v := element_view(frame, info, el)
		// "shadow":true widens the crop to the element's drop shadow (#310);
		// by default a capture is the element's own drawn pixels.
		with_shadow, _ := obj["shadow"].(json.Boolean)
		sh_logical, sh_px, has_shadow := element_shadow_pixels(frame, info, el, v)
		has_shadow = has_shadow && bool(with_shadow)
		if !v.visible && !has_shadow {
			return reply_error("Not_Drawn")
		}
		logical, px = v.drawn, v.drawn_pixels
		if has_shadow {
			if v.visible {
				logical, px = rect_union(v.drawn, sh_logical), pixel_union(v.drawn_pixels, sh_px)
			} else {
				logical, px = sh_logical, sh_px
			}
		}
	}
	png, captured := view.capture(view.ctx, px)
	if !captured {
		return reply_error("Capture_Failed")
	}
	defer delete(png)
	encoded, enc_err := base64.encode(png)
	if enc_err != nil {
		return reply_error("Capture_Failed")
	}
	defer delete(encoded)

	b: strings.Builder
	strings.builder_init(&b, 0, len(encoded) + 512)
	strings.write_string(&b, "{\"ok\":true,")
	write_view_header(&b, info)
	if has_id {
		strings.write_string(&b, ",\"id\":")
		strings.write_u64(&b, raw_id)
	}
	strings.write_string(&b, ",\"format\":\"png\",\"encoding\":\"base64\",\"rect\":")
	write_rect(&b, logical)
	strings.write_string(&b, ",\"rect_pixels\":")
	write_pixel_rect(&b, px)
	strings.write_string(&b, ",\"width\":")
	strings.write_int(&b, px.width)
	strings.write_string(&b, ",\"height\":")
	strings.write_int(&b, px.height)
	strings.write_string(&b, ",\"data\":\"")
	strings.write_string(&b, encoded)
	strings.write_string(&b, "\"}")
	return strings.to_string(b)
}
