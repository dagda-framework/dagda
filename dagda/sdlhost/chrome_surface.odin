package sdlhost

import "core:fmt"
import "core:math"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Chrome surfaces (#313). Palette.chrome_bar_surface, chrome_popup_surface
// and chrome_highlight_surface paint host chrome with the #312 surface
// painter (draw_surface_fill): the same CPU raster, cache and exact blend
// as a button face, so software and GPU renderers match at 1x and 2x.
//
//   bar:       the menu bar strip
//   popup:     menus and submenus, dropdown lists, the colour picker popup,
//              tooltips, KeyTip badges and the command palette
//   highlight: the hovered or keyboard row of a menu, list or the command
//              palette, the colour picker's "More colours..." row, and an
//              open or KeyTip-focused menu title
//
// A slot left nil paints the flat chrome colour exactly as before, and so
// does every slot while the system asks for high contrast (#170). Borders,
// separators, marks and text keep their chrome colours; tooltips and KeyTip
// badges, which have fixed colours of their own, take the chrome text and
// border colours while a popup surface paints them. Chrome rectangles are
// square, so corner radius is 0 and a bevel follows the rectangle's edges.
//
// Each painted chrome rectangle has a synthetic cache identity
// (chrome_surface_id) so that rows, popups and badges of different sizes do
// not evict one another from the surface cache.

@(private = "package")
Chrome_Part :: enum u8 {
	Bar,
	Title,
	Menu,      // index: the menu level (0 is the menu, 1.. submenus)
	Menu_Row,  // index: the menu level
	Dropdown,
	Dropdown_Row,
	Color_Picker,
	Color_Row,
	Tooltip,   // index: the tooltip's position in the table
	Keytip,    // index: the badge's position in App.key_tips
	Palette,
	Palette_Row,
	Popover,     // #346
	Popover_Row, // #346
}

@(private = "package")
CHROME_SURFACE_ID_BASE :: u64(0xC313_0000_0000_0000)

// chrome_surface_id is the cache identity of one chrome rectangle. It lies
// far from app IDs and from the driver frame's synthetic menu title IDs
// (counted down from max(u64)); a collision would cost a re-raster, never a
// wrong pixel, because the cache key also holds the size and the content.
@(private = "package")
chrome_surface_id :: proc(part: Chrome_Part, index: int) -> dagda.Object_Id {
	return dagda.Object_Id(CHROME_SURFACE_ID_BASE | (u64(part) << 24) | u64(index & 0xFF_FFFF))
}

// chrome_high_contrast reports the system high-contrast mode, in which
// chrome surfaces are ignored.
@(private = "package")
chrome_high_contrast :: proc(h: ^Host) -> bool {
	return h != nil && h.appearance.initialized && h.appearance.current.contrast == .High
}

// chrome_surface returns the surface that paints slot this frame: the
// palette's (App.palette over the host base) unless high contrast is on.
@(private = "package")
chrome_surface :: proc(h: ^Host, slot: dagda.Chrome_Surface_Slot) -> (dagda.Surface, bool) {
	if h == nil || slot == .None || chrome_high_contrast(h) {
		return {}, false
	}
	return dagda.palette_chrome_surface(host_palette(h), slot)
}

// chrome_surfaces_over copies the chrome surfaces top sets over out
// (palette_over's share for #313).
@(private = "package")
chrome_surfaces_over :: proc(out: ^dagda.Palette, top: dagda.Palette) {
	if top.chrome_bar_surface != nil {
		out.chrome_bar_surface = top.chrome_bar_surface
	}
	if top.chrome_popup_surface != nil {
		out.chrome_popup_surface = top.chrome_popup_surface
	}
	if top.chrome_highlight_surface != nil {
		out.chrome_highlight_surface = top.chrome_highlight_surface
	}
}

// chrome_surface_prepare_blur captures and blurs the clean scene behind a
// chrome popup BEFORE popup_shadow_draw paints its drop shadow (#443).
@(private = "package")
chrome_surface_prepare_blur :: proc(
	h: ^Host,
	slot: dagda.Chrome_Surface_Slot,
	part: Chrome_Part,
	index: int,
	rect: dagda.Rect,
	scale_x, scale_y: f32,
	clip: sdl.Rect,
) -> Backdrop_Blur_Prepared {
	surf, ok := chrome_surface(h, slot)
	if !ok || h.renderer == nil || !(rect.width > 0 && rect.height > 0) || clip.w <= 0 || clip.h <= 0 {
		return {}
	}
	bb, has_bb := dagda.surface_backdrop_blur(surf)
	if !has_bb {
		return {}
	}
	px := scale_frect({rect.x, rect.y, rect.width, rect.height}, scale_x, scale_y)
	el := dagda.Resolved_Element{info = {id = chrome_surface_id(part, index)}, kind = .Rectangle}
	return backdrop_blur_prepare(h, el, px, bb, 0, nil, scale_x, scale_y, 0, 1, clip)
}

// chrome_surface_fill paints rect (logical window points) with slot's
// surface inside clip (output pixels). False means the slot has no surface
// this frame and the caller paints its flat colour, exactly as before.
// A flat-colour surface (no gradient, image or bevel) fills with its colour.
@(private = "package")
chrome_surface_fill :: proc(
	h: ^Host,
	slot: dagda.Chrome_Surface_Slot,
	part: Chrome_Part,
	index: int,
	rect: dagda.Rect,
	scale_x, scale_y: f32,
	clip: sdl.Rect,
	prepared_blur: Backdrop_Blur_Prepared = {},
) -> bool {
	surf, ok := chrome_surface(h, slot)
	if !ok || h.renderer == nil {
		return false
	}
	if !(rect.width > 0 && rect.height > 0) {
		return true
	}
	r := h.renderer
	px := scale_frect({rect.x, rect.y, rect.width, rect.height}, scale_x, scale_y)
	el := dagda.Resolved_Element{info = {id = chrome_surface_id(part, index)}, kind = .Rectangle}
	if prepared_blur.active {
		backdrop_blur_composite(h, prepared_blur)
	} else if bb, has_bb := dagda.surface_backdrop_blur(surf); has_bb {
		backdrop_blur_draw(h, el, px, bb, 0, nil, scale_x, scale_y, 0, 1, clip)
	}
	if draw_surface_fill(h, el, px, surf, 0, nil, scale_x, scale_y, 0, 1, clip) {
		return true
	}
	c := surf.color
	if c.a == 0 {
		return true
	}
	old: sdl.BlendMode
	_ = sdl.GetRenderDrawBlendMode(r, &old)
	_ = sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)
	sdl.SetRenderDrawColor(r, c.r, c.g, c.b, c.a)
	fill_rect_snapped(r, px)
	_ = sdl.SetRenderDrawBlendMode(r, old)
	return true
}

