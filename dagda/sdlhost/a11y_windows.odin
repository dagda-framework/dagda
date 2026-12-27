#+build windows
package sdlhost

import "core:os"
import win "core:sys/windows"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Native Windows UI Automation (UIA) host adapter for Dagda's SDL3 host.
// Connects the platform-neutral Resolved_A11y_Node contract (a11y.odin) to the
// COM/UIA provider engine (a11y_windows_provider.odin) via WM_GETOBJECT.

@(private = "file")
Win_A11y_Sync_Key :: struct {
	initialized:      bool,
	frame_gen:        u64,
	viewport:         dagda.Size,
	origin_x:         i32,
	origin_y:         i32,
	client_w:         i32,
	client_h:         i32,
	focus_has:        bool,
	focus_id:         dagda.Object_Id,
	te_focused:       bool,
	te_active_id:     dagda.Object_Id,
	te_anchor:        int,
	te_caret:         int,
	ls_active:        bool,
	ls_anchor_id:     dagda.Object_Id,
	ls_anchor_off:    int,
	ls_focus_id:      dagda.Object_Id,
	ls_focus_off:     int,
	menu_open:        bool,
	menu_kind:        Menu_Popup_Kind,
	menu_index:       int,
	menu_ctx_index:   int,
	menu_depth:       int,
	menu_hi_index:    int,
	menu_hi_has:      bool,
	menu_hi_id:       dagda.Object_Id,
}

A11y_State :: struct {
	active:         bool,
	rebuild_failed: bool,
	win:            ^Win_A11y_State,
	pending_cmds:   [dynamic]Win_A11y_Command,
	last_sync_key:  Win_A11y_Sync_Key,
}

@(private = "file")
win_a11y_wake_host :: proc(user_data: rawptr) {
	handle := (^Rebuild_Handle)(user_data)
	if handle != nil && handle.event_type != 0 {
		request_rebuild(handle^)
	}
}

@(private = "file")
win_a11y_is_exposed_element :: proc(el: dagda.Resolved_Element) -> bool {
	#partial switch el.kind {
	case .Label, .Button:
		return true
	}
	return false
}

@(private = "package")
win_a11y_map_role :: proc(role: Accessibility_Role) -> Win_A11y_Role {
	switch role {
	case .Table_Header: return .Table_Header
	case .Table: return .Table
	case .Column_Header: return .Column_Header
	case .Row: return .Row
	case .Cell: return .Cell
	case .Auto, .Label: return .Label
	case .Heading:      return .Heading
	case .Paragraph:    return .Paragraph
	case .Button:       return .Button
	case .Text_Field:   return .Text_Field
	case .Menu:         return .Menu
	case .Menu_Item:    return .Menu_Item
	case .Link:         return .Link
	case .Dialog:       return .Dialog
	case .Combo_Box:    return .Combo_Box
	case .List:         return .List
	case .List_Item:    return .List_Item
	case .Status:       return .Status
	case .Alert:        return .Alert
	case .Splitter:     return .Splitter
	case .Navigation:   return .Navigation
	case .Image:        return .Image
	}
	return .Label
}

@(private = "file")
win_a11y_map_flags :: proc(rn: Resolved_A11y_Node) -> Win_A11y_Flags {
	flags: Win_A11y_Flags
	if .Enabled in rn.states       { flags += {.Enabled} }
	if .Visible in rn.states       { flags += {.Visible} }
	if .Focusable in rn.states     { flags += {.Focusable} }
	if .Focused in rn.states       { flags += {.Focused} }
	if .Editable in rn.states      { flags += {.Editable} }
	if .Multi_Line in rn.states    { flags += {.Multi_Line} }
	if .Checked in rn.states       { flags += {.Checked} }
	if .Indeterminate in rn.states { flags += {.Indeterminate} }
	if .Disabled in rn.states      { flags += {.Disabled} }
	if rn.can_activate             { flags += {.Can_Activate} }
	if rn.is_toggle                { flags += {.Is_Toggle} }
	if rn.is_menu_item                 { flags += {.Is_Menu_Item} }
	if .Secure in rn.states            { flags += {.Is_Password} }
	if .Selectable_Text in rn.states   { flags += {.Selectable_Text} }
	return flags
}

