package main

import "core:fmt"
import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

ROW_COUNT  :: 10000
ROW_HEIGHT :: f32(32)
LIST_VP    :: dagda.Rect{x = 20, y = 56, width = 440, height = 320}

ID_STATUS :: dagda.Object_Id(1)
ID_SWAP   :: dagda.Object_Id(2)
ID_LIST   :: dagda.Object_Id(100)
ROW_BASE  :: dagda.Object_Id(1000) // initial stable ID of record r is Object_Id(1000 + r)

MAX_VISIBLE_ROWS :: 64

App_State :: struct {
	row_records:   [ROW_COUNT]int, // row_records[visual_row] = stable record number (ID = ROW_BASE + record)
	record_to_row: [ROW_COUNT]int, // inverse index for O(1) offscreen ID -> visual row lookup
	selected_row:  int,
	activated_rec: int,
	activated_row: int,
	has_activated: bool,
	status_buf:    [128]u8,
	row_labels:    [MAX_VISIBLE_ROWS][48]u8,
	elements:      [MAX_VISIBLE_ROWS + 2]dagda.Canvas_Element,
	child_ids:     [MAX_VISIBLE_ROWS]dagda.Object_Id,
	containers:    [1]dagda.Scroll_Container,
}

lookup_row_index :: proc(data: rawptr, id: dagda.Object_Id) -> (int, bool) {
	s := (^App_State)(data)
	base := u64(ROW_BASE)
	raw := u64(id)
	if raw < base || raw - base >= ROW_COUNT {
		return 0, false
	}
	rec := int(raw - base)
	return s.record_to_row[rec], true
}

build_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^App_State)(user_data)

	vis := sdlhost.scroll_visible_rows(ID_LIST, LIST_VP.height, ROW_COUNT, ROW_HEIGHT, overscan = 1)
	count := min(vis.count, MAX_VISIBLE_ROWS)

	status: string
	if s.has_activated {
		status = fmt.bprintf(s.status_buf[:], "Rows: %d | Built: %d | Sel: %d | Act: rec %d @ row %d", ROW_COUNT, count, s.selected_row, s.activated_rec, s.activated_row)
	} else {
		status = fmt.bprintf(s.status_buf[:], "Rows: %d | Built: %d | Sel: %d", ROW_COUNT, count, s.selected_row)
	}

	s.elements[0] = {
		info   = {id = ID_STATUS, role = "outline.status"},
		kind   = .Label,
		text   = status,
		bounds = {20, 14, 340, 30},
	}
	s.elements[1] = {
		info   = {id = ID_SWAP, role = "outline.swap"},
		kind   = .Button,
		text   = "Swap",
		bounds = {370, 14, 90, 30},
	}

	for i in 0 ..< count {
		row := vis.first + i
		rec := s.row_records[row]
		id := dagda.Object_Id(u64(ROW_BASE) + u64(rec))
		marker := row == s.selected_row ? "> " : "  "
		lbl := fmt.bprintf(s.row_labels[i][:], "%sRecord %d (row %d)", marker, rec, row)
		s.elements[i + 2] = {
			info   = {id = id, role = "outline.row"},
			kind   = .Button,
			text   = lbl,
			bounds = {0, f32(row) * ROW_HEIGHT, LIST_VP.width - 14, ROW_HEIGHT - 2},
		}
		s.child_ids[i] = id
	}

	s.containers[0] = {
		id           = ID_LIST,
		role         = "outline.scroll",
		viewport     = LIST_VP,
		content_size = {LIST_VP.width, vis.total_height},
		child_ids    = s.child_ids[:count],
		virtual_list = {
			row_count       = ROW_COUNT,
			row_height      = ROW_HEIGHT,
			row_index_of    = lookup_row_index,
			row_lookup_data = s,
		},
	}

	return dagda.Canvas{
		size     = {width = 480, height = 400},
		elements = s.elements[:count + 2],
	}
}

on_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate {
		return false
	}
	s := (^App_State)(user_data)
	if id == ID_SWAP {
		a, b := s.row_records[9000], s.row_records[4500]
		s.row_records[9000], s.row_records[4500] = b, a
		s.record_to_row[b], s.record_to_row[a] = 9000, 4500
		fmt.printf("SWAPPED row9000=rec%d row4500=rec%d\n", b, a)
		_ = os.flush(os.stdout)
		return true
	}
	row_idx, ok := lookup_row_index(s, id)
	if !ok {
		return false
	}
	rec := s.row_records[row_idx]
	s.selected_row = row_idx
	s.activated_rec = rec
	s.activated_row = row_idx
	s.has_activated = true
	_ = sdlhost.scroll_into_view(ID_LIST, {0, f32(row_idx) * ROW_HEIGHT, LIST_VP.width, ROW_HEIGHT})
	fmt.printf("ACTIVATED row=%d rec=%d id=%d origin=%v\n", row_idx, rec, id, sdlhost.current_action_origin())
	_ = os.flush(os.stdout)
	return true
}

on_key :: proc(user_data: rawptr, key: sdlhost.Key, mods: sdlhost.Key_Mods, repeat: bool) -> bool {
	_ = repeat
	if mods != {} {
		return false
	}
	s := (^App_State)(user_data)
	next := s.selected_row
	page := max(int(LIST_VP.height / ROW_HEIGHT) - 1, 1)
	#partial switch key {
	case .Down:     next += 1
	case .Up:       next -= 1
	case .PageDown: next += page
	case .PageUp:   next -= page
	case .Home:     next = 0
	case .End:      next = ROW_COUNT - 1
	case .Enter:
		rec := s.row_records[s.selected_row]
		return on_handle(user_data, dagda.Object_Id(u64(ROW_BASE) + u64(rec)), .Activate)
	case:
		return false
	}
	next = clamp(next, 0, ROW_COUNT - 1)
	if next == s.selected_row {
		return false
	}
	s.selected_row = next
	_ = sdlhost.scroll_into_view(ID_LIST, {0, f32(next) * ROW_HEIGHT, LIST_VP.width, ROW_HEIGHT})
	fmt.printf("SELECTED row=%d\n", next)
	_ = os.flush(os.stdout)
	return true
}

on_ready :: proc(user_data: rawptr, handle: sdlhost.Rebuild_Handle) {
	_ = user_data
	_ = handle
	fmt.println("READY")
	_ = os.flush(os.stdout)
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: virtual-list [--socket PATH] [--size WxH] [--control-stdin]")
		os.exit(2)
	}

	s := new(App_State)
	for i in 0 ..< ROW_COUNT {
		s.row_records[i] = i
		s.record_to_row[i] = i
	}
	_ = build_canvas(s)

	app := sdlhost.App{
		title             = "Dagda Virtual List (10,000 rows)",
		width             = 480,
		height            = 400,
		user_data         = s,
		canvas            = build_canvas,
		handle            = on_handle,
		on_key            = on_key,
		on_ready          = on_ready,
		scroll_containers = s.containers[:],
	}

	code := sdlhost.run(app, opts)
	free(s)
	os.exit(code)
}