// chrome_current_clip is the renderer's clip rectangle, or the whole
// output when clipping is off.
@(private = "package")
chrome_current_clip :: proc(h: ^Host, scale_x, scale_y: f32) -> sdl.Rect {
	r := h.renderer
	if r != nil && sdl.RenderClipEnabled(r) {
		c: sdl.Rect
		sdl.GetRenderClipRect(r, &c)
		return c
	}
	return menu_window_clip_px(h, scale_x, scale_y)
}

// chrome_popup_shadow_override reports whether the popup surface names its
// own shadow, which then replaces Palette.popup_shadow for every popup it
// paints. paints is false for an explicit shadow shadow_valid rejects.
@(private = "package")
chrome_popup_shadow_override :: proc(h: ^Host) -> (s: dagda.Shadow, paints: bool, overrides: bool) {
	surf, ok := chrome_surface(h, .Popup)
	if !ok || !dagda.surface_shadow_set(surf) {
		return {}, false, false
	}
	s, paints = dagda.surface_shadow(surf)
	return s, paints, true
}

// --- Text on chrome surfaces, for dagda verify -------------------------

// Chrome_Text_Note is one run of text the host painted on a chrome surface
// in the last frame: where the surface is, where the text is, and its
// colour. The final-frame audit measures each with surface_text_contrast.
@(private = "package")
Chrome_Text_Note :: struct {
	slot:      dagda.Chrome_Surface_Slot,
	part:      string, // "menu.title", "menu.item", "dropdown.option", "color.more", "tooltip", "keytip", "palette.row"
	id:        dagda.Object_Id, // the element or item, or 0
	text_buf:  [64]u8,
	text_len:  int,
	control:   dagda.Rect, // the surface rectangle, logical window points
	text_rect: dagda.Rect, // the laid-out text, logical window points
	px:        f32,
	color:     sdl.Color,
	open:      bool, // false for a closed menu measured at the size it opens at
}

