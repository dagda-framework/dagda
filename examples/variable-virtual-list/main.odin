package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "dagda:dagda"
import "dagda:dagda/controls"
import "dagda:dagda/sdlhost"

// Variable-height virtual list message timeline example (issue #340).
//
// Demonstrates 100,000 rows of deterministic random heights (28..124 pt):
// - Lazy per-row height measurement (only visible + overscan rows measured).
// - Bottom pinning: stays pinned on append when at bottom; stays put and shows
//   a "New messages" marker when scrolled up.
// - Prepend anchoring: inserting 50 older rows above keeps the first visible
//   row at the exact same screen position.
// - Jump to row by stable ID with top, centre, or bottom alignment.
// - Scrollbar colours driven by controls tokens and App.palette.

DEFAULT_ROW_COUNT :: 100000
ESTIMATED_HEIGHT  :: f32(56)
LIST_VP           :: dagda.Rect{x = 16, y = 56, width = 688, height = 388}
CANVAS_W          :: f32(720)
CANVAS_H          :: f32(460)

ID_STATUS   :: dagda.Object_Id(1)
ID_APPEND   :: dagda.Object_Id(2)
ID_PREPEND  :: dagda.Object_Id(3)
ID_JUMP     :: dagda.Object_Id(4)
ID_NEW_MSGS :: dagda.Object_Id(5)
ID_LIST     :: dagda.Object_Id(100)

// Initial stable IDs start at 1,000,000 so prepended older rows count downward
// (999,999, 999,998, ...) and appended newer rows count upward, giving O(1)
// bidirectional row_index <-> Object_Id mapping with zero re-indexing on prepend.
INITIAL_FIRST_ID :: dagda.Object_Id(1_000_000)

MAX_VISIBLE_ROWS :: 64

App_State :: struct {
	first_id:       dagda.Object_Id,
	row_count:      int,
	unread_count:   int,
	measure_calls:  int,
	selected_id:    dagda.Object_Id,
	has_selected:   bool,
	palette:        dagda.Palette,
	tokens:         controls.Tokens,

	status_buf:     [128]u8,
	new_msgs_buf:   [64]u8,
	row_labels:     [MAX_VISIBLE_ROWS][72]u8,
	elements:       [MAX_VISIBLE_ROWS + 5]dagda.Canvas_Element,
	label_styles:   [1]dagda.Label_Style_Entry,
	button_styles:  [4]dagda.Button_Style_Entry,
	child_ids:      [MAX_VISIBLE_ROWS]dagda.Object_Id,
	containers:     [1]dagda.Scroll_Container,
}

// Deterministic pseudo-random row height in [28, 124] logical points from the
// row's stable ID, so every message has a fixed height across prepends/appends.
row_height_for_id :: proc(id: dagda.Object_Id) -> f32 {
	x := u64(id) * 6364136223846793005 + 1442695040888963407
	x ~= x >> 33
	x *= 0xff51afd7ed558ccd
	x ~= x >> 33
	return f32(28 + (x % 97))
}

lookup_row_index :: proc(data: rawptr, id: dagda.Object_Id) -> (int, bool) {
	s := (^App_State)(data)
	if s.row_count <= 0 {
		return 0, false
	}
	base := u64(s.first_id)
	raw := u64(id)
	if raw < base {
		return 0, false
	}
	delta := raw - base
	if delta >= u64(s.row_count) {
		return 0, false
	}
	return int(delta), true
}

lookup_row_id :: proc(data: rawptr, row_index: int) -> (dagda.Object_Id, bool) {
	s := (^App_State)(data)
	if row_index < 0 || row_index >= s.row_count {
		return 0, false
	}
	return dagda.Object_Id(u64(s.first_id) + u64(row_index)), true
}

measure_row :: proc(data: rawptr, row_index: int, id: dagda.Object_Id) -> (f32, bool) {
	_ = row_index
	s := (^App_State)(data)
	s.measure_calls += 1
	return row_height_for_id(id), true
}

