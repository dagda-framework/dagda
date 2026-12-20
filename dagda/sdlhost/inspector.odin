package sdlhost

import "core:fmt"
import "core:math"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// The development inspector (#184, docs/inspector.md): point at an element
// in the running window and see what it is.
//
// Compiled in only with -define:DAGDA_INSPECTOR=true. Without it the state
// below is zero-sized, every hook returns at once, the shortcut reaches the
// app as before, and the "inspector" driver ops are not registered.
//
// Primary+Shift+I (Ctrl on Linux and Windows, Cmd on macOS), or the driver op
// {"op":"inspector-set","open":true}, opens it in picking mode:
//
//   - The element under the pointer is outlined with its drawn bounds.
//     A click selects it; the panel lists its object ID, role, kind, text,
//     declared, window and drawn bounds, style, focus state and the source
//     line that declared it (#168, with -define:DAGDA_SOURCE_LOCATIONS=true).
//   - While it is open, pointer, wheel, key, text and IME input, and drops,
//     go to the inspector and never to the app: a pick does not click, focus
//     or type into what it points at. Window events (resize, focus, theme)
//     are handled as usual.
//   - Escape or the shortcut closes it. The app's focus, text-editing focus,
//     caret and selection are as they were; text input restarts on the
//     focused field if it is still there and still focused, and the
//     pointer's hover is re-delivered where it now is.
//   - It does not open over a live IME composition, which would lose the
//     uncommitted text: the shortcut then reaches the app unchanged (as in a
//     release build) and inspector-set is refused with Busy_Composing.
INSPECTOR_ENABLED :: #config(DAGDA_INSPECTOR, false)

when INSPECTOR_ENABLED {
	Inspector_State :: struct {
		open:               bool,
		hover_id:           dagda.Object_Id,
		has_hover:          bool,
		selected_id:        dagda.Object_Id,
		has_selected:       bool,
		restart_text_input: bool,  // text input was running when it opened
		swallow_key_up:     sdl.Keycode, // the closing key's release stays out of the app
	}
} else {
	Inspector_State :: struct {}
}

INSPECTOR_HOVER_COLOR :: sdl.Color{56, 189, 248, 255}
INSPECTOR_HOVER_FILL :: sdl.Color{56, 189, 248, 48}
INSPECTOR_SELECTED_COLOR :: sdl.Color{244, 114, 182, 255}
INSPECTOR_PANEL_BG :: sdl.Color{17, 24, 39, 236}
INSPECTOR_PANEL_BORDER :: sdl.Color{148, 163, 184, 255}
INSPECTOR_KEY_COLOR :: sdl.Color{148, 163, 184, 255}
INSPECTOR_VALUE_COLOR :: sdl.Color{241, 245, 249, 255}
INSPECTOR_FONT_PX :: f32(13)
INSPECTOR_LINE_H :: f32(18)
INSPECTOR_PAD :: f32(8)
INSPECTOR_KEY_W :: f32(64)
INSPECTOR_MARGIN :: f32(8)
INSPECTOR_TEXT_MAX :: 40 // characters of an element's text the panel shows

// inspector_is_toggle reports the primary+Shift+I press that opens and
// closes the inspector.
@(private = "package")
inspector_is_toggle :: proc(ev: ^sdl.Event) -> bool {
	if ev.type != .KEY_DOWN || ev.key.repeat || ev.key.key != sdl.K_I {
		return false
	}
	mod := ev.key.mod
	shift := mod & {.LSHIFT, .RSHIFT} != {}
	alt := mod & {.LALT, .RALT} != {}
	return has_primary_modifier(mod) && shift && !alt
}

