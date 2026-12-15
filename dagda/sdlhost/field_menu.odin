package sdlhost

import "dagda:dagda"
import sdl "vendor:sdl3"

// Field context menus (#276): an editable field's own Context_Menu, opened
// where the pointer or the caret is, and merged with the spelling menu on a
// misspelled word.
//
// A secondary click inside an editable field that has a Context_Menu first
// places the caret at the click (or keeps a selection that contains it), so
// the field's commands act on that spot. On a misspelled word of a
// spell-checked field the menu shows the spelling rows first (suggestions,
// Ignore, Add to Dictionary), then a separator, then the field's own items
// with their submenus, checks, disabled states and shortcuts. The combined
// menu is the ordinary context menu popup (Menu_State .Context): the spelling
// rows are host-owned items at the top of level 0, chosen through
// spell_choose; every other row reaches App.handle as before.

// Context_Menu_Text says where in an editable field the open context menu
// was asked for: the byte offset of a secondary click, or of the caret (the
// start of the selection) for Shift+F10 or the Menu key, and the word there.
// Offsets index the field's committed text as it was when the menu opened.
Context_Menu_Text :: struct {
	field_id:   dagda.Object_Id,
	offset:     int,  // byte offset of the click, or of the caret for the keyboard
	word_start: int,  // the word at offset, when has_word
	word_end:   int,
	has_word:   bool, // offset is inside a word, or at its end
	misspelled: bool, // that word is marked misspelled: the menu starts with spelling rows
	pointer:    bool, // opened by a secondary click (false: Shift+F10 or the Menu key)
}

// current_context_menu_text reports the field and offset the open context
// menu belongs to, for an app that offers word-level commands. It is valid
// while that menu is open (App.view, App.canvas, App.handle and the other
// host-thread callbacks) and while App.handle runs for an item chosen from
// it. ok is false for any other menu, outside host callbacks, and on other
// threads.
current_context_menu_text :: proc() -> (text: Context_Menu_Text, ok: bool) {
	h := dispatch_host
	if h == nil || !h.menu.has_text {
		return {}, false
	}
	return h.menu.text, true
}

// field_menu_combined reports whether the open context menu starts with
// spelling rows.
@(private = "package")
field_menu_combined :: proc(h: ^Host) -> bool {
	return h.menu.kind == .Context && h.menu.spell_rows > 0
}

// spell_menu_active reports whether spelling rows are showing: the spelling
// popup on its own, or at the top of a field's context menu.
@(private = "package")
spell_menu_active :: proc(h: ^Host) -> bool {
	return spell_menu_is_open(h) || field_menu_combined(h)
}

// field_menu_spell_row is the spelling row whose item ID is id in the open
// combined menu, or -1.
@(private = "package")
field_menu_spell_row :: proc(h: ^Host, id: dagda.Object_Id) -> int {
	if !field_menu_combined(h) {
		return -1
	}
	rows := h.spell.menu.rows[:]
	for i in 0 ..< min(h.menu.spell_rows, len(rows)) {
		if rows[i].id == id {
			return i
		}
	}
	return -1
}

// field_menu_clear forgets the spelling rows and the clicked offset of the
// context menu that is closing.
@(private = "package")
field_menu_clear :: proc(h: ^Host) {
	if h.menu.spell_rows > 0 {
		spell_menu_clear(&h.spell.menu)
		clear(&h.spell.menu.items)
		clear(&h.spell.menu.labels)
	}
	h.menu.spell_rows = 0
	h.menu.spell_ignore_row = 0
	h.menu.has_text = false
	h.menu.text = {}
}

