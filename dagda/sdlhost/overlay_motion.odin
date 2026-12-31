package sdlhost

import "core:c"
import "core:math"
import "core:mem"
import "core:os"
import "core:strings"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Default motion for built-in surfaces (menus, submenus, popovers, tooltips,
// dropdowns) and eased hover/press colour transitions on standard controls
// (#438).
//
// Built-in overlay surfaces use short ease-out enter (110 ms) and exit (90 ms)
// fades when overlay_motion.enabled is true (live interactive windows; disabled
// on --snap, --script, --control-stdin, and --driven-clock unless
// DAGDA_OVERLAY_MOTION=1 is set explicitly). Under reduced motion, surface
// fades shorten to 70 ms with no movement, and button hover/press states snap.

@(private = "package")
overlay_motion_should_enable :: proc(script_path: string, control_stdin, driven_clock, headless: bool) -> bool {
	if headless {
		return false
	}
	buf: [32]u8
	if raw, err := os.lookup_env_buf(buf[:], "DAGDA_OVERLAY_MOTION"); err == nil && len(raw) > 0 {
		t := strings.trim_space(raw)
		if strings.equal_fold(t, "1") || strings.equal_fold(t, "true") || strings.equal_fold(t, "yes") || strings.equal_fold(t, "on") {
			return true
		}
		if strings.equal_fold(t, "0") || strings.equal_fold(t, "false") || strings.equal_fold(t, "no") || strings.equal_fold(t, "off") {
			return false
		}
	}
	return len(script_path) == 0 && !control_stdin && !driven_clock
}

OVERLAY_ENTER_MS   :: f32(110)
OVERLAY_EXIT_MS    :: f32(90)
OVERLAY_REDUCED_MS :: f32(70)
BUTTON_HOVER_MS    :: f32(90)
BUTTON_PRESS_MS    :: f32(60)
OVERLAY_SHADOW_PAD :: f32(36)

@(private = "package")
Overlay_Fade_Slot :: struct {
	active:       bool,
	exiting:      bool,
	alpha:        f32,
	from_alpha:   f32,
	target_alpha: f32,
	elapsed_ms:   f32,
	duration_ms:  f32,
	exit_tex:     ^sdl.Texture,
	exit_rect:    sdl.FRect,
}

@(private = "package")
Button_Color_Motion :: struct {
	active:       bool,
	elapsed_ms:   f32,
	duration_ms:  f32,
	fill_from:    dagda.Color,
	fill_cur:     dagda.Color,
	fill_target:  dagda.Color,
	border_from:  dagda.Color,
	border_cur:   dagda.Color,
	border_target: dagda.Color,
	text_from:    dagda.Color,
	text_cur:     dagda.Color,
	text_target:  dagda.Color,
}

@(private = "package")
Overlay_Motion_State :: struct {
	enabled:       bool,
	menus:         [MENU_MAX_DEPTH + 1]Overlay_Fade_Slot,
	popover:       Overlay_Fade_Slot,
	tooltip:       Overlay_Fade_Slot,
	dropdown:      Overlay_Fade_Slot,
	button_colors: map[dagda.Object_Id]Button_Color_Motion,
	// What overlay_motion_prepare_buttons last reconciled against.
	prep_valid:    bool,
	prep_key:      Button_Prepare_Key,
	prep_state:    Button_Prepare_State,
	prep_full:     u64, // full passes so far (tests read it)
	scratch_tex:   ^sdl.Texture,
	scratch_ren:   ^sdl.Renderer,
	scratch_w:     c.int,
	scratch_h:     c.int,
	active_count:  int,
}

@(private = "file")
overlay_slot_clear_exit :: proc(slot: ^Overlay_Fade_Slot) {
	if slot.exit_tex != nil {
		sdl.DestroyTexture(slot.exit_tex)
		slot.exit_tex = nil
	}
	slot.exit_rect = {}
	slot.exiting = false
}

@(private = "file")
overlay_slot_destroy :: proc(slot: ^Overlay_Fade_Slot) {
	overlay_slot_clear_exit(slot)
	slot^ = {}
}

@(private = "package")
overlay_motion_destroy :: proc(om: ^Overlay_Motion_State) {
	if om == nil {
		return
	}
	for &s in om.menus {
		overlay_slot_destroy(&s)
	}
	overlay_slot_destroy(&om.popover)
	overlay_slot_destroy(&om.tooltip)
	overlay_slot_destroy(&om.dropdown)
	delete(om.button_colors)
	if om.scratch_tex != nil {
		sdl.DestroyTexture(om.scratch_tex)
	}
	om^ = {}
}

@(private = "package")
overlay_motion_has_active :: proc(om: ^Overlay_Motion_State) -> bool {
	return om != nil && om.active_count > 0
}

@(private = "file")
overlay_recount_active :: proc(om: ^Overlay_Motion_State) {
	n := 0
	for &s in om.menus {
		if s.active { n += 1 }
	}
	if om.popover.active  { n += 1 }
	if om.tooltip.active  { n += 1 }
	if om.dropdown.active { n += 1 }
	for _, b in om.button_colors {
		if b.active { n += 1 }
	}
	om.active_count = n
	// Release the full-window scratch texture once no overlay fade is active.
	if n == 0 && om.scratch_tex != nil {
		sdl.DestroyTexture(om.scratch_tex)
		om.scratch_tex = nil
		om.scratch_ren = nil
		om.scratch_w = 0
		om.scratch_h = 0
	}
}

// overlay_motion_sync_buttons prunes cached button colours for buttons that
// left h.frame so the map stays bounded and a reopened button ID never animates
// from its stale pressed colour (#438). Uses O(1) indexed lookup.
@(private = "package")
overlay_motion_sync_buttons :: proc(h: ^Host) {
	if h == nil || len(h.overlay_motion.button_colors) == 0 {
		return
	}
	stale: [dynamic]dagda.Object_Id
	defer delete(stale)
	for id in h.overlay_motion.button_colors {
		if el, ok := host_find_element(h, id); !ok || el.kind != .Button {
			append(&stale, id)
		}
	}
	if len(stale) > 0 {
		for id in stale {
			delete_key(&h.overlay_motion.button_colors, id)
		}
		overlay_recount_active(&h.overlay_motion)
	}
}

// overlay_motion_settle_all finishes all in-flight overlay fades and button
// colour transitions immediately so real-clock driver captures see settled
// menus and popovers rather than mid-fade frames (#438).
@(private = "package")
overlay_motion_settle_all :: proc(h: ^Host) {
	if h == nil || h.overlay_motion.active_count == 0 {
		return
	}
	settle_slot :: proc(s: ^Overlay_Fade_Slot) {
		if !s.active {
			return
		}
		s.alpha = s.target_alpha
		s.active = false
		if s.exiting {
			overlay_slot_clear_exit(s)
		}
	}
	om := &h.overlay_motion
	for &s in om.menus {
		settle_slot(&s)
	}
	settle_slot(&om.popover)
	settle_slot(&om.tooltip)
	settle_slot(&om.dropdown)
	for id in om.button_colors {
		b := &om.button_colors[id]
		if !b.active {
			continue
		}
		b.fill_cur = b.fill_target
		b.border_cur = b.border_target
		b.text_cur = b.text_target
		b.active = false
	}
	overlay_recount_active(om)
}

// overlay_slot_settle_open marks a slot immediately opaque (alpha = 1) with no
// fade, used when switching between already-open menus along the menu bar.
@(private = "package")
overlay_slot_settle_open :: proc(h: ^Host, slot: ^Overlay_Fade_Slot) {
	if h == nil || slot == nil {
		return
	}
	overlay_slot_clear_exit(slot)
	slot.alpha = 1
	slot.from_alpha = 1
	slot.target_alpha = 1
	slot.elapsed_ms = 0
	slot.active = false
	overlay_recount_active(&h.overlay_motion)
}

@(private = "file")
overlay_ensure_scratch :: proc(h: ^Host, w, ht: c.int) -> ^sdl.Texture {
	om := &h.overlay_motion
	r := h.renderer
	if r == nil || w <= 0 || ht <= 0 {
		return nil
	}
	if om.scratch_tex != nil && om.scratch_ren == r && om.scratch_w == w && om.scratch_h == ht {
		return om.scratch_tex
	}
	if om.scratch_tex != nil && om.scratch_ren == r {
		sdl.DestroyTexture(om.scratch_tex)
	}
	om.scratch_tex = nil
	tex := label_render_target(r, w, ht)
	if tex == nil {
		return nil
	}
	_ = sdl.SetTextureBlendMode(tex, sdl.BLENDMODE_BLEND)
	om.scratch_tex = tex
	om.scratch_ren = r
	om.scratch_w = w
	om.scratch_h = ht
	return tex
}

@(private = "file")
overlay_padded_px :: proc(h: ^Host, bounds: dagda.Rect, scale_x, scale_y: f32) -> sdl.Rect {
	out_w, out_h: c.int
	if h.renderer == nil || !sdl.GetCurrentRenderOutputSize(h.renderer, &out_w, &out_h) || out_w <= 0 || out_h <= 0 {
		return {}
	}
	pad := OVERLAY_SHADOW_PAD
	px := scale_frect({
		x = bounds.x - pad,
		y = bounds.y - pad,
		w = bounds.width + pad * 2,
		h = bounds.height + pad * 2,
	}, scale_x, scale_y)
	x0 := max(c.int(math.floor(px.x)), 0)
	y0 := max(c.int(math.floor(px.y)), 0)
	x1 := min(c.int(math.ceil(px.x + px.w)), out_w)
	y1 := min(c.int(math.ceil(px.y + px.h)), out_h)
	return {x = x0, y = y0, w = max(x1 - x0, 0), h = max(y1 - y0, 0)}
}

// overlay_fade_open starts an enter fade on slot (retargeting smoothly from
// its current alpha if re-opened mid-exit).
@(private = "package")
overlay_fade_open :: proc(h: ^Host, slot: ^Overlay_Fade_Slot) {
	if h == nil || slot == nil {
		return
	}
	start := slot.exiting ? slot.alpha : f32(0)
	overlay_slot_clear_exit(slot)
	if !h.overlay_motion.enabled {
		slot.alpha = 1
		slot.from_alpha = 1
		slot.target_alpha = 1
		slot.active = false
		slot.elapsed_ms = 0
		overlay_recount_active(&h.overlay_motion)
		return
	}
	dur := host_reduced_motion(h) ? OVERLAY_REDUCED_MS : OVERLAY_ENTER_MS
	slot.from_alpha = clamp(start, 0, 1)
	slot.alpha = slot.from_alpha
	slot.target_alpha = 1
	slot.elapsed_ms = 0
	slot.duration_ms = dur
	slot.active = slot.alpha < 0.999
	if !slot.active {
		slot.alpha = 1
	}
	overlay_recount_active(&h.overlay_motion)
	h.needs_redraw = true
}

// overlay_fade_capture_exit renders draw_fn into a tight offscreen snapshot
// texture for bounds and begins an exit fade from the slot's current alpha
// down to 0.
@(private = "package")
overlay_fade_capture_exit :: proc(
	h: ^Host,
	slot: ^Overlay_Fade_Slot,
	bounds: dagda.Rect,
	draw_fn: proc(h: ^Host, arg: int, scale_x, scale_y: f32),
	arg: int,
) {
	if h == nil || slot == nil {
		return
	}
	start_alpha := slot.active ? slot.alpha : f32(1)
	overlay_slot_clear_exit(slot)
	captured := false
	defer if !captured {
		slot.active = false
		slot.alpha = 0
		slot.from_alpha = 0
		slot.target_alpha = 0
		slot.elapsed_ms = 0
		overlay_recount_active(&h.overlay_motion)
	}
	if !h.overlay_motion.enabled || h.renderer == nil || !(bounds.width > 0 && bounds.height > 0) || start_alpha <= 0.001 {
		return
	}
	r := h.renderer
	scale_x, scale_y := host_render_scale(h)
	out_w, out_h: c.int
	if !sdl.GetCurrentRenderOutputSize(r, &out_w, &out_h) || out_w <= 0 || out_h <= 0 {
		return
	}
	sub := overlay_padded_px(h, bounds, scale_x, scale_y)
	if sub.w <= 0 || sub.h <= 0 {
		return
	}
	scratch := overlay_ensure_scratch(h, out_w, out_h)
	if scratch == nil {
		return
	}
	exit_tex := label_render_target(r, sub.w, sub.h)
	if exit_tex == nil {
		return
	}
	_ = sdl.SetTextureBlendMode(exit_tex, sdl.BLENDMODE_BLEND)

	prev_target := sdl.GetRenderTarget(r)
	prev_clip: sdl.Rect
	had_clip := sdl.RenderClipEnabled(r)
	if had_clip {
		sdl.GetRenderClipRect(r, &prev_clip)
	}
	prev_blend: sdl.BlendMode
	sdl.GetRenderDrawBlendMode(r, &prev_blend)
	prev_col: sdl.Color
	sdl.GetRenderDrawColor(r, &prev_col.r, &prev_col.g, &prev_col.b, &prev_col.a)
	prev_lcd := h.font.lcd_order
	h.font.lcd_order = .Gray
	defer {
		h.font.lcd_order = prev_lcd
		_ = sdl.SetRenderTarget(r, prev_target)
		if had_clip {
			_ = sdl.SetRenderClipRect(r, &prev_clip)
		} else {
			_ = sdl.SetRenderClipRect(r, nil)
		}
		_ = sdl.SetRenderDrawBlendMode(r, prev_blend)
		_ = sdl.SetRenderDrawColor(r, prev_col.r, prev_col.g, prev_col.b, prev_col.a)
	}

	if !sdl.SetRenderTarget(r, scratch) {
		sdl.DestroyTexture(exit_tex)
		return
	}
	_ = sdl.SetRenderClipRect(r, &sub)
	_ = sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_NONE)
	_ = sdl.SetRenderDrawColor(r, 0, 0, 0, 0)
	sub_f := sdl.FRect{f32(sub.x), f32(sub.y), f32(sub.w), f32(sub.h)}
	_ = sdl.RenderFillRect(r, &sub_f)
	_ = sdl.SetRenderClipRect(r, nil)
	_ = sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)

	draw_fn(h, arg, scale_x, scale_y)

	if !sdl.SetRenderTarget(r, exit_tex) {
		sdl.DestroyTexture(exit_tex)
		return
	}
	_ = sdl.SetRenderClipRect(r, nil)
	_ = sdl.SetTextureBlendMode(scratch, sdl.BLENDMODE_NONE)
	_ = sdl.SetTextureAlphaMod(scratch, 255)
	dst_f := sdl.FRect{0, 0, f32(sub.w), f32(sub.h)}
	ok := sdl.RenderTexture(r, scratch, &sub_f, &dst_f)
	_ = sdl.SetTextureBlendMode(scratch, sdl.BLENDMODE_BLEND)
	if !ok {
		sdl.DestroyTexture(exit_tex)
		return
	}

	dur := host_reduced_motion(h) ? OVERLAY_REDUCED_MS : OVERLAY_EXIT_MS
	slot.exit_tex = exit_tex
	slot.exit_rect = sub_f
	slot.exiting = true
	slot.from_alpha = clamp(start_alpha, 0, 1)
	slot.alpha = slot.from_alpha
	slot.target_alpha = 0
	slot.elapsed_ms = 0
	slot.duration_ms = dur
	slot.active = true
	captured = true
	overlay_recount_active(&h.overlay_motion)
	h.needs_redraw = true
}

