#+test
package driver

import "core:encoding/json"
import "core:strings"
import "core:testing"
import "dagda:dagda"

@(test)
test_inspect_text_path_and_hit_test_extent :: proc(t: ^testing.T) {
	elems := [2]dagda.Canvas_Element{
		{info = {1, "arc.title"}, kind = .Label, text = "Curved Title", bounds = {0, 0, 0, 0}},
		{info = {2, "plain.label"}, kind = .Label, text = "Plain", bounds = {10, 10, 80, 24}},
	}
	frame, ok := dagda.resolve_canvas({size = {640, 360}, elements = elems[:]}, {640, 360})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)

	tps := [1]dagda.Resolved_Text_Path{
		{
			id            = 1,
			kind          = .Arc,
			path_length   = 376.99,
			placed_width  = 180.5,
			scale         = 1,
			clipped       = false,
			extent_canvas = {120, 60, 240, 80},
			extent_window = {120, 60, 240, 80},
		},
	}
	frame.text_paths = tps[:]

	reply, _ := dispatch(frame, nil, nil, `{"op":"inspect"}`)
	defer delete(reply)
	testing.expect(t, strings.contains(reply, `"text":"Curved Title"`))
	testing.expect(t, strings.contains(reply, `"text_path":{"kind":"arc"`))
	testing.expect(t, strings.contains(reply, `"extent":{"x":120,"y":60,"width":240,"height":80}`))

	// Hit-test uses the measured curved-text extent even when declared bounds are empty.
	hit_id, hit_ok := dagda.hit_test_canvas(frame, {200, 100})
	testing.expect(t, hit_ok)
	testing.expect_value(t, hit_id, dagda.Object_Id(1))

	// Plain label omits "text_path".
	parsed, perr := json.parse_string(reply)
	testing.expect(t, perr == .None)
	defer json.destroy_value(parsed)
	arr := parsed.(json.Object)["elements"].(json.Array)
	plain_obj := arr[1].(json.Object)
	_, has_tp := plain_obj["text_path"]
	testing.expect(t, !has_tp)
}
