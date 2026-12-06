// Fixture for tests/cli/cli_test.py: pointer targeting of elements whose
// layout bounds are not what is painted. On a 360x180 canvas in a 360x180
// window:
//   clip.edge   hangs off the bottom: the middle of its bounds is outside
//               the window, the middle of its painted part is inside;
//   clip.off    lies wholly outside: nothing of it is painted;
//   clip.under  is covered completely by clip.over, drawn after it.
// clip.count shows which buttons have been activated.
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

COUNT_ID :: dagda.Object_Id(1)
EDGE_ID  :: dagda.Object_Id(2)
OFF_ID   :: dagda.Object_Id(3)
UNDER_ID :: dagda.Object_Id(4)
OVER_ID  :: dagda.Object_Id(5)

Model :: struct {
	edge, off, under, over: int,
	elements:               [5]dagda.Canvas_Element,
	buf:                    [64]u8,
}

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	m := (^Model)(user_data)
	m.elements = {
		{info = {id = COUNT_ID, role = "clip.count"}, kind = .Label, bounds = {16, 10, 328, 30},
		 text = fmt.bprintf(m.buf[:], "edge=%d off=%d under=%d over=%d", m.edge, m.off, m.under, m.over)},
		{info = {id = UNDER_ID, role = "clip.under"}, kind = .Button, bounds = {16, 60, 160, 40}, text = "Under"},
		{info = {id = OVER_ID, role = "clip.over"}, kind = .Button, bounds = {16, 60, 160, 40}, text = "Over"},
		{info = {id = EDGE_ID, role = "clip.edge"}, kind = .Button, bounds = {16, 150, 160, 70}, text = "Edge"},
		{info = {id = OFF_ID, role = "clip.off"}, kind = .Button, bounds = {200, 400, 120, 40}, text = "Off"},
	}
	return {size = {360, 180}, elements = m.elements[:]}
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	m := (^Model)(user_data)
	if action != .Activate {
		return false
	}
	switch id {
	case EDGE_ID:  m.edge += 1
	case OFF_ID:   m.off += 1
	case UNDER_ID: m.under += 1
	case OVER_ID:  m.over += 1
	case:          return false
	}
	return true
}

main :: proc() {
	m: Model
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		os.exit(2)
	}
	os.exit(sdlhost.run({title = "Clipped", width = 360, height = 180, user_data = &m, canvas = canvas, handle = handle}, opts))
}