// overlay_fade_draw_entering draws an open overlay through the scratch target
// with alpha modulation when its enter fade is active (0 < alpha < 1).
// Returns true when handled (including alpha == 0); returns false when settled
// at alpha >= 1 so the caller paints directly to the window with zero overhead.
@(private = "package")
overlay_fade_draw_entering :: proc(
	h: ^Host,
	slot: ^Overlay_Fade_Slot,
	bounds: dagda.Rect,
	scale_x, scale_y: f32,
	draw_fn: proc(h: ^Host, arg: int, scale_x, scale_y: f32),
	arg: int,
) -> bool {
	if h == nil || slot == nil || !slot.active || slot.exiting || slot.alpha >= 0.999 {
		return false
	}
	if slot.alpha <= 0.001 {
		return true
	}
	r := h.renderer
	if r == nil {
		return false
	}
	out_w, out_h: c.int
	if !sdl.GetCurrentRenderOutputSize(r, &out_w, &out_h) || out_w <= 0 || out_h <= 0 {
		return false
	}
	sub := overlay_padded_px(h, bounds, scale_x, scale_y)
	if sub.w <= 0 || sub.h <= 0 {
		return true
	}
	scratch := overlay_ensure_scratch(h, out_w, out_h)
	if scratch == nil {
		return false
	}

	prev_target := sdl.GetRenderTarget(r)
	prev_clip: sdl.Rect
	had_clip := sdl.RenderClipEnabled(r)
	if had_clip {
		sdl.GetRenderClipRect(r, &prev_clip)
	}
	prev_blend: sdl.BlendMode
	sdl.GetRenderDrawBlendMode(r, &prev_blend)
	prev_col: sdl.Color
	sdl.GetRenderDrawColor(r, &prev_col.r, &prev_col.g, &prev_col.b, &prev_col.a)
	prev_lcd := h.font.lcd_order
	h.font.lcd_order = .Gray

	if !sdl.SetRenderTarget(r, scratch) {
		h.font.lcd_order = prev_lcd
		return false
	}
	sub_f := sdl.FRect{f32(sub.x), f32(sub.y), f32(sub.w), f32(sub.h)}
	_ = sdl.SetRenderClipRect(r, &sub)
	_ = sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_NONE)
	_ = sdl.SetRenderDrawColor(r, 0, 0, 0, 0)
	_ = sdl.RenderFillRect(r, &sub_f)
	_ = sdl.SetRenderClipRect(r, nil)
	_ = sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)

	draw_fn(h, arg, scale_x, scale_y)

	h.font.lcd_order = prev_lcd
	_ = sdl.SetRenderTarget(r, prev_target)
	if had_clip {
		_ = sdl.SetRenderClipRect(r, &prev_clip)
	} else {
		_ = sdl.SetRenderClipRect(r, nil)
	}
	_ = sdl.SetRenderDrawBlendMode(r, prev_blend)
	_ = sdl.SetRenderDrawColor(r, prev_col.r, prev_col.g, prev_col.b, prev_col.a)

	a_u8 := u8(clamp(math.round(slot.alpha * 255.0), 0, 255))
	_ = sdl.SetTextureBlendMode(scratch, sdl.BLENDMODE_BLEND)
	_ = sdl.SetTextureAlphaMod(scratch, a_u8)
	_ = sdl.RenderTexture(r, scratch, &sub_f, &sub_f)
	_ = sdl.SetTextureAlphaMod(scratch, 255)
	return true
}

