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
// - App.hover_targets updated via sdlhost.set_hover_targets to the exact slice
//   of visible message row IDs (no zero padding) so pointer motion over a row's
//   body label or its revealed action buttons (Edit, Delete, Pin, React, More)
//   causes zero extra callbacks and zero extra rebuilds.
// - Stable per-row action IDs derived from the message row ID so keyboard focus
//   (Tab -> Enter) and driver `invoke` always target the intended row even if
//   the pointer moves elsewhere.
// - Keyboard focus keeping a row's toolbar visible via App.on_focus_change.
// - A "More" dropdown and a "React" popover anchored to revealed toolbar buttons
//   staying open while hovered/interacted with because open host overlays freeze
//   the reported hover stack until they close.
// - Automatic hover updates when scrolling moves a different row under a still
//   pointer, when Delete removes the hovered row, and when the pointer leaves.

DEFAULT_ROW_COUNT :: 500
ESTIMATED_HEIGHT  :: f32(60)
CANVAS_W          :: f32(720)
CANVAS_H          :: f32(460)
LIST_VP           :: dagda.Rect{x = 16, y = 56, width = 688, height = 388}
SCROLLBAR_GUTTER  :: f32(14)

ID_STATUS :: dagda.Object_Id(1)
ID_LIST   :: dagda.Object_Id(100)

INITIAL_ROW_ID   :: dagda.Object_Id(10_000)
BODY_ID_OFFSET   :: dagda.Object_Id(1_000_000)
ACTION_ID_BASE   :: dagda.Object_Id(2_000_000)
ACTION_ID_STRIDE :: u64(16)

Row_Action :: enum u64 {
	None        = 0,
	Edit        = 1,
	Delete      = 2,
	Pin         = 3,
	React       = 4,
	More        = 5,
	More_Copy   = 6,
	More_Unread = 7,
	React_Pop   = 8,
	React_Up    = 9,
	React_Heart = 10,
	React_Party = 11,
}

row_action_id :: proc(row_id: dagda.Object_Id, act: Row_Action) -> dagda.Object_Id {
	return dagda.Object_Id(u64(ACTION_ID_BASE) + u64(row_id) * ACTION_ID_STRIDE + u64(act))
}

decode_row_action :: proc(id: dagda.Object_Id) -> (row_id: dagda.Object_Id, act: Row_Action, ok: bool) {
	raw := u64(id)
	if raw < u64(ACTION_ID_BASE) {
		return 0, .None, false
	}
	rel := raw - u64(ACTION_ID_BASE)
	slot := rel % ACTION_ID_STRIDE
	rid := rel / ACTION_ID_STRIDE
	if rid < u64(INITIAL_ROW_ID) || slot == 0 || slot > u64(Row_Action.React_Party) {
		return 0, .None, false
	}
	return dagda.Object_Id(rid), Row_Action(slot), true
}

MAX_VISIBLE_ROWS    :: 48
MAX_ACTIVE_TOOLBARS :: 3 // hovered row, keyboard-focused row, and/or popover-anchored row
MAX_TOOLBAR_BTNS    :: 5
MAX_ELEMENTS        :: MAX_VISIBLE_ROWS * 2 + MAX_ACTIVE_TOOLBARS * MAX_TOOLBAR_BTNS + 8
MAX_CHILDREN        :: MAX_VISIBLE_ROWS * 2 + MAX_ACTIVE_TOOLBARS * MAX_TOOLBAR_BTNS + 4

Message :: struct {
	id:        dagda.Object_Id,
	index_num: int,
	height:    f32,
	edited:    bool,
	pinned:    bool,
	unread:    bool,
	reactions: int,
}

