package main

// Object IDs the script runner must keep exact (#166): adjacent IDs above
// 2^53 (one f64), around 2^63 (the end of i64), and a menu whose title the
// host numbers down from max(u64), in the same frame as the app's own IDs.

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

LOW_VALUE :: dagda.Object_Id(9007199254740992) // 2^53
LOW_BUTTON :: dagda.Object_Id(9007199254740993) // 2^53 + 1: the same f64 as LOW_VALUE
HIGH_VALUE :: dagda.Object_Id(9223372036854775806)
HIGH_BUTTON :: dagda.Object_Id(9223372036854775807) // 2^63 - 1
BIG_VALUE :: dagda.Object_Id(9223372036854775808) // 2^63: no i64
BIG_BUTTON :: dagda.Object_Id(9223372036854775809)
PING_ITEM :: dagda.Object_Id(9223372036854775810) // a menu item above i64
MARKER :: dagda.Object_Id(18446744073709551615) // max(u64): menu titles start below it
// Text that begins with the bytes the script runner tags IDs with: it must
// stay text (#166 review).
MARKER_TEXT :: "\x00u64:18446744073709551614"

Ids :: struct {
	low, high, big, ping: int,
	low_buf:   [32]u8,
	high_buf:  [32]u8,
	big_buf:   [64]u8,
	elements:  [7]dagda.Element,
	items:     [1]sdlhost.Menu_Item,
	menus:     [1]sdlhost.Menu,
}

view :: proc(user_data: rawptr) -> dagda.View {
	s := (^Ids)(user_data)
	s.elements = {
		{info = {id = LOW_VALUE, role = "low.value"}, kind = .Label, text = fmt.bprintf(s.low_buf[:], "%d", s.low)},
		{info = {id = LOW_BUTTON, role = "low.increment"}, kind = .Button, text = "Low"},
		{info = {id = HIGH_VALUE, role = "high.value"}, kind = .Label, text = fmt.bprintf(s.high_buf[:], "%d", s.high)},
		{info = {id = HIGH_BUTTON, role = "high.increment"}, kind = .Button, text = "High"},
		{info = {id = BIG_VALUE, role = "big.value"}, kind = .Label, text = fmt.bprintf(s.big_buf[:], "%d ping=%d", s.big, s.ping)},
		{info = {id = BIG_BUTTON, role = "big.increment"}, kind = .Button, text = "Big"},
		{info = {id = MARKER, role = "marker.text"}, kind = .Label, text = MARKER_TEXT},
	}
	return {elements = s.elements[:]}
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	s := (^Ids)(user_data)
	if action != .Activate {
		return false
	}
	switch id {
	case LOW_BUTTON:
		s.low += 1
	case HIGH_BUTTON:
		s.high += 1
	case BIG_BUTTON:
		s.big += 1
	case PING_ITEM:
		s.ping += 1
	case:
		return false
	}
	fmt.printf("ACTIVATE id=%d\n", u64(id))
	return true
}

main :: proc() {
	s: Ids
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		os.exit(2)
	}
	s.items = {{info = {id = PING_ITEM, role = "tools.ping"}, text = "Ping", enabled = true}}
	s.menus = {{text = "Tools", items = s.items[:]}}
	app := sdlhost.App{
		title = "Dagda stable IDs", width = 420, height = 320,
		user_data = &s, view = view, handle = handle, menus = s.menus[:],
	}
	os.exit(sdlhost.run(app, opts))
}