// inspector_handle_event sees every window event before the host does. It
// returns true for an event the inspector took, which nothing else sees.
@(private = "package")
inspector_handle_event :: proc(h: ^Host, ev: ^sdl.Event) -> bool {
	when !INSPECTOR_ENABLED {
		return false
	} else {
		ins := &h.inspector
		if ev.type == .KEY_UP && ins.swallow_key_up != 0 && ev.key.key == ins.swallow_key_up {
			ins.swallow_key_up = 0
			return true
		}
		if !ins.open {
			// Refused over a live composition: the key goes on to the app.
			if inspector_is_toggle(ev) && inspector_open(h) {
				ins.swallow_key_up = sdl.K_I
				return true
			}
			return false
		}
		#partial switch ev.type {
		case .KEY_DOWN:
			if inspector_is_toggle(ev) || (ev.key.key == sdl.K_ESCAPE && !ev.key.repeat) {
				key := ev.key.key
				inspector_close(h)
				ins.swallow_key_up = key
			}
			return true
		case .KEY_UP, .TEXT_EDITING, .TEXT_INPUT, .MOUSE_WHEEL, .PINCH_BEGIN, .PINCH_UPDATE, .PINCH_END,
		     .DROP_BEGIN, .DROP_POSITION, .DROP_FILE, .DROP_TEXT, .DROP_COMPLETE, .MOUSE_BUTTON_UP,
		     .WINDOW_MOUSE_ENTER:
			return true
		case .WINDOW_MOUSE_LEAVE:
			ins.has_hover = false
			h.needs_redraw = true
			return true
		case .MOUSE_MOTION:
			inspector_hover_at(h, {ev.motion.x, ev.motion.y})
			return true
		case .MOUSE_BUTTON_DOWN:
			inspector_hover_at(h, {ev.button.x, ev.button.y})
			if ev.button.button == sdl.BUTTON_LEFT && ins.has_hover {
				ins.selected_id, ins.has_selected = ins.hover_id, true
			}
			return true
		}
		return false
	}
}

// inspector_is_open reports whether picking mode is on.
@(private = "package")
inspector_is_open :: proc(h: ^Host) -> bool {
	when INSPECTOR_ENABLED {
		return h.inspector.open
	} else {
		return false
	}
}

when INSPECTOR_ENABLED {
	// inspector_open starts picking, and reports false (changing nothing)
	// over a live IME composition. The app keeps its focus and editing state;
	// a press or drag in progress is cancelled so no half-gesture is left in
	// the app, and OS text input stops so the IME does not compose behind
	// the inspector.
	@(private = "package")
	inspector_open :: proc(h: ^Host) -> bool {
		ins := &h.inspector
		if ins.open {
			return true
		}
		if host_active_composition(h).active {
			return false
		}
		ins.open = true
		ins.has_hover = false
		ins.has_selected = false
		host_clear_pressed_on_cancel(h)
		ins.restart_text_input = false
		if h.ime_window != nil && sdl.TextInputActive(h.ime_window) {
			_ = sdl.StopTextInput(h.ime_window)
			ins.restart_text_input = true
		}
		_ = hover_set_cursor(h, .Default)
		// Outline what is under the pointer already, before it moves.
		if h.window != nil && sdl.GetMouseFocus() == h.window {
			x, y: f32
			mouse_state_logical(h.window, &x, &y)
			inspector_hover_at(h, {x, y})
		}
		h.needs_redraw = true
		return true
	}

	// inspector_close ends picking and gives input back to the app as it was.
	@(private = "package")
	inspector_close :: proc(h: ^Host) {
		ins := &h.inspector
		if !ins.open {
			return
		}
		ins.open = false
		ins.has_hover = false
		ins.has_selected = false
		if ins.restart_text_input && h.ime_window != nil && inspector_text_input_owner(h) {
			_ = sdl.StartTextInput(h.ime_window)
			text_edit_update_ime_area(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets)
		}
		ins.restart_text_input = false
		// Shift releases went to the inspector: take the keyboard's real state.
		mods := sdl.GetModState()
		h.lshift_held = .LSHIFT in mods
		h.rshift_held = .RSHIFT in mods
		// The pointer moved without the app seeing it: deliver where it is now.
		if h.window != nil && sdl.GetMouseFocus() == h.window {
			mouse_state_logical(h.window, &h.hover.point.x, &h.hover.point.y)
			h.hover.has_point, h.hover.outside, h.hover.pending = true, false, true
		}
		h.hover.refresh_cursor = true
		h.needs_redraw = true
	}

	// inspector_text_input_owner reports whether something still wants text
	// input when the inspector closes: the field that had editing focus, if a
	// rebuild has not removed it or taken its focus meanwhile, or an open
	// colour picker that started text input for its fields.
	@(private = "package")
	inspector_text_input_owner :: proc(h: ^Host) -> bool {
		te := &h.text_edit
		if te.focused {
			_, exists := dagda.find(h.frame, te.active_id)
			return exists && text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, te.active_id)
		}
		return h.color_popup.started_input
	}

	@(private = "file")
	inspector_hover_at :: proc(h: ^Host, p: [2]f32) {
		id, ok := inspector_pick(h, p)
		h.inspector.hover_id, h.inspector.has_hover = id, ok
		h.needs_redraw = true
	}
}