App_State :: struct {
	messages:           [dynamic]Message,
	has_hovered:        bool,
	hovered_row:        dagda.Object_Id,
	has_focused_row:    bool,
	focused_row:        dagda.Object_Id,
	react_popover_open: bool,
	react_popover_row:  dagda.Object_Id,
	build_count:        int,
	hover_target_count: int,
	last_action:        [64]u8,
	last_action_len:    int,

	scheme:             controls.Scheme,
	tokens:             controls.Tokens,
	palette:            dagda.Palette,

	status_buf:         [160]u8,
	row_text_bufs:      [MAX_VISIBLE_ROWS][128]u8,
	pin_label_bufs:     [MAX_ACTIVE_TOOLBARS][16]u8,

	elements:           [MAX_ELEMENTS]dagda.Canvas_Element,
	graphics:           [MAX_VISIBLE_ROWS]sdlhost.Graphic,
	label_styles:       [MAX_VISIBLE_ROWS + 1]dagda.Label_Style_Entry,
	button_styles:      [MAX_ACTIVE_TOOLBARS * MAX_TOOLBAR_BTNS + 3]dagda.Button_Style_Entry,
	hover_targets:      [MAX_VISIBLE_ROWS]dagda.Object_Id,
	child_ids:          [MAX_CHILDREN]dagda.Object_Id,
	containers:         [1]dagda.Scroll_Container,
	dropdowns:          [MAX_ACTIVE_TOOLBARS]dagda.Dropdown,
	dropdown_opts:      [MAX_ACTIVE_TOOLBARS][2]dagda.Dropdown_Option,
	popovers:           [1]dagda.Popover,
	pop_content:        [3]dagda.Object_Id,
	pop_items:          [3]dagda.Object_Id,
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
	btn_style_n := 0
	ch_n := 0
	tb_n := 0
	popover_row_built := false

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

	for i in 0 ..< MAX_VISIBLE_ROWS {
		s.graphics[i] = {}
	}
	for i in 1 ..< len(s.label_styles) {
		s.label_styles[i] = {}
	}
	for i in 0 ..< len(s.button_styles) {
		s.button_styles[i] = {}
	}
	for i in 0 ..< len(s.dropdowns) {
		s.dropdowns[i] = {}
	}
	s.popovers[0] = {}

	row_bg_idle := s.scheme == .Light ? dagda.Color{242, 244, 248, 255} : dagda.Color{36, 40, 48, 255}
	row_bg_hover := s.scheme == .Light ? dagda.Color{224, 236, 252, 255} : dagda.Color{50, 62, 82, 255}
	row_border_idle := s.scheme == .Light ? dagda.Color{216, 222, 232, 255} : dagda.Color{54, 60, 72, 255}
	row_border_hover := s.scheme == .Light ? dagda.Color{110, 156, 228, 255} : dagda.Color{96, 146, 224, 255}
	row_text_color := s.scheme == .Light ? dagda.Color{24, 28, 36, 255} : dagda.Color{232, 236, 244, 255}

	row_w := LIST_VP.width - SCROLLBAR_GUTTER - 4
	action_btn_style := dagda.Button_Style{font_size = 12, corner_radius = 4}

	for i in 0 ..< count {
		row_idx := vis.first + i
		msg := s.messages[row_idx]
		y, h := sdlhost.scroll_row_metrics(ID_LIST, row_idx, ESTIMATED_HEIGHT)
		card_h := max(h - 4, 24)
		is_hov := s.has_hovered && s.hovered_row == msg.id
		is_foc := s.has_focused_row && s.focused_row == msg.id
		is_pop := s.react_popover_open && s.react_popover_row == msg.id
		show_toolbar := (is_hov || is_foc || is_pop) && tb_n < MAX_ACTIVE_TOOLBARS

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
			id            = msg.id,
			fill          = (is_hov || is_pop) ? row_bg_hover : row_bg_idle,
			stroke        = (is_hov || is_foc || is_pop) ? row_border_hover : row_border_idle,
			stroke_width  = 1,
			corner_radius = 6,
		}
		gfx_n += 1

		// Message body label (not in hover_targets: moving over it keeps the row hovered).
		body_id := dagda.Object_Id(u64(msg.id) + u64(BODY_ID_OFFSET))
		flags_ed := msg.edited ? " [edited]" : ""
		flags_pin := msg.pinned ? " [pinned]" : ""
		flags_unread := msg.unread ? " [unread]" : ""
		body_str: string
		if msg.reactions > 0 {
			body_str = fmt.bprintf(
				s.row_text_bufs[i][:],
				"%s (#%d): Message %d%s%s%s +%d",
				author_for_num(msg.index_num),
				u64(msg.id),
				msg.index_num,
				flags_ed,
				flags_pin,
				flags_unread,
				msg.reactions,
			)
		} else {
			body_str = fmt.bprintf(
				s.row_text_bufs[i][:],
				"%s (#%d): Message %d%s%s%s",
				author_for_num(msg.index_num),
				u64(msg.id),
				msg.index_num,
				flags_ed,
				flags_pin,
				flags_unread,
			)
		}
		body_w := show_toolbar ? max(row_w - 298, 80) : row_w - 20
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

		// Reveal-on-hover (or keyboard-focused / popover-anchored) action toolbar
		// with stable IDs derived from msg.id.
		if show_toolbar {
			btn_h := f32(24)
			btn_y := y + (card_h - btn_h) * 0.5
			bx := row_w - 282
			pin_text := msg.pinned ? fmt.bprintf(s.pin_label_bufs[tb_n][:], "Unpin") : fmt.bprintf(s.pin_label_bufs[tb_n][:], "Pin")

			edit_id := row_action_id(msg.id, .Edit)
			del_id := row_action_id(msg.id, .Delete)
			pin_id := row_action_id(msg.id, .Pin)
			react_id := row_action_id(msg.id, .React)
			more_id := row_action_id(msg.id, .More)

			s.elements[el_n] = {
				info   = {id = edit_id, role = "message.action.edit"},
				kind   = .Button,
				text   = "Edit",
				bounds = {bx, btn_y, 42, btn_h},
			}
			el_n += 1
			s.child_ids[ch_n] = edit_id
			ch_n += 1
			s.button_styles[btn_style_n] = {id = edit_id, style = action_btn_style}
			btn_style_n += 1

			s.elements[el_n] = {
				info   = {id = del_id, role = "message.action.delete"},
				kind   = .Button,
				text   = "Delete",
				bounds = {bx + 46, btn_y, 54, btn_h},
			}
			el_n += 1
			s.child_ids[ch_n] = del_id
			ch_n += 1
			s.button_styles[btn_style_n] = {id = del_id, style = action_btn_style}
			btn_style_n += 1

			s.elements[el_n] = {
				info   = {id = pin_id, role = "message.action.pin"},
				kind   = .Button,
				text   = pin_text,
				bounds = {bx + 104, btn_y, 48, btn_h},
			}
			el_n += 1
			s.child_ids[ch_n] = pin_id
			ch_n += 1
			s.button_styles[btn_style_n] = {id = pin_id, style = action_btn_style}
			btn_style_n += 1

			s.elements[el_n] = {
				info   = {id = react_id, role = "message.action.react"},
				kind   = .Button,
				text   = "React",
				bounds = {bx + 156, btn_y, 50, btn_h},
			}
			el_n += 1
			s.child_ids[ch_n] = react_id
			ch_n += 1
			s.button_styles[btn_style_n] = {id = react_id, style = action_btn_style}
			btn_style_n += 1

			s.elements[el_n] = {
				info   = {id = more_id, role = "message.action.more"},
				kind   = .Button,
				text   = "More",
				bounds = {bx + 210, btn_y, 64, btn_h},
			}
			el_n += 1
			s.child_ids[ch_n] = more_id
			ch_n += 1
			s.button_styles[btn_style_n] = {id = more_id, style = action_btn_style}
			btn_style_n += 1

			s.dropdown_opts[tb_n] = {
				{info = {id = row_action_id(msg.id, .More_Copy), role = "message.more.copy"}, text = "Copy link"},
				{info = {id = row_action_id(msg.id, .More_Unread), role = "message.more.unread"}, text = "Mark unread"},
			}
			s.dropdowns[tb_n] = {
				id      = more_id,
				kind    = .List,
				options = s.dropdown_opts[tb_n][:],
			}
			tb_n += 1

			if is_pop {
				popover_row_built = true
			}
		}
	}

	// Pass hover_targets as an exact slice of the currently visible rows (no 0 padding).
	s.hover_target_count = count
	sdlhost.set_hover_targets(s.hover_targets[:count])

	// React picker popover anchored to the active row's React button.
	if popover_row_built {
		row_id := s.react_popover_row
		up_id := row_action_id(row_id, .React_Up)
		heart_id := row_action_id(row_id, .React_Heart)
		party_id := row_action_id(row_id, .React_Party)

		s.elements[el_n] = {
			info   = {id = up_id, role = "message.react.thumbsup"},
			kind   = .Button,
			text   = "+1 Thumbs up",
			bounds = {8, 8, 124, 26},
		}
		el_n += 1
		s.button_styles[btn_style_n] = {id = up_id, style = action_btn_style}
		btn_style_n += 1

		s.elements[el_n] = {
			info   = {id = heart_id, role = "message.react.heart"},
			kind   = .Button,
			text   = "Heart",
			bounds = {8, 38, 124, 26},
		}
		el_n += 1
		s.button_styles[btn_style_n] = {id = heart_id, style = action_btn_style}
		btn_style_n += 1

		s.elements[el_n] = {
			info   = {id = party_id, role = "message.react.party"},
			kind   = .Button,
			text   = "Party",
			bounds = {8, 68, 124, 26},
		}
		el_n += 1
		s.button_styles[btn_style_n] = {id = party_id, style = action_btn_style}
		btn_style_n += 1

		s.pop_content = {up_id, heart_id, party_id}
		s.pop_items = {up_id, heart_id, party_id}
		s.popovers[0] = {
			info      = {id = row_action_id(row_id, .React_Pop), role = "message.react.popover"},
			anchor    = .Element,
			anchor_id = row_action_id(row_id, .React),
			side      = .Below,
			size      = {140, 102},
			content   = s.pop_content[:],
			items     = s.pop_items[:],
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
	if change.has_target {
		if _, is_row := lookup_row_index(s, change.target_id); is_row {
			s.has_hovered = true
			s.hovered_row = change.target_id
			fmt.printf("HOVER target=%d\n", u64(change.target_id))
			_ = os.flush(os.stdout)
			return true
		}
	}
	if !s.has_hovered {
		return false
	}
	s.has_hovered = false
	s.hovered_row = 0
	fmt.println("HOVER none")
	_ = os.flush(os.stdout)
	return true
}

on_focus_change :: proc(user_data: rawptr, change: sdlhost.Focus_Change) -> bool {
	s := (^App_State)(user_data)
	if change.is_scope {
		return false
	}
	row_id, act, ok := decode_row_action(change.id)
	if !ok {
		return false
	}
	#partial switch act {
	case .Edit, .Delete, .Pin, .React, .More:
		if change.entered {
			if !s.has_focused_row || s.focused_row != row_id {
				s.has_focused_row = true
				s.focused_row = row_id
				return true
			}
		} else if s.has_focused_row && s.focused_row == row_id {
			s.has_focused_row = false
			s.focused_row = 0
			return true
		}
	}
	return false
}

