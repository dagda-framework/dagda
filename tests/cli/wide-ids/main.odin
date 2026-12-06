// Fixture for tests/cli/cli_test.py: object IDs above max(i64). The menu-bar
// title gets the host's synthetic ID (counting down from max(u64)); the
// button and the menu command use app IDs with the top bit set.
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

COUNT_ID   :: dagda.Object_Id(1)
BUMP_ID    :: dagda.Object_Id(0x8000_0000_0000_0007)
ADD_TEN_ID :: dagda.Object_Id(0xffff_ffff_ffff_fff1)

Model :: struct {
	count:    int,
	items:    [1]sdlhost.Menu_Item,
	menus:    [1]sdlhost.Menu,
	elements: [2]dagda.Element,
	buf:      [32]u8,
}

view :: proc(user_data: rawptr) -> dagda.View {
	m := (^Model)(user_data)
	m.elements = {
		{info = {id = COUNT_ID, role = "wide.count"}, kind = .Label, text = fmt.bprintf(m.buf[:], "%d", m.count)},
		{info = {id = BUMP_ID, role = "wide.bump"}, kind = .Button, text = "Bump"},
	}
	return {elements = m.elements[:]}
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	m := (^Model)(user_data)
	if action != .Activate {
		return false
	}
	switch id {
	case BUMP_ID:
		m.count += 1
	case ADD_TEN_ID:
		m.count += 10
	case:
		return false
	}
	return true
}

main :: proc() {
	m: Model
	m.items = {{info = {id = ADD_TEN_ID, role = "wide.add_ten"}, text = "Add Ten", enabled = true}}
	m.menus = {{text = "Edit", items = m.items[:]}}
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		os.exit(2)
	}
	os.exit(sdlhost.run({title = "Wide IDs", width = 360, height = 180, user_data = &m, view = view, handle = handle, menus = m.menus[:]}, opts))
}