// chrome_note_text records text painted on a surface this frame. Callers
// call it only when chrome_surface_fill painted that surface, so an app
// with no chrome surfaces records nothing.
@(private = "package")
chrome_note_text :: proc(
	h: ^Host,
	slot: dagda.Chrome_Surface_Slot,
	part: string,
	id: dagda.Object_Id,
	text: string,
	control, text_rect: dagda.Rect,
	px: f32,
	color: sdl.Color,
	open := true,
) {
	n := Chrome_Text_Note{slot = slot, part = part, id = id, control = control, text_rect = text_rect, px = px, color = color, open = open}
	n.text_len = copy(n.text_buf[:], text)
	_, _ = append(&h.chrome_text_notes, n)
}

// chrome_text_rect is the box of one line of text at (x, y): its measured
// width, cut at max_w, by the font size.
@(private = "package")
chrome_text_rect :: proc(h: ^Host, text: string, x, y, max_w, px: f32, face: Run_Face = {}) -> dagda.Rect {
	w := font_measure_width_face(&h.font, text, px, face)
	return {x = x, y = y, width = max(min(w, max_w), 0), height = px}
}

// chrome_notes_for_closed_menus adds, for every menu bar menu that is not
// open, its rows as they would be painted when it opens: text on the popup
// surface and on the highlight. A verify run that never opens a menu still
// measures them.
@(private = "package")
chrome_notes_for_closed_menus :: proc(h: ^Host, out: ^[dynamic]Chrome_Text_Note) {
	if !menu_bar_visible(h) {
		return
	}
	_, has_popup := chrome_surface(h, .Popup)
	_, has_hi := chrome_surface(h, .Highlight)
	if !has_popup && !has_hi {
		return
	}
	ch := host_chrome(h)
	m := menu_metrics(h)
	_, scale_y := host_render_scale(h)
	vp_w := h.viewport.width > 0 ? h.viewport.width : 960
	vp_h := h.viewport.height > 0 ? h.viewport.height : 540
	for menu, mi in h.app.menus[:menu_bar_count(h)] {
		if h.menu.kind == .Menu_Bar && h.menu.menu_index == mi {
			continue // painted, so already noted
		}
		items := menu.items
		if len(items) == 0 {
			continue
		}
		tr := menu_bar_title_rect(h, mi)
		w := min(menu_items_width(h, items), vp_w)
		ht := min(f32(len(items)) * m.item_h + m.popup_pad_y * 2, vp_h)
		x := clamp(tr.x, 0, max(vp_w - w, 0))
		y := min(m.bar_h, max(vp_h - ht, 0))
		popup := dagda.Rect{x, y, w, ht}
		gutter := menu_items_leading_gutter(h, items) ? m.check_gutter : 0
		for item, i in items {
			if !item.enabled {
				continue
			}
			ir := dagda.Rect{popup.x + 2, popup.y + m.popup_pad_y + f32(i) * m.item_h, max(popup.width - 4, 0), m.item_h}
			disp := menu_display_text_temp(item.text)
			tx := ir.x + m.item_pad_x - 2 + gutter
			ty := optical_text_y(&h.font, ir, m.font_px, m.face, scale_y)
			right := popup.x + popup.width - m.item_pad_x
			if menu_item_is_submenu(h, item.info.id) {
				right -= m.arrow_col
			}
			text_rect := chrome_text_rect(h, disp, tx, ty, right - tx, m.font_px, m.face)
			n := Chrome_Text_Note{part = "menu.item", id = item.info.id, text_rect = text_rect, px = m.font_px}
			n.text_len = copy(n.text_buf[:], disp)
			if has_popup {
				n.slot, n.control, n.color = .Popup, popup, ch.text
				_, _ = append(out, n)
			}
			if has_hi {
				n.slot, n.control, n.color = .Highlight, ir, ch.highlight_text
				_, _ = append(out, n)
			}
		}
	}
}

// Chrome_Contrast is one measured note.
@(private = "package")
Chrome_Contrast :: struct {
	note:     Chrome_Text_Note,
	contrast: f64,
	worst:    sdl.Color, // the surface pixel (over the backdrop) the text is least readable on
	required: f64,
}