on_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate {
		return false
	}
	s := (^App_State)(user_data)
	row_id, act, decoded := decode_row_action(id)
	if !decoded {
		return false
	}
	idx, ok := lookup_row_index(s, row_id)
	if !ok {
		return false
	}
	msg_id := s.messages[idx].id
	#partial switch act {
	case .Edit:
		s.messages[idx].edited = true
		set_last_action(s, "edit %d", u64(msg_id))
		fmt.printf("ACTION edit id=%d\n", u64(msg_id))
		_ = os.flush(os.stdout)
		return true
	case .Delete:
		ordered_remove(&s.messages, idx)
		if s.has_focused_row && s.focused_row == msg_id {
			s.has_focused_row = false
			s.focused_row = 0
		}
		if s.react_popover_open && s.react_popover_row == msg_id {
			s.react_popover_open = false
			s.react_popover_row = 0
		}
		set_last_action(s, "delete %d", u64(msg_id))
		fmt.printf("ACTION delete id=%d\n", u64(msg_id))
		_ = os.flush(os.stdout)
		return true
	case .Pin:
		s.messages[idx].pinned = !s.messages[idx].pinned
		set_last_action(s, "%s %d", s.messages[idx].pinned ? "pin" : "unpin", u64(msg_id))
		fmt.printf("ACTION pin id=%d pinned=%v\n", u64(msg_id), s.messages[idx].pinned)
		_ = os.flush(os.stdout)
		return true
	case .React:
		if s.react_popover_open && s.react_popover_row == msg_id {
			s.react_popover_open = false
			s.react_popover_row = 0
			fmt.printf("POPOVER close id=%d\n", u64(msg_id))
		} else {
			s.react_popover_open = true
			s.react_popover_row = msg_id
			fmt.printf("POPOVER open id=%d\n", u64(msg_id))
		}
		_ = os.flush(os.stdout)
		return true
	}
	return false
}