// overlay_fade_draw_exiting blits a slot's captured exit snapshot texture at
// its decaying alpha.
@(private = "package")
overlay_fade_draw_exiting :: proc(h: ^Host, slot: ^Overlay_Fade_Slot) {
	if h == nil || slot == nil || !slot.exiting || slot.exit_tex == nil || slot.alpha <= 0.001 || h.renderer == nil {
		return
	}
	a_u8 := u8(clamp(math.round(slot.alpha * 255.0), 0, 255))
	if a_u8 == 0 {
		return
	}
	_ = sdl.SetTextureBlendMode(slot.exit_tex, sdl.BLENDMODE_BLEND)
	_ = sdl.SetTextureAlphaMod(slot.exit_tex, a_u8)
	dst := slot.exit_rect
	_ = sdl.RenderTexture(h.renderer, slot.exit_tex, nil, &dst)
	_ = sdl.SetTextureAlphaMod(slot.exit_tex, 255)
}

// overlay_motion_prepare_buttons reconciles button colour transition targets
// BEFORE damage hashing and painting so damage_hash_element, partial tile
// repaints, and full DAGDA_DAMAGE_CHECK repaints all observe identical,
// read-only button colours (#438).
@(private = "package")
overlay_motion_prepare_buttons :: proc(h: ^Host) {
	if h == nil || !h.overlay_motion.enabled || host_reduced_motion(h) {
		return
	}
	om := &h.overlay_motion
	// A button's target colours depend on the frame (its own fields, toggle,
	// dropdown and picker tables), the palette, the chrome, the button style
	// table, and which button is hovered, pressed or space-pending. With
	// none of them changed there is nothing to reconcile; when only the
	// pointer or key state changed, only the buttons it names (#506).
	key := button_prepare_key(h)
	state := Button_Prepare_State{h.has_hovered, h.hovered_id, h.has_pressed, h.pressed_id, h.focus.has_space_pending, h.focus.space_pending_id}
	recount := false
	if om.prep_valid && om.prep_key == key {
		if om.prep_state == state {
			return
		}
		before := om.prep_state
		ids := [6]dagda.Object_Id{}
		n := 0
		for pair in ([?]struct{has: bool, id: dagda.Object_Id}{
			{before.has_hovered, before.hovered}, {state.has_hovered, state.hovered},
			{before.has_pressed, before.pressed}, {state.has_pressed, state.pressed},
			{before.has_space, before.space}, {state.has_space, state.space}}) {
			if !pair.has { continue }
			seen := false
			for id in ids[:n] { if id == pair.id { seen = true } }
			if !seen { ids[n] = pair.id; n += 1 }
		}
		for id in ids[:n] {
			if el, ok := host_find_element(h, id); ok && el.kind == .Button {
				button_prepare_one(h, el, &recount)
			}
		}
		om.prep_state = state
		if recount {
			overlay_recount_active(om)
		}
		return
	}
	for el in h.frame.elements {
		if el.kind == .Button {
			button_prepare_one(h, el, &recount)
		}
	}
	om.prep_valid, om.prep_key, om.prep_state = true, key, state
	om.prep_full += 1
	if recount {
		overlay_recount_active(om)
	}
}

