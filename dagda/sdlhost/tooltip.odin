package sdlhost

import "core:c"
import "core:math"
import "core:strconv"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Tooltips (issue #104). The app lists optional hint text per element in
// App.tooltips (see dagda.Tooltip). The host shows a tooltip after the pointer
// rests on the element, or after the element takes keyboard focus, for
// tooltip_delay_ms. Moving straight to another tooltip control while one is
// shown (or within TOOLTIP_WARM_MS of it hiding) switches immediately.
//
// A tooltip is paint only: it never takes focus, is never hit-tested, and so
// never intercepts a click, changes the text selection, or touches an IME
// composition. A press, a non-modifier key, the window losing focus, or an
// open menu hides it; it stays hidden for that element until the pointer or
// focus moves to a different one. Escape hides a shown tooltip and is
// consumed, unless a composition is active, in which case it reaches the IME.
//
// The chord comes from the command's active binding in App.menu_shortcuts,
// through the same resolver and labels as menu rows (menu_item_shortcut_label),
// so a changed, removed, or conflicting binding updates the tooltip on the
// next rebuild. A tooltip without a command on an element that
// App.action_controls maps to a named action shows that action's binding
// for the current focus (#178).

TOOLTIP_DEFAULT_DELAY_MS :: u64(500)
TOOLTIP_WARM_MS :: u64(300)
TOOLTIP_PAD_X :: f32(8)
TOOLTIP_PAD_Y :: f32(5)
TOOLTIP_GAP :: f32(16) // between the text and the chord
TOOLTIP_OFFSET :: f32(6) // from the control's edge
TOOLTIP_MARGIN :: f32(4) // from the window's edge
TOOLTIP_BG :: sdl.Color{44, 50, 64, 255}
TOOLTIP_BORDER :: sdl.Color{132, 146, 176, 255}

// Tooltip_Metrics sizes tooltips for the app's Chrome_Font (#307).
@(private = "package")
Tooltip_Metrics :: struct {
	font_px, pad_x, pad_y, gap: f32,
	face: Run_Face,
}

@(private = "package")
tooltip_metrics :: proc(h: ^Host) -> Tooltip_Metrics {
	px := chrome_font_px(h)
	k := px / MENU_FONT_PX
	return {
		font_px = px,
		pad_x   = chrome_metric(TOOLTIP_PAD_X, k),
		pad_y   = chrome_metric(TOOLTIP_PAD_Y, k),
		gap     = chrome_metric(TOOLTIP_GAP, k),
		face    = chrome_font_face(h),
	}
}

// Tooltip_Modality is the input the person used last. Pointer motion selects
// .Pointer; a key press selects .Keyboard, so Tabbing to a control reveals its
// tooltip even while the pointer rests on another one.
Tooltip_Modality :: enum u8 {
	Pointer,
	Keyboard,
}

Tooltip_State :: struct {
	delay_ms:       u64,
	modality:       Tooltip_Modality,
	has_target:     bool,
	target_id:      dagda.Object_Id,
	since_ms:       u64,
	visible:        bool,
	warm_until_ms:  u64,
	has_suppressed: bool,
	suppressed_id:  dagda.Object_Id,
	unfocused:      bool,
}

// tooltip_init reads DAGDA_TOOLTIP_DELAY_MS (milliseconds; tests use it to
// make appearance immediate or deliberately slow).
tooltip_init :: proc() -> Tooltip_State {
	t := Tooltip_State{delay_ms = TOOLTIP_DEFAULT_DELAY_MS}
	if v := string(sdl.GetEnvironmentVariable(sdl.GetEnvironment(), "DAGDA_TOOLTIP_DELAY_MS")); len(v) > 0 {
		if ms, ok := strconv.parse_u64(v); ok {
			t.delay_ms = ms
		}
	}
	return t
}

// host_resolve_tooltips rebuilds the frame's tooltip table from App.tooltips:
// entries with text whose ID is in this frame (not host chrome), first entry
// wins for a repeated ID, chord from the command's current binding. The shown
// state carries over by ID.
@(private = "package")
host_resolve_tooltips :: proc(h: ^Host) -> bool {
	clear(&h.tooltips)
	h.frame.tooltips = nil
	outer: for t in h.app.tooltips {
		if len(t.text) == 0 {
			continue
		}
		for seen in h.tooltips {
			if seen.id == t.id {
				continue outer
			}
		}
		el, found := dagda.find(h.frame, t.id)
		if !found || el.window_overlay {
			continue
		}
		shortcut := ""
		if cmd, has := t.command.?; has {
			shortcut = menu_item_shortcut_label(h, cmd)
		} else {
			// An element mapped to a named action shows its binding (#178).
			shortcut = keymap_control_label(h, t.id)
		}
		if _, err := append(&h.tooltips, dagda.Tooltip_Entry{id = t.id, text = t.text, shortcut = shortcut}); err != nil {
			clear(&h.tooltips)
			return false
		}
	}
	h.frame.tooltips = h.tooltips[:]
	// A rebuild can move the target away from a stationary pointer, remove
	// it, or change focus: drop a target that is no longer the desired one
	// before laying anything out against the new frame.
	if t := &h.tooltip; t.has_target {
		if id, ok := tooltip_desired(h); !ok || id != t.target_id {
			t.has_target, t.visible = false, false
		}
	}
	tooltip_sync_entries(h)
	return true
}

// tooltip_desired is the element whose tooltip should be pending or shown,
// when nothing (an open menu, a press, a drag or pointer capture, an
// unfocused window) rules tooltips out. After a key press it is the
// keyboard-focused element; after pointer motion it is the element under the
// pointer in the current frame (hit-tested at the pointer's last window
// point, so a rebuild that moves a control away from a stationary pointer
// takes its tooltip with it).
@(private = "package")
tooltip_desired :: proc(h: ^Host) -> (id: dagda.Object_Id, ok: bool) {
	t := &h.tooltip
	if len(h.tooltips) == 0 || t.unfocused || menu_is_open(&h.menu) || control_popup_is_open(h) || h.has_pressed || h.text_edit.dragging || h.pointer.active {
		return 0, false
	}
	switch t.modality {
	case .Keyboard:
		if h.focus.has_focus {
			if _, has := dagda.tooltip_of(h.frame, h.focus.focused_id); has {
				return h.focus.focused_id, true
			}
		}
	case .Pointer:
		if h.hover.has_point && !h.hover.outside && !hover_over_menu(h, h.hover.point) {
			if hit, found := dagda.hit_test(h.frame, h.hover.point); found {
				if _, has := dagda.tooltip_of(h.frame, hit); has {
					return hit, true
				}
			}
		}
	}
	return 0, false
}

// tooltip_update advances the tooltip state to now (monotonic milliseconds,
// supplied by the caller so tests can drive the clock). It returns true when
// what is painted changed.
@(private = "package")
tooltip_update :: proc(h: ^Host, now: u64) -> bool {
	t := &h.tooltip
	id, ok := tooltip_desired(h)
	if t.has_suppressed && (!ok || id != t.suppressed_id) {
		t.has_suppressed = false
	}
	if t.has_suppressed {
		ok = false
	}
	if !ok {
		if t.has_target {
			if t.visible {
				t.warm_until_ms = now + TOOLTIP_WARM_MS
			}
			t.has_target, t.visible = false, false
		}
	} else if !t.has_target || t.target_id != id {
		warm := t.visible || now < t.warm_until_ms
		t.has_target, t.target_id, t.since_ms = true, id, now
		t.visible = warm
	}
	if t.has_target && !t.visible && now >= t.since_ms && now - t.since_ms >= t.delay_ms {
		t.visible = true
	}
	return tooltip_sync_entries(h)
}

// tooltip_suppress hides the current tooltip (shown or pending) until the
// pointer or focus moves to another element.
@(private = "package")
tooltip_suppress :: proc(h: ^Host) -> bool {
	t := &h.tooltip
	if !t.has_target {
		return false
	}
	t.has_suppressed, t.suppressed_id = true, t.target_id
	t.has_target, t.visible, t.warm_until_ms = false, false, 0
	return tooltip_sync_entries(h)
}

// tooltip_observe_event applies the dismissal rules to one input event before
// it is dispatched. It returns consumed = true only for an Escape that
// dismissed a shown tooltip outside a composition.
@(private = "package")
tooltip_observe_event :: proc(h: ^Host, ev: ^sdl.Event) -> (consumed: bool) {
	#partial switch ev.type {
	case .WINDOW_FOCUS_LOST:
		h.tooltip.unfocused = true
		if tooltip_suppress(h) { h.needs_redraw = true }
	case .WINDOW_FOCUS_GAINED:
		h.tooltip.unfocused = false
	case .MOUSE_MOTION:
		h.tooltip.modality = .Pointer
	case .MOUSE_BUTTON_DOWN:
		h.tooltip.modality = .Pointer
		if tooltip_suppress(h) { h.needs_redraw = true }
	case .KEY_DOWN:
		switch ev.key.key {
		case sdl.K_LSHIFT, sdl.K_RSHIFT, sdl.K_LCTRL, sdl.K_RCTRL, sdl.K_LALT, sdl.K_RALT, sdl.K_LGUI, sdl.K_RGUI:
			return false
		}
		h.tooltip.modality = .Keyboard
		shown := h.tooltip.visible
		if tooltip_suppress(h) { h.needs_redraw = true }
		return shown && ev.key.key == sdl.K_ESCAPE && !dagda.is_composing(&h.text_edit.session) && !menu_is_open(&h.menu)
	}
	return false
}

