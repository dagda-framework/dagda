package controls

import "core:fmt"
import "dagda:dagda"
import "dagda:dagda/icons"
import "dagda:dagda/sdlhost"

// Toast notifications (#437): short notification banners stacked in a
// configurable corner, painted strictly from the active skin's tokens, with
// deterministic auto-dismiss via sdlhost.set_timer / host_now_ms (so
// --clock driven tests advance them cleanly), hover pause/resume, optional
// action & dismiss buttons, and Status/Alert accessibility roles.

Toast_Corner :: enum u8 {
	Bottom_Right,
	Bottom_Left,
	Top_Right,
	Top_Left,
}

Toast_Tone :: enum u8 {
	Info,
	Success,
	Warning,
	Danger,
}

Toast_Event_Kind :: enum u8 {
	None,
	Dismissed,
	Action,
}

Toast_Event :: struct {
	kind:      Toast_Event_Kind,
	id:        dagda.Object_Id,
	action_id: dagda.Object_Id,
}

TOAST_MAX :: 8
TOAST_DEFAULT_DURATION_MS :: u64(4000)

Toast_Item :: struct {
	id:                dagda.Object_Id,
	tone:              Toast_Tone,
	title_buf:         [128]u8,
	title_len:         int,
	message_buf:       [256]u8,
	message_len:       int,
	action_label_buf:  [48]u8,
	action_label_len:  int,
	action_id:         dagda.Object_Id,
	dismissible:       bool,
	dismiss_on_action: bool,

	// Auto-dismiss timer state (all timestamps read sdlhost.host_now_ms()).
	duration_ms:       u64,
	remaining_ms:      u64,
	started_at_ms:     u64,
	timer_id:          sdlhost.Timer_Id,
	paused:            bool,
}

Toast_Stack :: struct {
	id_base: dagda.Object_Id,
	next_id: u64,
	corner:  Toast_Corner,
	width:   f32, // canvas units before Tokens.scale (0 defaults to 340)
	items:   [TOAST_MAX]Toast_Item,
	count:   int,
}

toast_init :: proc(stack: ^Toast_Stack, id_base: dagda.Object_Id, corner := Toast_Corner.Bottom_Right, width: f32 = 340) {
	stack^ = {
		id_base = id_base,
		next_id = 1,
		corner  = corner,
		width   = width > 0 ? width : 340,
	}
}

// toast_destroy cancels every pending host timer and clears the stack.
toast_destroy :: proc(stack: ^Toast_Stack) {
	for i in 0 ..< stack.count {
		if stack.items[i].timer_id != 0 {
			_ = sdlhost.cancel_timer(stack.items[i].timer_id)
			stack.items[i].timer_id = 0
		}
	}
	stack.count = 0
}

@(private = "file")
toast_remove_at :: proc(stack: ^Toast_Stack, index: int) {
	if index < 0 || index >= stack.count {
		return
	}
	if stack.items[index].timer_id != 0 {
		_ = sdlhost.cancel_timer(stack.items[index].timer_id)
		stack.items[index].timer_id = 0
	}
	for i := index; i + 1 < stack.count; i += 1 {
		stack.items[i] = stack.items[i + 1]
	}
	stack.count -= 1
	stack.items[stack.count] = {}
}

@(private = "file")
toast_timer_cb :: proc(user_data: rawptr, id: sdlhost.Timer_Id) -> bool {
	stack := (^Toast_Stack)(user_data)
	if stack == nil || id == 0 {
		return false
	}
	for i in 0 ..< stack.count {
		if stack.items[i].timer_id == id {
			stack.items[i].timer_id = 0
			if stack.items[i].paused {
				return false
			}
			toast_remove_at(stack, i)
			return true
		}
	}
	return false
}