when INSPECTOR_ENABLED {
// inspector_pick returns the element at logical point p as the pointer
// would hit it: dagda.hit_test decides (window chrome first, then the
// topmost element whose rotated geometry contains p, inside its zoom and
// scroll clips), so the inspector and a click always agree. Frame and
// Handle decorations, which hit-testing passes through, are picked only
// where nothing else is hit, by the same geometry and clips.
@(private = "package")
inspector_pick :: proc(h: ^Host, at: [2]f32) -> (id: dagda.Object_Id, ok: bool) {
	frame := host_driver_frame(h)^
	p := dagda.Point{at.x, at.y}
	if hit, found := dagda.hit_test(frame, p); found {
		return hit, true
	}
	if frame.has_canvas {
		t := frame.transform
		fitted := dagda.Rect{x = t.offset.x, y = t.offset.y, width = t.canvas.width * t.scale, height = t.canvas.height * t.scale}
		if !dagda.contains(fitted, p) {
			return 0, false
		}
	}
	#reverse for el in frame.elements {
		if el.window_overlay || !dagda.is_decoration(el.kind) {
			continue
		}
		if el.zoomed && frame.has_zoom && !dagda.contains(frame.zoom_clip_window, p) {
			continue
		}
		if el.has_clip && !dagda.contains(el.clip_window, p) {
			continue
		}
		if dagda.contains_rotated(dagda.line_extent_bounds(frame, el), p, dagda.rotation_of(frame, el.info.id)) {
			return el.info.id, true
		}
	}
	return 0, false
}

@(private = "file")
kind_name :: proc(k: dagda.Element_Kind) -> string {
	switch k {
	case .Label:     return "label"
	case .Button:    return "button"
	case .Frame:     return "frame"
	case .Handle:    return "handle"
	case .Rectangle: return "rectangle"
	case .Ellipse:   return "ellipse"
	case .Line:      return "line"
	case .Image:     return "image"
	case .Path:      return "path"
	case .Custom:      return "custom"
	}
	return "element"
}

@(private = "file")
rect_text :: proc(r: dagda.Rect) -> string {
	return fmt.tprintf("x %v  y %v  w %v  h %v", r.x, r.y, r.width, r.height)
}

// Inspector_Line is one row of the panel: a key and its value.
Inspector_Line :: struct {
	key, value: string,
}

