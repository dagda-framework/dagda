package driver

import "core:strings"
import "dagda:dagda"

// write_shadow adds "shadow":{"offset":{"x","y"},"blur","spread","color",
// "rgba":[r,g,b,a]} when the frame carries a resolved shadow for this
// element (#310). Lengths are in the units the app gave them (canvas units
// on a canvas). Elements without a shadow omit the key, so existing inspect
// consumers see no change. The shadow is a property of the element: its
// bounds, hit-testing and "drawn" rectangle do not include it.
// write_shadow_value writes one shadow object. The element key and the
// surface key use the same shape.
write_shadow_value :: proc(b: ^strings.Builder, s: dagda.Shadow) {
	strings.write_string(b, "{\"offset\":{\"x\":")
	write_f32_exact(b, s.offset.x)
	strings.write_string(b, ",\"y\":")
	write_f32_exact(b, s.offset.y)
	strings.write_string(b, "},\"blur\":")
	write_f32_exact(b, s.blur)
	strings.write_string(b, ",\"spread\":")
	write_f32_exact(b, s.spread)
	strings.write_string(b, ",\"color\":")
	buf: [9]u8
	write_json_string(b, dagda.color_hex(buf[:], s.color, s.color.a < 255))
	strings.write_string(b, ",\"rgba\":[")
	strings.write_int(b, int(s.color.r))
	strings.write_byte(b, ',')
	strings.write_int(b, int(s.color.g))
	strings.write_byte(b, ',')
	strings.write_int(b, int(s.color.b))
	strings.write_byte(b, ',')
	strings.write_int(b, int(s.color.a))
	strings.write_string(b, "]}")
}

write_shadow :: proc(b: ^strings.Builder, frame: dagda.Frame, el: dagda.Resolved_Element) {
	s, ok := dagda.shadow_of(frame, el.info.id)
	if !ok {
		return
	}
	strings.write_string(b, ",\"shadow\":")
	write_shadow_value(b, s)
}

// element_shadow_pixels returns the output pixels el's shadow paints, inside
// the clip v (from element_view) it is painted under, and the matching
// logical rectangle. ok is false when the element has no shadow or none of
// it shows. capture {"id":N,"shadow":true} crops to v.drawn_pixels united
// with this.
element_shadow_pixels :: proc(frame: dagda.Frame, info: View_Info, el: dagda.Resolved_Element, v: Element_View) -> (logical: dagda.Rect, px: Pixel_Rect, ok: bool) {
	s, has := dagda.shadow_of(frame, el.info.id)
	if !has {
		return
	}
	sx, sy := view_scale(info)
	k: f32 = 1
	if frame.has_canvas { // as the host's frame_canvas_scale
		k = el.zoomed && frame.has_zoom ? frame.zoom_transform.scale : frame.transform.scale
	}
	b := el.bounds
	bounds_px := dagda.Rect{b.x * sx, b.y * sy, b.width * sx, b.height * sy}
	x0, y0, x1, y1, ext_ok := dagda.shadow_extent(bounds_px, dagda.rotation_of(frame, el.info.id), s, k * sx, k * sy)
	if !ext_ok {
		return
	}
	// The shadow is cut off where the element is: at its view's clip.
	clip := v.clip_pixels
	x0 = max(x0, clip.x)
	y0 = max(y0, clip.y)
	x1 = min(x1, clip.x + clip.width)
	y1 = min(y1, clip.y + clip.height)
	if x1 <= x0 || y1 <= y0 {
		return
	}
	px = {x = x0, y = y0, width = x1 - x0, height = y1 - y0}
	logical = {x = f32(x0) / sx, y = f32(y0) / sy, width = f32(x1 - x0) / sx, height = f32(y1 - y0) / sy}
	return logical, px, true
}

// pixel_union is the smallest rectangle holding a and b.
pixel_union :: proc(a, b: Pixel_Rect) -> Pixel_Rect {
	x0 := min(a.x, b.x)
	y0 := min(a.y, b.y)
	x1 := max(a.x + a.width, b.x + b.width)
	y1 := max(a.y + a.height, b.y + b.height)
	return {x = x0, y = y0, width = x1 - x0, height = y1 - y0}
}

// rect_union is the smallest rectangle holding a and b.
rect_union :: proc(a, b: dagda.Rect) -> dagda.Rect {
	x0 := min(a.x, b.x)
	y0 := min(a.y, b.y)
	x1 := max(a.x + a.width, b.x + b.width)
	y1 := max(a.y + a.height, b.y + b.height)
	return {x = x0, y = y0, width = x1 - x0, height = y1 - y0}
}