// chrome_contrast_audit measures the text noted in the last frame, plus the
// closed menu bar menus, against the chrome surfaces (see
// surface_text_contrast). Nothing is measured when no chrome surface paints.
@(private = "package")
chrome_contrast_audit :: proc(h: ^Host, out: ^[dynamic]Chrome_Contrast) {
	notes := make([dynamic]Chrome_Text_Note, 0, len(h.chrome_text_notes) + 8, context.temp_allocator)
	for n in h.chrome_text_notes {
		_, _ = append(&notes, n)
	}
	closed := make([dynamic]Chrome_Text_Note, 0, 8, context.temp_allocator)
	chrome_notes_for_closed_menus(h, &closed)
	for n in closed {
		m := n
		m.open = false
		_, _ = append(&notes, m)
	}
	if len(notes) == 0 {
		return
	}
	scale_x, _ := host_render_scale(h)
	if !(scale_x > 0) {
		scale_x = 1
	}
	backdrop := host_palette(h).background.? or_else dagda.Color{22, 25, 32, 255}
	backdrop.a = 255
	for n in notes {
		surf, ok := chrome_surface(h, n.slot)
		if !ok {
			continue
		}
		rel := dagda.Rect{n.text_rect.x - n.control.x, n.text_rect.y - n.control.y, n.text_rect.width, n.text_rect.height}
		text := dagda.Color{n.color.r, n.color.g, n.color.b, n.color.a}
		ratio, worst, measured := surface_text_contrast(h, surf, text, {n.control.width, n.control.height}, rel, backdrop, scale_x)
		if !measured {
			continue
		}
		_, _ = append(out, Chrome_Contrast{
			note     = n,
			contrast = ratio,
			worst    = {worst.r, worst.g, worst.b, worst.a},
			required = n.px >= 24 ? 3 : 4.5,
		})
	}
}

// audit_write_chrome_text adds "chrome_text":[{"surface","role","id",
// "text","open","color","background","bounds","surface_bounds","contrast",
// "required"}] to the final-frame audit (docs/verify.md): each run of text
// on a chrome surface (bounds) and the surface rectangle it was measured on
// (surface_bounds), with its worst contrast. "background" is the surface pixel the
// text is least readable on; "open" is false for a closed menu measured at
// the size it opens at. The key is absent when no chrome surface paints.
@(private = "package")
audit_write_chrome_text :: proc(h: ^Host, b: ^strings.Builder) {
	if h == nil || h.renderer == nil || chrome_high_contrast(h) || !dagda.palette_has_chrome_surface(host_palette(h)) {
		return
	}
	// The notes come from painting: force a full paint of the current state so
	// every chrome surface on screen records its notes (even after a partial or
	// zero-dirty-tile frame), without overwriting the live frame's damage stats.
	saved_last := h.damage.last
	saved_was_partial := h.damage.last_was_partial
	damage_invalidate_all(&h.damage)
	host_draw(h)
	h.damage.last = saved_last
	h.damage.last_was_partial = saved_was_partial
	found := make([dynamic]Chrome_Contrast, 0, 16, context.temp_allocator)
	chrome_contrast_audit(h, &found)
	if len(found) == 0 {
		return
	}
	strings.write_string(b, `,"chrome_text":[`)
	for c, i in found {
		if i > 0 {
			strings.write_byte(b, ',')
		}
		n := c.note
		strings.write_string(b, `{"surface":`)
		driver.write_json_string(b, dagda.chrome_surface_slot_name(n.slot))
		strings.write_string(b, `,"role":`)
		driver.write_json_string(b, n.part)
		strings.write_string(b, `,"id":`)
		if n.id != 0 {
			strings.write_u64(b, u64(n.id))
		} else {
			strings.write_string(b, "null")
		}
		strings.write_string(b, `,"text":`)
		driver.write_json_string(b, string(n.text_buf[:n.text_len]))
		strings.write_string(b, n.open ? `,"open":true` : `,"open":false`)
		strings.write_string(b, `,"color":`)
		driver.write_rgba(b, {n.color.r, n.color.g, n.color.b, n.color.a})
		strings.write_string(b, `,"background":`)
		driver.write_rgba(b, {c.worst.r, c.worst.g, c.worst.b, c.worst.a})
		strings.write_string(b, `,"bounds":`)
		audit_write_rect(b, n.text_rect)
		strings.write_string(b, `,"surface_bounds":`)
		audit_write_rect(b, n.control)
		// Rounded down, so a ratio just under what is required never reads as enough.
		fmt.sbprintf(b, `,"contrast":%.2f,"required":%.1f}`, math.floor(c.contrast * 100) / 100, c.required)
	}
	strings.write_byte(b, ']')
}