@(private = "package")
a11y_init :: proc(h: ^Host) {
	if h == nil || h.window == nil {
		return
	}
	if val, ok := os.lookup_env("DAGDA_ACCESSIBILITY", context.allocator); ok {
		disabled := val == "0"
		delete(val)
		if disabled {
			return
		}
	}
	// Only attach when SDL is using the real Win32 video backend (not dummy/offscreen).
	if string(sdl.GetCurrentVideoDriver()) != "windows" {
		return
	}
	props := sdl.GetWindowProperties(h.window)
	hwnd := win.HWND(sdl.GetPointerProperty(props, sdl.PROP_WINDOW_WIN32_HWND_POINTER, nil))
	if hwnd == nil {
		return
	}

	title := len(h.app.title) > 0 ? h.app.title : "Dagda"
	// Use the process-lifetime Win32 heap allocator so OS-retained COM providers
	// remain safe to release on arbitrary RPC threads even after sdlhost.run returns.
	state := win_a11y_state_create(
		hwnd,
		title,
		win_a11y_wake_host,
		&h.rebuild,
		load_uia = true,
		allocator = win_a11y_process_heap_allocator(),
	)
	if state == nil || state.uia == nil {
		if state != nil {
			win_a11y_state_teardown(state)
		}
		return
	}
	h.a11y.win = state
	h.a11y.active = true
	h.a11y.last_sync_key = {}
	a11y_sync(h)
}

@(private = "package")
a11y_destroy :: proc(h: ^Host) {
	if h == nil {
		return
	}
	if h.a11y.win != nil {
		win_a11y_commands_clear(h.a11y.win, &h.a11y.pending_cmds)
		delete(h.a11y.pending_cmds)
		h.a11y.pending_cmds = nil
		win_a11y_state_teardown(h.a11y.win)
		h.a11y.win = nil
	}
	h.a11y.active = false
	h.a11y.rebuild_failed = false
	h.a11y.last_sync_key = {}
}