// field_menu_build_items lays out level 0 of the combined menu: one item per
// spelling row, then the field's own items, which are borrowed from
// App.context_menus and so are rebuilt after every rebuild. A row's '&' is
// doubled so the menu label shows it as typed.
@(private = "package")
field_menu_build_items :: proc(h: ^Host) -> bool {
	m := &h.spell.menu
	ctx := menu_active_context_items(h)
	clear(&m.items)
	clear(&m.labels)
	extra := 0
	for row in m.rows {
		for i in 0 ..< len(row.text) {
			if row.text[i] == '&' {
				extra += 1
			}
		}
	}
	if extra > 0 {
		label_bytes := extra
		for row in m.rows {
			label_bytes += len(row.text)
		}
		// Reserved once, so the slices taken below stay valid.
		if err := reserve(&m.labels, label_bytes); err != nil || cap(m.labels) < label_bytes {
			return false
		}
	}
	want := len(m.rows) + len(ctx)
	if err := reserve(&m.items, want); err != nil || cap(m.items) < want {
		return false
	}
	for row in m.rows {
		text := row.text
		if extra > 0 {
			start := len(m.labels)
			for i in 0 ..< len(row.text) {
				_, _ = append(&m.labels, row.text[i])
				if row.text[i] == '&' {
					_, _ = append(&m.labels, '&')
				}
			}
			text = string(m.labels[start:])
		}
		_, _ = append(&m.items, Menu_Item{
			info    = {id = row.id, role = SPELL_ROW_ROLES[row.kind]},
			text    = text,
			enabled = spell_row_choosable(row),
		})
	}
	for item in ctx {
		_, _ = append(&m.items, item)
	}
	return len(m.items) == want
}

// menu_active_context_items are the app's own items of the open context
// menu, without any spelling rows.
@(private = "package")
menu_active_context_items :: proc(h: ^Host) -> []Menu_Item {
	if h.menu.kind == .Context && h.menu.context_index >= 0 && h.menu.context_index < len(h.app.context_menus) {
		return h.app.context_menus[h.menu.context_index].items
	}
	return nil
}

// field_menu_spell_still_valid is spell_menu_reconcile's test for the
// combined menu: the spelling rows belong to the text the menu opened on.
@(private = "package")
field_menu_spell_still_valid :: proc(h: ^Host) -> bool {
	m := &h.spell.menu
	el, found := dagda.find(h.frame, m.field_id)
	if !found || !spell_is_target(h, m.field_id) || !h.text_edit.focused || h.text_edit.active_id != m.field_id ||
	   dagda.is_composing(&h.text_edit.session) || el.text != m.snapshot {
		return false
	}
	if h.app.text_version_of != nil {
		v, ok := h.app.text_version_of(h.app.user_data, m.field_id)
		if ok != m.has_version || (ok && v != m.version) {
			return false
		}
	}
	return true
}

// Top-level separators of the combined menu: before Ignore and before the
// field's first own item (or between a selectable label's Copy row and its
// own context menu items).
@(private = "package")
menu_top_sep_before :: proc(h: ^Host, index: int) -> f32 {
	if label_sel_menu_active(h) && len(menu_active_context_items(h)) > 0 {
		if index >= h.menu.label_sel_rows {
			return menu_metrics(h).sep_h
		}
		return 0
	}
	if !field_menu_combined(h) {
		return 0
	}
	seps := 0
	if index >= h.menu.spell_ignore_row {
		seps += 1
	}
	if index >= h.menu.spell_rows {
		seps += 1
	}
	return f32(seps) * menu_metrics(h).sep_h
}

@(private = "package")
menu_top_sep_total :: proc(h: ^Host, count: int) -> f32 {
	if (!field_menu_combined(h) && !(label_sel_menu_active(h) && len(menu_active_context_items(h)) > 0)) || count <= 0 {
		return 0
	}
	return menu_top_sep_before(h, count - 1)
}

