package driver

import "core:strings"
import "dagda:dagda"

// write_field_style adds "field_style" only when the element has a resolved
// explicit Field_Style (#355, #397), and within it only explicit fields.
// Unstyled elements omit the key so existing consumers see byte-identical
// output.
write_field_style :: proc(b: ^strings.Builder, frame: dagda.Frame, el: dagda.Resolved_Element) {
	fs, ok := dagda.field_style_of(frame, el.info.id)
	if !ok || !dagda.field_style_is_set(fs) {
		return
	}
	strings.write_string(b, ",\"field_style\":{")
	first := true
	key :: proc(b: ^strings.Builder, first: ^bool, name: string) {
		if !first^ {
			strings.write_byte(b, ',')
		}
		first^ = false
		write_json_string(b, name)
		strings.write_byte(b, ':')
	}
	if size, has_sz := dagda.field_style_font_size(fs); has_sz {
		key(b, &first, "font_size")
		write_f32_exact(b, size)
	}
	if radius, has_rad := dagda.field_style_corner_radius(fs); has_rad {
		key(b, &first, "corner_radius")
		write_f32_exact(b, radius)
	}
	if box, has_box := fs.box.?; has_box {
		key(b, &first, "box")
		write_json_string(b, box == .None ? "none" : "box")
	}
	if fs.corner_style == .Continuous {
		key(b, &first, "corner_style")
		write_json_string(b, "continuous")
	}
	if v, has_v := fs.valign.?; has_v {
		key(b, &first, "valign")
		write_json_string(b, v == .Top ? "top" : v == .Middle ? "middle" : "bottom")
	}
	strings.write_byte(b, '}')
}