// tooltip_wait_ms shortens the event wait to the pending tooltip's deadline.
@(private = "package")
tooltip_wait_ms :: proc(t: ^Tooltip_State, now: u64, maximum: c.int) -> c.int {
	if !t.has_target || t.visible {
		return maximum
	}
	// Saturating: neither a huge delay nor a clock that has not advanced can
	// overflow or go negative.
	elapsed := now >= t.since_ms ? now - t.since_ms : 0
	if elapsed >= t.delay_ms {
		return 0
	}
	// A negative maximum means "no other deadline" to SDL; keep a bound.
	limit := maximum < 0 ? u64(max(c.int)) : u64(maximum)
	return c.int(min(limit, t.delay_ms - elapsed))
}

// tooltip_sync_entries mirrors the state into the resolved table (read by
// painting, driver inspect, and adapters) and lays out the shown tooltip.
@(private = "package")
tooltip_sync_entries :: proc(h: ^Host) -> bool {
	t := &h.tooltip
	was_visible := false
	prev_bounds: dagda.Rect
	for e in h.tooltips {
		if e.visible && e.bounds.width > 0 && e.bounds.height > 0 {
			was_visible = true
			prev_bounds = e.bounds
			break
		}
	}
	now_visible := false
	for &e in h.tooltips {
		if t.has_target && t.visible && e.id == t.target_id {
			if _, found := dagda.find(h.frame, e.id); found {
				now_visible = true
				break
			}
		}
	}
	if was_visible && !now_visible && h.overlay_motion.enabled {
		overlay_fade_capture_exit(h, &h.overlay_motion.tooltip, prev_bounds, overlay_draw_tooltip_cb, 0)
	}
	changed := false
	for &e in h.tooltips {
		visible := t.has_target && t.visible && e.id == t.target_id
		bounds: dagda.Rect
		if visible {
			if el, found := dagda.find(h.frame, e.id); found {
				bounds = tooltip_layout(h, e, el.bounds)
			}
		}
		if visible != e.visible || bounds != e.bounds {
			e.visible, e.bounds = visible, bounds
			changed = true
		}
	}
	if !was_visible && now_visible {
		overlay_fade_open(h, &h.overlay_motion.tooltip)
	}
	return changed
}