// menu_draw_top_separators paints the combined menu's separator lines.
@(private = "package")
menu_draw_top_separators :: proc(h: ^Host, popup: dagda.Rect, scale_x, scale_y: f32) {
	if label_sel_menu_active(h) && len(menu_active_context_items(h)) > 0 {
		ch := host_chrome(h)
		sep_h := menu_metrics(h).sep_h
		n := len(menu_active_items(h))
		at := h.menu.label_sel_rows
		if at > 0 && at < n {
			row := menu_level_item_rect(h, 0, popup, at)
			sep := scale_frect({popup.x + 8, row.y - sep_h * 0.5, popup.width - 16, 1}, scale_x, scale_y)
			sdl.SetRenderDrawColor(h.renderer, ch.popup_border.r, ch.popup_border.g, ch.popup_border.b, ch.popup_border.a)
			sdl.RenderFillRect(h.renderer, &sep)
		}
		return
	}
	if !field_menu_combined(h) {
		return
	}
	ch := host_chrome(h)
	sep_h := menu_metrics(h).sep_h
	n := len(menu_active_items(h))
	for at in ([2]int{h.menu.spell_ignore_row, h.menu.spell_rows}) {
		if at <= 0 || at >= n {
			continue
		}
		row := menu_level_item_rect(h, 0, popup, at)
		sep := scale_frect({popup.x + 8, row.y - sep_h * 0.5, popup.width - 16, 1}, scale_x, scale_y)
		sdl.SetRenderDrawColor(h.renderer, ch.popup_border.r, ch.popup_border.g, ch.popup_border.b, ch.popup_border.a)
		sdl.RenderFillRect(h.renderer, &sep)
	}
}

// field_menu_word_at is the word that contains offset, or ends at it.
@(private = "package")
field_menu_word_at :: proc(text: string, offset: int) -> (start, end: int, ok: bool) {
	segs := make([dynamic]Word_Segment, 0, 32, context.temp_allocator)
	if !text_word_segments(text, 0, &segs) {
		return offset, offset, false
	}
	for s in segs {
		if s.word && s.start <= offset && offset <= s.end {
			return s.start, s.end, true
		}
	}
	return offset, offset, false
}

// field_menu_target is the editable field under p (or the focused one, for
// the keyboard) whose own Context_Menu a field menu opens, with that menu's
// index.
@(private = "file")
field_menu_context_of :: proc(h: ^Host, id: dagda.Object_Id) -> (ctx_idx: int, ok: bool) {
	if len(h.app.context_menus) == 0 || !text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, id) {
		return -1, false
	}
	ctx_idx = menu_find_context(h.app.context_menus, id)
	return ctx_idx, ctx_idx >= 0
}

// field_menu_open opens field id's context menu at anchor (its top-left
// corner), after the spelling rows when word is misspelled there. The caret
// is already where the menu acts.
@(private = "file")
field_menu_open :: proc(h: ^Host, id: dagda.Object_Id, ctx_idx: int, anchor: dagda.Point, text: Context_Menu_Text, highlight_first: bool) -> bool {
	text := text
	if _, found := dagda.find(h.frame, id); !found {
		return false
	}
	if text.misspelled {
		word := dagda.Spell_Range{start = text.word_start, end = text.word_end}
		if !spell_menu_fill(h, id, word, {x = anchor.x, y = anchor.y, width = 1, height = 1}) {
			text.misspelled = false
		}
	}
	if !text.misspelled {
		_ = control_popup_close(h)
		menu_open_context(h, ctx_idx, anchor, highlight_first)
		h.menu.text, h.menu.has_text = text, true
		return true
	}
	rows := h.spell.menu.rows[:]
	ignore_row := len(rows)
	for r, i in rows {
		if r.kind == .Ignore {
			ignore_row = i
			break
		}
	}
	h.menu.kind = .Context
	h.menu.depth = 0
	h.menu.context_index = ctx_idx
	h.menu.context_id = id
	h.menu.anchor = anchor
	h.menu.opened_by_keyboard = false
	h.menu.spell_rows = len(rows)
	h.menu.spell_ignore_row = ignore_row
	h.menu.text, h.menu.has_text = text, true
	h.spell.typed = false
	spell_menu_assign_ids(h)
	if !field_menu_build_items(h) {
		_ = menu_close(h)
		return false
	}
	items := menu_active_items(h)
	menu_set_highlight(h, items, highlight_first ? menu_first_enabled(items) : -1)
	h.needs_redraw = true
	host_sync_driver_frame(h)
	return true
}

