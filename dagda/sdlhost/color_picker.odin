package sdlhost

import "core:math"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Colour pickers bind a palette (and optionally a "More colours" RGB/hex/alpha
// view) to an existing .Button through App.color_pickers (see
// dagda.Color_Picker and docs/color-picker.md). The app owns the swatches and
// the current value; the host owns the open popup, its highlight, the draft
// colour and the field being edited, and reports previews, commits and
// cancellations to App.on_color.

// Color_Event_Kind:
//   .Preview — the person is browsing: show color on the slide until the next
//              event; nil means show the committed value again.
//   .Commit  — the person (or a driver) chose color; swatch_id is set when it
//              came from a swatch. Accepted closes the picker.
//   .Cancel  — the picker closed without a commit: drop any preview and show
//              the committed value. color is nil.
Color_Event_Kind :: enum {
	Preview,
	Commit,
	Cancel,
}

Color_Event :: struct {
	picker_id: dagda.Object_Id,
	kind:      Color_Event_Kind,
	color:     Maybe(dagda.Color),
	swatch_id: Maybe(dagda.Object_Id),
}

// Color_Result is the app's verdict on a .Commit (ignored for the others).
// Refusing keeps the picker open.
Color_Result :: enum {
	Refused,
	Accepted,
}

// Color_Highlight says what the palette highlight is on. Swatch IDs are
// app-owned and may be 0, so the kind is explicit rather than encoded in the
// ID.
Color_Highlight :: enum u8 {
	None,
	Swatch, // Control_Popup.highlighted_id names it
	More,   // "More colours..."
}

Color_Popup_State :: struct {
	highlight:      Color_Highlight,
	draft:          dagda.Color,
	field:          dagda.Color_Picker_Field,
	custom:         bool,
	hex:            [8]u8,
	hex_len:        int,
	typed:          int, // digits typed into the focused channel, or -1
	last_preview:   Maybe(dagda.Color),
	dragging:       bool,
	started_input:  bool, // the popup started SDL text input for its fields
}

COLOR_CELL :: f32(24)
COLOR_SWATCH :: f32(20)
COLOR_COLS :: 8
COLOR_PAD :: f32(8)
COLOR_MORE_H :: f32(28)
COLOR_CUSTOM_W :: f32(288)
COLOR_PREVIEW_H :: f32(36)
COLOR_ROW_H :: f32(30)
COLOR_BUTTON_W :: f32(72)
COLOR_BUTTONS_H :: f32(34)
COLOR_LABEL_W :: f32(40)
COLOR_VALUE_W :: f32(52)

// host_resolve_color_pickers rebuilds frame.color_pickers from
// App.color_pickers, keeping the first entry per control ID whose kind is
// bound and whose element is an ordinary .Button. Swatches are copied into
// host storage, dropping any whose ID is used by a frame element, a menu item,
// a dropdown option or an earlier swatch. Storage is reserved up front; a
// short or failed allocation fails the rebuild with no picker resolved. A
// disabled picker's control loses .Activate in this frame.
@(private = "package")
host_resolve_color_pickers :: proc(h: ^Host) -> bool {
	clear(&h.color_entries)
	clear(&h.color_swatches)
	h.frame.color_pickers = nil
	if len(h.app.color_pickers) == 0 {
		return true
	}
	total := 0
	for p in h.app.color_pickers {
		total += len(p.swatches)
	}
	if err := reserve(&h.color_swatches, total); err != nil || cap(h.color_swatches) < total {
		return color_resolve_fail(h)
	}
	if err := reserve(&h.color_entries, len(h.app.color_pickers)); err != nil || cap(h.color_entries) < len(h.app.color_pickers) {
		return color_resolve_fail(h)
	}
	outer: for p in h.app.color_pickers {
		if p.kind != .Palette && p.kind != .Full {
			continue
		}
		for seen in h.color_entries {
			if seen.id == p.id {
				continue outer
			}
		}
		el_index := -1
		for el, i in h.frame.elements {
			if el.info.id == p.id {
				el_index = i
				break
			}
		}
		if el_index < 0 {
			continue
		}
		el := h.frame.elements[el_index]
		if el.kind != .Button || el.window_overlay {
			continue
		}
		if _, is_dropdown := dagda.dropdown_of(h.frame, p.id); is_dropdown {
			continue
		}
		start := len(h.color_swatches)
		sw: for s in p.swatches {
			if menu_id_used_host(h, h.frame.elements, s.info.id, h.dropdown_options[:], h.color_swatches[:]) {
				continue sw
			}
			prev := len(h.color_swatches)
			if n, err := append(&h.color_swatches, s); err != nil || n != 1 || len(h.color_swatches) != prev + 1 {
				return color_resolve_fail(h)
			}
		}
		entry := dagda.Color_Picker_Entry{
			id       = p.id,
			kind     = p.kind,
			swatches = h.color_swatches[start:len(h.color_swatches)],
			value    = p.value,
			alpha    = p.alpha,
			// A disabled .Button control (#243) is a disabled picker.
			disabled = p.disabled || el.disabled,
		}
		prev := len(h.color_entries)
		if n, err := append(&h.color_entries, entry); err != nil || n != 1 || len(h.color_entries) != prev + 1 {
			return color_resolve_fail(h)
		}
		if p.disabled {
			h.frame.elements[el_index].actions -= {.Activate}
		}
	}
	h.frame.color_pickers = h.color_entries[:]
	color_picker_sync_entries(h)
	return true
}

@(private = "file")
color_resolve_fail :: proc(h: ^Host) -> bool {
	clear(&h.color_entries)
	clear(&h.color_swatches)
	h.frame.color_pickers = nil
	if h.popup.kind == .Color {
		h.color_pending_cancel = h.popup.owner_id
		color_picker_end_text_input(h)
		h.popup = {highlighted = -1}
		h.color_popup = {}
	}
	return false
}

// color_picker_flush_cancel delivers the .Cancel owed for a picker that a
// rebuild closed (removed, disabled or failed to resolve), once, after the
// rebuild completed. It reports whether the app was called, in which case
// the caller rebuilds again so the dropped preview shows.
@(private = "package")
color_picker_flush_cancel :: proc(h: ^Host) -> bool {
	id, pending := h.color_pending_cancel.?
	if !pending {
		return false
	}
	h.color_pending_cancel = nil
	_ = color_picker_dispatch(h, {picker_id = id, kind = .Cancel}, .Local)
	return true
}

// color_picker_sync_entries mirrors the open popup onto the resolved entries
// that painting, inspect and adapters read.
@(private = "package")
color_picker_sync_entries :: proc(h: ^Host) {
	for &e in h.color_entries {
		e.expanded = h.popup.kind == .Color && h.popup.owner_id == e.id
		e.view = .Palette
		e.draft = {}
		e.field = .Hex
		if e.expanded {
			e.view = h.color_popup.custom ? .Custom : .Palette
			e.draft = h.color_popup.draft
			e.field = h.color_popup.field
		}
	}
}

@(private = "package")
color_picker_find :: proc(h: ^Host, id: dagda.Object_Id) -> (^dagda.Color_Picker_Entry, bool) {
	for &e in h.color_entries {
		if e.id == id {
			return &e, true
		}
	}
	return nil, false
}

@(private = "package")
color_open_entry :: proc(h: ^Host) -> (^dagda.Color_Picker_Entry, bool) {
	if h.popup.kind != .Color {
		return nil, false
	}
	return color_picker_find(h, h.popup.owner_id)
}

// The palette's highlight runs over the swatches, then "More colours" (index
// len(swatches)) for a .Full picker.
@(private = "file")
color_item_count :: proc(e: ^dagda.Color_Picker_Entry) -> int {
	return len(e.swatches) + (e.kind == .Full ? 1 : 0)
}

@(private = "file")
color_cols :: proc(e: ^dagda.Color_Picker_Entry) -> int {
	return clamp(len(e.swatches), 1, COLOR_COLS)
}

@(private = "file")
color_fields :: proc(e: ^dagda.Color_Picker_Entry) -> []dagda.Color_Picker_Field {
	@(static) with_alpha := [?]dagda.Color_Picker_Field{.Hex, .R, .G, .B, .A, .OK, .Cancel}
	@(static) opaque := [?]dagda.Color_Picker_Field{.Hex, .R, .G, .B, .OK, .Cancel}
	return e.alpha ? with_alpha[:] : opaque[:]
}

@(private = "file")
color_channel_rows :: proc(e: ^dagda.Color_Picker_Entry) -> int {
	return e.alpha ? 5 : 4 // hex + channels
}

// color_popup_rect places the open picker below (or above) its control.
@(private = "package")
color_popup_rect :: proc(h: ^Host) -> dagda.Rect {
	e, ok := color_open_entry(h)
	if !ok {
		return {}
	}
	el, found := dagda.find(h.frame, e.id)
	if !found {
		return {}
	}
	w, ht: f32
	if h.color_popup.custom {
		w = COLOR_CUSTOM_W
		ht = 2 * COLOR_PAD + COLOR_PREVIEW_H + 6 + f32(color_channel_rows(e)) * COLOR_ROW_H + 6 + COLOR_BUTTONS_H
	} else {
		rows := (len(e.swatches) + color_cols(e) - 1) / color_cols(e)
		w = max(f32(color_cols(e)) * COLOR_CELL + 2 * COLOR_PAD, e.kind == .Full ? 160 : 0)
		ht = f32(rows) * COLOR_CELL + 2 * COLOR_PAD + (e.kind == .Full ? COLOR_MORE_H + 4 : 0)
	}
	rect, _ := control_popup_place(h.viewport, el.bounds, w, 1, ht, 0)
	return rect
}

// color_item_rect is palette item i (a swatch, or More colours).
@(private = "package")
color_item_rect :: proc(h: ^Host, e: ^dagda.Color_Picker_Entry, popup: dagda.Rect, i: int) -> dagda.Rect {
	if h.color_popup.custom || i < 0 || i >= color_item_count(e) {
		return {}
	}
	cols := color_cols(e)
	if i == len(e.swatches) {
		rows := (len(e.swatches) + cols - 1) / cols
		return {popup.x + 4, popup.y + COLOR_PAD + f32(rows) * COLOR_CELL + 4, popup.width - 8, COLOR_MORE_H}
	}
	inset := (COLOR_CELL - COLOR_SWATCH) * 0.5
	return {
		popup.x + COLOR_PAD + f32(i % cols) * COLOR_CELL + inset,
		popup.y + COLOR_PAD + f32(i / cols) * COLOR_CELL + inset,
		COLOR_SWATCH,
		COLOR_SWATCH,
	}
}

// Custom-view geometry: the preview strip, one row per field, and the buttons.
@(private = "package")
color_field_row :: proc(e: ^dagda.Color_Picker_Entry, popup: dagda.Rect, f: dagda.Color_Picker_Field) -> dagda.Rect {
	top := popup.y + COLOR_PAD + COLOR_PREVIEW_H + 6
	switch f {
	case .Hex, .R, .G, .B, .A:
		row := int(f)
		return {popup.x + COLOR_PAD, top + f32(row) * COLOR_ROW_H, popup.width - 2 * COLOR_PAD, COLOR_ROW_H}
	case .OK, .Cancel:
		y := top + f32(color_channel_rows(e)) * COLOR_ROW_H + 6
		x := popup.x + popup.width - COLOR_PAD - 2 * COLOR_BUTTON_W - 8
		if f == .Cancel {
			x += COLOR_BUTTON_W + 8
		}
		return {x, y + 4, COLOR_BUTTON_W, COLOR_BUTTONS_H - 8}
	}
	return {}
}

// color_field_box is the slider track (channels) or text box (hex) of a row.
@(private = "package")
color_field_box :: proc(row: dagda.Rect) -> dagda.Rect {
	return {row.x + COLOR_LABEL_W, row.y + 6, max(row.width - COLOR_LABEL_W - COLOR_VALUE_W, 0), row.height - 12}
}

@(private = "file")
color_channel :: proc(c: ^dagda.Color, f: dagda.Color_Picker_Field) -> ^u8 {
	#partial switch f {
	case .R: return &c.r
	case .G: return &c.g
	case .B: return &c.b
	case .A: return &c.a
	}
	return nil
}