// --- Driver reports ------------------------------------------------------

// chrome_surface_reports appends a Surface_Report for each chrome element
// of the driver frame a chrome surface paints under: menu titles on the bar
// (or the highlight, when open), rows of open menus, submenus and dropdown
// lists (the highlight on the highlighted row, else the popup), and the
// swatches of an open colour picker. Nothing is added when no chrome
// surface paints, so other apps keep their tree JSON.
@(private = "package")
chrome_surface_reports :: proc(h: ^Host) {
	if h == nil || chrome_high_contrast(h) {
		return
	}
	pal := host_palette(h)
	if !dagda.palette_has_chrome_surface(pal) {
		return
	}
	bar, has_bar := dagda.palette_chrome_surface(pal, .Bar)
	popup, has_popup := dagda.palette_chrome_surface(pal, .Popup)
	hi, has_hi := dagda.palette_chrome_surface(pal, .Highlight)
	add :: proc(h: ^Host, id: dagda.Object_Id, slot: dagda.Chrome_Surface_Slot, surf: dagda.Surface) {
		_, _ = append(&h.surface_reports, dagda.Surface_Report{
			id = id, state = .Normal, has_surface = true, surface = surf, chrome = slot,
		})
	}
	row :: proc(h: ^Host, id: dagda.Object_Id, lit: bool, popup, hi: dagda.Surface, has_popup, has_hi: bool) {
		if lit {
			if has_hi {
				add(h, id, .Highlight, hi)
			}
		} else if has_popup {
			add(h, id, .Popup, popup)
		}
	}

	// Titles: the driver frame lists them in bar order, role "menu.title".
	if menu_bar_visible(h) && (has_bar || has_hi) {
		i := 0
		for el in h.driver_frame.elements {
			if !el.window_overlay || el.info.role != "menu.title" {
				continue
			}
			active := (h.menu.kind == .Menu_Bar && h.menu.menu_index == i) ||
				(h.keytips.active && !menu_is_open(&h.menu) && h.keytips.bar_focus == i)
			if active {
				if has_hi {
					add(h, el.info.id, .Highlight, hi)
				}
			} else if has_bar {
				add(h, el.info.id, .Bar, bar)
			}
			i += 1
		}
	}
	if !has_popup && !has_hi {
		return
	}
	if menu_is_open(&h.menu) {
		for level in 0 ..= h.menu.depth {
			lit_index, has_lit, _ := menu_level_highlight(h, level)
			for item, i in menu_level_items(h, level) {
				row(h, item.info.id, item.enabled && has_lit && lit_index == i, popup, hi, has_popup, has_hi)
			}
		}
	}
	if e, ok := dropdown_open_entry(h); ok {
		dd_popup, rows := dropdown_popup_rect(h)
		for o, i in e.options {
			if dropdown_row_rect(h, dd_popup, rows, i).width <= 0 {
				continue
			}
			lit := dropdown_option_choosable(e, i) && h.popup.has_highlighted && h.popup.highlighted == i
			row(h, o.info.id, lit, popup, hi, has_popup, has_hi)
		}
	}
	if e, ok := color_open_entry(h); ok && !h.color_popup.custom && has_popup {
		for sw in e.swatches {
			add(h, sw.info.id, .Popup, popup)
		}
	}
}

// chrome_rect_px_clip is rect in output pixels, rounded out, for a clip.
@(private = "package")
chrome_rect_px_clip :: proc(rect: dagda.Rect, scale_x, scale_y: f32, win_clip: sdl.Rect) -> sdl.Rect {
	px := scale_frect({rect.x, rect.y, rect.width, rect.height}, scale_x, scale_y)
	x0 := max(i32(math.floor(px.x)), win_clip.x)
	y0 := max(i32(math.floor(px.y)), win_clip.y)
	x1 := min(i32(math.ceil(px.x + px.w)), win_clip.x + win_clip.w)
	y1 := min(i32(math.ceil(px.y + px.h)), win_clip.y + win_clip.h)
	return {x = x0, y = y0, w = max(x1 - x0, 0), h = max(y1 - y0, 0)}
}