// tooltip_layout places the tooltip below the control, centred on it, or
// above it when there is no room below, kept TOOLTIP_MARGIN inside the
// window (logical coordinates). A tooltip wider than the window is
// shortened: the chord is kept and the text ends in an ellipsis.
@(private = "package")
tooltip_layout :: proc(h: ^Host, e: dagda.Tooltip_Entry, anchor: dagda.Rect) -> dagda.Rect {
	vw, vh := max(h.viewport.width, 0), max(h.viewport.height, 0)
	tm := tooltip_metrics(h)
	tw := math.ceil(font_measure_width_face(&h.font, e.text, tm.font_px, tm.face))
	w := tm.pad_x * 2 + tw
	if len(e.shortcut) > 0 {
		w += tm.gap + math.ceil(font_measure_width_face(&h.font, e.shortcut, tm.font_px, tm.face))
	}
	ht := tm.font_px + tm.pad_y * 2
	w = min(w, max(vw - TOOLTIP_MARGIN * 2, 0))
	ht = min(ht, max(vh - TOOLTIP_MARGIN * 2, 0))
	x := anchor.x + anchor.width * 0.5 - w * 0.5
	x = max(min(x, vw - TOOLTIP_MARGIN - w), TOOLTIP_MARGIN)
	y := anchor.y + anchor.height + TOOLTIP_OFFSET
	if y + ht > vh - TOOLTIP_MARGIN {
		y = anchor.y - TOOLTIP_OFFSET - ht
	}
	y = max(min(y, vh - TOOLTIP_MARGIN - ht), TOOLTIP_MARGIN)
	// A window smaller than the margins: a zero-size tooltip at the margin.
	return {x = math.round(x), y = math.round(y), width = w, height = ht}
}