on_dropdown :: proc(user_data: rawptr, choice: sdlhost.Dropdown_Choice) -> sdlhost.Dropdown_Result {
	if choice.kind != .Option {
		return .Refused
	}
	s := (^App_State)(user_data)
	row_id, act, decoded := decode_row_action(choice.option_id)
	if !decoded {
		return .Refused
	}
	idx, ok := lookup_row_index(s, row_id)
	if !ok {
		return .Refused
	}
	msg_id := s.messages[idx].id
	#partial switch act {
	case .More_Copy:
		set_last_action(s, "copy %d", u64(msg_id))
		fmt.printf("ACTION copy-link id=%d\n", u64(msg_id))
		_ = os.flush(os.stdout)
		return .Accepted
	case .More_Unread:
		s.messages[idx].unread = !s.messages[idx].unread
		set_last_action(s, "%s %d", s.messages[idx].unread ? "unread" : "read", u64(msg_id))
		fmt.printf("ACTION unread id=%d unread=%v\n", u64(msg_id), s.messages[idx].unread)
		_ = os.flush(os.stdout)
		return .Accepted
	}
	return .Refused
}

on_popover :: proc(user_data: rawptr, ev: sdlhost.Popover_Event) -> bool {
	s := (^App_State)(user_data)
	#partial switch ev.kind {
	case .Accept:
		row_id, act, decoded := decode_row_action(ev.item_id)
		if !decoded {
			return false
		}
		idx, ok := lookup_row_index(s, row_id)
		if !ok {
			s.react_popover_open = false
			s.react_popover_row = 0
			return true
		}
		choice_name := "react"
		#partial switch act {
		case .React_Up:    choice_name = "thumbsup"
		case .React_Heart: choice_name = "heart"
		case .React_Party: choice_name = "party"
		}
		s.messages[idx].reactions += 1
		s.react_popover_open = false
		s.react_popover_row = 0
		set_last_action(s, "react %d (%s)", u64(row_id), choice_name)
		fmt.printf("ACTION react id=%d choice=%s count=%d\n", u64(row_id), choice_name, s.messages[idx].reactions)
		_ = os.flush(os.stdout)
		return true
	case .Dismiss:
		row_id := s.react_popover_row
		s.react_popover_open = false
		s.react_popover_row = 0
		fmt.printf("POPOVER dismiss id=%d reason=%v\n", u64(row_id), ev.reason)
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
		dropdowns         = s.dropdowns[:],
		on_dropdown       = on_dropdown,
		popovers          = s.popovers[:],
		on_popover        = on_popover,
		on_focus_change   = on_focus_change,
		palette           = &s.palette,
		hover_targets     = s.hover_targets[:s.hover_target_count],
		on_hover_change   = on_hover_change,
	}

	code := sdlhost.run(app, opts)
	delete(s.messages)
	free(s)
	os.exit(code)
}
