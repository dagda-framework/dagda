// Fixture for tests/verify/verify_test.py (#165): a `dagda new`-style project
// whose test lives at the project root (tests/), not beside the package (src/).
package main

import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

Model :: struct {
	elements: [1]dagda.Canvas_Element,
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	m := (^Model)(data)
	m.elements = {{info = {id = 1, role = "project.title"}, kind = .Label, text = "Draft", bounds = {20, 20, 280, 48}}}
	return {size = {320, 120}, elements = m.elements[:]}
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok { os.exit(2) }
	m: Model
	os.exit(sdlhost.run({title = "Verify project", width = 320, height = 120, user_data = &m, canvas = canvas}, opts))
}