// field_menu_text_at describes offset of field id for Context_Menu_Text.
@(private = "file")
field_menu_text_at :: proc(h: ^Host, id: dagda.Object_Id, text: string, offset: int, pointer: bool) -> Context_Menu_Text {
	t := Context_Menu_Text{field_id = id, offset = offset, word_start = offset, word_end = offset, pointer = pointer}
	if host_is_masked_hidden(h, id) {
		return t
	}
	if w, ok := spell_misspelled_at(h, id, offset); ok && spell_is_target(h, id) && h.spell.has_checker {
		t.word_start, t.word_end, t.has_word, t.misspelled = w.start, w.end, true, true
		return t
	}
	t.word_start, t.word_end, t.has_word = field_menu_word_at(text, offset)
	return t
}

// field_menu_is_document reports whether editable field id is a document
// field: spell-checked or listed in App.context_menu_focus_targets. A
// document field takes text focus from a secondary click, and its menu
// never opens during an IME composition. Any other editable field with a
// Context_Menu is a slide row: its menu opens without taking focus.
@(private = "package")
field_menu_is_document :: proc(h: ^Host, id: dagda.Object_Id) -> bool {
	if spell_is_target(h, id) {
		return true
	}
	for target in h.app.context_menu_focus_targets {
		if target == id {
			return true
		}
	}
	return false
}

// field_menu_handle_press opens the field menu for a secondary press inside
// an editable field that has its own Context_Menu, and declines (changing
// nothing) for any other press. During an IME composition it consumes,
// without effect, a press on the composing field or on any document field,
// so no menu opens there; a slide row elsewhere still opens its menu and
// leaves the composition alone.
@(private = "package")
field_menu_handle_press :: proc(h: ^Host, ev: ^sdl.Event) -> (consumed: bool, needs_rebuild: bool) {
	if ev.type != .MOUSE_BUTTON_DOWN || ev.button.button != sdl.BUTTON_RIGHT || control_popup_is_open(h) || h.menu.kind == .Menu_Bar {
		return false, false
	}
	p := dagda.Point{ev.button.x, ev.button.y}
	id, hit := dagda.hit_test(h.frame, p)
	if !hit {
		return false, false
	}
	ctx_idx, has_ctx := field_menu_context_of(h, id)
	if !has_ctx {
		return false, false
	}
	focused := h.text_edit.focused && h.text_edit.active_id == id
	document := field_menu_is_document(h, id)
	composing := h.text_edit.focused && dagda.is_composing(&h.text_edit.session)
	if composing && (focused || document) {
		_ = menu_close(h)
		h.menu.swallow_up = true
		return true, false
	}
	if h.pointer.active {
		if pres := host_handle_pointer_cancel_event(h, ev); pres.changed {
			needs_rebuild = true
		}
	}
	_ = menu_close(h)
	h.menu.mouse_pos, h.menu.has_mouse = p, true
	el, _ := dagda.find(h.frame, id)
	offset := dagda.clamp_grapheme_boundary(el.text, spell_offset_at(h, el, p))
	if !focused {
		// A document field takes text focus and the caret, so its commands
		// act on it; a slide row's menu leaves the field being edited alone.
		text := field_menu_text_at(h, id, el.text, offset, true)
		if document {
			control_focus_on_press(h, id, true, p)
		}
		if !(h.text_edit.focused && h.text_edit.active_id == id) {
			text.misspelled = false
			menu_open_context(h, ctx_idx, p, false)
			h.menu.text, h.menu.has_text = text, true
			h.menu.swallow_up = true
			return true, needs_rebuild
		}
	}
	sel_s, sel_e := dagda.selection_bounds(&h.text_edit.session)
	if !(sel_s < sel_e && sel_s <= offset && offset <= sel_e) {
		dagda.set_caret(&h.text_edit.session, el.text, offset)
		h.text_edit.has_preferred_x = false
		h.needs_redraw = true
	}
	if spell_is_target(h, id) {
		h.spell.typed = false
	}
	text := field_menu_text_at(h, id, el.text, offset, true)
	_ = field_menu_open(h, id, ctx_idx, p, text, false)
	h.menu.swallow_up = true
	return true, needs_rebuild
}

