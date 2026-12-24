#+test
package sdlhost

import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Graphic.state_of: a control's part takes its hover colours while the
// control is hovered, its pressed colours (falling back to hover) while
// pressed, and keeps its resting colours otherwise or when nothing is set.
@(test)
test_graphic_follows_control_pointer_state :: proc(t: ^testing.T) {
	REST, HOVER, PRESS := dagda.Color{1, 1, 1, 255}, dagda.Color{2, 2, 2, 255}, dagda.Color{3, 3, 3, 255}
	EDGE, EDGE_HOVER := dagda.Color{10, 10, 10, 255}, dagda.Color{20, 20, 20, 255}
	g := Graphic{id = 7, fill = REST, stroke = EDGE, state_of = 5, hover_fill = HOVER, hover_stroke = EDGE_HOVER, pressed_fill = PRESS}
	h: Host

	out := graphic_apply_state(&h, g)
	testing.expect(t, out.fill == REST && out.stroke == EDGE)

	h.has_hovered, h.hovered_id = true, 5
	out = graphic_apply_state(&h, g)
	testing.expect(t, out.fill == HOVER && out.stroke == EDGE_HOVER)

	h.has_pressed, h.pressed_id = true, 5
	out = graphic_apply_state(&h, g)
	testing.expect(t, out.fill == PRESS, "pressed_fill wins while pressed")
	testing.expect(t, out.stroke == EDGE_HOVER, "no pressed_stroke: falls back to hover_stroke")

	// Another element hovered or pressed: resting colours.
	h.has_pressed, h.pressed_id = false, 0
	h.hovered_id = 6
	out = graphic_apply_state(&h, g)
	testing.expect(t, out.fill == REST && out.stroke == EDGE)

	// state_of 0 follows nothing, even when element 0 is "hovered".
	plain := g
	plain.state_of = 0
	h.hovered_id = 0
	out = graphic_apply_state(&h, plain)
	testing.expect(t, out.fill == REST)
}

// A field's hover edge travels from Field_Editing_Colors into the palette
// the field box draws with; unset, it stays nil (the resting edge).
@(test)
test_field_hover_border_reaches_draw_palette :: proc(t: ^testing.T) {
	ink, bg := sdl.Color{20, 20, 20, 255}, sdl.Color{250, 250, 250, 255}
	hb := sdl.Color{90, 90, 90, 255}
	with := editing_field_palette({}, ink, bg, {id = 1, border = sdl.Color{200, 200, 200, 255}, hover_border = hb})
	got, ok := with.hover_border.?
	testing.expect(t, ok && got == hb)
	without := editing_field_palette({}, ink, bg, {id = 1})
	_, has := without.hover_border.?
	testing.expect(t, !has)
}

@(private = "file")
IS_BUTTON :: dagda.Object_Id(3)

@(private = "file")
IS_App :: struct {
	elements: [2]dagda.Canvas_Element,
}

@(private = "file")
is_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^IS_App)(data)
	a.elements = {
		{info = {id = 1, role = "bg"}, kind = .Rectangle, bounds = {0, 0, 320, 200}},
		{info = {id = IS_BUTTON, role = "button"}, kind = .Button, text = "Go", bounds = {20, 20, 100, 32}},
	}
	return {size = {320, 200}, elements = a.elements[:]}
}

// Focus visible: a pointer press hides the keyboard focus ring without
// moving focus away; the next non-modifier key shows it again.
@(test)
test_focus_ring_hides_on_pointer_and_returns_on_key :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: IS_App
	h: Host
	h.viewport = {320, 200}
	h.app = App{title = "IS", width = 320, height = 200, user_data = &a, canvas = is_canvas}
	if !testing.expect(t, font_init(&h.font)) { return }
	defer font_destroy(&h.font)
	defer dagda.frame_destroy(&h.frame)
	defer dagda.frame_destroy(&h.driver_frame)
	defer text_edit_destroy(&h.text_edit)
	if !testing.expect(t, host_rebuild_frame(&h)) { return }

	h.focus.has_focus, h.focus.focused_id = true, IS_BUTTON
	testing.expect(t, focus_ring_visible(&h.focus, IS_BUTTON))

	down: sdl.Event
	down.type = .MOUSE_BUTTON_DOWN
	down.button.button = sdl.BUTTON_LEFT
	down.button.down = true
	down.button.x, down.button.y = 250, 150
	_ = host_dispatch_mouse_event(&h, &down)
	testing.expect(t, h.focus.ring_hidden, "a pointer press hides the ring")
	testing.expect(t, !focus_ring_visible(&h.focus, IS_BUTTON))

	key :: proc(h: ^Host, k: sdl.Keycode) {
		ev: sdl.Event
		ev.type = .KEY_DOWN
		ev.key.key = k
		_, _, pending := host_dispatch_key_event(h, &ev)
		dagda.edit_destroy(&h.text_edit.session, &pending)
		up: sdl.Event
		up.type = .KEY_UP
		up.key.key = k
		_, _, pending2 := host_dispatch_key_event(h, &up)
		dagda.edit_destroy(&h.text_edit.session, &pending2)
	}
	key(&h, sdl.K_LSHIFT)
	testing.expect(t, h.focus.ring_hidden, "a modifier alone keeps it hidden")
	h.focus.has_focus, h.focus.focused_id = true, IS_BUTTON
	key(&h, sdl.K_RIGHT)
	testing.expect(t, !h.focus.ring_hidden, "a key press shows it again")
}
