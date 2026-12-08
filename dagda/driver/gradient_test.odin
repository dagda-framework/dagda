#+test
package driver

import "core:encoding/json"
import "core:strings"
import "core:testing"
import "dagda:dagda"

@(test)
test_inspect_gradient_fills_and_path_kind :: proc(t: ^testing.T) {
	lin_stops := [2]dagda.Gradient_Stop{
		{position = 0, color = {0x1F, 0x3A, 0x93, 255}},
		{position = 1, color = {0x6F, 0xA8, 0xDC, 255}},
	}
	rad_stops := [2]dagda.Gradient_Stop{
		{position = 0, color = {255, 255, 255, 255}},
		{position = 1, color = {0x1F, 0x3A, 0x93, 128}},
	}
	elems := [3]dagda.Canvas_Element{
		{info = {1, "bg"}, kind = .Rectangle, bounds = {0, 0, 1280, 720}},
		{info = {2, "shape.path"}, kind = .Path, bounds = {100, 100, 200, 150}},
		{info = {3, "solid.rect"}, kind = .Rectangle, bounds = {400, 100, 120, 80}},
	}
	frame, ok := dagda.resolve_canvas({size = {1280, 720}, elements = elems[:]}, {1280, 720})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)

	grads := [2]dagda.Element_Gradient{
		{id = 1, gradient = {kind = .Linear, angle_degrees = 90, stops = lin_stops[:]}},
		{id = 2, gradient = {kind = .Radial, center = {0.5, 0.5}, radius = 0.5, stops = rad_stops[:]}},
	}
	frame.gradients = grads[:]

	reply, _ := dispatch(frame, nil, nil, `{"op":"inspect"}`)
	defer delete(reply)
	testing.expect(t, strings.contains(reply, `"kind":"path"`))
	testing.expect(t, strings.contains(reply, `"fill":{"kind":"linear","angle_degrees":90,"stops":[{"position":0,"color":"#1F3A93","rgba":[31,58,147,255]},{"position":1,"color":"#6FA8DC","rgba":[111,168,220,255]}]}`))
	testing.expect(t, strings.contains(reply, `"fill":{"kind":"radial","center":{"x":0.5,"y":0.5},"radius":0.5,"stops":[{"position":0,"color":"#FFFFFF","rgba":[255,255,255,255]},{"position":1,"color":"#1F3A9380","rgba":[31,58,147,128]}]}`))

	// Solid element without gradient omits "fill".
	parsed, perr := json.parse_string(reply)
	testing.expect(t, perr == .None)
	defer json.destroy_value(parsed)
	root := parsed.(json.Object)
	arr := root["elements"].(json.Array)
	testing.expect_value(t, len(arr), 3)
	solid_obj := arr[2].(json.Object)
	_, has_fill := solid_obj["fill"]
	testing.expect(t, !has_fill)
}
