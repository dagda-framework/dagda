package dagda

// Image surfaces (#312). A Surface can carry an image from App.images,
// painted over its colour and gradient and under its bevel. The fit modes
// mean the same as sdlhost.Graphic.image_fit (#311):
//
//   Stretch     the image fills the shape's bounding box.
//   Fit         the image keeps its aspect ratio, centred in the box; the
//               rest of the box shows the colour and gradient.
//   Tile        the image repeats at its natural size, anchored top-left.
//   Nine_Slice  corners keep their natural size, edges stretch along one
//               axis and the centre stretches in both (or tiles, with
//               slice_tile_center).
//   Cover       (#343) the image keeps its aspect ratio and covers the
//               whole box, centred and cropped: avatars and photos.
//
// The natural size is pixels / Image_Source.scale. slice_* are insets in
// image pixels, divided by the same scale. The image is clipped to the
// shape: a rounded rectangle, an ellipse or a path. An id that names no
// loaded image paints the rest of the surface and no image.

Image_Fit :: enum {
	Stretch,
	Fit,
	Tile,
	Nine_Slice,
	// Cover (#343) keeps the aspect ratio and fills the whole box,
	// centred; the overflow is cropped. Use it for avatars and photos.
	Cover,
}

Surface_Image :: struct {
	id:                                               u64,
	fit:                                              Image_Fit,
	slice_left, slice_top, slice_right, slice_bottom: f32,
	slice_tile_center:                                bool,
	// Optional monochrome colour override for SVG icons (#344), appended at
	// the end. Zero alpha leaves the image's own colours untouched.
	tint:                                             Color,
}

image_fit_name :: proc(f: Image_Fit) -> string {
	switch f {
	case .Stretch:
		return "stretch"
	case .Fit:
		return "fit"
	case .Tile:
		return "tile"
	case .Nine_Slice:
		return "nine_slice"
	case .Cover:
		return "cover"
	}
	return "stretch"
}