@(private = "package")
Button_Prepare_Key :: struct {
	build_gen:   u64,
	elements:    rawptr,
	n:           int,
	styles:      rawptr,
	styles_n:    int,
	palette:     u64, // hash of host_palette and host_chrome
}

@(private = "package")
Button_Prepare_State :: struct {
	has_hovered: bool,
	hovered:     dagda.Object_Id,
	has_pressed: bool,
	pressed:     dagda.Object_Id,
	has_space:   bool,
	space:       dagda.Object_Id,
}

@(private = "file")
button_prepare_key :: proc(h: ^Host) -> Button_Prepare_Key {
	pal := host_palette(h)
	ch := host_chrome(h)
	hv: u64 = 14695981039346656037
	for b in mem.ptr_to_bytes(&pal) { hv = (hv ~ u64(b)) * 1099511628211 }
	for b in mem.ptr_to_bytes(&ch) { hv = (hv ~ u64(b)) * 1099511628211 }
	return {
		build_gen = h.scroll.build_gen,
		elements  = raw_data(h.frame.elements),
		n         = len(h.frame.elements),
		styles    = raw_data(h.button_styles),
		styles_n  = len(h.button_styles),
		palette   = hv,
	}
}

// button_prepare_one reconciles one button's colour targets.
@(private = "file")
button_prepare_one :: proc(h: ^Host, el: dagda.Resolved_Element, recount: ^bool) {
	target_fill, target_border, target_text, pressed, has_active_surface := button_target_colors(h, el)
	if has_active_surface {
		if _, had := h.overlay_motion.button_colors[el.info.id]; had {
			delete_key(&h.overlay_motion.button_colors, el.info.id)
			recount^ = true
		}
		return
	}
	tf := dagda.Color{target_fill.r, target_fill.g, target_fill.b, target_fill.a}
	tb := dagda.Color{target_border.r, target_border.g, target_border.b, target_border.a}
	tt := dagda.Color{target_text.r, target_text.g, target_text.b, target_text.a}
	if existing, found := &h.overlay_motion.button_colors[el.info.id]; found {
		if existing.fill_target != tf || existing.border_target != tb || existing.text_target != tt {
			existing.fill_from = existing.fill_cur
			existing.border_from = existing.border_cur
			existing.text_from = existing.text_cur
			existing.fill_target = tf
			existing.border_target = tb
			existing.text_target = tt
			existing.elapsed_ms = 0
			existing.duration_ms = pressed ? BUTTON_PRESS_MS : BUTTON_HOVER_MS
			existing.active = true
			recount^ = true
			h.needs_redraw = true
		}
	} else {
		h.overlay_motion.button_colors[el.info.id] = {
			fill_from     = tf,
			fill_cur      = tf,
			fill_target   = tf,
			border_from   = tb,
			border_cur    = tb,
			border_target = tb,
			text_from     = tt,
			text_cur      = tt,
			text_target   = tt,
		}
	}
}