@(private = "file")
color_load_hex :: proc(h: ^Host, e: ^dagda.Color_Picker_Entry) {
	buf: [9]u8
	s := dagda.color_hex(buf[:], h.color_popup.draft, e.alpha)
	h.color_popup.hex_len = copy(h.color_popup.hex[:], s[1:])
}

@(private = "file")
color_set_draft :: proc(h: ^Host, e: ^dagda.Color_Picker_Entry, c: dagda.Color, reload_hex := true) {
	h.color_popup.draft = c
	if !e.alpha {
		h.color_popup.draft.a = 255
	}
	if reload_hex {
		color_load_hex(h, e)
	}
	color_picker_sync_entries(h)
	h.needs_redraw = true
}

@(private = "package")
color_picker_dispatch :: proc(h: ^Host, ev: Color_Event, origin: Action_Origin) -> Color_Result {
	if h.app.on_color == nil {
		return .Refused
	}
	prev := dispatch_action_origin
	dispatch_action_origin = origin
	defer dispatch_action_origin = prev
	scope := focus_restore_enter(true)
	result := h.app.on_color(h.app.user_data, ev)
	focus_restore_leave(scope, true)
	return result
}

// color_preview reports the colour the person is looking at when it changed
// since the last preview: the draft in the More colours view, the highlighted
// swatch in the palette, or nil (the committed value) otherwise.
@(private = "file")
color_preview_target :: proc(h: ^Host, e: ^dagda.Color_Picker_Entry) -> (want: Maybe(dagda.Color)) {
	if h.color_popup.custom {
		return h.color_popup.draft
	} else if h.popup.has_highlighted && h.popup.highlighted < len(e.swatches) {
		return e.swatches[h.popup.highlighted].color
	}
	return nil
}

