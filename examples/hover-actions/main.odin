package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "dagda:dagda"
import "dagda:dagda/controls"
import "dagda:dagda/sdlhost"

// Reveal-on-hover per-message action toolbar in a variable-height virtual list (#400).
//
// Demonstrates:
// - App.hover_targets listing only visible message row IDs so pointer motion
//   over a row's body label or its revealed action buttons (Edit, Delete, Pin,
//   React) causes zero extra callbacks and zero extra rebuilds.
// - App.on_hover_change firing only when the hovered row changes, returning
//   true to rebuild once.
// - Automatic hover updates when scrolling moves a different row under a still
//   pointer, when Delete removes the hovered row, and when the pointer leaves.
// - One handler for both local pointer motion and driver hover (dagda-client hover).

DEFAULT_ROW_COUNT :: 500
ESTIMATED_HEIGHT  :: f32(60)
CANVAS_W          :: f32(720)
CANVAS_H          :: f32(460)
LIST_VP           :: dagda.Rect{x = 16, y = 56, width = 688, height = 388}
SCROLLBAR_GUTTER  :: f32(14)

ID_STATUS     :: dagda.Object_Id(1)
ID_LIST       :: dagda.Object_Id(100)
ID_ACT_EDIT   :: dagda.Object_Id(201)
ID_ACT_DELETE :: dagda.Object_Id(202)
ID_ACT_PIN    :: dagda.Object_Id(203)
ID_ACT_REACT  :: dagda.Object_Id(204)

INITIAL_ROW_ID :: dagda.Object_Id(10_000)
BODY_ID_OFFSET :: dagda.Object_Id(1_000_000)

MAX_VISIBLE_ROWS :: 48
MAX_ELEMENTS     :: MAX_VISIBLE_ROWS * 2 + 8
MAX_CHILDREN     :: MAX_VISIBLE_ROWS * 2 + 4

Message :: struct {
	id:        dagda.Object_Id,
	index_num: int,
	height:    f32,
	edited:    bool,
	pinned:    bool,
	reactions: int,
}

App_State :: struct {
	messages:       [dynamic]Message,
	has_hovered:    bool,
	hovered_row:    dagda.Object_Id,
	build_count:    int,
	last_action:    [64]u8,
	last_action_len: int,

	scheme:         controls.Scheme,
	tokens:         controls.Tokens,
	palette:        dagda.Palette,

	status_buf:     [160]u8,
	row_text_bufs:  [MAX_VISIBLE_ROWS][128]u8,
	pin_label_buf:  [16]u8,

	elements:       [MAX_ELEMENTS]dagda.Canvas_Element,
	graphics:       [MAX_VISIBLE_ROWS]sdlhost.Graphic,
	label_styles:   [MAX_VISIBLE_ROWS + 1]dagda.Label_Style_Entry,
	button_styles:  [4]dagda.Button_Style_Entry,
	hover_targets:  [MAX_VISIBLE_ROWS]dagda.Object_Id,
	child_ids:      [MAX_CHILDREN]dagda.Object_Id,
	containers:     [1]dagda.Scroll_Container,
}

row_height_for_id :: proc(id: dagda.Object_Id) -> f32 {
	x := u64(id) * 6364136223846793005 + 1442695040888963407
	x ~= x >> 33
	x *= 0xff51afd7ed558ccd
	x ~= x >> 33
	return f32(48 + (x % 45))
}

author_for_num :: proc(n: int) -> string {
	authors := [?]string{"Alice", "Bob", "Carol", "Dave", "Eve"}
	return authors[n % len(authors)]
}