// overlay_motion_button_colors returns the current eased hover/press colours
// for a standard button (pure read-only; targets are reconciled beforehand by
// overlay_motion_prepare_buttons).
@(private = "package")
overlay_motion_button_colors :: proc(
	h: ^Host,
	id: dagda.Object_Id,
	target_fill, target_border, target_text: sdl.Color,
) -> (fill, border, text: sdl.Color) {
	if h == nil || !h.overlay_motion.enabled || host_reduced_motion(h) {
		return target_fill, target_border, target_text
	}
	if existing, found := h.overlay_motion.button_colors[id]; found && existing.active {
		return to_sdl_color(existing.fill_cur), to_sdl_color(existing.border_cur), to_sdl_color(existing.text_cur)
	}
	return target_fill, target_border, target_text
}

@(private = "file")
advance_slot :: proc(slot: ^Overlay_Fade_Slot, dt_ms: f32) -> bool {
	if !slot.active {
		return false
	}
	slot.elapsed_ms += dt_ms
	curve := dagda.transition_ease_out(slot.duration_ms)
	t, done := dagda.transition_eval_duration(curve, slot.elapsed_ms)
	if done {
		slot.alpha = slot.target_alpha
		slot.active = false
		if slot.exiting {
			overlay_slot_clear_exit(slot)
		}
	} else {
		slot.alpha = clamp(dagda.transition_lerp_f32(slot.from_alpha, slot.target_alpha, t), 0, 1)
	}
	return true
}