@(private = "file")
color_preview :: proc(h: ^Host, e: ^dagda.Color_Picker_Entry) -> (needs_rebuild: bool) {
	want := color_preview_target(h, e)
	if want == h.color_popup.last_preview {
		return false
	}
	h.color_popup.last_preview = want
	_ = color_picker_dispatch(h, {picker_id = e.id, kind = .Preview, color = want}, .Local)
	return true
}

@(private = "file")
color_set_highlight :: proc(h: ^Host, e: ^dagda.Color_Picker_Entry, index: int) {
	if !e.disabled && index >= 0 && index < color_item_count(e) {
		h.popup.highlighted = index
		h.popup.has_highlighted = true
		if index < len(e.swatches) {
			h.color_popup.highlight = .Swatch
			h.popup.highlighted_id = e.swatches[index].info.id
		} else {
			h.color_popup.highlight = .More
			h.popup.highlighted_id = 0
		}
	} else {
		h.popup.highlighted = -1
		h.popup.has_highlighted = false
		h.popup.highlighted_id = 0
		h.color_popup.highlight = .None
	}
	h.needs_redraw = true
}

// color_picker_open opens the palette with the highlight on the swatch equal
// to the current value, if any. Focus and the text session are untouched.
@(private = "file")
color_picker_open :: proc(h: ^Host, e: ^dagda.Color_Picker_Entry) {
	if e.disabled {
		return
	}
	_ = menu_close(h)
	h.popup = {kind = .Color, owner_id = e.id, highlighted = -1}
	overlay_fade_open(h, &h.overlay_motion.dropdown)
	h.color_popup = {typed = -1}
	start := 0
	if v, ok := e.value.?; ok {
		h.color_popup.draft = v
		for s, i in e.swatches {
			if s.color == v {
				start = i
				break
			}
		}
	} else {
		h.color_popup.draft = {0, 0, 0, 255}
	}
	if len(e.swatches) == 0 {
		start = color_item_count(e) - 1
	}
	color_set_highlight(h, e, start)
	// Opening previews nothing: the initial highlight counts as shown, so the
	// first preview is sent when the person moves.
	h.color_popup.last_preview = color_preview_target(h, e)
	color_load_hex(h, e)
	color_picker_sync_entries(h)
	host_sync_driver_frame(h)
}

