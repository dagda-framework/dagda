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
TOAST_DEFAULT_MAX_VISIBLE :: 4
// TOAST_ID_SLOTS is the bounded number of Object_Ids reserved starting at
// Toast_Stack.id_base: [id_base, id_base + TOAST_ID_SLOTS). Pushing thousands
// of toasts cycles through unused slots in this range so toast IDs never
// collide with neighboring app control IDs. Internal parts derive via part_id.
TOAST_ID_SLOTS :: 64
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
	id_base:           dagda.Object_Id,
	next_slot:         int,
	corner:            Toast_Corner,
	width:             f32, // canvas units before Tokens.scale (0 defaults to 340)
	max_visible:       int, // capped to 1..TOAST_MAX (0 defaults to TOAST_DEFAULT_MAX_VISIBLE)
	items:             [TOAST_MAX]Toast_Item,
	count:             int,

	// Focus recovery when a toast whose action or dismiss button holds
	// keyboard focus is evicted, dismissed, or expires.
	return_focus_id:   dagda.Object_Id,
	has_return_focus:  bool,
	fallback_focus_id: dagda.Object_Id,
	pending_focus_id:  dagda.Object_Id,
	has_pending_focus: bool,
	focus_lost:        bool,
}

toast_init :: proc(stack: ^Toast_Stack, id_base: dagda.Object_Id, corner := Toast_Corner.Bottom_Right, width: f32 = 340, max_visible := TOAST_DEFAULT_MAX_VISIBLE) {
	stack^ = {
		id_base     = id_base,
		next_slot   = 0,
		corner      = corner,
		width       = width > 0 ? width : 340,
		max_visible = clamp(max_visible, 1, TOAST_MAX),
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
	stack.return_focus_id = 0
	stack.has_return_focus = false
	stack.pending_focus_id = 0
	stack.has_pending_focus = false
	stack.focus_lost = false
}

@(private = "file")
toast_item_owns_focus :: proc(item: Toast_Item, id: dagda.Object_Id) -> (owned: bool, prefer_action: bool) {
	if item.dismissible && id == part_id(item.id, 3) {
		return true, false
	}
	if item.action_label_len > 0 && id == part_id(item.id, 4) {
		return true, true
	}
	return false, false
}

@(private = "file")
toast_stack_owns_slot_id :: proc(stack: ^Toast_Stack, id: dagda.Object_Id) -> bool {
	base := u64(stack.id_base)
	for slot in 0 ..< TOAST_ID_SLOTS {
		tid := dagda.Object_Id(base + u64(slot))
		if id == tid || id == part_id(tid, 3) || id == part_id(tid, 4) {
			return true
		}
	}
	return false
}

@(private = "file")
toast_item_focus_button :: proc(item: Toast_Item, prefer_action: bool) -> (dagda.Object_Id, bool) {
	if prefer_action {
		if item.action_label_len > 0 {
			return part_id(item.id, 4), true
		}
		if item.dismissible {
			return part_id(item.id, 3), true
		}
	} else {
		if item.dismissible {
			return part_id(item.id, 3), true
		}
		if item.action_label_len > 0 {
			return part_id(item.id, 4), true
		}
	}
	return 0, false
}

@(private = "file")
toast_current_focus_id :: proc() -> (id: dagda.Object_Id, ok: bool) {
	path, focused := sdlhost.current_focus_path()
	if focused && path.count > 0 {
		return path.entries[0].id, true
	}
	return 0, false
}

@(private = "file")
toast_record_return_focus :: proc(stack: ^Toast_Stack) {
	if stack.has_pending_focus || stack.focus_lost {
		return
	}
	if fid, ok := toast_current_focus_id(); ok && !toast_stack_owns_slot_id(stack, fid) {
		stack.return_focus_id = fid
		stack.has_return_focus = true
	}
}

@(private = "file")
toast_item_has_active_focus :: proc(stack: ^Toast_Stack, item: Toast_Item) -> (owned: bool, prefer_action: bool) {
	if fid, ok := toast_current_focus_id(); ok {
		if own, pref := toast_item_owns_focus(item, fid); own {
			return true, pref
		}
	}
	if stack.pending_focus_id != 0 {
		if own, pref := toast_item_owns_focus(item, stack.pending_focus_id); own {
			return true, pref
		}
	}
	return false, false
}

// toast_pick_fallback_focus chooses a surviving focus target after a focused
// toast was removed at removed_index: first a button on the neighbor that
// slid into removed_index (or earlier surviving toasts), else the saved
// pre-toast return focus element.
@(private = "package")
toast_pick_fallback_focus :: proc(stack: ^Toast_Stack, removed_index: int, prefer_action: bool) -> (target: dagda.Object_Id, ok: bool) {
	if stack.count > 0 {
		start := clamp(removed_index, 0, stack.count - 1)
		for i := start; i < stack.count; i += 1 {
			if btn, has := toast_item_focus_button(stack.items[i], prefer_action); has {
				return btn, true
			}
		}
		for i := start - 1; i >= 0; i -= 1 {
			if btn, has := toast_item_focus_button(stack.items[i], prefer_action); has {
				return btn, true
			}
		}
	}
	if stack.has_return_focus {
		return stack.return_focus_id, true
	}
	if stack.fallback_focus_id != 0 {
		return stack.fallback_focus_id, true
	}
	return 0, false
}

@(private = "file")
toast_apply_focus_after_removal :: proc(stack: ^Toast_Stack, removed_index: int, prefer_action: bool) {
	if target, ok := toast_pick_fallback_focus(stack, removed_index, prefer_action); ok {
		if sdlhost.request_focus(target) {
			stack.pending_focus_id = target
			stack.has_pending_focus = false
			stack.focus_lost = false
			return
		}
		stack.pending_focus_id = target
		stack.has_pending_focus = true
		stack.focus_lost = true
		return
	}
	stack.pending_focus_id = 0
	stack.has_pending_focus = false
	stack.focus_lost = true
}

@(private = "file")
toast_remove_at_raw :: proc(stack: ^Toast_Stack, index: int) {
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
toast_remove_at :: proc(stack: ^Toast_Stack, index: int) {
	if index < 0 || index >= stack.count {
		return
	}
	had_focus, prefer_action := toast_item_has_active_focus(stack, stack.items[index])
	toast_remove_at_raw(stack, index)
	if had_focus {
		toast_apply_focus_after_removal(stack, index, prefer_action)
	}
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

@(private = "file")
toast_id_in_use :: proc(stack: ^Toast_Stack, id: dagda.Object_Id) -> bool {
	for i in 0 ..< stack.count {
		if stack.items[i].id == id {
			return true
		}
	}
	return false
}

@(private = "file")
toast_alloc_id :: proc(stack: ^Toast_Stack) -> dagda.Object_Id {
	base := u64(stack.id_base)
	for offset in 0 ..< TOAST_ID_SLOTS {
		slot := (stack.next_slot + offset) % TOAST_ID_SLOTS
		cand := dagda.Object_Id(base + u64(slot))
		if cand != 0 && !toast_id_in_use(stack, cand) {
			stack.next_slot = (slot + 1) % TOAST_ID_SLOTS
			return cand
		}
	}
	slot := stack.next_slot % TOAST_ID_SLOTS
	stack.next_slot = (slot + 1) % TOAST_ID_SLOTS
	return dagda.Object_Id(base + u64(slot))
}

@(private = "file")
toast_copy_utf8 :: proc(dst: []u8, src: string) -> int {
	n := min(len(dst), len(src))
	if n < len(src) {
		for n > 0 && (src[n] & 0xC0) == 0x80 {
			n -= 1
		}
	}
	return copy(dst[:n], src[:n])
}

// toast_push adds a new toast notification to stack and schedules its
// auto-dismiss timer on the host clock when duration_ms > 0. Returns the
// toast's stable Object_Id within [id_base, id_base + TOAST_ID_SLOTS).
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
	toast_record_return_focus(stack)
	limit := clamp(stack.max_visible > 0 ? stack.max_visible : TOAST_DEFAULT_MAX_VISIBLE, 1, TOAST_MAX)
	lost_focus := false
	lost_idx := 0
	lost_prefer_action := false
	for stack.count >= limit {
		// Prefer evicting the oldest non-hovered toast so a toast the user is
		// reading stays visible while older unhovered items rotate out.
		drop_idx := 0
		for i in 0 ..< stack.count {
			if !stack.items[i].paused {
				drop_idx = i
				break
			}
		}
		if had_focus, pref := toast_item_has_active_focus(stack, stack.items[drop_idx]); had_focus {
			lost_focus = true
			lost_idx = drop_idx
			lost_prefer_action = pref
		}
		toast_remove_at_raw(stack, drop_idx)
	}
	if lost_focus {
		toast_apply_focus_after_removal(stack, lost_idx, lost_prefer_action)
	}
	id := toast_alloc_id(stack)

	item := Toast_Item{
		id                = id,
		tone              = tone,
		action_id         = action_id,
		dismissible       = dismissible,
		dismiss_on_action = dismiss_on_action,
		duration_ms       = duration_ms,
		remaining_ms      = duration_ms,
	}
	item.title_len = toast_copy_utf8(item.title_buf[:], title)
	item.message_len = toast_copy_utf8(item.message_buf[:], message)
	item.action_label_len = toast_copy_utf8(item.action_label_buf[:], action_label)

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

// toasts paints active toasts stacked in stack.corner. Call after page content
// and popups, and before modal dialogs so modal scrims dim and cover toasts
// cleanly alongside the modal focus trap.
toasts :: proc(ui: ^Ui, stack: ^Toast_Stack) {
	// Record a page-button fallback for timer expiry when no prior focus was
	// active before a toast button was focused.
	stack.fallback_focus_id = 0
	for el in ui.elements[:ui.n_elements] {
		if el.kind == .Button && !el.disabled && el.focus != .Child &&
		   !toast_stack_owns_slot_id(stack, el.info.id) {
			stack.fallback_focus_id = el.info.id
			break
		}
	}
	// Resolve any deferred focus handoff (e.g. unit tests outside a live host
	// callback) before early-returning on an empty stack.
	if stack.has_pending_focus || stack.focus_lost {
		moved := false
		if stack.has_pending_focus && stack.pending_focus_id != 0 {
			moved = sdlhost.request_focus(stack.pending_focus_id)
		}
		if !moved && stack.has_return_focus {
			moved = sdlhost.request_focus(stack.return_focus_id)
		}
		if !moved && stack.fallback_focus_id != 0 {
			_ = sdlhost.request_focus(stack.fallback_focus_id)
		}
		stack.pending_focus_id = 0
		stack.has_pending_focus = false
		stack.focus_lost = false
	} else {
		stack.pending_focus_id = 0
		toast_record_return_focus(stack)
	}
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

	// If a caller emitted a modal dialog earlier in the same build, suppress
	// interactive toast buttons so unclickable buttons are never painted above
	// the modal scrim.
	modal_present := false
	for sc in ui.scopes[:ui.n_scopes] {
		if sc.kind == .Modal {
			modal_present = true
			break
		}
	}

	limit := clamp(stack.max_visible > 0 ? stack.max_visible : TOAST_DEFAULT_MAX_VISIBLE, 1, TOAST_MAX)
	draw_count := min(stack.count, limit)

	for idx in 0 ..< draw_count {
		item := &stack.items[idx]
		has_msg := item.message_len > 0
		has_action := item.action_label_len > 0
		h := has_msg ? px(t, 64) : px(t, 46)
		y: f32
		if from_bottom {
			y = cursor_y - h
			if idx > 0 && y < margin {
				break
			}
			cursor_y = y - gap
		} else {
			y = cursor_y
			if idx > 0 && y + h > ui.size.height - margin {
				break
			}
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
		if item.dismissible && !modal_present {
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
		if has_action && !modal_present {
			act_text := string(item.action_label_buf[:item.action_label_len])
			act_str := keep_text(ui, act_text)
			aw := max(f32(len(act_text)) * px(t, t.font_small) * 0.65 + px(t, 18), px(t, 52))
			ah := px(t, 26)
			ar := dagda.Rect{right_edge - aw, card.y + (card.height - ah) / 2, aw, ah}
			add_element(ui, {id = part_id(item.id, 4), role = "toast.action"}, .Button, ar, act_str)
			st := button_style(t, .Quiet)
			st.font_size = px(t, t.font_small)
			st.text = t.scheme == .Dark ? t.focus : t.accent
			st.corner_radius = px(t, 4)
			add_button_style(ui, part_id(item.id, 4), st)
			add_a11y(ui, {id = part_id(item.id, 4), role = .Button, name = act_str, parent = item.id})
			scope_add(ui, {}, part_id(item.id, 4))
			right_edge = ar.x - px(t, 6)
		}

		// Leave >= 4 px horizontal inset inside the label box so
		// text_box_push_interior_clip (TEXT_BOX_CLIP_INSET = 2 px) never
		// clips the leading glyph of the title or message line.
		label_inset := px(t, 4)
		text_x := icon_x + isz + px(t, 10) - label_inset
		text_w := max(right_edge - text_x, 0)
		title_str := keep_text(ui, string(item.title_buf[:item.title_len]))
		if has_msg {
			msg_str := keep_text(ui, string(item.message_buf[:item.message_len]))
			tid := part_id(item.id, 5)
			mid := part_id(item.id, 6)
			add_element(ui, {id = tid, role = "toast.title"}, .Label, {text_x, card.y + px(t, 10), text_w, px(t, 22)}, title_str)
			add_label_style(ui, tid, {box = .None, color = t.text, font_size = px(t, t.font_body), align = .Left, valign = .Middle, inset = label_inset})
			add_element(ui, {id = mid, role = "toast.message"}, .Label, {text_x, card.y + px(t, 34), text_w, px(t, 20)}, msg_str)
			add_label_style(ui, mid, {box = .None, color = t.text_muted, font_size = px(t, t.font_small), align = .Left, valign = .Middle, inset = label_inset})
			ann_buf: [400]u8
			ann := keep_text(ui, fmt.bprintf(ann_buf[:], "%s: %s", title_str, msg_str))
			add_a11y(ui, {id = item.id, role = toast_a11y_role(item.tone), name = ann})
		} else {
			tid := part_id(item.id, 5)
			add_element(ui, {id = tid, role = "toast.title"}, .Label, {text_x, card.y + (card.height - px(t, 22)) / 2, text_w, px(t, 22)}, title_str)
			add_label_style(ui, tid, {box = .None, color = t.text, font_size = px(t, t.font_body), align = .Left, valign = .Middle, inset = label_inset})
			add_a11y(ui, {id = item.id, role = toast_a11y_role(item.tone), name = title_str})
		}
		_ = control_end(ui, m)
	}
}