// toast_push adds a new toast notification to stack and schedules its
// auto-dismiss timer on the host clock when duration_ms > 0. Returns the
// toast's stable Object_Id.
toast_push :: proc(
	stack: ^Toast_Stack,
	title: string,
	message := "",
	tone := Toast_Tone.Info,
	duration_ms: u64 = TOAST_DEFAULT_DURATION_MS,
	action_label := "",
	action_id: dagda.Object_Id = 0,
	dismissible := true,
	dismiss_on_action := true,
) -> dagda.Object_Id {
	if stack.count >= TOAST_MAX {
		toast_remove_at(stack, 0)
	}
	id := dagda.Object_Id(u64(stack.id_base) + stack.next_id)
	stack.next_id += 1

	item := Toast_Item{
		id                = id,
		tone              = tone,
		action_id         = action_id,
		dismissible       = dismissible,
		dismiss_on_action = dismiss_on_action,
		duration_ms       = duration_ms,
		remaining_ms      = duration_ms,
	}
	item.title_len = copy(item.title_buf[:], title)
	item.message_len = copy(item.message_buf[:], message)
	item.action_label_len = copy(item.action_label_buf[:], action_label)

	if duration_ms > 0 {
		item.started_at_ms = sdlhost.host_now_ms()
		item.timer_id = sdlhost.set_timer(duration_ms, toast_timer_cb, stack)
	}

	stack.items[stack.count] = item
	stack.count += 1
	return id
}

// toast_dismiss removes the toast with the given ID and cancels its timer.
toast_dismiss :: proc(stack: ^Toast_Stack, id: dagda.Object_Id) -> bool {
	for i in 0 ..< stack.count {
		if stack.items[i].id == id {
			toast_remove_at(stack, i)
			return true
		}
	}
	return false
}

// toast_hover updates hover-pause state for every toast in stack from
// App.on_hover_change. While the pointer is over a toast card (or any child
// element inside it), its auto-dismiss timer pauses and records remaining_ms;
// when the pointer leaves, the timer resumes with the remaining duration.
toast_hover :: proc(stack: ^Toast_Stack, change: sdlhost.Hover_Change) -> bool {
	now := sdlhost.host_now_ms()
	return toast_hover_at(stack, change, now)
}

@(private = "package")
toast_hover_at :: proc(stack: ^Toast_Stack, change: sdlhost.Hover_Change, now_ms: u64) -> bool {
	changed := false
	i := 0
	for i < stack.count {
		item := &stack.items[i]
		hovered := sdlhost.hover_change_contains(change, item.id) ||
			sdlhost.hover_change_contains(change, part_id(item.id, 3)) ||
			sdlhost.hover_change_contains(change, part_id(item.id, 4))
		if hovered && !item.paused {
			if item.duration_ms > 0 {
				elapsed := now_ms >= item.started_at_ms ? now_ms - item.started_at_ms : 0
				item.remaining_ms = elapsed >= item.remaining_ms ? 0 : item.remaining_ms - elapsed
				if item.timer_id != 0 {
					_ = sdlhost.cancel_timer(item.timer_id)
					item.timer_id = 0
				}
			}
			item.paused = true
			changed = true
			i += 1
		} else if !hovered && item.paused {
			item.paused = false
			changed = true
			if item.duration_ms > 0 {
				if item.remaining_ms == 0 {
					toast_remove_at(stack, i)
					continue
				}
				item.started_at_ms = now_ms
				item.timer_id = sdlhost.set_timer(item.remaining_ms, toast_timer_cb, stack)
			}
			i += 1
		} else {
			i += 1
		}
	}
	return changed
}

// toast_tick expires any unpaused timed toasts whose deadline has passed at
// now_ms. Useful for deterministic unit tests outside a live sdlhost loop.
toast_tick :: proc(stack: ^Toast_Stack, now_ms: u64) -> bool {
	changed := false
	i := 0
	for i < stack.count {
		item := &stack.items[i]
		if item.duration_ms > 0 && !item.paused {
			elapsed := now_ms >= item.started_at_ms ? now_ms - item.started_at_ms : 0
			if elapsed >= item.remaining_ms {
				toast_remove_at(stack, i)
				changed = true
				continue
			}
		}
		i += 1
	}
	return changed
}