@(private = "file")
color_enter_custom :: proc(h: ^Host, e: ^dagda.Color_Picker_Entry) -> (needs_rebuild: bool) {
	if e.kind != .Full {
		return false
	}
	if h.popup.has_highlighted && h.popup.highlighted < len(e.swatches) {
		h.color_popup.draft = e.swatches[h.popup.highlighted].color
	}
	h.color_popup.custom = true
	h.color_popup.field = .Hex
	h.color_popup.typed = -1
	color_set_draft(h, e, h.color_popup.draft)
	color_set_highlight(h, e, -1)
	// The fields take typed text; start SDL text input when no text field
	// already has it running.
	if !h.text_edit.focused && h.ime_window != nil {
		h.color_popup.started_input = sdl.StartTextInput(h.ime_window)
	}
	host_sync_driver_frame(h)
	return color_preview(h, e)
}

@(private = "package")
color_picker_end_text_input :: proc(h: ^Host) {
	if h.color_popup.started_input && !h.text_edit.focused && h.ime_window != nil {
		_ = sdl.StopTextInput(h.ime_window)
	}
	h.color_popup.started_input = false
}

// color_picker_dismiss closes the picker without a commit and tells the app
// (.Cancel), which drops any preview.
@(private = "file")
color_picker_dismiss :: proc(h: ^Host, e: ^dagda.Color_Picker_Entry) -> (needs_rebuild: bool) {
	id := e.id
	_ = control_popup_close(h)
	_ = color_picker_dispatch(h, {picker_id = id, kind = .Cancel}, .Local)
	return true
}

@(private = "file")
color_commit :: proc(h: ^Host, e: ^dagda.Color_Picker_Entry, c: dagda.Color, swatch: Maybe(dagda.Object_Id)) -> (needs_rebuild: bool) {
	if color_picker_dispatch(h, {picker_id = e.id, kind = .Commit, color = c, swatch_id = swatch}, .Local) == .Accepted {
		_ = control_popup_close(h)
	}
	return true
}

@(private = "file")
color_commit_custom :: proc(h: ^Host, e: ^dagda.Color_Picker_Entry) -> (needs_rebuild: bool) {
	if h.color_popup.field == .Cancel {
		return color_picker_dismiss(h, e)
	}
	if h.color_popup.field == .Hex {
		c, ok := dagda.color_parse_hex(string(h.color_popup.hex[:h.color_popup.hex_len]))
		if !ok {
			return false
		}
		color_set_draft(h, e, c, false)
	}
	return color_commit(h, e, h.color_popup.draft, nil)
}

// color_picker_driver_choose is the driver path: invoking a swatch commits its
// colour with origin .Driver. The person's popup is not opened, closed or
// changed, and focus does not move.
@(private = "package")
color_picker_driver_choose :: proc(h: ^Host, swatch_id: dagda.Object_Id) -> (handled: bool, accepted: bool) {
	for &e in h.color_entries {
		for s in e.swatches {
			if s.info.id == swatch_id {
				if e.disabled {
					return true, false
				}
				return true, color_picker_dispatch(h, {picker_id = e.id, kind = .Commit, color = s.color, swatch_id = swatch_id}, .Driver) == .Accepted
			}
		}
	}
	return false, false
}

// color_picker_reconcile runs after each rebuild. The popup closes, without a
// callback, if its control left the frame, lost its picker or became
// disabled; the palette highlight follows its swatch ID.
@(private = "package")
color_picker_reconcile :: proc(h: ^Host) {
	if h.popup.kind != .Color {
		return
	}
	e, ok := color_picker_find(h, h.popup.owner_id)
	if !ok || e.disabled || (h.color_popup.custom && e.kind != .Full) {
		// Closed by the app's rebuild, not the person: the open still ends
		// with one .Cancel (delivered after this rebuild, see
		// color_picker_flush_cancel) so a live preview is always dropped.
		id := h.popup.owner_id
		swallow := h.popup.swallow_up
		_ = control_popup_close(h)
		h.popup.swallow_up = swallow
		h.color_pending_cancel = id
		return
	}
	if !h.color_popup.custom {
		switch h.color_popup.highlight {
		case .Swatch:
			index := -1
			for s, i in e.swatches {
				if s.info.id == h.popup.highlighted_id {
					index = i
					break
				}
			}
			color_set_highlight(h, e, index)
		case .More:
			color_set_highlight(h, e, e.kind == .Full ? len(e.swatches) : -1)
		case .None:
			color_set_highlight(h, e, -1)
		}
	}
	if h.color_popup.field == .A && !e.alpha {
		h.color_popup.field = .Hex
	}
	color_picker_sync_entries(h)
}

@(private = "file")
color_key_owner :: proc(h: ^Host) -> (^dagda.Color_Picker_Entry, bool) {
	if h.text_edit.focused || !h.focus.has_focus {
		return nil, false
	}
	return color_picker_find(h, h.focus.focused_id)
}

@(private = "file")
color_step_field :: proc(h: ^Host, e: ^dagda.Color_Picker_Entry, delta: int) {
	fields := color_fields(e)
	at := 0
	for f, i in fields {
		if f == h.color_popup.field {
			at = i
		}
	}
	h.color_popup.field = fields[(at + delta + len(fields)) % len(fields)]
	h.color_popup.typed = -1
	color_load_hex(h, e)
	color_picker_sync_entries(h)
	h.needs_redraw = true
}

@(private = "file")
color_adjust :: proc(h: ^Host, e: ^dagda.Color_Picker_Entry, set: Maybe(int), delta: int) -> (needs_rebuild: bool) {
	c := h.color_popup.draft
	ch := color_channel(&c, h.color_popup.field)
	if ch == nil {
		return false
	}
	v := int(ch^) + delta
	if s, ok := set.?; ok {
		v = s
	}
	ch^ = u8(clamp(v, 0, 255))
	color_set_draft(h, e, c)
	return color_preview(h, e)
}

