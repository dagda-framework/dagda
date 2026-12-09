package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

// Surfaces (#312): a colour, a gradient, an image, a bevel and a shadow,
// on canvas shapes and on each button state. Unset slots keep that state's
// existing colour. The palette is pinned so the plain button is the same
// blue on every platform. The image row is a nine-slice button skin drawn
// in code as an @2x asset: one image per state (normal, hover, pressed,
// disabled), the same skin on a toggled-on button, and a tiled image
// clipped to an ellipse. The bottom row is a shape with a hard surface
// shadow; the raised button's shadow shrinks while pressed. Beside it, a
// bevelled rounded rectangle, a bevelled triangle path and a rotated
// bevelled ellipse show the anti-aliased edges of a rasterized surface.

// Skin art, in image pixels. The skin is 24x24 at scale 2 (12x12 points):
// a 1pt rim, 4pt rounded corners left transparent outside the curve, and
// a face whose top and bottom halves differ, so a stretched centre shows
// where it was cut.
SKIN_PX :: 24
SKIN_INSET :: 8
RIM :: dagda.Color{20, 28, 48, 255}
TILE_A :: dagda.Color{236, 214, 160, 255}
TILE_B :: dagda.Color{150, 90, 60, 255}

Skin :: struct {
	top, bottom: dagda.Color,
}

SKINS :: [4]Skin{
	{{70, 150, 230, 255}, {40, 110, 200, 255}}, // normal
	{{110, 180, 250, 255}, {70, 140, 230, 255}}, // hover
	{{30, 80, 160, 255}, {20, 60, 130, 255}}, // pressed
	{{150, 150, 156, 255}, {120, 120, 126, 255}}, // disabled
}

paint_skin :: proc(pix: []u8, skin: Skin) {
	r := f32(SKIN_INSET)
	for y in 0 ..< SKIN_PX {
		for x in 0 ..< SKIN_PX {
			fx := f32(x) + 0.5
			fy := f32(y) + 0.5
			// Distance outside the rounded corner's circle, if in a corner.
			cx := clamp(fx, r, SKIN_PX - r)
			cy := clamp(fy, r, SKIN_PX - r)
			dx := fx - cx
			dy := fy - cy
			d2 := dx * dx + dy * dy
			col: dagda.Color
			if d2 > r * r {
				col = {}
			} else if d2 > (r - 2) * (r - 2) || x < 2 || y < 2 || x >= SKIN_PX - 2 || y >= SKIN_PX - 2 {
				col = RIM
			} else {
				col = y < SKIN_PX / 2 ? skin.top : skin.bottom
			}
			off := (y * SKIN_PX + x) * 4
			pix[off + 0] = col.r
			pix[off + 1] = col.g
			pix[off + 2] = col.b
			pix[off + 3] = col.a
		}
	}
}