lookup_row_index :: proc(data: rawptr, id: dagda.Object_Id) -> (int, bool) {
	s := (^App_State)(data)
	// Message IDs are strictly increasing even after deletions: binary search.
	lo, hi := 0, len(s.messages)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		mid_id := s.messages[mid].id
		if mid_id == id {
			return mid, true
		}
		if mid_id < id {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return 0, false
}

lookup_row_id :: proc(data: rawptr, row_index: int) -> (dagda.Object_Id, bool) {
	s := (^App_State)(data)
	if row_index < 0 || row_index >= len(s.messages) {
		return 0, false
	}
	return s.messages[row_index].id, true
}

measure_row :: proc(data: rawptr, row_index: int, id: dagda.Object_Id) -> (f32, bool) {
	_ = id
	s := (^App_State)(data)
	if row_index < 0 || row_index >= len(s.messages) {
		return ESTIMATED_HEIGHT, false
	}
	return s.messages[row_index].height, true
}

make_vlist_spec :: proc(s: ^App_State) -> dagda.Virtual_List_Spec {
	return {
		row_count            = len(s.messages),
		row_index_of         = lookup_row_index,
		row_id_of            = lookup_row_id,
		row_lookup_data      = s,
		estimated_row_height = ESTIMATED_HEIGHT,
		measure_row          = measure_row,
		measure_data         = s,
		pin_to_bottom        = false,
		anchor_on_prepend    = false,
	}
}

set_last_action :: proc(s: ^App_State, format: string, args: ..any) {
	str := fmt.bprintf(s.last_action[:], format, ..args)
	s.last_action_len = len(str)
}

build_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^App_State)(user_data)
	s.build_count += 1

	spec := make_vlist_spec(s)
	vis := sdlhost.scroll_virtual_rows(ID_LIST, LIST_VP.height, spec, overscan = 1)
	count := min(vis.count, MAX_VISIBLE_ROWS)

	last := s.last_action_len > 0 ? string(s.last_action[:s.last_action_len]) : "none"
	status: string
	if s.has_hovered {
		status = fmt.bprintf(
			s.status_buf[:],
			"Hovered: %d | Messages: %d | Rebuilds: %d | Last: %s",
			u64(s.hovered_row),
			len(s.messages),
			s.build_count,
			last,
		)
	} else {
		status = fmt.bprintf(
			s.status_buf[:],
			"Hovered: none | Messages: %d | Rebuilds: %d | Last: %s",
			len(s.messages),
			s.build_count,
			last,
		)
	}

	el_n := 0
	gfx_n := 0
	lbl_n := 0
	ch_n := 0

	s.elements[el_n] = {
		info   = {id = ID_STATUS, role = "timeline.status"},
		kind   = .Label,
		text   = status,
		bounds = {16, 14, 688, 30},
	}
	el_n += 1
	s.label_styles[lbl_n] = {
		id    = ID_STATUS,
		style = {font_size = 13, align = .Left, inset = 8},
	}
	lbl_n += 1

	// Clear unused hover_targets and graphics slots in place (borrowed backing arrays).
	for i in 0 ..< MAX_VISIBLE_ROWS {
		s.hover_targets[i] = 0
		s.graphics[i] = {}
	}
	for i in 1 ..< len(s.label_styles) {
		s.label_styles[i] = {}
	}

	row_bg_idle := s.scheme == .Light ? dagda.Color{242, 244, 248, 255} : dagda.Color{36, 40, 48, 255}
	row_bg_hover := s.scheme == .Light ? dagda.Color{224, 236, 252, 255} : dagda.Color{50, 62, 82, 255}
	row_border_idle := s.scheme == .Light ? dagda.Color{216, 222, 232, 255} : dagda.Color{54, 60, 72, 255}
	row_border_hover := s.scheme == .Light ? dagda.Color{110, 156, 228, 255} : dagda.Color{96, 146, 224, 255}
	row_text_color := s.scheme == .Light ? dagda.Color{24, 28, 36, 255} : dagda.Color{232, 236, 244, 255}

	row_w := LIST_VP.width - SCROLLBAR_GUTTER - 4
	action_btn_style := dagda.Button_Style{font_size = 12, corner_radius = 4}
	s.button_styles[0] = {id = ID_ACT_EDIT, style = action_btn_style}
	s.button_styles[1] = {id = ID_ACT_DELETE, style = action_btn_style}
	s.button_styles[2] = {id = ID_ACT_PIN, style = action_btn_style}
	s.button_styles[3] = {id = ID_ACT_REACT, style = action_btn_style}

	for i in 0 ..< count {
		row_idx := vis.first + i
		msg := s.messages[row_idx]
		y, h := sdlhost.scroll_row_metrics(ID_LIST, row_idx, ESTIMATED_HEIGHT)
		card_h := max(h - 4, 24)
		is_hov := s.has_hovered && s.hovered_row == msg.id

		// Row container rectangle: opted into App.hover_targets.
		s.elements[el_n] = {
			info   = {id = msg.id, role = "message.row"},
			kind   = .Rectangle,
			bounds = {0, y, row_w, card_h},
		}
		el_n += 1
		s.child_ids[ch_n] = msg.id
		ch_n += 1
		s.hover_targets[i] = msg.id
		s.graphics[gfx_n] = {
			id           = msg.id,
			fill         = is_hov ? row_bg_hover : row_bg_idle,
			stroke       = is_hov ? row_border_hover : row_border_idle,
			stroke_width  = 1,
			corner_radius = 6,
		}
		gfx_n += 1

		// Message body label (not in hover_targets: moving over it keeps the row hovered).
		body_id := dagda.Object_Id(u64(msg.id) + u64(BODY_ID_OFFSET))
		flags_ed := msg.edited ? " [edited]" : ""
		flags_pin := msg.pinned ? " [pinned]" : ""
		body_str: string
		if msg.reactions > 0 {
			body_str = fmt.bprintf(
				s.row_text_bufs[i][:],
				"%s (#%d): Message %d%s%s +%d",
				author_for_num(msg.index_num),
				u64(msg.id),
				msg.index_num,
				flags_ed,
				flags_pin,
				msg.reactions,
			)
		} else {
			body_str = fmt.bprintf(
				s.row_text_bufs[i][:],
				"%s (#%d): Message %d%s%s",
				author_for_num(msg.index_num),
				u64(msg.id),
				msg.index_num,
				flags_ed,
				flags_pin,
			)
		}
		body_w := is_hov ? max(row_w - 252, 80) : row_w - 20
		s.elements[el_n] = {
			info   = {id = body_id, role = "message.body"},
			kind   = .Label,
			text   = body_str,
			bounds = {10, y + 6, body_w, card_h - 12},
		}
		el_n += 1
		s.child_ids[ch_n] = body_id
		ch_n += 1
		s.label_styles[lbl_n] = {
			id    = body_id,
			style = {box = dagda.Label_Box.None, color = row_text_color, font_size = 13, align = .Left, inset = 4},
		}
		lbl_n += 1

		// Reveal-on-hover action toolbar: shown ONLY for the currently hovered row.
		if is_hov {
			btn_h := f32(24)
			btn_y := y + (card_h - btn_h) * 0.5
			bx := row_w - 236
			pin_text := msg.pinned ? fmt.bprintf(s.pin_label_buf[:], "Unpin") : fmt.bprintf(s.pin_label_buf[:], "Pin")

			s.elements[el_n] = {
				info   = {id = ID_ACT_EDIT, role = "message.action.edit"},
				kind   = .Button,
				text   = "Edit",
				bounds = {bx, btn_y, 48, btn_h},
			}
			el_n += 1
			s.child_ids[ch_n] = ID_ACT_EDIT
			ch_n += 1

			s.elements[el_n] = {
				info   = {id = ID_ACT_DELETE, role = "message.action.delete"},
				kind   = .Button,
				text   = "Delete",
				bounds = {bx + 52, btn_y, 60, btn_h},
			}
			el_n += 1
			s.child_ids[ch_n] = ID_ACT_DELETE
			ch_n += 1

			s.elements[el_n] = {
				info   = {id = ID_ACT_PIN, role = "message.action.pin"},
				kind   = .Button,
				text   = pin_text,
				bounds = {bx + 116, btn_y, 52, btn_h},
			}
			el_n += 1
			s.child_ids[ch_n] = ID_ACT_PIN
			ch_n += 1

			s.elements[el_n] = {
				info   = {id = ID_ACT_REACT, role = "message.action.react"},
				kind   = .Button,
				text   = "React",
				bounds = {bx + 172, btn_y, 56, btn_h},
			}
			el_n += 1
			s.child_ids[ch_n] = ID_ACT_REACT
			ch_n += 1
		}
	}

	s.containers[0] = {
		id           = ID_LIST,
		role         = "timeline.scroll",
		viewport     = LIST_VP,
		content_size = {LIST_VP.width, vis.total_height},
		child_ids    = s.child_ids[:ch_n],
		virtual_list = spec,
	}

	return dagda.Canvas{
		size     = {width = CANVAS_W, height = CANVAS_H},
		elements = s.elements[:el_n],
	}
}