// overlay_motion_advance steps all active overlay fades and button hover/press
// colour transitions by dt_ms. Returns true when any visual changed.
@(private = "package")
overlay_motion_advance :: proc(h: ^Host, dt_ms: f32) -> bool {
	if h == nil || h.overlay_motion.active_count == 0 {
		return false
	}
	om := &h.overlay_motion
	reduced := host_reduced_motion(h)
	valid_dt := !math.is_nan(dt_ms) && !math.is_inf(dt_ms) && dt_ms > 0
	moved := false

	if valid_dt {
		for &s in om.menus {
			if advance_slot(&s, dt_ms) { moved = true }
		}
		if advance_slot(&om.popover, dt_ms)  { moved = true }
		if advance_slot(&om.tooltip, dt_ms)  { moved = true }
		if advance_slot(&om.dropdown, dt_ms) { moved = true }
	}

	for id in om.button_colors {
		b := &om.button_colors[id]
		if !b.active {
			continue
		}
		if reduced {
			b.fill_cur = b.fill_target
			b.border_cur = b.border_target
			b.text_cur = b.text_target
			b.active = false
			moved = true
			continue
		}
		if !valid_dt {
			continue
		}
		moved = true
		b.elapsed_ms += dt_ms
		t, done := dagda.transition_eval_duration(dagda.transition_ease_out(b.duration_ms), b.elapsed_ms)
		if done {
			b.fill_cur = b.fill_target
			b.border_cur = b.border_target
			b.text_cur = b.text_target
			b.active = false
		} else {
			b.fill_cur = dagda.transition_lerp_color(b.fill_from, b.fill_target, t)
			b.border_cur = dagda.transition_lerp_color(b.border_from, b.border_target, t)
			b.text_cur = dagda.transition_lerp_color(b.text_from, b.text_target, t)
		}
	}

	overlay_recount_active(om)
	if moved {
		h.needs_redraw = true
	}
	return moved
}

