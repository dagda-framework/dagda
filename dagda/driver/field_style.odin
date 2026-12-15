package driver

import "core:strings"
import "dagda:dagda"

// write_field_style adds "field_style" only when the element has a resolved
// explicit Field_Style (#355), and within it only explicit fields. Unstyled
// elements omit the key so existing consumers see byte-identical output.
write_field_style :: proc(b: ^strings.Builder, frame: dagda.Frame, el: dagda.Resolved_Element) {
	size, ok := dagda.field_font_size_of(frame, el.info.id)
	if !ok {
		return
	}
	strings.write_string(b, ",\"field_style\":{\"font_size\":")
	write_f32_exact(b, size)
	strings.write_byte(b, '}')
}