// color_picker_handle_key_event:
//
// Closed: a keyboard-focused picker control opens on Space, Enter, Alt+Down
// or F4.
//
// Palette: arrows move over the swatch grid (Down from the last row reaches
// More colours), Home/End go to the first/last swatch, Enter or Space chooses
// the highlighted swatch or opens More colours, and Escape, Tab, Alt+Up and F4
// cancel. Moving the highlight previews the swatch.
//
// More colours: Tab/Shift+Tab or Up/Down move between Hex, R, G, B, (A), OK
// and Cancel; on a channel, Left/Right change it by 1 (Shift: 16),
// PageUp/PageDown by 16, Home/End to 0/255, and typed digits set it; on Hex,
// typed hex digits replace the colour once they form #RGB, #RRGGBB or
// #RRGGBBAA; Backspace deletes. Enter commits the draft (on Cancel it
// cancels); Escape cancels. Each change previews the draft.
//
// An active composition takes precedence over all of these.
@(private = "package")
color_picker_handle_key_event :: proc(h: ^Host, ev: ^sdl.Event) -> (consumed: bool, needs_rebuild: bool) {
	if ev.type == .WINDOW_FOCUS_LOST {
		if e, open := color_open_entry(h); open {
			return false, color_picker_dismiss(h, e)
		}
		return false, false
	}
	if ev.type != .KEY_DOWN && ev.type != .KEY_UP {
		return false, false
	}
	if menu_is_composing(h) {
		return false, false
	}
	key := ev.key.key
	mod := ev.key.mod
	alt := (mod & sdl.KMOD_ALT) != {}
	shift := (mod & sdl.KMOD_SHIFT) != {}
	plain := (mod & (sdl.KMOD_ALT | sdl.KMOD_CTRL | sdl.KMOD_GUI | sdl.KMOD_SHIFT)) == {}

	e, open := color_open_entry(h)
	if !open {
		if ev.type != .KEY_DOWN || ev.key.repeat {
			return false, false
		}
		owner, ok := color_key_owner(h)
		if !ok || owner.disabled {
			return false, false
		}
		opens := (key == sdl.K_DOWN && alt && (mod & (sdl.KMOD_CTRL | sdl.KMOD_GUI)) == {}) ||
		         (plain && (key == sdl.K_F4 || key == sdl.K_SPACE || key == sdl.K_RETURN || key == sdl.K_KP_ENTER))
		if !opens {
			return false, false
		}
		_ = focus_cancel_pending_space(&h.focus)
		color_picker_open(h, owner)
		return true, false
	}
	if ev.type != .KEY_DOWN {
		return true, false
	}

	switch key {
	case sdl.K_ESCAPE, sdl.K_F4:
		return true, color_picker_dismiss(h, e)
	}
	if (key == sdl.K_UP || key == sdl.K_DOWN) && alt {
		return true, color_picker_dismiss(h, e)
	}

	if !h.color_popup.custom {
		n := color_item_count(e)
		cols := color_cols(e)
		cur := h.popup.has_highlighted ? h.popup.highlighted : -1
		next := cur
		switch key {
		case sdl.K_TAB:
			return true, color_picker_dismiss(h, e)
		case sdl.K_LEFT:
			next = cur <= 0 ? 0 : cur - 1
		case sdl.K_RIGHT:
			next = min(cur + 1, n - 1)
		case sdl.K_UP:
			if cur == len(e.swatches) {
				next = max(len(e.swatches) - 1, 0)
			} else if cur >= cols {
				next = cur - cols
			}
		case sdl.K_DOWN:
			if cur < 0 {
				next = 0
			} else if cur + cols < len(e.swatches) {
				next = cur + cols
			} else if e.kind == .Full {
				next = len(e.swatches)
			}
		case sdl.K_HOME:
			next = 0
		case sdl.K_END:
			next = max(len(e.swatches) - 1, 0)
		case sdl.K_RETURN, sdl.K_KP_ENTER, sdl.K_SPACE:
			if ev.key.repeat || !h.popup.has_highlighted {
				return true, false
			}
			if h.popup.highlighted == len(e.swatches) {
				return true, color_enter_custom(h, e)
			}
			s := e.swatches[h.popup.highlighted]
			return true, color_commit(h, e, s.color, s.info.id)
		case:
			return true, false
		}
		if next != cur {
			color_set_highlight(h, e, next)
			return true, color_preview(h, e)
		}
		return true, false
	}

	// More colours.
	f := h.color_popup.field
	channel := f == .R || f == .G || f == .B || f == .A
	switch key {
	case sdl.K_TAB:
		color_step_field(h, e, shift ? -1 : 1)
	case sdl.K_UP:
		color_step_field(h, e, -1)
	case sdl.K_DOWN:
		color_step_field(h, e, 1)
	case sdl.K_LEFT, sdl.K_RIGHT:
		if channel {
			step := shift ? 16 : 1
			h.color_popup.typed = -1
			return true, color_adjust(h, e, nil, key == sdl.K_RIGHT ? step : -step)
		}
	case sdl.K_PAGEUP, sdl.K_PAGEDOWN:
		if channel {
			h.color_popup.typed = -1
			return true, color_adjust(h, e, nil, key == sdl.K_PAGEUP ? 16 : -16)
		}
	case sdl.K_HOME, sdl.K_END:
		if channel {
			h.color_popup.typed = -1
			return true, color_adjust(h, e, key == sdl.K_HOME ? 0 : 255, 0)
		}
	case sdl.K_BACKSPACE:
		if f == .Hex && h.color_popup.hex_len > 0 {
			h.color_popup.hex_len -= 1
			h.needs_redraw = true
		} else if channel && h.color_popup.typed > 0 {
			h.color_popup.typed /= 10
			return true, color_adjust(h, e, h.color_popup.typed, 0)
		}
	case sdl.K_RETURN, sdl.K_KP_ENTER, sdl.K_SPACE:
		if ev.key.repeat {
			return true, false
		}
		if key == sdl.K_SPACE && f != .OK && f != .Cancel {
			return true, false
		}
		return true, color_commit_custom(h, e)
	}
	return true, false
}