// inspector_lines describes element id as the panel shows it, in
// context.temp_allocator.
@(private = "package")
inspector_lines :: proc(h: ^Host, id: dagda.Object_Id) -> []Inspector_Line {
	frame := host_driver_frame(h)^
	el, found := dagda.find(frame, id)
	out: [dynamic]Inspector_Line
	out.allocator = context.temp_allocator
	if !found {
		append(&out, Inspector_Line{"id", fmt.tprintf("#%d (no longer in the frame)", u64(id))})
		return out[:]
	}
	append(&out, Inspector_Line{"id", fmt.tprintf("#%d", u64(id))})
	append(&out, Inspector_Line{"role", len(el.info.role) > 0 ? el.info.role : "(none)"})

	kind := strings.builder_make(context.temp_allocator)
	strings.write_string(&kind, kind_name(el.kind))
	editable := text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, id)
	mf, is_masked := dagda.masked_field_of(frame, id)
	if editable {
		strings.write_string(&kind, ", editable")
		if is_masked {
			strings.write_string(&kind, mf.revealed ? ", masked (revealed)" : ", masked")
		} else if text_edit_is_multiline(h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets, id) {
			strings.write_string(&kind, ", multiline")
		}
	} else if is_masked {
		strings.write_string(&kind, mf.revealed ? ", masked (revealed)" : ", masked")
	}
	if el.window_overlay {
		strings.write_string(&kind, ", host chrome")
	}
	if .Activate in el.actions {
		strings.write_string(&kind, ", activates")
	}
	if el.disabled {
		strings.write_string(&kind, ", disabled")
	}
	append(&out, Inspector_Line{"kind", strings.to_string(kind)})

	if is_masked {
		append(&out, Inspector_Line{"text", fmt.tprintf("(masked, %d characters)", dagda.grapheme_count(el.text))})
	} else if len(el.text) > 0 {
		t := strings.builder_make(context.temp_allocator)
		strings.write_byte(&t, '"')
		n := 0
		for r in el.text {
			if n == INSPECTOR_TEXT_MAX {
				strings.write_string(&t, "…")
				break
			}
			switch r {
			case '\n': strings.write_string(&t, "⏎")
			case '\t': strings.write_string(&t, "⇥")
			case:      strings.write_rune(&t, r)
			}
			n += 1
		}
		strings.write_byte(&t, '"')
		append(&out, Inspector_Line{"text", strings.to_string(t)})
	}

	if frame.has_canvas && !el.window_overlay {
		append(&out, Inspector_Line{"declared", rect_text(el.canvas_bounds)})
		append(&out, Inspector_Line{"window", rect_text(el.bounds)})
	} else {
		append(&out, Inspector_Line{"declared", rect_text(el.bounds)})
	}
	info, has_info := host_view_info(h)
	if has_info {
		v := driver.element_view(frame, info, el)
		if v.visible {
			append(&out, Inspector_Line{"drawn", rect_text(v.drawn)})
		} else {
			append(&out, Inspector_Line{"drawn", "not painted"})
		}
	}

	style := strings.builder_make(context.temp_allocator)
	if ls := dagda.label_style_of(frame, id); dagda.label_style_is_set(ls) {
		if a, ok := ls.align.?; ok { fmt.sbprintf(&style, "align %v, ", a) }
		if a, ok := ls.valign.?; ok { fmt.sbprintf(&style, "valign %v, ", a) }
		if s, ok := dagda.label_style_font_size(ls); ok { fmt.sbprintf(&style, "size %v, ", s) }
		if c, ok := ls.color.?; ok { fmt.sbprintf(&style, "color #%02x%02x%02x%02x, ", c.r, c.g, c.b, c.a) }
		if b, ok := ls.box.?; ok { fmt.sbprintf(&style, "box %v, ", b) }
	}
	if bs, has := dagda.button_style_of(frame, id); has {
		if f, ok := bs.fill.?; ok { fmt.sbprintf(&style, "fill #%02x%02x%02x%02x, ", f.r, f.g, f.b, f.a) }
		if c, ok := bs.text.?; ok { fmt.sbprintf(&style, "text #%02x%02x%02x%02x, ", c.r, c.g, c.b, c.a) }
		if s, ok := bs.font_size.?; ok { fmt.sbprintf(&style, "size %v, ", s) }
	}
	if fs, has := dagda.field_font_size_of(frame, id); has {
		fmt.sbprintf(&style, "size %v, ", fs)
	}
	if sh, ok := dagda.shadow_of(frame, id); ok { // #310
		fmt.sbprintf(&style, "shadow %v,%v blur %v spread %v #%02x%02x%02x%02x, ", sh.offset.x, sh.offset.y, sh.blur, sh.spread, sh.color.r, sh.color.g, sh.color.b, sh.color.a)
	}
	if fam := dagda.text_family_of(frame, id); len(fam) > 0 {
		fmt.sbprintf(&style, "family %s, ", fam)
	}
	if st, has := dagda.styled_text_of(frame, id); has && len(st.spans) > 0 {
		fmt.sbprintf(&style, "%d styled runs, ", len(st.spans))
	}
	s := strings.to_string(style)
	append(&out, Inspector_Line{"style", len(s) > 0 ? s[:len(s) - 2] : "default"})

	focus := strings.builder_make(context.temp_allocator)
	if h.focus.has_focus && h.focus.focused_id == id {
		strings.write_string(&focus, "keyboard focus, ")
	}
	if h.text_edit.focused && h.text_edit.active_id == id {
		sess := &h.text_edit.session
		if sess.anchor == sess.caret {
			fmt.sbprintf(&focus, "editing, caret %d, ", sess.caret)
		} else {
			fmt.sbprintf(&focus, "editing, selection %d-%d, ", min(sess.anchor, sess.caret), max(sess.anchor, sess.caret))
		}
	}
	f := strings.to_string(focus)
	append(&out, Inspector_Line{"focus", len(f) > 0 ? f[:len(f) - 2] : "none"})

	if src, has := dagda.source_location_of(frame, id); has {
		append(&out, Inspector_Line{"source", fmt.tprintf("%s:%d:%d", inspector_short_path(src.file), src.line, src.column)})
	} else if dagda.SOURCE_LOCATIONS_ENABLED {
		append(&out, Inspector_Line{"source", "not recorded (declare it with dagda.annotate_*)"})
	} else {
		append(&out, Inspector_Line{"source", "build with -define:DAGDA_SOURCE_LOCATIONS=true"})
	}
	return out[:]
}

