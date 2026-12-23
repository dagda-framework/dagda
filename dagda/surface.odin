package dagda

import "core:math"

// Surface fills (#312). A surface is a colour, an optional gradient (#264),
// an optional bevel and an optional shadow (#310). Nil gradient paints the
// colour. A bevel whose width is not greater than zero, or is not finite,
// paints no edge. A nil shadow, or one shadow_valid rejects, paints nothing.
//
// The host paints one surface from bottom to top: shadow, colour, gradient,
// image, bevel. The bevel is part of the surface raster, so it covers the
// image.
//
// Stops inside a gradient are borrowed, the same way Element strings are.
// The image (#311 fit modes) is sampled per pixel; see surface_image.odin.
// A shadow's lengths are the same unit as the bevel width: logical points,
// and canvas units on a canvas.
//
// SURFACE_MAX_STOPS is the most stops a paint or a driver report will
// normalise. A longer list is ignored and the colour (and a valid bevel)
// is used instead.

SURFACE_MAX_STOPS :: 64

Bevel_Kind :: enum {
	Raised,
	Inset,
}

// Bevel is a lit edge inside the shape. Raised lights the top and left
// edges (the outward normal faces the top-left); Inset swaps the two colours.
// width is in logical points, canvas units on a canvas, the same unit as
// Button_Style.corner_radius.
Bevel :: struct {
	light, dark: Color,
	width:       f32,
	kind:        Bevel_Kind,
}

Surface :: struct {
	color:         Color,
	gradient:      Maybe(Gradient),
	bevel:         Maybe(Bevel),
	image:         Maybe(Surface_Image),
	shadow:        Maybe(Shadow),
	backdrop_blur: Maybe(Backdrop_Blur),
}

// Surface_State is the button look the host is painting. Toggled is On or
// Mixed and uses Button_Style.surface, the same slot as Normal. Disabled
// wins over Pressed, Pressed over Hover, Hover over Toggled.
Surface_State :: enum {
	Normal,
	Hover,
	Pressed,
	Disabled,
	Toggled,
}

// Button_Surface_Input is the interaction button_surface_state reads.
// disabled is the inert state: Element.disabled, or a disabled dropdown or
// colour-picker trigger. pressed and hovered are false while inert.
Button_Surface_Input :: struct {
	disabled, pressed, hovered, toggled: bool,
}

// Surface_Report is one element's active surface, for the driver tree.
// The host owns the array and the frame borrows it. has_surface is false
// when this state has no surface of its own and the colour path paints.
// pressed_offset is set only while that offset is applied. surface stops
// are borrowed from the app.
Surface_Report :: struct {
	id:             Object_Id,
	state:          Surface_State,
	pressed_offset: Maybe(Point),
	has_surface:    bool,
	surface:        Surface,
	// Appended in v0.17.0 (#313): which chrome surface paints under a host
	// chrome element (a menu title, menu item, dropdown option or swatch);
	// .None for buttons and canvas shapes.
	chrome:         Chrome_Surface_Slot,
}

// bevel_valid reports a bevel the painter will draw.
bevel_valid :: proc(b: Bevel) -> bool {
	return b.width > 0 && !math.is_nan(b.width) && !math.is_inf(b.width)
}

// bevel_is_light reports whether an outward normal (y down) takes the light
// colour. Raised is light when nx+ny < 0, or when the sum is 0 and ny < 0,
// so the top and left edges are light, the bottom and right are dark, the
// top-right corner is light and the bottom-left corner is dark. Inset swaps.
bevel_is_light :: proc(nx, ny: f32, kind: Bevel_Kind) -> bool {
	sum := nx + ny
	light := sum < 0 || (sum == 0 && ny < 0)
	if kind == .Inset {
		return !light
	}
	return light
}

button_surface_state :: proc(input: Button_Surface_Input) -> Surface_State {
	if input.disabled {
		return .Disabled
	}
	if input.pressed {
		return .Pressed
	}
	if input.hovered {
		return .Hover
	}
	if input.toggled {
		return .Toggled
	}
	return .Normal
}

