#+build !darwin
#+private
package sdlhost

import sdl "vendor:sdl3"

Contour_Metal_State :: struct {
	failed: bool,
}

contour_metal_release :: proc(metal: ^Contour_Metal_State) {}

contour_metal_draw_spans :: proc(metal: ^Contour_Metal_State, r: ^sdl.Renderer, spans: []Contour_Span, clip: sdl.Rect) -> bool {
	return false
}