// inspector_short_path shows a source path from the repository (or its last
// three components) with '/' separators on every platform, so it fits the
// panel. The driver's inspect object reports the path whole, as recorded.
@(private = "package")
inspector_short_path :: proc(path: string) -> string {
	p, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
	if info, dev := build_info(); dev {
		for root in ([?]string{info.dagda_root, info.source_dir}) {
			r, _ := strings.replace_all(root, "\\", "/", context.temp_allocator)
			if len(r) > 0 && strings.has_prefix(p, r) {
				if rest := strings.trim_left(p[len(r):], "/"); len(rest) > 0 {
					return rest
				}
			}
		}
	}
	parts := 0
	#reverse for c, i in p {
		if c == '/' {
			parts += 1
			if parts == 3 { return p[i + 1:] }
		}
	}
	return p
}
}

// inspector_draw paints the outlines and the panel over everything else.
@(private = "package")
inspector_draw :: proc(h: ^Host, scale_x, scale_y: f32) {
	when INSPECTOR_ENABLED {
		ins := &h.inspector
		if !ins.open {
			return
		}
		r := h.renderer
		frame := host_driver_frame(h)^
		info, has_info := host_view_info(h)
		if !has_info {
			return
		}
		old_blend: sdl.BlendMode
		_ = sdl.GetRenderDrawBlendMode(r, &old_blend)
		sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)
		defer sdl.SetRenderDrawBlendMode(r, old_blend)
		host_reset_clip(h)

		target_rect: Maybe(dagda.Rect)
		outline :: proc(r: ^sdl.Renderer, rect: dagda.Rect, col: sdl.Color, fill: Maybe(sdl.Color), sx, sy: f32) {
			box := scale_frect({rect.x, rect.y, rect.width, rect.height}, sx, sy)
			if f, ok := fill.?; ok {
				sdl.SetRenderDrawColor(r, f.r, f.g, f.b, f.a)
				fill_rect_snapped(r, box)
			}
			sdl.SetRenderDrawColor(r, col.r, col.g, col.b, col.a)
			stroke_rect_snapped(r, box)
			inner := sdl.FRect{box.x + 1, box.y + 1, max(box.w - 2, 0), max(box.h - 2, 0)}
			stroke_rect_snapped(r, inner)
		}
		if ins.has_hover {
			if el, ok := dagda.find(frame, ins.hover_id); ok {
				v := driver.element_view(frame, info, el)
				if v.visible {
					outline(r, v.drawn, INSPECTOR_HOVER_COLOR, INSPECTOR_HOVER_FILL, scale_x, scale_y)
					target_rect = v.drawn
				}
			}
		}
		if ins.has_selected {
			if el, ok := dagda.find(frame, ins.selected_id); ok {
				v := driver.element_view(frame, info, el)
				if v.visible {
					outline(r, v.drawn, INSPECTOR_SELECTED_COLOR, nil, scale_x, scale_y)
					target_rect = v.drawn
				}
			}
		}

		lines: []Inspector_Line
		switch {
		case ins.has_selected: lines = inspector_lines(h, ins.selected_id)
		case ins.has_hover:    lines = inspector_lines(h, ins.hover_id)
		case:
			hint := [?]Inspector_Line{{"inspector", "point at an element, click to select, Esc to close"}}
			lines = hint[:]
		}

		value_w: f32
		for l in lines {
			value_w = max(value_w, font_measure_width(&h.font, l.value, INSPECTOR_FONT_PX))
		}
		win := info.window
		w := min(INSPECTOR_PAD * 2 + INSPECTOR_KEY_W + math.ceil(value_w), max(win.width - 2 * INSPECTOR_MARGIN, 40))
		ph := INSPECTOR_PAD * 2 + INSPECTOR_LINE_H * f32(len(lines))
		// Below the element, above it, or in a corner: whichever covers the
		// least of it (the first, on a tie), kept inside the window.
		pos := [2]f32{win.width - w - INSPECTOR_MARGIN, win.height - ph - INSPECTOR_MARGIN}
		if t, ok := target_rect.?; ok {
			candidates := [6][2]f32{
				{t.x + t.width - w, t.y + t.height + INSPECTOR_MARGIN},
				{t.x + t.width - w, t.y - ph - INSPECTOR_MARGIN},
				{win.width - w - INSPECTOR_MARGIN, win.height - ph - INSPECTOR_MARGIN},
				{INSPECTOR_MARGIN, win.height - ph - INSPECTOR_MARGIN},
				{win.width - w - INSPECTOR_MARGIN, INSPECTOR_MARGIN},
				{INSPECTOR_MARGIN, INSPECTOR_MARGIN},
			}
			best := f32(-1)
			for cand in candidates {
				c := [2]f32{clamp(cand.x, 0, max(win.width - w, 0)), clamp(cand.y, 0, max(win.height - ph, 0))}
				ox := max(min(c.x + w, t.x + t.width) - max(c.x, t.x), 0)
				oy := max(min(c.y + ph, t.y + t.height) - max(c.y, t.y), 0)
				if covered := ox * oy; best < 0 || covered < best {
					best, pos = covered, c
				}
			}
		}
		pos = {max(pos.x, 0), max(pos.y, 0)}
		box := scale_frect({pos.x, pos.y, w, ph}, scale_x, scale_y)
		clip := sdl.Rect{x = i32(math.floor(box.x)), y = i32(math.floor(box.y)), w = i32(math.ceil(box.w)), h = i32(math.ceil(box.h))}
		sdl.SetRenderDrawColor(r, INSPECTOR_PANEL_BG.r, INSPECTOR_PANEL_BG.g, INSPECTOR_PANEL_BG.b, INSPECTOR_PANEL_BG.a)
		fill_rect_snapped(r, box)
		sdl.SetRenderDrawColor(r, INSPECTOR_PANEL_BORDER.r, INSPECTOR_PANEL_BORDER.g, INSPECTOR_PANEL_BORDER.b, INSPECTOR_PANEL_BORDER.a)
		stroke_rect_snapped(r, box)
		host_set_clip(h, clip)
		y := pos.y + INSPECTOR_PAD
		for l in lines {
			x := pos.x + INSPECTOR_PAD
			_ = font_draw_text(&h.font, r, l.key, x, y, INSPECTOR_FONT_PX, INSPECTOR_KEY_COLOR, scale_x, scale_y)
			_ = font_draw_text(&h.font, r, l.value, x + INSPECTOR_KEY_W, y, INSPECTOR_FONT_PX, INSPECTOR_VALUE_COLOR, scale_x, scale_y)
			y += INSPECTOR_LINE_H
		}
		host_reset_clip(h)
	}
}