make_vlist_spec :: proc(s: ^App_State) -> dagda.Virtual_List_Spec {
	return {
		row_count            = s.row_count,
		row_index_of         = lookup_row_index,
		row_id_of            = lookup_row_id,
		row_lookup_data      = s,
		estimated_row_height = ESTIMATED_HEIGHT,
		measure_row          = measure_row,
		measure_data         = s,
		pin_to_bottom        = true,
		anchor_on_prepend    = true,
	}
}

build_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^App_State)(user_data)
	spec := make_vlist_spec(s)

	vis := sdlhost.scroll_virtual_rows(ID_LIST, LIST_VP.height, spec, overscan = 1)
	count := min(vis.count, MAX_VISIBLE_ROWS)
	pinned := sdlhost.scroll_is_pinned(ID_LIST)
	if pinned {
		s.unread_count = 0
	}

	status := fmt.bprintf(
		s.status_buf[:],
		"Rows: %d | Built: %d | Meas: %d | %s",
		s.row_count,
		count,
		s.measure_calls,
		pinned ? "Pinned" : "Scrolled",
	)

	el_n := 0
	s.elements[el_n] = {
		info   = {id = ID_STATUS, role = "timeline.status"},
		kind   = .Label,
		text   = status,
		bounds = {16, 14, 344, 30},
	}
	el_n += 1

	s.elements[el_n] = {
		info   = {id = ID_APPEND, role = "timeline.append"},
		kind   = .Button,
		text   = "Append",
		bounds = {368, 14, 92, 30},
	}
	el_n += 1

	s.elements[el_n] = {
		info   = {id = ID_PREPEND, role = "timeline.prepend"},
		kind   = .Button,
		text   = "Prepend 50",
		bounds = {468, 14, 120, 30},
	}
	el_n += 1

	s.elements[el_n] = {
		info   = {id = ID_JUMP, role = "timeline.jump"},
		kind   = .Button,
		text   = "Jump Mid",
		bounds = {596, 14, 108, 30},
	}
	el_n += 1

	s.label_styles[0] = {
		id = ID_STATUS,
		style = {font_size = 13, align = .Left, inset = 8},
	}
	btn_font := dagda.Button_Style{font_size = 13}
	s.button_styles[0] = {id = ID_APPEND, style = btn_font}
	s.button_styles[1] = {id = ID_PREPEND, style = btn_font}
	s.button_styles[2] = {id = ID_JUMP, style = btn_font}
	s.button_styles[3] = {id = ID_NEW_MSGS, style = btn_font}

	for i in 0 ..< count {
		row := vis.first + i
		id, _ := lookup_row_id(s, row)
		y, h := sdlhost.scroll_row_metrics(ID_LIST, row, ESTIMATED_HEIGHT)
		marker := (s.has_selected && s.selected_id == id) ? "> " : "  "
		lbl := fmt.bprintf(s.row_labels[i][:], "%sMsg #%d (row %d, %dpt)", marker, u64(id), row, int(h))
		s.elements[el_n] = {
			info   = {id = id, role = "timeline.row"},
			kind   = .Button,
			text   = lbl,
			bounds = {0, y, LIST_VP.width - 14, max(h - 2, 1)},
		}
		el_n += 1
		s.child_ids[i] = id
	}

	if !pinned && s.unread_count > 0 {
		badge := fmt.bprintf(s.new_msgs_buf[:], "New messages (%d)", s.unread_count)
		s.elements[el_n] = {
			info   = {id = ID_NEW_MSGS, role = "timeline.new_messages"},
			kind   = .Button,
			text   = badge,
			bounds = {LIST_VP.x + LIST_VP.width - 184, LIST_VP.y + LIST_VP.height - 38, 164, 30},
		}
		el_n += 1
	}

	s.containers[0] = {
		id           = ID_LIST,
		role         = "timeline.scroll",
		viewport     = LIST_VP,
		content_size = {LIST_VP.width, vis.total_height},
		child_ids    = s.child_ids[:count],
		virtual_list = spec,
	}

	return dagda.Canvas{
		size     = {width = CANVAS_W, height = CANVAS_H},
		elements = s.elements[:el_n],
	}
}