// tooltip_draw paints the shown tooltip over everything else, with default
// enter/exit fades when overlay motion is enabled (#438).
@(private = "package")
tooltip_draw :: proc(h: ^Host, scale_x, scale_y: f32) {
	slot := &h.overlay_motion.tooltip
	if bounds, ok := overlay_tooltip_visible_bounds(h); ok {
		if overlay_fade_draw_entering(h, slot, bounds, scale_x, scale_y, overlay_draw_tooltip_cb, 0) {
			return
		}
		tooltip_draw_direct(h, scale_x, scale_y)
	} else if slot.exiting && slot.alpha > 0.001 {
		overlay_fade_draw_exiting(h, slot)
	}
}

@(private = "package")
tooltip_draw_direct :: proc(h: ^Host, scale_x, scale_y: f32) {
	r := h.renderer
	tm := tooltip_metrics(h)
	for e, index in h.tooltips {
		if !e.visible {
			continue
		}
		b := e.bounds
		box := scale_frect({b.x, b.y, b.width, b.height}, scale_x, scale_y)
		clip := host_clip_rect(h, sdl.Rect{
			x = c.int(math.floor(box.x)), y = c.int(math.floor(box.y)),
			w = c.int(math.ceil(box.w)), h = c.int(math.ceil(box.h)),
		})
		tip_bb := chrome_surface_prepare_blur(h, .Popup, .Tooltip, index, b, scale_x, scale_y, clip) // #443
		popup_shadow_draw(h, b, menu_window_clip_px(h, scale_x, scale_y), scale_x, scale_y, .Tooltip) // #310
		if clip.w <= 0 || clip.h <= 0 {
			continue
		}
		sdl.SetRenderClipRect(r, &clip)
		// #313: a popup surface paints the tooltip in the chrome text and
		// border colours; without one it keeps its own fixed colours.
		text_col, shortcut_col, border_col := MENU_ITEM_ENABLED_TEXT, MENU_ITEM_SHORTCUT_TEXT, TOOLTIP_BORDER
		surfaced := chrome_surface_fill(h, .Popup, .Tooltip, index, b, scale_x, scale_y, clip, tip_bb)
		if surfaced {
			ch := host_chrome(h)
			text_col, shortcut_col, border_col = ch.text, ch.shortcut, ch.popup_border
		} else {
			sdl.SetRenderDrawColor(r, TOOLTIP_BG.r, TOOLTIP_BG.g, TOOLTIP_BG.b, TOOLTIP_BG.a)
			fill_rect_snapped(r, box)
		}
		ty := optical_text_y(&h.font, b, tm.font_px, tm.face, scale_y)
		tx := b.x + tm.pad_x
		right := b.x + b.width - tm.pad_x
		label_w := max(right - tx, 0)
		if len(e.shortcut) > 0 {
			sw := math.ceil(font_measure_width_face(&h.font, e.shortcut, tm.font_px, tm.face))
			sx := max(right - sw, tx)
			label_w = max(sx - tm.gap - tx, 0)
			menu_draw_fitted_label(&h.font, r, e.text, tx, ty, label_w, text_col, scale_x, scale_y, &clip, px = tm.font_px, face = tm.face)
			_ = font_draw_text_face(&h.font, r, e.shortcut, sx, ty, tm.font_px, tm.face, shortcut_col, scale_x, scale_y)
		} else {
			menu_draw_fitted_label(&h.font, r, e.text, tx, ty, label_w, text_col, scale_x, scale_y, &clip, px = tm.font_px, face = tm.face)
		}
		if surfaced {
			chrome_note_text(h, .Popup, "tooltip", e.id, e.text, b, chrome_text_rect(h, e.text, tx, ty, label_w, tm.font_px, tm.face), tm.font_px, text_col)
		}
		if chrome_border_drawn(border_col) {
			sdl.SetRenderDrawColor(r, border_col.r, border_col.g, border_col.b, border_col.a)
			stroke_rect_snapped(r, box)
		}
		host_reset_clip(h)
	}
}