// color_picker_text_event: while the picker is open, typed text goes to its
// focused hex or channel field (ASCII digits only) and never reaches a text
// field; composition events still reach a composing field.
@(private = "package")
color_picker_text_event :: proc(h: ^Host, ev: ^sdl.Event) -> (allowed: bool, needs_rebuild: bool) {
	e, open := color_open_entry(h)
	if !open || menu_is_composing(h) || ev.type == .TEXT_EDITING {
		return true, false
	}
	if ev.type != .TEXT_INPUT || !h.color_popup.custom {
		return false, false
	}
	text := string(ev.text.text)
	f := h.color_popup.field
	changed := false
	for i in 0 ..< len(text) {
		b := text[i]
		switch f {
		case .Hex:
			hexd := (b >= '0' && b <= '9') || (b >= 'a' && b <= 'f') || (b >= 'A' && b <= 'F')
			limit := e.alpha ? 8 : 6
			if hexd && h.color_popup.hex_len < limit {
				h.color_popup.hex[h.color_popup.hex_len] = b
				h.color_popup.hex_len += 1
				changed = true
			}
		case .R, .G, .B, .A:
			if b >= '0' && b <= '9' {
				t := max(h.color_popup.typed, 0) * 10 + int(b - '0')
				if h.color_popup.typed < 0 || t > 255 {
					t = int(b - '0')
				}
				h.color_popup.typed = t
				changed = true
			}
		case .OK, .Cancel:
		}
	}
	if !changed {
		return false, false
	}
	h.needs_redraw = true
	if f == .Hex {
		hex := string(h.color_popup.hex[:h.color_popup.hex_len])
		n := len(hex)
		if c, ok := dagda.color_parse_hex(hex); ok && (n == 6 || n == 8 || n == 3) {
			color_set_draft(h, e, c, false)
			return false, color_preview(h, e)
		}
		return false, false
	}
	return false, color_adjust(h, e, h.color_popup.typed, 0)
}

@(private = "file")
color_slider_value :: proc(box: dagda.Rect, x: f32) -> int {
	if box.width <= 0 {
		return 0
	}
	return int(math.round(clamp((x - box.x) / box.width, 0, 1) * 255))
}

// color_picker_handle_mouse_event: while open the picker owns the pointer.
// In the palette, hovering previews a swatch, a press chooses it (or opens
// More colours); in More colours a press focuses a field, a press or drag on
// a channel track sets it, and OK/Cancel commit or cancel. A press on the
// control or outside the popup cancels. While closed, a primary press on an
// enabled picker control opens it and focuses the control (unless
// App.keep_text_focus_on_press keeps a focused text field).
@(private = "package")
color_picker_handle_mouse_event :: proc(h: ^Host, ev: ^sdl.Event) -> (consumed: bool, needs_rebuild: bool) {
	e, open := color_open_entry(h)
	#partial switch ev.type {
	case .MOUSE_MOTION:
		if !open {
			return false, false
		}
		p := dagda.Point{ev.motion.x, ev.motion.y}
		popup := color_popup_rect(h)
		if h.color_popup.custom {
			if h.color_popup.dragging {
				box := color_field_box(color_field_row(e, popup, h.color_popup.field))
				return true, color_adjust(h, e, color_slider_value(box, p.x), 0)
			}
			return true, false
		}
		for i in 0 ..< color_item_count(e) {
			if dagda.contains(color_item_rect(h, e, popup, i), p) && i != h.popup.highlighted {
				color_set_highlight(h, e, i)
				return true, color_preview(h, e)
			}
		}
		return true, false

	case .MOUSE_BUTTON_DOWN:
		p := dagda.Point{ev.button.x, ev.button.y}
		if open {
			h.popup.swallow_up = true
			popup := color_popup_rect(h)
			if !dagda.contains(popup, p) || ev.button.button != sdl.BUTTON_LEFT {
				rebuild := color_picker_dismiss(h, e)
				h.popup.swallow_up = true
				return true, rebuild
			}
			if !h.color_popup.custom {
				for i in 0 ..< color_item_count(e) {
					if dagda.contains(color_item_rect(h, e, popup, i), p) {
						if i == len(e.swatches) {
							return true, color_enter_custom(h, e)
						}
						s := e.swatches[i]
						rebuild := color_commit(h, e, s.color, s.info.id)
						h.popup.swallow_up = true
						return true, rebuild
					}
				}
				return true, false
			}
			for f in color_fields(e) {
				row := color_field_row(e, popup, f)
				if !dagda.contains(row, p) {
					continue
				}
				h.color_popup.field = f
				h.color_popup.typed = -1
				color_load_hex(h, e)
				color_picker_sync_entries(h)
				h.needs_redraw = true
				switch f {
				case .OK, .Cancel:
					rebuild := color_commit_custom(h, e)
					h.popup.swallow_up = true
					return true, rebuild
				case .R, .G, .B, .A:
					box := color_field_box(row)
					if dagda.contains(box, p) {
						h.color_popup.dragging = true
						return true, color_adjust(h, e, color_slider_value(box, p.x), 0)
					}
				case .Hex:
				}
				return true, false
			}
			return true, false
		}
		if ev.button.button != sdl.BUTTON_LEFT {
			return false, false
		}
		id, hit := dagda.hit_test(h.frame, p)
		if !hit {
			return false, false
		}
		owner, ok := color_picker_find(h, id)
		if !ok || owner.disabled {
			return false, false
		}
		control_focus_on_press(h, owner.id, false, p)
		color_picker_open(h, owner)
		h.popup.swallow_up = true
		return true, false

	case .MOUSE_BUTTON_UP:
		h.color_popup.dragging = false
		if h.popup.swallow_up {
			h.popup.swallow_up = false
			return true, false
		}
		return open, false
	}
	return false, false
}