on_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate {
		return false
	}
	s := (^App_State)(user_data)

	switch id {
	case ID_APPEND:
		was_pinned := sdlhost.scroll_is_pinned(ID_LIST)
		new_id := dagda.Object_Id(u64(s.first_id) + u64(s.row_count))
		s.row_count += 1
		if !was_pinned {
			s.unread_count += 1
		}
		fmt.printf("APPENDED id=%d count=%d pinned=%v unread=%d\n", u64(new_id), s.row_count, was_pinned, s.unread_count)
		_ = os.flush(os.stdout)
		return true

	case ID_PREPEND:
		PREPEND_N :: 50
		if u64(s.first_id) <= PREPEND_N + 1000 {
			return false
		}
		s.first_id = dagda.Object_Id(u64(s.first_id) - PREPEND_N)
		s.row_count += PREPEND_N
		fmt.printf("PREPENDED n=%d first_id=%d count=%d\n", PREPEND_N, u64(s.first_id), s.row_count)
		_ = os.flush(os.stdout)
		return true

	case ID_JUMP:
		mid_idx := s.row_count / 2
		mid_id, ok := lookup_row_id(s, mid_idx)
		if !ok {
			return false
		}
		_ = sdlhost.scroll_to_row_id(ID_LIST, mid_id, .Center)
		fmt.printf("JUMPED id=%d row=%d\n", u64(mid_id), mid_idx)
		_ = os.flush(os.stdout)
		return true

	case ID_NEW_MSGS:
		s.unread_count = 0
		_ = sdlhost.scroll_pin_to_bottom(ID_LIST)
		fmt.println("PINNED")
		_ = os.flush(os.stdout)
		return true
	}

	if row_idx, ok := lookup_row_index(s, id); ok {
		s.selected_id = id
		s.has_selected = true
		fmt.printf("SELECTED id=%d row=%d\n", u64(id), row_idx)
		_ = os.flush(os.stdout)
		return true
	}
	return false
}

on_ready :: proc(user_data: rawptr, handle: sdlhost.Rebuild_Handle) {
	_ = user_data
	_ = handle
	fmt.println("READY")
	_ = os.flush(os.stdout)
}

main :: proc() {
	opts, app_argv, ok := sdlhost.parse_cli_args_split(os.args[1:])
	if !ok {
		fmt.eprintln("usage: variable-virtual-list [host-flags...] [--rows N] [--theme dark|light]")
		os.exit(2)
	}

	row_count := DEFAULT_ROW_COUNT
	scheme := controls.Scheme.Dark
	for i := 0; i < len(app_argv); i += 1 {
		arg := app_argv[i]
		if arg == "--rows" && i + 1 < len(app_argv) {
			i += 1
			n, parsed := strconv.parse_int(app_argv[i])
			if !parsed || n <= 0 {
				fmt.eprintf("variable-virtual-list: invalid --rows %q\n", app_argv[i])
				os.exit(2)
			}
			row_count = n
			continue
		}
		if arg == "--theme" && i + 1 < len(app_argv) {
			i += 1
			switch app_argv[i] {
			case "dark":
				scheme = .Dark
			case "light":
				scheme = .Light
			case:
				fmt.eprintf("variable-virtual-list: invalid --theme %q (expected dark or light)\n", app_argv[i])
				os.exit(2)
			}
			continue
		}
		fmt.eprintf("variable-virtual-list: unknown argument %q\n", arg)
		os.exit(2)
	}

	s := new(App_State)
	s.first_id = INITIAL_FIRST_ID
	s.row_count = row_count
	s.tokens = controls.tokens(scheme)
	s.palette = controls.palette_of(s.tokens)
	_ = build_canvas(s)

	app := sdlhost.App{
		title             = "Dagda Variable-Height Virtual List (100,000 rows)",
		width             = i32(CANVAS_W),
		height            = i32(CANVAS_H),
		user_data         = s,
		canvas            = build_canvas,
		handle            = on_handle,
		on_ready          = on_ready,
		scroll_containers = s.containers[:],
		label_styles      = s.label_styles[:],
		button_styles     = s.button_styles[:],
		palette           = &s.palette,
	}

	code := sdlhost.run(app, opts)
	free(s)
	os.exit(code)
}