// toast_activate handles App.handle .Activate on a toast's dismiss or action
// button.
toast_activate :: proc(stack: ^Toast_Stack, id: dagda.Object_Id) -> (ev: Toast_Event, ok: bool) {
	for i in 0 ..< stack.count {
		item := stack.items[i]
		if item.dismissible && id == part_id(item.id, 3) {
			toast_remove_at(stack, i)
			return {kind = .Dismissed, id = item.id}, true
		}
		if item.action_label_len > 0 && id == part_id(item.id, 4) {
			tid := item.id
			aid := item.action_id
			if item.dismiss_on_action {
				toast_remove_at(stack, i)
			}
			return {kind = .Action, id = tid, action_id = aid}, true
		}
	}
	return {}, false
}

@(private = "file")
toast_tone_color :: proc(t: Tokens, tone: Toast_Tone) -> Color {
	switch tone {
	case .Info:    return t.accent
	case .Success: return t.success
	case .Warning: return t.warning
	case .Danger:  return t.danger
	}
	return t.accent
}

@(private = "file")
toast_tone_icon :: proc(tone: Toast_Tone) -> icons.Icon {
	switch tone {
	case .Info:    return .Info
	case .Success: return .Check_Circle
	case .Warning: return .Alert_Triangle
	case .Danger:  return .Alert_Circle
	}
	return .Info
}

@(private = "file")
toast_a11y_role :: proc(tone: Toast_Tone) -> sdlhost.Accessibility_Role {
	switch tone {
	case .Warning, .Danger:
		return .Alert
	case .Info, .Success:
		return .Status
	}
	return .Status
}

