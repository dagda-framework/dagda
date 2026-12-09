package driver

import "core:strings"
import "dagda:dagda"

// write_surface_image adds "image":{"id","fit","slice":{...}} to a surface
// report when the surface carries an image (#312). slice holds the
// nine-slice insets in image pixels and tile_center; it is written for
// every fit so the shape of the object does not depend on the mode. The
// id is reported whether or not it names a loaded image.
write_surface_image :: proc(b: ^strings.Builder, s: dagda.Surface) {
	img, ok := s.image.?
	if !ok {
		return
	}
	strings.write_string(b, ",\"image\":{\"id\":")
	strings.write_u64(b, img.id)
	strings.write_string(b, ",\"fit\":")
	write_json_string(b, dagda.image_fit_name(img.fit))
	strings.write_string(b, ",\"slice\":{\"left\":")
	write_f32_exact(b, img.slice_left)
	strings.write_string(b, ",\"top\":")
	write_f32_exact(b, img.slice_top)
	strings.write_string(b, ",\"right\":")
	write_f32_exact(b, img.slice_right)
	strings.write_string(b, ",\"bottom\":")
	write_f32_exact(b, img.slice_bottom)
	strings.write_string(b, ",\"tile_center\":")
	strings.write_string(b, img.slice_tile_center ? "true" : "false")
	strings.write_string(b, "}}")
}