@(private = "package")
a11y_sync :: proc(h: ^Host) {
	if h == nil || !h.a11y.active || h.a11y.win == nil {
		return
	}

	hwnd := h.a11y.win.hwnd
	origin := win.POINT{0, 0}
	client_w: i32 = 0
	client_h: i32 = 0
	scale_x: f64 = 1.0
	scale_y: f64 = 1.0
	if hwnd != nil {
		_ = win.ClientToScreen(hwnd, &origin)
		rc: win.RECT
		if win.GetClientRect(hwnd, &rc) {
			client_w = rc.right - rc.left
			client_h = rc.bottom - rc.top
			if h.viewport.width > 0 {
				scale_x = f64(client_w) / f64(h.viewport.width)
			}
			if h.viewport.height > 0 {
				scale_y = f64(client_h) / f64(h.viewport.height)
			}
		}
	}

	menu_open := menu_is_open(&h.menu)
	hi_idx := -1
	hi_has := false
	hi_id: dagda.Object_Id
	if menu_open {
		hi_idx, hi_has, hi_id = menu_level_highlight(h, h.menu.depth)
	}

	// Pure O(1) idle gate: frame_gen increments on every host_rebuild_frame;
	// scalar focus, caret/selection, window geometry, and menu overlay fields
	// catch all live changes between rebuilds without iterating elements.
	key := Win_A11y_Sync_Key{
		initialized    = true,
		frame_gen      = h.frame_gen,
		viewport       = h.viewport,
		origin_x       = origin.x,
		origin_y       = origin.y,
		client_w       = client_w,
		client_h       = client_h,
		focus_has      = h.focus.has_focus,
		focus_id       = h.focus.focused_id,
		te_focused     = h.text_edit.focused,
		te_active_id   = h.text_edit.active_id,
		te_anchor      = h.text_edit.focused ? h.text_edit.session.anchor : 0,
		te_caret       = h.text_edit.focused ? h.text_edit.session.caret : 0,
		ls_active      = h.label_sel.active,
		ls_anchor_id   = h.label_sel.active ? h.label_sel.anchor.id : 0,
		ls_anchor_off  = h.label_sel.active ? h.label_sel.anchor.offset : 0,
		ls_focus_id    = h.label_sel.active ? h.label_sel.focus.id : 0,
		ls_focus_off   = h.label_sel.active ? h.label_sel.focus.offset : 0,
		menu_open      = menu_open,
		menu_kind      = h.menu.kind,
		menu_index     = h.menu.menu_index,
		menu_ctx_index = h.menu.context_index,
		menu_depth     = h.menu.depth,
		menu_hi_index  = hi_idx,
		menu_hi_has    = hi_has,
		menu_hi_id     = hi_id,
	}
	if h.a11y.last_sync_key == key {
		return
	}

	inputs := make([dynamic]Win_A11y_Node_Input, 0, len(h.frame.elements) + 8, context.temp_allocator)
	has_focus := false
	focused_id: dagda.Object_Id

	for el in h.frame.elements {
		if !win_a11y_is_exposed_element(el) {
			continue
		}
		rn := a11y_resolve_element(h, el)
		flags := win_a11y_map_flags(rn)
		if .Focused in flags {
			has_focus = true
			focused_id = rn.id
		}

		val := rn.value
		if .Secure in rn.states {
			if bullets, ok_b := dagda.masked_bullets(rn.masked_length, context.temp_allocator); ok_b {
				val = bullets
			}
		}

		sel_start_utf16 := 0
		sel_end_utf16 := 0
		if h.text_edit.focused && h.text_edit.active_id == el.info.id {
			s0 := min(h.text_edit.session.anchor, h.text_edit.session.caret)
			s1 := max(h.text_edit.session.anchor, h.text_edit.session.caret)
			if .Secure in rn.states {
				sel_start_utf16 = dagda.grapheme_index_at_byte(el.text, s0)
				sel_end_utf16 = dagda.grapheme_index_at_byte(el.text, s1)
			} else {
				sel_start_utf16 = a11y_utf8_byte_to_utf16_offset(rn.value, s0)
				sel_end_utf16 = a11y_utf8_byte_to_utf16_offset(rn.value, s1)
			}
		} else if s0, s1, has_ls := label_sel_range_for(h, el.info.id); has_ls {
			sel_start_utf16 = a11y_utf8_byte_to_utf16_offset(rn.value, s0)
			sel_end_utf16 = a11y_utf8_byte_to_utf16_offset(rn.value, s1)
		}

		screen_rect := UIA_Rect{
			left   = f64(origin.x) + f64(rn.bounds.x) * scale_x,
			top    = f64(origin.y) + f64(rn.bounds.y) * scale_y,
			width  = f64(rn.bounds.width) * scale_x,
			height = f64(rn.bounds.height) * scale_y,
		}

		append(&inputs, Win_A11y_Node_Input{
			id              = rn.id,
			role            = win_a11y_map_role(rn.role),
			parent          = rn.parent_id,
			table           = rn.table,
			driver_role     = rn.driver_role,
			name            = rn.name,
			value           = val,
			level           = rn.level,
			screen_rect     = screen_rect,
			flags           = flags,
			sel_start_utf16 = sel_start_utf16,
			sel_end_utf16   = sel_end_utf16,
		})
		if el.kind == .Label && len(h.frame.text_links) > 0 {
			for link in h.frame.text_links {
				if link.id != el.info.id {
					continue
				}
				lrn := a11y_resolve_text_link(h, el, link)
				lflags := win_a11y_map_flags(lrn)
				if .Focused in lflags {
					has_focus = true
					focused_id = lrn.id
				}
				append(&inputs, Win_A11y_Node_Input{
					id          = lrn.id,
					role        = .Link,
					driver_role = lrn.driver_role,
					name        = lrn.name,
					screen_rect = {
						left   = f64(origin.x) + f64(lrn.bounds.x) * scale_x,
						top    = f64(origin.y) + f64(lrn.bounds.y) * scale_y,
						width  = f64(lrn.bounds.width) * scale_x,
						height = f64(lrn.bounds.height) * scale_y,
					},
					flags       = lflags,
				})
			}
		}
		if el.kind == .Label && len(h.frame.inline_images) > 0 && !dagda.is_masked_field(h.frame, el.info.id) {
			for img in h.frame.inline_images {
				if img.id != el.info.id || !a11y_inline_image_exposed(img) {
					continue
				}
				irn := a11y_resolve_inline_image(h, el, img)
				append(&inputs, Win_A11y_Node_Input{
					id          = irn.id,
					role        = .Image,
					driver_role = irn.driver_role,
					name        = irn.name,
					parent      = el.info.id,
					screen_rect = {
						left   = f64(origin.x) + f64(irn.bounds.x) * scale_x,
						top    = f64(origin.y) + f64(irn.bounds.y) * scale_y,
						width  = f64(irn.bounds.width) * scale_x,
						height = f64(irn.bounds.height) * scale_y,
					},
					flags       = win_a11y_map_flags(irn),
				})
			}
		}
	}

	// Emit currently open menu popup levels (menu bar, context menu, and open
	// submenus) with their resolved overlay bounds, visibility, and deepest-level
	// highlighted focus.
	emitted_menu_ids := make(map[dagda.Object_Id]struct{}, 16, context.temp_allocator)
	if menu_open {
		for level := 0; level <= h.menu.depth; level += 1 {
			popup := menu_level_rect(h, level)
			items := menu_level_items(h, level)
			lvl_hi, lvl_has_hi, _ := menu_level_highlight(h, level)
			for item, item_idx in items {
				if item.info.id in emitted_menu_ids {
					continue
				}
				emitted_menu_ids[item.info.id] = {}
				rn := a11y_resolve_menu_item(h, item)
				row := menu_level_item_rect(h, level, popup, item_idx)
				flags := win_a11y_map_flags(rn)
				if row.width > 0 && row.height > 0 {
					flags += {.Visible}
				} else {
					flags -= {.Visible}
				}
				if level == h.menu.depth && item.enabled && lvl_has_hi && lvl_hi == item_idx {
					flags += {.Focused}
					has_focus = true
					focused_id = item.info.id
				}
				append(&inputs, Win_A11y_Node_Input{
					id          = rn.id,
					role        = win_a11y_map_role(rn.role),
					driver_role = rn.driver_role,
					name        = rn.name,
					screen_rect = {
						left   = f64(origin.x) + f64(row.x) * scale_x,
						top    = f64(origin.y) + f64(row.y) * scale_y,
						width  = f64(row.width) * scale_x,
						height = f64(row.height) * scale_y,
					},
					flags       = flags,
				})
			}
		}
	}

	// Keep closed menu-bar items discoverable in the tree as offscreen.
	for menu, menu_idx in h.app.menus {
		for item, item_idx in menu.items {
			if item.info.id in emitted_menu_ids {
				continue
			}
			rn := a11y_resolve_menu_item(h, item, menu_idx, item_idx)
			flags := win_a11y_map_flags(rn)
			flags -= {.Visible}
			append(&inputs, Win_A11y_Node_Input{
				id          = rn.id,
				role        = win_a11y_map_role(rn.role),
				driver_role = rn.driver_role,
				name        = rn.name,
				flags       = flags,
			})
		}
	}

	title := len(h.app.title) > 0 ? h.app.title : "Dagda"
	if win_a11y_update_snapshot(h.a11y.win, title, inputs[:], has_focus, focused_id) {
		h.a11y.last_sync_key = key
	}
}