COLOR_SWATCH_BORDER :: sdl.Color{92, 108, 138, 255}
COLOR_SWATCH_SELECTED :: sdl.Color{146, 224, 255, 255}
COLOR_SWATCH_HIGHLIGHT :: sdl.Color{255, 255, 255, 255}
COLOR_FIELD_FOCUS :: sdl.Color{255, 206, 84, 255}
COLOR_FIELD_BG :: sdl.Color{20, 24, 33, 255}

@(private = "file")
fill :: proc(r: ^sdl.Renderer, rect: dagda.Rect, c: sdl.Color, sx, sy: f32) {
	px := scale_frect({rect.x, rect.y, rect.width, rect.height}, sx, sy)
	sdl.SetRenderDrawColor(r, c.r, c.g, c.b, c.a)
	fill_rect_snapped(r, px)
}

// border_outline is outline for a chrome border colour (popup_border,
// swatch_border, or the field focus in its place): alpha 0 draws nothing.
@(private = "file")
border_outline :: proc(r: ^sdl.Renderer, rect: dagda.Rect, c: sdl.Color, sx, sy: f32) {
	if chrome_border_drawn(c) {
		outline(r, rect, c, sx, sy)
	}
}

@(private = "file")
outline :: proc(r: ^sdl.Renderer, rect: dagda.Rect, c: sdl.Color, sx, sy: f32) {
	px := scale_frect({rect.x, rect.y, rect.width, rect.height}, sx, sy)
	sdl.SetRenderDrawColor(r, c.r, c.g, c.b, c.a)
	stroke_rect_snapped(r, px)
}

// color_fill_checked paints c over a light/dark checkerboard so alpha shows.
@(private = "file")
color_fill_checked :: proc(r: ^sdl.Renderer, rect: dagda.Rect, c: dagda.Color, sx, sy: f32) {
	if c.a < 255 {
		cell := f32(5)
		for y := f32(0); y < rect.height; y += cell {
			for x := f32(0); x < rect.width; x += cell {
				odd := (int(x / cell) + int(y / cell)) % 2 == 1
				fill(r, {rect.x + x, rect.y + y, min(cell, rect.width - x), min(cell, rect.height - y)}, odd ? sdl.Color{200, 200, 200, 255} : sdl.Color{250, 250, 250, 255}, sx, sy)
			}
		}
		_ = sdl.SetRenderDrawBlendMode(r, {.BLEND})
		defer _ = sdl.SetRenderDrawBlendMode(r, {})
		fill(r, rect, {c.r, c.g, c.b, c.a}, sx, sy)
		return
	}
	fill(r, rect, {c.r, c.g, c.b, 255}, sx, sy)
}

// color_picker_draw_value paints the current colour as a bar along the
// bottom of a picker control (an outline only when there is no value).
@(private = "package")
color_picker_draw_value :: proc(h: ^Host, rect: sdl.FRect, e: dagda.Color_Picker_Entry, scale_x, scale_y: f32, opacity: f32 = 1) {
	bar := dagda.Rect{rect.x + 6, rect.y + rect.h - 9, max(rect.w - 12 - DROPDOWN_CHEVRON_W, 4), 5}
	if v, ok := e.value.?; ok {
		scaled := transition_scale_color_alpha(v, opacity)
		color_fill_checked(h.renderer, bar, scaled, scale_x, scale_y)
	} else {
		outline(h.renderer, bar, transition_scale_sdl_alpha(host_chrome(h).no_value, opacity), scale_x, scale_y)
	}
}

