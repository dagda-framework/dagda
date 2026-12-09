#+test
package dagda

import "core:testing"

@(test)
test_bevel_is_light_raised_and_inset :: proc(t: ^testing.T) {
	// y down. Top and left are light; bottom and right are dark.
	// The top-right tie is light; the bottom-left tie is dark.
	testing.expect(t, bevel_is_light(-1, -1, .Raised))
	testing.expect(t, bevel_is_light(-1, 0, .Raised))
	testing.expect(t, bevel_is_light(0, -1, .Raised))
	testing.expect(t, bevel_is_light(1, -1, .Raised))
	testing.expect(t, !bevel_is_light(1, 1, .Raised))
	testing.expect(t, !bevel_is_light(1, 0, .Raised))
	testing.expect(t, !bevel_is_light(0, 1, .Raised))
	testing.expect(t, !bevel_is_light(-1, 1, .Raised))
	testing.expect(t, !bevel_is_light(-1, -1, .Inset))
	testing.expect(t, bevel_is_light(1, 1, .Inset))
	testing.expect(t, bevel_is_light(-1, 1, .Inset))
	testing.expect(t, !bevel_is_light(1, -1, .Inset))
}

@(test)
test_button_surface_state_priority :: proc(t: ^testing.T) {
	testing.expect_value(t, button_surface_state({}), .Normal)
	testing.expect_value(t, button_surface_state({toggled = true}), .Toggled)
	testing.expect_value(t, button_surface_state({hovered = true, toggled = true}), .Hover)
	testing.expect_value(t, button_surface_state({pressed = true, hovered = true, toggled = true}), .Pressed)
	testing.expect_value(t, button_surface_state({disabled = true, pressed = true, hovered = true, toggled = true}), .Disabled)
}

@(test)
test_button_surface_slots_and_offset :: proc(t: ^testing.T) {
	normal := Surface{color = {1, 0, 0, 255}}
	hover := Surface{color = {2, 0, 0, 255}}
	pressed := Surface{color = {3, 0, 0, 255}}
	disabled := Surface{color = {4, 0, 0, 255}}
	style := Button_Style{
		surface = normal, hover_surface = hover, pressed_surface = pressed, disabled_surface = disabled,
		pressed_offset = Point{4, 3},
	}
	s, ok := button_surface_for(style, .Normal)
	testing.expect(t, ok && s.color == normal.color)
	s, ok = button_surface_for(style, .Toggled)
	testing.expect(t, ok && s.color == normal.color)
	s, ok = button_surface_for(style, .Hover)
	testing.expect(t, ok && s.color == hover.color)
	s, ok = button_surface_for(style, .Pressed)
	testing.expect(t, ok && s.color == pressed.color)
	s, ok = button_surface_for(style, .Disabled)
	testing.expect(t, ok && s.color == disabled.color)

	// Unset hover and pressed slots reuse surface; disabled does not.
	only_normal := Button_Style{surface = normal}
	s, ok = button_surface_for(only_normal, .Hover)
	testing.expect(t, ok && s.color == normal.color)
	s, ok = button_surface_for(only_normal, .Pressed)
	testing.expect(t, ok && s.color == normal.color)
	_, ok = button_surface_for(only_normal, .Disabled)
	testing.expect(t, !ok)

	// Pressed follows hover_surface when it has no slot or colour.
	with_hover := Button_Style{surface = normal, hover_surface = hover}
	s, ok = button_surface_for(with_hover, .Pressed)
	testing.expect(t, ok && s.color == hover.color)

	// A state's own colour wins over the fallback.
	hover_colour := Button_Style{surface = normal, hover = Color{9, 9, 9, 255}}
	_, ok = button_surface_for(hover_colour, .Hover)
	testing.expect(t, !ok)
	_, ok = button_surface_for(hover_colour, .Pressed)
	testing.expect(t, !ok, "pressed defaults to the hover colour")
	pressed_colour := Button_Style{surface = normal, pressed = Color{8, 8, 8, 255}}
	s, ok = button_surface_for(pressed_colour, .Hover)
	testing.expect(t, ok && s.color == normal.color)
	_, ok = button_surface_for(pressed_colour, .Pressed)
	testing.expect(t, !ok)

	p, has := button_pressed_offset(style, true)
	testing.expect(t, has && p == (Point{4, 3}))
	_, has = button_pressed_offset(style, false)
	testing.expect(t, !has)
	bad := Button_Style{pressed_offset = Point{x = 0, y = 1e20}}
	// 1e20 is finite. A NaN is not.
	nan := Button_Style{pressed_offset = Point{x = 0, y = max(f32) * max(f32)}}
	_, has = button_pressed_offset(nan, true)
	testing.expect(t, !has)
	_, has = button_pressed_offset(bad, true)
	testing.expect(t, has)

	testing.expect(t, button_style_is_set(Button_Style{disabled_surface = disabled}))
	testing.expect(t, !button_style_face_is_set(Button_Style{disabled_surface = disabled}))
	testing.expect(t, button_style_is_set(Button_Style{pressed_offset = Point{1, 0}}))
	testing.expect(t, !button_style_face_is_set(Button_Style{pressed_offset = Point{1, 0}}))
	testing.expect(t, button_style_face_is_set(Button_Style{surface = normal}))
	testing.expect(t, button_style_face_is_set(Button_Style{hover_surface = hover}))
	testing.expect(t, button_style_uses_surface(Button_Style{pressed_offset = Point{1, 0}}))
	testing.expect(t, !button_style_uses_surface(Button_Style{fill = Color{1, 2, 3, 255}}))
}