// button_surface_for returns the surface painted in state. Normal and
// Toggled share surface. Unset hover and pressed slots follow the same
// chain as the colours: hover defaults to surface and pressed to hover's
// result, unless the style sets that state's own colour (hover or pressed),
// which then paints. A nil disabled_surface keeps the disabled colours.
// False means the colour path paints.
button_surface_for :: proc(style: Button_Style, state: Surface_State) -> (Surface, bool) {
	switch state {
	case .Disabled:
		s, ok := style.disabled_surface.?
		return s, ok
	case .Pressed:
		if s, ok := style.pressed_surface.?; ok {
			return s, true
		}
		if _, has_colour := style.pressed.?; has_colour {
			return {}, false
		}
		return button_surface_for(style, .Hover)
	case .Hover:
		if s, ok := style.hover_surface.?; ok {
			return s, true
		}
		if _, has_colour := style.hover.?; has_colour {
			return {}, false
		}
		return button_surface_for(style, .Normal)
	case .Toggled, .Normal:
		s, ok := style.surface.?
		return s, ok
	}
	return {}, false
}

// button_pressed_offset returns the shift applied while pressed. A missing
// or non-finite offset leaves the face where it is.
button_pressed_offset :: proc(style: Button_Style, pressed: bool) -> (Point, bool) {
	if !pressed {
		return {}, false
	}
	p, ok := style.pressed_offset.?
	if !ok {
		return {}, false
	}
	if math.is_nan(p.x) || math.is_inf(p.x) || math.is_nan(p.y) || math.is_inf(p.y) {
		return {}, false
	}
	return p, true
}

// button_style_uses_surface reports a style the driver tree should describe.
// An offset with no surface still counts, so a press is visible in the tree.
button_style_uses_surface :: proc(s: Button_Style) -> bool {
	_, a := s.surface.?
	_, b := s.hover_surface.?
	_, c := s.pressed_surface.?
	_, d := s.disabled_surface.?
	_, e := s.pressed_offset.?
	return a || b || c || d || e
}

// surface_shadow returns the shadow this surface paints. A nil shadow, or
// one shadow_valid rejects, paints nothing. An explicit zero shadow is
// "none": it does not fall through to a Graphic.shadow.
surface_shadow :: proc(s: Surface) -> (Shadow, bool) {
	sh, ok := s.shadow.?
	if !ok || !shadow_valid(sh) {
		return {}, false
	}
	return sh, true
}

// surface_shadow_set reports whether the surface names a shadow, including
// one that paints nothing. A nil shadow is unset.
surface_shadow_set :: proc(s: Surface) -> bool {
	_, ok := s.shadow.?
	return ok
}

// surface_bevel returns the bevel when it will be painted.
surface_bevel :: proc(s: Surface) -> (Bevel, bool) {
	b, ok := s.bevel.?
	if !ok || !bevel_valid(b) {
		return {}, false
	}
	return b, true
}

// surface_backdrop_blur returns the surface's backdrop blur configuration, if set.
surface_backdrop_blur :: proc(s: Surface) -> (Backdrop_Blur, bool) {
	bb, ok := s.backdrop_blur.?
	return bb, ok
}

// surface_needs_raster reports a gradient, bevel or image the CPU painter
// draws. A flat colour does not: it reuses the existing fill path. The host
// also drops an image whose id names no loaded image before asking.
surface_needs_raster :: proc(s: Surface) -> bool {
	if g, ok := s.gradient.?; ok && gradient_valid(g) && len(g.stops) <= SURFACE_MAX_STOPS {
		return true
	}
	if _, ok := surface_bevel(s); ok {
		return true
	}
	if _, ok := s.image.?; ok {
		return true
	}
	return false
}

surface_report_of :: proc(frame: Frame, id: Object_Id) -> (Surface_Report, bool) {
	for rep in frame.surface_reports {
		if rep.id == id {
			return rep, true
		}
	}
	return {}, false
}

surface_state_name :: proc(s: Surface_State) -> string {
	switch s {
	case .Normal:
		return "normal"
	case .Hover:
		return "hover"
	case .Pressed:
		return "pressed"
	case .Disabled:
		return "disabled"
	case .Toggled:
		return "toggled"
	}
	return "normal"
}
