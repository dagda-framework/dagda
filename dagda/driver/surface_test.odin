#+test
package driver

import "core:strings"
import "core:testing"
import "dagda:dagda"

// #312: inspect adds "surface" only for an element with a report. The state,
// the pressed offset while it is applied, and the normalised gradient and
// bevel travel with it. An element with no report keeps the previous JSON.
@(test)
test_inspect_surface_report :: proc(t: ^testing.T) {
	elems := [2]dagda.Element{
		{info = {id = 1, role = "btn.raised"}, kind = .Button, text = "Go"},
		{info = {id = 2, role = "btn.plain"}, kind = .Button, text = "Plain"},
	}
	frame, ok := dagda.resolve({elements = elems[:]}, {width = 360, height = 120})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)

	stops := [2]dagda.Gradient_Stop{
		{position = 1, color = {0, 0, 255, 255}},
		{position = -0.2, color = {255, 0, 0, 255}},
	}
	reports := [1]dagda.Surface_Report{{
		id             = 1,
		state          = .Pressed,
		pressed_offset = dagda.Point{1, 2},
		has_surface    = true,
		surface        = {
			color = {10, 20, 30, 255},
			gradient = dagda.Gradient{kind = .Linear, angle_degrees = 90, stops = stops[:]},
			bevel = dagda.Bevel{
				light = {255, 230, 210, 255},
				dark  = {90, 20, 20, 255},
				width = 6,
				kind  = .Raised,
			},
			shadow = dagda.Shadow{offset = {0, 4}, blur = 10, color = {16, 24, 40, 110}},
		},
	}}
	frame.surface_reports = reports[:]
	shadows := [1]dagda.Element_Shadow{{
		id = 1, shadow = dagda.Shadow{offset = {0, 4}, blur = 10, color = {16, 24, 40, 110}},
	}}
	frame.shadows = shadows[:]

	got, _ := dispatch(frame, nil, nil, `{"op":"inspect","role":"btn.raised"}`)
	defer delete(got)
	testing.expect(t, strings.contains(got, `"surface":{"state":"pressed","pressed_offset":{"x":1,"y":2},"color":{"r":10,"g":20,"b":30,"a":255}`))
	// Stops are normalised: position -0.2 clamps to 0 and sorts ahead of 1.
	testing.expect(t, strings.contains(got, `"gradient":{"kind":"linear","angle_degrees":90,"stops":[{"position":0,"color":"#FF0000"`))
	testing.expect(t, strings.contains(got, `"bevel":{"kind":"raised","width":6,"light":{"r":255,"g":230,"b":210,"a":255},"dark":{"r":90,"g":20,"b":20,"a":255}}`))
	testing.expect(t, strings.contains(got, `"shadow":{"offset":{"x":0,"y":4},"blur":10,"spread":0,"color":"#1018286E","rgba":[16,24,40,110]}`))

	plain, _ := dispatch(frame, nil, nil, `{"op":"inspect","role":"btn.plain"}`)
	defer delete(plain)
	testing.expect(t, !strings.contains(plain, `"surface"`))
	testing.expect(t, strings.contains(plain, `"actions":["activate"]`))
}
