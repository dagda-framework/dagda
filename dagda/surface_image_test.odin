#+test
package dagda

import "core:testing"

@(test)
test_surface_image_needs_raster_and_names :: proc(t: ^testing.T) {
	flat := Surface{color = {10, 20, 30, 255}}
	testing.expect(t, !surface_needs_raster(flat))
	img := flat
	img.image = Surface_Image{id = 7, fit = .Nine_Slice, slice_left = 4, slice_top = 4, slice_right = 4, slice_bottom = 4}
	testing.expect(t, surface_needs_raster(img))
	// Every fit mode, including the zero value Stretch, is an image.
	img.image = Surface_Image{id = 7}
	testing.expect(t, surface_needs_raster(img))

	testing.expect_value(t, image_fit_name(.Stretch), "stretch")
	testing.expect_value(t, image_fit_name(.Fit), "fit")
	testing.expect_value(t, image_fit_name(.Tile), "tile")
	testing.expect_value(t, image_fit_name(.Nine_Slice), "nine_slice")

	// The image rides along in every button slot.
	style := Button_Style{
		surface = img,
		hover_surface = Surface{image = Surface_Image{id = 8}},
	}
	got, ok := button_surface_for(style, .Pressed)
	testing.expect(t, ok)
	gi, has := got.image.?
	testing.expect(t, has && gi.id == 8)
	got, ok = button_surface_for(style, .Toggled)
	gi, has = got.image.?
	testing.expect(t, ok && has && gi.id == 7 && gi.fit == .Stretch)
}