// field_menu_handle_key_event opens the focused editable field's own context
// menu for Shift+F10 or the Menu key, below the caret, merged with the
// spelling rows when the caret (or the start of the selection) is in a
// misspelled word. An IME composition keeps the key, as for every menu.
@(private = "package")
field_menu_handle_key_event :: proc(h: ^Host, ev: ^sdl.Event) -> (consumed: bool, needs_rebuild: bool) {
	if ev.type != .KEY_DOWN || ev.key.repeat || menu_is_open(&h.menu) || control_popup_is_open(h) ||
	   menu_is_composing(h) || h.file_dialog.pending || !h.text_edit.focused {
		return false, false
	}
	mod := ev.key.mod
	shift := (mod & sdl.KMOD_SHIFT) != {}
	others := (mod & (sdl.KMOD_ALT | sdl.KMOD_CTRL | sdl.KMOD_GUI)) != {}
	key := ev.key.key
	if !((key == sdl.K_F10 && shift && !others) || (key == sdl.K_APPLICATION && !others)) {
		return false, false
	}
	id := h.text_edit.active_id
	ctx_idx, has_ctx := field_menu_context_of(h, id)
	if !has_ctx {
		return false, false
	}
	el, found := dagda.find(h.frame, id)
	if !found {
		return false, false
	}
	sel_s, _ := dagda.selection_bounds(&h.text_edit.session)
	offset := clamp(sel_s, 0, len(el.text))
	text := field_menu_text_at(h, id, el.text, offset, false)
	multiline := text_edit_is_multiline(h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets, id)
	cx, cy, px := text_edit_caret_pos(&h.text_edit, &h.font, h.frame, el.bounds, el.text, multiline)
	b := el.bounds
	anchor := dagda.Point{
		x = clamp(cx, b.x, max(b.x + b.width, b.x)),
		y = clamp(cy + px + 4, b.y, max(b.y + b.height, b.y)),
	}
	if spell_is_target(h, id) {
		h.spell.typed = false
	}
	return field_menu_open(h, id, ctx_idx, anchor, text, true), false
}

// menu_choose_item performs an enabled command row of an open menu for the
// pointer, the keyboard, keytips and assistive technology alike: a spelling
// row of the combined menu goes through spell_choose (which closes the menu
// and revalidates); any other row closes the menu and reaches App.handle,
// with the field's clicked offset still readable through
// current_context_menu_text while it runs.
@(private = "package")
menu_choose_item :: proc(h: ^Host, item_id: dagda.Object_Id, origin: Action_Origin) -> (needs_rebuild: bool) {
	if row := field_menu_spell_row(h, item_id); row >= 0 {
		rebuild, _ := spell_choose(h, row, origin)
		return rebuild
	}
	if row := label_sel_menu_row(h, item_id); row >= 0 {
		_ = label_sel_menu_choose(h, row)
		return false
	}
	text, has_text := h.menu.text, h.menu.has_text
	_ = menu_close(h)
	h.menu.text, h.menu.has_text = text, has_text
	defer {
		h.menu.text, h.menu.has_text = {}, false
	}
	if origin == .Driver {
		dispatch := Action_Dispatch{handler = h.app.handle, user_data = h.app.user_data, origin = .Driver, host = h}
		return action_dispatch_trampoline(&dispatch, item_id, .Activate)
	}
	return menu_activate_local(h, item_id)
}