@(private = "file")
win_a11y_find_enabled_menu_item :: proc(h: ^Host, id: dagda.Object_Id) -> bool {
	if menu_is_open(&h.menu) {
		for level := 0; level <= h.menu.depth; level += 1 {
			for item in menu_level_items(h, level) {
				if item.info.id == id {
					return item.enabled
				}
			}
		}
	}
	for menu in h.app.menus {
		for item in menu.items {
			if item.info.id == id {
				return item.enabled
			}
		}
	}
	for cm in h.app.context_menus {
		for item in cm.items {
			if item.info.id == id {
				return item.enabled
			}
		}
	}
	for sm in h.app.submenus {
		for item in sm.items {
			if item.info.id == id {
				return item.enabled
			}
		}
	}
	return false
}

@(private = "package")
win_a11y_apply_command :: proc(h: ^Host, cmd: Win_A11y_Command) -> bool {
	// Run traces (#147): one "accessibility" input per UIA request, on entry,
	// with every refusal recorded (trace.odin, trace_assistive).
	switch cmd.kind {
	case .Activate:
		menu_item := win_a11y_find_enabled_menu_item(h, cmd.id)
		trace_assistive(h, menu_item ? "a11y_menu_activate" : "a11y_activate", cmd.id)
	case .Set_Focus:
		trace_assistive(h, "a11y_focus", cmd.id)
	case .Set_Value:
		trace_assistive(h, "a11y_text_replace", cmd.id)
	case .Select_Row, .Add_Row, .Remove_Row:
		trace_assistive(h, "a11y_select_row", cmd.id)
	case .Select_Text_Range:
		trace_assistive(h, "a11y_select", cmd.id)
	}
	defer trace_assistive_done(h)
	// An open command palette (#246) is modal. This adapter does not expose
	// its nodes yet, so every request under it is refused, as the shared
	// model refuses one.
	if palette_is_open(h) {
		trace_assistive_refused(h, "modal")
		return true
	}
	switch cmd.kind {
	case .Activate, .Select_Row, .Add_Row, .Remove_Row:
		target := cmd.id
		prev_click := activation_click
		defer activation_click = prev_click
		if cmd.kind != .Activate {
			row, ok := a11y_find_node(h.app.accessibility_nodes, cmd.id)
			if !ok || row.role != .Row { return true }
			if cmd.kind == .Add_Row && row.table.selected || cmd.kind == .Remove_Row && !row.table.selected { return true }
			if !row.table.multiple && (cmd.kind == .Remove_Row || cmd.kind == .Add_Row && row.table.has_selection) { return true }
			found := false
			for cell in h.app.accessibility_nodes {
				if cell.role == .Cell && cell.parent == cmd.id {
					target, found = cell.id, true
					break
				}
			}
			if !found { return true }
			activation_click = {}
			if cmd.kind != .Select_Row && row.table.multiple { activation_click.mods = {.Ctrl} }
		}
		// Preserve focused editable field & caret/selection across action dispatch
		// (e.g. toggling Bold while an editable paragraph is focused).
		had_te := h.text_edit.focused
		te_id := h.text_edit.active_id
		te_anchor := had_te ? h.text_edit.session.anchor : 0
		te_caret := had_te ? h.text_edit.session.caret : 0

		prev_host := dispatch_host
		dispatch_host = h
		local_action := Action_Dispatch{
			handler   = h.app.handle,
			user_data = h.app.user_data,
			origin    = .Local,
			host      = h,
		}
		applied := false
		if el, found := dagda.find(h.frame, target); found && (.Activate in el.actions) {
			if dagda.invoke(h.frame, target, .Activate, action_dispatch_trampoline, &local_action) == .Applied {
				applied = true
			}
		} else if _, is_link := dagda.text_link_find_action(h.frame, cmd.id); is_link {
			if dagda.invoke(h.frame, cmd.id, .Activate, action_dispatch_trampoline, &local_action) == .Applied {
				applied = true
			}
		} else if win_a11y_find_enabled_menu_item(h, cmd.id) {
			if action_dispatch_trampoline(&local_action, cmd.id, .Activate) {
				applied = true
			}
		}
		dispatch_host = prev_host
		if !applied {
			trace_assistive_refused(h, "not_activatable")
		}
		if applied {
			if !host_rebuild_frame(h) {
				h.a11y.rebuild_failed = true
				return false
			}
			if had_te && h.text_edit.focused && h.text_edit.active_id == te_id {
				if el, ok := dagda.find(h.frame, te_id); ok {
					h.text_edit.session.anchor = dagda.clamp_grapheme_boundary(el.text, te_anchor)
					h.text_edit.session.caret = dagda.clamp_grapheme_boundary(el.text, te_caret)
				}
			}
		}

	case .Set_Focus:
		if text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, cmd.id) {
			_ = focus_clear(&h.focus)
			if text_edit_focus_id(
				&h.text_edit,
				h.ime_window,
				&h.font,
				h.frame,
				h.app.text_edit,
				cmd.id,
				h.app.editable_text_targets,
				h.app.multiline_text_targets,
			) {
				h.needs_redraw = true
			}
		} else if el, found := dagda.find(h.frame, cmd.id); found && is_focusable(el) {
			_ = text_edit_blur(&h.text_edit, h.ime_window)
			h.focus.has_focus = true
			h.focus.focused_id = cmd.id
			h.needs_redraw = true
		} else if _, is_link := dagda.text_link_find_action(h.frame, cmd.id); is_link {
			_ = text_edit_blur(&h.text_edit, h.ime_window)
			_ = label_sel_clear(&h.label_sel)
			h.focus.has_focus = true
			h.focus.focused_id = cmd.id
			h.needs_redraw = true
		} else {
			trace_assistive_refused(h, "not_focusable")
		}
		if h.a11y.win != nil && h.a11y.win.hwnd != nil {
			_ = win.SetFocus(h.a11y.win.hwnd)
		}

	case .Set_Value:
		if !text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, cmd.id) ||
		   h.app.text_edit.on_commit == nil {
			trace_assistive_refused(h, "not_editable")
			return true
		}
		// Respect live IME composition policy: never mutate committed text under
		// an active composition on this field.
		if h.text_edit.focused && h.text_edit.active_id == cmd.id && dagda.is_composing(&h.text_edit.session) {
			trace_assistive_refused(h, "composing")
			return true
		}
		el, found := dagda.find(h.frame, cmd.id)
		if !found {
			return true
		}
		// Validate through dagda.replace_range so single-line newline refusal
		// and text validation match normal editing and Linux AT-SPI2.
		multiline := text_edit_is_multiline(h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets, cmd.id)
		was_focused := h.text_edit.focused && h.text_edit.active_id == cmd.id
		val_session: dagda.Text_Session
		dagda.text_session_init(&val_session, el.text, context.allocator, multiline)
		defer dagda.text_session_destroy(&val_session)
		edit := dagda.replace_range(&val_session, el.text, 0, len(el.text), cmd.text)
		if edit.err != .None {
			trace_assistive_refused(h, "invalid_edit")
			return true
		}
		defer dagda.edit_destroy(&val_session, &edit)
		if !edit.changed {
			return true
		}
		if h.app.text_edit.on_commit(h.app.user_data, cmd.id, edit.text) {
			if !host_rebuild_frame(h) {
				h.a11y.rebuild_failed = true
				return false
			}
			if was_focused {
				if !h.text_edit.focused || h.text_edit.active_id != cmd.id {
					_ = text_edit_focus_id(
						&h.text_edit,
						h.ime_window,
						&h.font,
						h.frame,
						h.app.text_edit,
						cmd.id,
						h.app.editable_text_targets,
						h.app.multiline_text_targets,
					)
				}
				if h.text_edit.focused && h.text_edit.active_id == cmd.id {
					if el2, ok2 := dagda.find(h.frame, cmd.id); ok2 {
						end_byte := dagda.clamp_grapheme_boundary(el2.text, len(el2.text))
						h.text_edit.session.anchor = end_byte
						h.text_edit.session.caret = end_byte
						h.needs_redraw = true
					}
				}
			}
		} else {
			trace_assistive_refused(h, "rejected_by_app")
		}

	case .Select_Text_Range:
		if !text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, cmd.id) {
			trace_assistive_refused(h, "not_focusable")
			return true
		}
		// Respect live IME composition policy: preserve preedit and existing range
		// while composing on this field.
		if h.text_edit.focused && h.text_edit.active_id == cmd.id && dagda.is_composing(&h.text_edit.session) {
			trace_assistive_refused(h, "composing")
			return true
		}
		if !h.text_edit.focused || h.text_edit.active_id != cmd.id {
			_ = focus_clear(&h.focus)
			_ = text_edit_focus_id(
				&h.text_edit,
				h.ime_window,
				&h.font,
				h.frame,
				h.app.text_edit,
				cmd.id,
				h.app.editable_text_targets,
				h.app.multiline_text_targets,
			)
		}
		if h.text_edit.focused && h.text_edit.active_id == cmd.id && !dagda.is_composing(&h.text_edit.session) {
			if el, found := dagda.find(h.frame, cmd.id); found {
				start_byte, end_byte: int
				if host_is_masked_field(h, cmd.id) {
					start_byte = dagda.byte_offset_at_grapheme(el.text, cmd.sel_start_utf16)
					end_byte = dagda.byte_offset_at_grapheme(el.text, cmd.sel_end_utf16)
				} else {
					start_byte = a11y_utf16_offset_to_grapheme_byte(el.text, cmd.sel_start_utf16)
					end_byte = a11y_utf16_offset_to_grapheme_byte(el.text, cmd.sel_end_utf16)
				}
				h.text_edit.session.anchor = start_byte
				h.text_edit.session.caret = end_byte
				h.needs_redraw = true
			}
		}
	}
	return true
}