// --- Built-in surface capture & draw callbacks ------------------------------

@(private = "package")
overlay_draw_menu_level_cb :: proc(h: ^Host, level: int, scale_x, scale_y: f32) {
	win_clip := menu_window_clip_px(h, scale_x, scale_y)
	sdl.SetRenderClipRect(h.renderer, &win_clip)
	menu_draw_level(h, level, win_clip, scale_x, scale_y)
	host_reset_clip(h)
}

@(private = "package")
overlay_draw_tooltip_cb :: proc(h: ^Host, _: int, scale_x, scale_y: f32) {
	tooltip_draw_direct(h, scale_x, scale_y)
}

@(private = "package")
overlay_draw_control_popup_cb :: proc(h: ^Host, _: int, scale_x, scale_y: f32) {
	dropdown_draw_popup(h, scale_x, scale_y)
	color_picker_draw_popup(h, scale_x, scale_y)
	spell_menu_draw(h, scale_x, scale_y)
}

@(private = "package")
overlay_control_popup_bounds :: proc(h: ^Host) -> (dagda.Rect, bool) {
	switch h.popup.kind {
	case .Dropdown:
		if _, ok := dropdown_open_entry(h); ok {
			rect, _ := dropdown_popup_rect(h)
			return rect, rect.width > 0 && rect.height > 0
		}
	case .Color:
		if _, ok := color_open_entry(h); ok {
			rect := color_popup_rect(h)
			return rect, rect.width > 0 && rect.height > 0
		}
	case .Spelling:
		rect := spell_menu_rect(h)
		return rect, rect.width > 0 && rect.height > 0
	case .None:
	}
	return {}, false
}

@(private = "package")
overlay_tooltip_visible_bounds :: proc(h: ^Host) -> (dagda.Rect, bool) {
	for e in h.tooltips {
		if e.visible && e.bounds.width > 0 && e.bounds.height > 0 {
			return e.bounds, true
		}
	}
	return {}, false
}

@(private = "package")
overlay_draw_popover_cb :: proc(h: ^Host, _: int, scale_x, scale_y: f32) {
	if !popover_tail_valid(h) {
		return
	}
	win_clip := menu_window_clip_px(h, scale_x, scale_y)
	for el_index in h.popover.tail_start ..< h.popover.tail_end {
		el := h.frame.elements[el_index]
		host_draw_element_at(h, el, el_index, win_clip, scale_x, scale_y, win_clip, win_clip)
	}
	host_reset_clip(h)
}