// Driver ops (registered only in inspector builds):
//
//   {"op":"inspector"}  Read. {"ok":true,"open":B,"hover":E|null,
//                       "selected":E|null}; E is the element as inspect
//                       reports it (with "source" when recorded) plus
//                       "drawn" and "panel", the rows the panel shows.
//   {"op":"inspector-set","open":B,"select":ID}  Mutate (inspector state
//                       only; the app is not touched). Either key may be
//                       left out; selecting opens the inspector.
@(private = "package")
inspector_register_ops :: proc(srv: ^driver.Server, h: ^Host) -> driver.Host_Op_Error {
	when !INSPECTOR_ENABLED {
		return .None
	} else {
		if err := driver.server_register_op(srv, {name = "inspector", access = .Read, ctx = h, handle = inspector_op}); err != .None {
			return err
		}
		return driver.server_register_op(srv, {name = "inspector-set", access = .Mutate, ctx = h, handle = inspector_op})
	}
}

when INSPECTOR_ENABLED {
	@(private = "package")
	inspector_op :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (reply: string, applied: bool) {
		h := (^Host)(ctx)
		if req.op != "inspector-set" {
			return inspector_state_json(h), false
		}
		// The whole request is checked before anything changes.
		open: Maybe(bool)
		if v, has := req.obj["open"]; has {
			b, is_bool := v.(bool)
			if !is_bool {
				return driver.reply_error("Malformed_Request"), false
			}
			open = b
		}
		select: Maybe(dagda.Object_Id)
		if _, has := req.obj["select"]; has {
			raw, found, ok := driver.extract_top_level_u64(req.line, "select")
			if !found || !ok {
				return driver.reply_error("Malformed_Request"), false
			}
			select = dagda.Object_Id(raw)
		}
		_, has_open := open.?
		id, has_select := select.?
		if !has_open && !has_select {
			return driver.reply_error("Malformed_Request"), false // nothing to set
		}
		if has_select && !(open.? or_else true) {
			return driver.reply_error("Malformed_Request"), false // select while closing
		}
		if has_select {
			if _, exists := dagda.find(host_driver_frame(h)^, id); !exists {
				return driver.reply_error("Unknown_Object"), false
			}
		}
		if open.? or_else true {
			if !inspector_open(h) {
				return driver.reply_error("Busy_Composing"), false
			}
			if has_select {
				h.inspector.selected_id, h.inspector.has_selected = id, true
			}
		} else {
			inspector_close(h)
		}
		h.needs_redraw = true
		return inspector_state_json(h), false
	}

	@(private = "package")
	inspector_state_json :: proc(h: ^Host) -> string {
		ins := &h.inspector
		b: strings.Builder
		strings.builder_init(&b)
		fmt.sbprintf(&b, `{{"ok":true,"open":%v,"hover":`, ins.open)
		inspector_write_element(&b, h, ins.hover_id, ins.open && ins.has_hover)
		strings.write_string(&b, `,"selected":`)
		inspector_write_element(&b, h, ins.selected_id, ins.open && ins.has_selected)
		strings.write_byte(&b, '}')
		return strings.to_string(b)
	}

	@(private = "file")
	inspector_write_element :: proc(b: ^strings.Builder, h: ^Host, id: dagda.Object_Id, present: bool) {
		frame := host_driver_frame(h)^
		el, found := dagda.find(frame, id)
		if !present || !found {
			strings.write_string(b, "null")
			return
		}
		driver.write_resolved_element(b, frame, el)
		_ = strings.pop_byte(b)
		strings.write_string(b, `,"drawn":`)
		info, has_info := host_view_info(h)
		v: driver.Element_View
		if has_info { v = driver.element_view(frame, info, el) }
		if v.visible {
			fmt.sbprintf(b, `{{"x":%v,"y":%v,"width":%v,"height":%v}}`, v.drawn.x, v.drawn.y, v.drawn.width, v.drawn.height)
		} else {
			strings.write_string(b, "null")
		}
		strings.write_string(b, `,"panel":{`)
		for l, i in inspector_lines(h, id) {
			if i > 0 { strings.write_byte(b, ',') }
			driver.write_json_string(b, l.key)
			strings.write_byte(b, ':')
			driver.write_json_string(b, l.value)
		}
		strings.write_string(b, "}}")
	}
}