// a11y_needs_fast_poll reports whether the host must wake every 16 ms for
// the adapter. This adapter receives requests off the host thread and polls for them on every pass.
@(private = "package")
a11y_needs_fast_poll :: proc(h: ^Host) -> bool {
	return h.a11y.active
}

// a11y_is_wake_event: only the macOS adapter posts wake events.
@(private = "package")
a11y_is_wake_event :: proc(h: ^Host, ev: ^sdl.Event) -> bool {
	_, _ = h, ev
	return false
}

@(private = "package")
a11y_poll :: proc(h: ^Host) {
	if h == nil || !h.a11y.active || h.a11y.win == nil {
		return
	}

	win_a11y_drain_commands(h.a11y.win, &h.a11y.pending_cmds)
	if len(h.a11y.pending_cmds) == 0 {
		return
	}
	defer win_a11y_commands_clear(h.a11y.win, &h.a11y.pending_cmds)

	for cmd in h.a11y.pending_cmds {
		if !win_a11y_apply_command(h, cmd) {
			return
		}
	}

	if !host_sync_text_selection(h) {
		h.a11y.rebuild_failed = true
		return
	}
	// Immediately reflect focus/selection/value changes in the UIA snapshot.
	a11y_sync(h)
}

// a11y_wait_fd: only the Linux adapter has a socket for the loop to wait on.
@(private = "package")
a11y_wait_fd :: proc(h: ^Host) -> (fd: i32, ok: bool) {
	_ = h
	return -1, false
}