@(test)
test_surface_raster_and_bevel_validity :: proc(t: ^testing.T) {
	flat := Surface{color = {1, 2, 3, 255}}
	testing.expect(t, !surface_needs_raster(flat))
	stops := [2]Gradient_Stop{{0, {1, 0, 0, 255}}, {1, {0, 0, 1, 255}}}
	grad := Surface{gradient = Gradient{kind = .Linear, stops = stops[:]}}
	testing.expect(t, surface_needs_raster(grad))
	bevel := Surface{bevel = Bevel{width = 4, kind = .Raised}}
	testing.expect(t, surface_needs_raster(bevel))
	testing.expect(t, !surface_needs_raster(Surface{bevel = Bevel{width = 0}}))
	testing.expect(t, !surface_needs_raster(Surface{bevel = Bevel{width = -2}}))
	_, ok := surface_bevel(Surface{bevel = Bevel{width = 0}})
	testing.expect(t, !ok)
	b: Bevel
	b, ok = surface_bevel(bevel)
	testing.expect(t, ok && b.width == 4)
}

@(test)
test_surface_shadow_valid_and_explicit_none :: proc(t: ^testing.T) {
	testing.expect(t, !surface_shadow_set(Surface{}))
	_, ok := surface_shadow(Surface{})
	testing.expect(t, !ok)
	zero := Surface{shadow = Shadow{}}
	testing.expect(t, surface_shadow_set(zero))
	_, ok = surface_shadow(zero)
	testing.expect(t, !ok, "alpha 0 paints nothing")
	lift := Shadow{offset = {0, 4}, blur = 10, color = {16, 24, 40, 110}}
	sh, ok2 := surface_shadow(Surface{color = {1, 2, 3, 255}, shadow = lift})
	testing.expect(t, ok2 && sh == lift)
	bad := Surface{shadow = Shadow{blur = -1, color = {0, 0, 0, 255}}}
	_, ok = surface_shadow(bad)
	testing.expect(t, !ok)
}

@(test)
test_gradient_normalize_clamps_and_sorts_stably :: proc(t: ^testing.T) {
	stops := [3]Gradient_Stop{
		{position = 0.5, color = {1, 0, 0, 255}},
		{position = 2, color = {0, 1, 0, 255}},
		{position = -1, color = {0, 0, 1, 255}},
	}
	// Two stops share a position after clamping? -1 -> 0, and there is no other 0.
	// Order of equal keys stays: the 0.5 stop stays ahead of the clamped 2 when sorted.
	buf: [8]Gradient_Stop
	g, ok := gradient_normalize(Gradient{kind = .Linear, stops = stops[:]}, buf[:])
	testing.expect(t, ok)
	testing.expect_value(t, len(g.stops), 3)
	testing.expect_value(t, g.stops[0].position, f32(0))
	testing.expect_value(t, g.stops[0].color.b, u8(1))
	testing.expect_value(t, g.stops[1].position, f32(0.5))
	testing.expect_value(t, g.stops[1].color.r, u8(1))
	testing.expect_value(t, g.stops[2].position, f32(1))
	testing.expect_value(t, g.stops[2].color.g, u8(1))
	// The app slice is unchanged.
	testing.expect_value(t, stops[0].position, f32(0.5))
	_, ok = gradient_normalize(Gradient{kind = .Linear, stops = stops[:1]}, buf[:])
	testing.expect(t, !ok)
	_, ok = gradient_normalize(Gradient{kind = .Linear, stops = stops[:]}, buf[:2])
	testing.expect(t, !ok)
}