// toasts paints all active toasts stacked in stack.corner. Call near the very
// end of the canvas build so notifications sit above page content and popups.
toasts :: proc(ui: ^Ui, stack: ^Toast_Stack) {
	if stack.count <= 0 {
		return
	}
	t := ui.tokens
	margin := px(t, 16)
	gap := px(t, t.gap)
	w := min(px(t, stack.width > 0 ? stack.width : 340), max(ui.size.width - 2 * margin, 0))
	if w <= 0 {
		return
	}
	from_right := stack.corner == .Bottom_Right || stack.corner == .Top_Right
	from_bottom := stack.corner == .Bottom_Right || stack.corner == .Bottom_Left
	x := from_right ? ui.size.width - margin - w : margin
	cursor_y := from_bottom ? ui.size.height - margin : margin

	for idx in 0 ..< stack.count {
		item := &stack.items[idx]
		has_msg := item.message_len > 0
		has_action := item.action_label_len > 0
		h := has_msg ? px(t, 64) : px(t, 46)
		y: f32
		if from_bottom {
			y = cursor_y - h
			cursor_y = y - gap
		} else {
			y = cursor_y
			cursor_y = y + h + gap
		}
		card := dagda.Rect{x, y, w, h}
		m := control_begin(ui)
		tone_col := toast_tone_color(t, item.tone)
		border_col := item.paused ? tone_col : t.border

		add_shape(
			ui,
			item.id,
			"toast.item",
			.Rectangle,
			card,
			t.surface_raised,
			border_col,
			1,
			px(t, t.radius),
			role_surface(t, t.surfaces.surface_raised),
			scale_shadow(t, t.shadow_popover),
		)

		// Leading tone accent stripe.
		stripe_w := px(t, 4)
		add_shape(
			ui,
			part_id(item.id, 1),
			"",
			.Rectangle,
			{card.x + px(t, 4), card.y + px(t, 8), stripe_w, max(card.height - px(t, 16), 4)},
			tone_col,
			radius = stripe_w / 2,
		)

		// Leading tone icon.
		isz := px(t, 18)
		icon_x := card.x + px(t, 14)
		icon_rect := dagda.Rect{icon_x, card.y + (has_msg ? px(t, 12) : (card.height - isz) / 2), isz, isz}
		add_element(ui, {id = part_id(item.id, 2), role = "toast.icon"}, .Image, icon_rect)
		if ui.n_graphics < len(ui.graphics) {
			ui.graphics[ui.n_graphics] = {
				id         = part_id(item.id, 2),
				image_id   = icons.image_id(toast_tone_icon(item.tone)),
				image_fit  = .Fit,
				image_tint = tone_col,
			}
			ui.n_graphics += 1
		} else {
			full(ui)
		}

		// Trailing controls: optional dismiss button and optional action button.
		right_edge := card.x + card.width - px(t, 8)
		if item.dismissible {
			db := px(t, 26)
			dr := dagda.Rect{right_edge - db, card.y + (card.height - db) / 2, db, db}
			icon_button(
				ui,
				{id = part_id(item.id, 3), role = "toast.dismiss"},
				dr,
				.Close,
				variant = .Quiet,
				tone = .Muted,
				icon_size = 14,
				accessible_name = "Dismiss notification",
			)
			right_edge = dr.x - px(t, 4)
		}
		if has_action {
			act_text := string(item.action_label_buf[:item.action_label_len])
			aw := max(f32(len(act_text)) * px(t, t.font_small) * 0.65 + px(t, 18), px(t, 52))
			ah := px(t, 26)
			ar := dagda.Rect{right_edge - aw, card.y + (card.height - ah) / 2, aw, ah}
			add_element(ui, {id = part_id(item.id, 4), role = "toast.action"}, .Button, ar, keep_text(ui, act_text))
			st := button_style(t, .Quiet)
			st.font_size = px(t, t.font_small)
			st.text = t.scheme == .Dark ? t.focus : t.accent
			st.corner_radius = px(t, 4)
			add_button_style(ui, part_id(item.id, 4), st)
			add_a11y(ui, {id = part_id(item.id, 4), role = .Button, name = keep_text(ui, act_text), parent = item.id})
			scope_add(ui, {}, part_id(item.id, 4))
			right_edge = ar.x - px(t, 6)
		}

		text_x := icon_x + isz + px(t, 10)
		text_w := max(right_edge - text_x, 0)
		title_str := keep_text(ui, string(item.title_buf[:item.title_len]))
		if has_msg {
			msg_str := keep_text(ui, string(item.message_buf[:item.message_len]))
			tid := part_id(item.id, 5)
			mid := part_id(item.id, 6)
			add_element(ui, {id = tid, role = "toast.title"}, .Label, {text_x, card.y + px(t, 10), text_w, px(t, 22)}, title_str)
			add_label_style(ui, tid, {box = .None, color = t.text, font_size = px(t, t.font_body), align = .Left, valign = .Middle, inset = 0})
			add_element(ui, {id = mid, role = "toast.message"}, .Label, {text_x, card.y + px(t, 34), text_w, px(t, 20)}, msg_str)
			add_label_style(ui, mid, {box = .None, color = t.text_muted, font_size = px(t, t.font_small), align = .Left, valign = .Middle, inset = 0})
			ann_buf: [400]u8
			ann := keep_text(ui, fmt.bprintf(ann_buf[:], "%s: %s", title_str, msg_str))
			add_a11y(ui, {id = item.id, role = toast_a11y_role(item.tone), name = ann})
		} else {
			tid := part_id(item.id, 5)
			add_element(ui, {id = tid, role = "toast.title"}, .Label, {text_x, card.y + (card.height - px(t, 22)) / 2, text_w, px(t, 22)}, title_str)
			add_label_style(ui, tid, {box = .None, color = t.text, font_size = px(t, t.font_body), align = .Left, valign = .Middle, inset = 0})
			add_a11y(ui, {id = item.id, role = toast_a11y_role(item.tone), name = title_str})
		}
		_ = control_end(ui, m)
	}
}