on_hover_change :: proc(user_data: rawptr, change: sdlhost.Hover_Change) -> bool {
	s := (^App_State)(user_data)
	s.has_hovered = change.has_target
	s.hovered_row = change.target_id
	if change.has_target {
		fmt.printf("HOVER target=%d\n", u64(change.target_id))
	} else {
		fmt.println("HOVER none")
	}
	_ = os.flush(os.stdout)
	return true
}

on_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate {
		return false
	}
	s := (^App_State)(user_data)
	if !s.has_hovered {
		return false
	}
	idx, ok := lookup_row_index(s, s.hovered_row)
	if !ok {
		return false
	}
	msg_id := s.messages[idx].id
	switch id {
	case ID_ACT_EDIT:
		s.messages[idx].edited = true
		set_last_action(s, "edit %d", u64(msg_id))
		fmt.printf("ACTION edit id=%d\n", u64(msg_id))
		_ = os.flush(os.stdout)
		return true
	case ID_ACT_DELETE:
		ordered_remove(&s.messages, idx)
		set_last_action(s, "delete %d", u64(msg_id))
		fmt.printf("ACTION delete id=%d\n", u64(msg_id))
		_ = os.flush(os.stdout)
		return true
	case ID_ACT_PIN:
		s.messages[idx].pinned = !s.messages[idx].pinned
		set_last_action(s, "%s %d", s.messages[idx].pinned ? "pin" : "unpin", u64(msg_id))
		fmt.printf("ACTION pin id=%d pinned=%v\n", u64(msg_id), s.messages[idx].pinned)
		_ = os.flush(os.stdout)
		return true
	case ID_ACT_REACT:
		s.messages[idx].reactions += 1
		set_last_action(s, "react %d (%d)", u64(msg_id), s.messages[idx].reactions)
		fmt.printf("ACTION react id=%d count=%d\n", u64(msg_id), s.messages[idx].reactions)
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
		fmt.eprintln("usage: hover-actions [host-flags...] [--rows N] [--theme dark|light]")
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
				fmt.eprintf("hover-actions: invalid --rows %q\n", app_argv[i])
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
				fmt.eprintf("hover-actions: invalid --theme %q\n", app_argv[i])
				os.exit(2)
			}
			continue
		}
		fmt.eprintf("hover-actions: unknown argument %q\n", arg)
		os.exit(2)
	}

	s := new(App_State)
	s.scheme = scheme
	s.tokens = controls.tokens(scheme)
	s.palette = controls.palette_of(s.tokens)
	reserve(&s.messages, row_count)
	for i in 0 ..< row_count {
		id := dagda.Object_Id(u64(INITIAL_ROW_ID) + u64(i))
		append(&s.messages, Message{
			id        = id,
			index_num = i,
			height    = row_height_for_id(id),
		})
	}
	// Seed initial borrowed slices before run.
	_ = build_canvas(s)
	s.build_count = 0

	app := sdlhost.App{
		title             = "Dagda Hover Row Actions",
		width             = i32(CANVAS_W),
		height            = i32(CANVAS_H),
		user_data         = s,
		canvas            = build_canvas,
		handle            = on_handle,
		on_ready          = on_ready,
		graphics          = s.graphics[:],
		label_styles      = s.label_styles[:],
		button_styles     = s.button_styles[:],
		scroll_containers = s.containers[:],
		palette           = &s.palette,
		hover_targets     = s.hover_targets[:],
		on_hover_change   = on_hover_change,
	}

	code := sdlhost.run(app, opts)
	delete(s.messages)
	free(s)
	os.exit(code)
}