State :: struct {
	elements:     [17]dagda.Canvas_Element,
	graphics:     [8]sdlhost.Graphic,
	paths:        [2]sdlhost.Element_Path,
	path_pts:     [4]dagda.Point,
	tri_pts:      [3]dagda.Point,
	rotations:    [1]dagda.Element_Rotation,
	edge_stops:   [2]dagda.Gradient_Stop,
	styles:       [8]dagda.Button_Style_Entry,
	toggles:      [2]dagda.Toggle_Button,
	images:       [5]sdlhost.Image_Source,
	skin_px:      [4][SKIN_PX * SKIN_PX * 4]u8,
	tile_px:      [8 * 8 * 4]u8,
	path_stops:   [2]dagda.Gradient_Stop,
	btn_stops:    [2]dagda.Gradient_Stop,
	orange_stops: [2]dagda.Gradient_Stop,
	palette:      dagda.Palette,
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^State)(data)
	return {size = {480, 380}, elements = s.elements[:]}
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		os.exit(2)
	}
	s := State{
		path_stops = {
			{position = 0, color = {255, 80, 40, 255}},
			{position = 1, color = {40, 80, 220, 255}},
		},
		btn_stops = {
			{position = 0, color = {255, 90, 40, 255}},
			{position = 1, color = {40, 70, 210, 255}},
		},
		orange_stops = {
			{position = 0, color = {220, 140, 20, 255}},
			{position = 1, color = {220, 140, 20, 255}},
		},
		path_pts = {{0, 0}, {1, 0}, {1, 1}, {0, 1}},
		tri_pts = {{0.5, 0}, {1, 1}, {0, 1}},
		edge_stops = {
			{position = 0, color = {90, 200, 160, 255}},
			{position = 1, color = {30, 110, 120, 255}},
		},
		rotations = {{id = 17, angle_degrees = 20}},
		palette = {
			sheet          = {26, 31, 42, 255},
			button_fill    = {52, 108, 194, 255},
			button_hover   = {64, 124, 214, 255},
			button_pressed = {46, 98, 178, 255},
			button_border  = {118, 176, 255, 255},
			button_text    = {248, 250, 255, 255},
		},
		elements = {
			{info = {1, "rect.bevel"}, kind = .Rectangle, bounds = {16, 16, 96, 64}},
			{info = {2, "ellipse.flat"}, kind = .Ellipse, bounds = {140, 16, 80, 64}},
			{info = {3, "path.grad"}, kind = .Path, bounds = {250, 16, 120, 80}},
			{info = {4, "btn.grad"}, kind = .Button, text = "Grad", bounds = {16, 110, 140, 48}},
			{info = {5, "btn.raised"}, kind = .Button, text = "Raised", bounds = {170, 110, 140, 48}},
			{info = {6, "btn.disabled"}, kind = .Button, text = "Off", bounds = {324, 110, 140, 48}, disabled = true},
			{info = {7, "btn.toggle"}, kind = .Button, text = "On", bounds = {16, 176, 140, 48}},
			{info = {8, "btn.offset"}, kind = .Button, text = "Nudge", bounds = {170, 176, 140, 48}},
			{info = {9, "btn.plain"}, kind = .Button, text = "Plain", bounds = {324, 176, 140, 48}},
			{info = {10, "ellipse.image"}, kind = .Ellipse, bounds = {384, 16, 80, 80}},
			{info = {11, "btn.image"}, kind = .Button, text = "Image", bounds = {16, 242, 140, 48}},
			{info = {12, "btn.image_off"}, kind = .Button, text = "Off", bounds = {170, 242, 140, 48}, disabled = true},
			{info = {13, "btn.image_on"}, kind = .Button, text = "On", bounds = {324, 242, 140, 48}},
			{info = {14, "rect.shadow"}, kind = .Rectangle, bounds = {16, 306, 100, 48}},
			{info = {15, "rect.round_bevel"}, kind = .Rectangle, bounds = {150, 306, 120, 56}},
			{info = {16, "path.bevel"}, kind = .Path, bounds = {290, 306, 70, 56}},
			{info = {17, "ellipse.rotated"}, kind = .Ellipse, bounds = {376, 312, 88, 44}},
		},
	}
	for skin, i in SKINS {
		paint_skin(s.skin_px[i][:], skin)
		s.images[i] = {id = u64(i + 1), format = .RGBA, width = SKIN_PX, height = SKIN_PX, bytes = s.skin_px[i][:], scale = 2}
	}
	for y in 0 ..< 8 {
		for x in 0 ..< 8 {
			col := (x / 4 + y / 4) % 2 == 0 ? TILE_A : TILE_B
			off := (y * 8 + x) * 4
			s.tile_px[off + 0] = col.r
			s.tile_px[off + 1] = col.g
			s.tile_px[off + 2] = col.b
			s.tile_px[off + 3] = col.a
		}
	}
	s.images[4] = {id = 5, format = .RGBA, width = 8, height = 8, bytes = s.tile_px[:]}
	// Anti-aliased edges: a rounded rectangle, a path and a rotated ellipse.
	edge_grad := dagda.Gradient{kind = .Linear, angle_degrees = 90, stops = s.edge_stops[:]}
	edge_bevel := dagda.Bevel{light = {220, 255, 240, 255}, dark = {10, 50, 60, 255}, width = 4, kind = .Raised}
	edge := dagda.Surface{gradient = edge_grad, bevel = edge_bevel}
	s.graphics = {
		{id = 1, surface = dagda.Surface{
			color = {210, 60, 50, 255},
			bevel = dagda.Bevel{
				light = {255, 230, 210, 255},
				dark  = {90, 20, 20, 255},
				width = 6,
				kind  = .Raised,
			},
		}},
		{id = 2, surface = dagda.Surface{color = {40, 90, 200, 255}}},
		{id = 3, surface = dagda.Surface{
			gradient = dagda.Gradient{kind = .Linear, angle_degrees = 90, stops = s.path_stops[:]},
		}},
		{id = 10, surface = dagda.Surface{
			color = {60, 40, 30, 255},
			image = dagda.Surface_Image{id = 5, fit = .Tile},
		}},
		// A hard surface shadow. It replaces Graphic.shadow; this shape sets none.
		{id = 14, surface = dagda.Surface{
			color = {72, 110, 160, 255},
			shadow = dagda.Shadow{offset = {8, 8}, color = {40, 48, 70, 255}},
		}},
		{id = 15, corner_radius = 14, surface = edge},
		{id = 16, surface = edge},
		{id = 17, surface = edge},
	}
	s.paths = {{id = 3, points = s.path_pts[:]}, {id = 16, points = s.tri_pts[:]}}
	grad := dagda.Surface{gradient = dagda.Gradient{kind = .Linear, angle_degrees = 90, stops = s.btn_stops[:]}}
	orange := dagda.Surface{gradient = dagda.Gradient{kind = .Linear, stops = s.orange_stops[:]}}
	raised := dagda.Surface{
		color = {200, 50, 40, 255},
		bevel = dagda.Bevel{
			light = {255, 236, 220, 255},
			dark  = {80, 16, 16, 255},
			width = 6,
			kind  = .Raised,
		},
		// The shadow sits in the gap above the button below. Pressed, a
		// smaller shadow on pressed_surface replaces it. pressed_offset is
		// not set here, so the face stays put.
		shadow = dagda.Shadow{offset = {0, 4}, blur = 10, color = {16, 24, 40, 110}},
	}
	// Hovered, the raised face brightens and keeps its shadow. Pressed,
	// the bevel turns inset and the shadow shrinks, so the button looks
	// pushed in.
	raised_hover := raised
	raised_hover.color = {224, 72, 60, 255}
	raised_pressed := raised
	raised_pressed.color = {170, 40, 32, 255}
	raised_pressed.bevel = dagda.Bevel{
		light = {255, 236, 220, 255},
		dark  = {80, 16, 16, 255},
		width = 6,
		kind  = .Inset,
	}
	raised_pressed.shadow = dagda.Shadow{offset = {0, 1}, blur = 2, spread = -2, color = {16, 24, 40, 80}}
	// Buttons that set only surface keep it while hovered and pressed.
	s.styles = {
		{id = 4, style = {border = dagda.Color{}, surface = grad}},
		{id = 5, style = {
			border = dagda.Color{},
			surface = raised,
			hover_surface = raised_hover,
			pressed_surface = raised_pressed,
		}},
		{id = 6, style = {disabled_surface = dagda.Surface{color = {120, 120, 120, 255}}}},
		{id = 7, style = {surface = dagda.Surface{color = {40, 160, 90, 255}}}},
		{id = 8, style = {border = dagda.Color{}, surface = orange, pressed_offset = dagda.Point{4, 3}}},
		{id = 11, style = skin_style()},
		{id = 12, style = skin_style()},
		{id = 13, style = skin_style()},
	}
	s.toggles = {{id = 7, state = .On}, {id = 13, state = .On}}

	fmt.println("READY")
	_ = os.flush(os.stdout)
	os.exit(sdlhost.run({
		title          = "Surfaces",
		width          = 480,
		height         = 380,
		user_data      = &s,
		canvas         = canvas,
		graphics       = s.graphics[:],
		paths          = s.paths[:],
		rotations      = s.rotations[:],
		button_styles  = s.styles[:],
		toggle_buttons = s.toggles[:],
		images         = s.images[:],
		palette        = &s.palette,
	}, opts))
}

// skin_image is the nine-slice skin with image id: 8px insets, 4pt at scale 2.
skin_image :: proc(id: u64) -> dagda.Surface_Image {
	return {id = id, fit = .Nine_Slice, slice_left = SKIN_INSET, slice_top = SKIN_INSET, slice_right = SKIN_INSET, slice_bottom = SKIN_INSET}
}

// skin_style gives every state its own skin. The colour stays transparent,
// so the skin's rounded corners show the sheet. The skin draws its own rim,
// so the border is off; the label shifts down a point while pressed.
skin_style :: proc() -> dagda.Button_Style {
	return {
		border           = dagda.Color{},
		surface          = dagda.Surface{image = skin_image(1)},
		hover_surface    = dagda.Surface{image = skin_image(2)},
		pressed_surface  = dagda.Surface{image = skin_image(3)},
		disabled_surface = dagda.Surface{image = skin_image(4)},
		pressed_offset   = dagda.Point{0, 1},
	}
}