@(private = "package")
color_picker_draw_popup :: proc(h: ^Host, scale_x, scale_y: f32) {
	e, ok := color_open_entry(h)
	if !ok {
		return
	}
	popup := color_popup_rect(h)
	if popup.width <= 0 || popup.height <= 0 {
		return
	}
	r := h.renderer
	win_clip := menu_window_clip_px(h, scale_x, scale_y)
	popup_clip := chrome_rect_px_clip(popup, scale_x, scale_y, win_clip)
	popup_bb := chrome_surface_prepare_blur(h, .Popup, .Color_Picker, 0, popup, scale_x, scale_y, popup_clip) // #443
	popup_shadow_draw(h, popup, win_clip, scale_x, scale_y, .Color_Picker) // #310
	sdl.SetRenderClipRect(r, &win_clip)
	defer host_reset_clip(h)
	ch := host_chrome(h)
	popup_surface := chrome_surface_fill(h, .Popup, .Color_Picker, 0, popup, scale_x, scale_y, popup_clip, popup_bb) // #313
	if !popup_surface {
		fill(r, popup, ch.popup, scale_x, scale_y)
	}

	if !h.color_popup.custom {
		value, has_value := e.value.?
		for s, i in e.swatches {
			rect := color_item_rect(h, e, popup, i)
			color_fill_checked(r, rect, s.color, scale_x, scale_y)
			border_outline(r, rect, ch.swatch_border, scale_x, scale_y)
			if has_value && value == s.color {
				outline(r, {rect.x - 2, rect.y - 2, rect.width + 4, rect.height + 4}, ch.swatch_selected, scale_x, scale_y)
			}
			if h.popup.has_highlighted && h.popup.highlighted == i {
				outline(r, {rect.x - 1, rect.y - 1, rect.width + 2, rect.height + 2}, ch.swatch_highlight, scale_x, scale_y)
				outline(r, {rect.x - 3, rect.y - 3, rect.width + 6, rect.height + 6}, ch.swatch_highlight, scale_x, scale_y)
			}
		}
		if e.kind == .Full {
			more := color_item_rect(h, e, popup, len(e.swatches))
			more_hi := h.popup.has_highlighted && h.popup.highlighted == len(e.swatches)
			more_surface := false
			if more_hi {
				more_surface = chrome_surface_fill(h, .Highlight, .Color_Row, 0, more, scale_x, scale_y, chrome_rect_px_clip(popup, scale_x, scale_y, win_clip)) // #313
				if !more_surface {
					fill(r, more, ch.highlight, scale_x, scale_y)
				}
			}
			more_x := more.x + CONTROL_POPUP_PAD_X - 4
			more_y := optical_text_y(&h.font, more, CONTROL_POPUP_FONT_PX, scale_y = scale_y)
			more_col := more_hi ? ch.highlight_text : ch.text
			if more_surface || (!more_hi && popup_surface) {
				chrome_note_text(h, more_hi ? .Highlight : .Popup, "color.more", 0, "More colours...", more_hi ? more : popup,
					chrome_text_rect(h, "More colours...", more_x, more_y, more.width, CONTROL_POPUP_FONT_PX), CONTROL_POPUP_FONT_PX, more_col)
			}
			_ = font_draw_text(&h.font, r, "More colours...", more_x, more_y, CONTROL_POPUP_FONT_PX, more_col, scale_x, scale_y, device_baseline = true)
		}
	} else {
		// Preview: the committed value (left) beside the draft (right).
		strip := dagda.Rect{popup.x + COLOR_PAD, popup.y + COLOR_PAD, popup.width - 2 * COLOR_PAD, COLOR_PREVIEW_H}
		half := strip.width * 0.5
		if v, has := e.value.?; has {
			color_fill_checked(r, {strip.x, strip.y, half, strip.height}, v, scale_x, scale_y)
		}
		color_fill_checked(r, {strip.x + half, strip.y, strip.width - half, strip.height}, h.color_popup.draft, scale_x, scale_y)
		border_outline(r, strip, ch.swatch_border, scale_x, scale_y)

		labels := [dagda.Color_Picker_Field]string{.Hex = "Hex", .R = "R", .G = "G", .B = "B", .A = "A", .OK = "OK", .Cancel = "Cancel"}
		tints := #partial [dagda.Color_Picker_Field]sdl.Color{.R = {220, 80, 80, 255}, .G = {80, 200, 110, 255}, .B = {90, 140, 240, 255}, .A = {200, 200, 200, 255}}
		for f in color_fields(e) {
			row := color_field_row(e, popup, f)
			focused := h.color_popup.field == f
			ty := optical_text_y(&h.font, row, CONTROL_POPUP_FONT_PX, scale_y = scale_y)
			switch f {
			case .OK, .Cancel:
				fill(r, row, focused ? ch.highlight : ch.control_hover, scale_x, scale_y)
				tw := font_measure_width(&h.font, labels[f], CONTROL_POPUP_FONT_PX)
				_ = font_draw_text(&h.font, r, labels[f], row.x + (row.width - tw) * 0.5, ty, CONTROL_POPUP_FONT_PX, focused ? ch.highlight_text : ch.text, scale_x, scale_y, device_baseline = true)
			case .Hex, .R, .G, .B, .A:
				_ = font_draw_text(&h.font, r, labels[f], row.x, ty, CONTROL_POPUP_FONT_PX, ch.text, scale_x, scale_y, device_baseline = true)
				box := color_field_box(row)
				fill(r, box, ch.field_bg, scale_x, scale_y)
				if f == .Hex {
					buf: [9]u8
					buf[0] = '#'
					n := copy(buf[1:], h.color_popup.hex[:h.color_popup.hex_len])
					_ = font_draw_text(&h.font, r, string(buf[:n + 1]), box.x + 6, ty, CONTROL_POPUP_FONT_PX, ch.text, scale_x, scale_y, device_baseline = true)
				} else {
					d := h.color_popup.draft
					v := color_channel(&d, f)^
					fill(r, {box.x, box.y, box.width * f32(v) / 255, box.height}, tints[f], scale_x, scale_y)
					digits: [3]u8
					n := 0
					for x := int(v); ; x /= 10 {
						digits[2 - n] = u8('0' + x % 10)
						n += 1
						if x < 10 { break }
					}
					_ = font_draw_text(&h.font, r, string(digits[3 - n:]), box.x + box.width + 8, ty, CONTROL_POPUP_FONT_PX, ch.text, scale_x, scale_y, device_baseline = true)
				}
				border_outline(r, box, focused ? ch.field_focus : ch.swatch_border, scale_x, scale_y)
			}
		}
	}
	border_outline(r, popup, ch.popup_border, scale_x, scale_y)
}
