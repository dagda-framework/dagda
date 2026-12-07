package sdlhost

import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/driver"

// The final-frame audit (#165, docs/verify.md).
//
// `--final-frame DIR` writes three files for the frame a run ends on: after a
// headless settle (no --script), or after a --script finishes, whether it
// passed or failed:
//
//   DIR/frame.png   the window, as `capture` returns it
//   DIR/tree.json   the driver tree, as `tree` returns it
//   DIR/audit.json  what `dagda verify` checks and the tree cannot say:
//                   each element's platform accessibility role and name, and
//                   where its text is laid out against the box it is painted in
//
// The host measures text with the geometry it paints with (label_draw,
// button_draw, the text_edit layouts), so a label reported as overflowing is
// one whose glyphs are cut off or spill out of its box on screen. The audit
// reports measurements and the host's intent for the element; deciding what is
// a failure is the verifier's job.

// Text_Intent is what the host does with text that does not fit, by design.
Text_Intent :: enum {
	Fit,        // text is expected to fit its box: overflow is a defect
	Scrolls,    // an editable field or a scroll viewport: hidden text scrolls into view
	Elides,     // the host shortens it with an ellipsis (menu items)
	Unmeasured, // rotated text: the host does not measure it here (verify fails it unless allowed)
}

Text_Audit :: struct {
	intent:   Text_Intent,
	text:     dagda.Rect, // where the glyphs are laid out, unclipped (logical points)
	box:      dagda.Rect, // where they can be seen: the element's box inside its clip
	px:       f32,        // font size in logical points
	lines:    int,
	// How far the text reaches past box on each side (0 when inside).
	left, right, top, bottom: f32,
	// The reason the box is smaller than the element, when it is: "window",
	// "canvas", "scroll" or "zoom"; "" when the box is the element's bounds.
	clipped_by: string,
}

@(private = "file")
audit_role_name :: proc(role: Accessibility_Role) -> string {
	switch role {
	case .Auto:       return "auto"
	case .Heading:    return "heading"
	case .Paragraph:  return "paragraph"
	case .Button:     return "button"
	case .Text_Field: return "text_field"
	case .Label:      return "label"
	case .Menu:       return "menu"
	case .Menu_Item:  return "menu_item"
	}
	return "auto"
}

@(private = "file")
audit_intent_name :: proc(i: Text_Intent) -> string {
	switch i {
	case .Fit:        return "fit"
	case .Scrolls:    return "scrolls"
	case .Elides:     return "elides"
	case .Unmeasured: return "unmeasured"
	}
	return "unmeasured"
}

@(private = "file")
audit_intersect :: proc(a, b: dagda.Rect) -> dagda.Rect {
	x0 := max(a.x, b.x)
	y0 := max(a.y, b.y)
	x1 := min(a.x + a.width, b.x + b.width)
	y1 := min(a.y + a.height, b.y + b.height)
	return {x = x0, y = y0, width = max(x1 - x0, 0), height = max(y1 - y0, 0)}
}

// AUDIT_EPSILON is the overflow, in logical points, below which text is
// taken to fit: layout rounding, not lost glyphs.
AUDIT_EPSILON :: f32(0.5)

// audit_overflow fills the four overflow distances of text against box, and
// keeps clipped_by only when the clip is what cuts the text: text that also
// spills out of the element's own bounds overflows, whatever else clips it.
@(private = "file")
audit_overflow :: proc(a: ^Text_Audit, bounds: dagda.Rect) {
	a.left = max(a.box.x - a.text.x, 0)
	a.right = max((a.text.x + a.text.width) - (a.box.x + a.box.width), 0)
	a.top = max(a.box.y - a.text.y, 0)
	a.bottom = max((a.text.y + a.text.height) - (a.box.y + a.box.height), 0)
	past_bounds := a.text.x < bounds.x - AUDIT_EPSILON || a.text.y < bounds.y - AUDIT_EPSILON ||
	               a.text.x + a.text.width > bounds.x + bounds.width + AUDIT_EPSILON ||
	               a.text.y + a.text.height > bounds.y + bounds.height + AUDIT_EPSILON
	if past_bounds {
		a.clipped_by = ""
	}
}

// audit_lines measures hard-broken lines: the widest line and the count.
@(private = "file")
audit_lines :: proc(h: ^Host, text: string, px: f32) -> (widest: f32, count: int) {
	start := 0
	for i := 0; i <= len(text); i += 1 {
		if i < len(text) && text[i] != '\n' && text[i] != '\r' {
			continue
		}
		widest = max(widest, font_measure_width(&h.font, text[start:i], px))
		count += 1
		if i < len(text) && text[i] == '\r' && i + 1 < len(text) && text[i + 1] == '\n' {
			i += 1
		}
		start = i + 1
	}
	return
}

// host_text_audit measures where el's text is laid out, with the geometry
// the host paints it with. ok is false for an element with no text or that
// paints nothing.
host_text_audit :: proc(h: ^Host, el: dagda.Resolved_Element, view: driver.Element_View) -> (a: Text_Audit, ok: bool) {
	if len(el.text) == 0 || !view.visible || (el.kind != .Label && el.kind != .Button) {
		return {}, false
	}
	bounds := el.bounds
	zoomed := el.zoomed && h.frame.has_zoom
	a.box = audit_intersect(bounds, view.clip)
	shrunk := a.box.x > bounds.x + AUDIT_EPSILON || a.box.y > bounds.y + AUDIT_EPSILON ||
	          a.box.x + a.box.width < bounds.x + bounds.width - AUDIT_EPSILON ||
	          a.box.y + a.box.height < bounds.y + bounds.height - AUDIT_EPSILON
	if shrunk {
		window := dagda.Rect{width = h.viewport.width, height = h.viewport.height}
		switch {
		case el.has_clip && !el.window_overlay:
			a.clipped_by = "scroll"
		case zoomed:
			a.clipped_by = "zoom"
		case h.frame.has_canvas && !el.window_overlay && audit_intersect(bounds, window) == bounds:
			a.clipped_by = "canvas"
		case:
			a.clipped_by = "window"
		}
	}
	if dagda.rotation_of(h.frame, el.info.id) != 0 {
		a.intent = .Unmeasured
		return a, true
	}
	editable := el.kind == .Label && text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, el.info.id)
	multiline := editable && text_edit_is_multiline(h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets, el.info.id)
	if editable {
		// An editable field scrolls its text under the caret: text past its
		// edges is reachable, not lost.
		a.intent = .Scrolls
		if multiline {
			tx, ty, px, line_h, _, _ := text_edit_multiline_layout(h.frame, bounds, el.zoomed)
			widest, count := audit_lines(h, el.text, px)
			a.px, a.lines = px, count
			a.text = {x = tx, y = ty, width = widest, height = f32(count - 1) * line_h + px}
		} else {
			tx, ty, px := text_edit_layout(h.frame, bounds, el.zoomed)
			a.px, a.lines = px, 1
			a.text = {x = tx, y = ty, width = font_measure_width(&h.font, el.text, px), height = px}
		}
		audit_overflow(&a, bounds)
		return a, true
	}
	if el.has_clip && !el.window_overlay {
		a.intent = .Scrolls
	}
	text_scale := frame_text_scale(h.frame, el.zoomed)

	if el.kind == .Button {
		style, styled := dagda.button_style_of(h.frame, el.info.id)
		dropdown, is_dropdown := dagda.dropdown_of(h.frame, el.info.id)
		_ = dropdown
		// As button_draw: only face fields lay the text out.
		styled = styled && !is_dropdown && dagda.button_style_face_is_set(style)
		px := max(18 * text_scale, 11)
		if styled {
			if size, has := style.font_size.?; has && size > 0 {
				px = max(size * frame_canvas_scale(h.frame, el.zoomed), 1)
			}
		}
		tw := font_measure_width(&h.font, el.text, px)
		tx := bounds.x + max((bounds.width - tw) * 0.5, 12)
		if styled {
			inset := max(style.inset.? or_else 12, 0) * (dagda.button_style_is_set(style) ? frame_canvas_scale(h.frame, el.zoomed) : text_scale)
			switch style.align.? or_else .Center {
			case .Left:   tx = bounds.x + inset
			case .Right:  tx = bounds.x + bounds.width - inset - tw
			case .Center: tx = bounds.x + (bounds.width - tw) * 0.5
			}
		}
		if is_dropdown {
			// The value reads from the leading edge; the chevron takes the end.
			tx = bounds.x + 10
			zone := dropdown_chevron_zone({bounds.x, bounds.y, bounds.width, bounds.height})
			a.box.width = max(min(a.box.x + a.box.width, zone.x) - a.box.x, 0)
		}
		a.px, a.lines = px, 1
		a.text = {x = tx, y = bounds.y + (bounds.height - px) * 0.5, width = tw, height = px}
		audit_overflow(&a, bounds)
		return a, true
	}

	// A read-only label, as label_draw lays it out.
	style := dagda.label_style_of(h.frame, el.info.id)
	if rich, has_rich := dagda.styled_text_of(h.frame, el.info.id); has_rich {
		// Rich text: the same layout call label_draw paints with, so every
		// span's own size and weight, wrapping and alignment are measured.
		default_px: f32 = 0
		if size, has := dagda.label_style_font_size(style); has {
			default_px = size * frame_canvas_scale(h.frame, el.zoomed)
		}
		default_valign := dagda.Label_V_Align.Top
		if dagda.label_style_is_set(style) {
			default_valign = style.valign.? or_else (label_is_multiline(el.text) ? dagda.Label_V_Align.Top : dagda.Label_V_Align.Middle)
		}
		layout := styled_text_layout_build(&h.font, h.frame, bounds, el.text, rich, {}, default_px = default_px,
			default_align = style.align.? or_else dagda.Label_H_Align.Left, default_valign = default_valign)
		defer styled_text_layout_destroy(&layout)
		a.px, a.lines = layout.base_px, len(layout.lines)
		for ln in layout.lines {
			a.px = max(a.px, ln.max_px)
		}
		a.text = {x = layout.text_x + layout.min_x, y = layout.first_line_y, width = max(layout.max_x - layout.min_x, 0), height = layout.total_height}
		audit_overflow(&a, bounds)
		return a, true
	}
	min_px: f32 = el.zoomed ? 6 : 12
	px := max(24 * text_scale, min_px)
	if size, has := dagda.label_style_font_size(style); has {
		px = size * frame_canvas_scale(h.frame, el.zoomed)
	}
	if !(px > 0) {
		return {}, false
	}
	pad_x := max(16 * text_scale, el.zoomed ? 4 : 10)
	pad_y := max(12 * text_scale, el.zoomed ? 3 : 8)
	a.px = px
	if !label_is_multiline(el.text) {
		tw := font_measure_width(&h.font, el.text, px)
		tx: f32
		if align, explicit := style.align.?; !explicit {
			tx = bounds.x + max((bounds.width - tw) * 0.5, 12)
		} else {
			switch align {
			case .Left:   tx = bounds.x + pad_x
			case .Center: tx = bounds.x + (bounds.width - tw) * 0.5
			case .Right:  tx = bounds.x + bounds.width - pad_x - tw
			}
		}
		ty: f32
		switch style.valign.? or_else .Middle {
		case .Top:    ty = bounds.y + min(pad_y, max((bounds.height - px) * 0.5, 0))
		case .Middle: ty = bounds.y + (bounds.height - px) * 0.5
		}
		a.lines = 1
		a.text = {x = tx, y = ty, width = tw, height = px}
		audit_overflow(&a, bounds)
		return a, true
	}
	vis := zoomed ? bounds : text_edit_visible_rect(h.frame, bounds, el.zoomed)
	line_h := math.ceil(px * 1.35)
	pad := min(pad_x, max((vis.width - TEXT_EDIT_CARET_WIDTH) * 0.5, 0))
	pad_top := min(pad_y, max((vis.height - line_h) * 0.5, 0))
	widest, count := audit_lines(h, el.text, px)
	block_h := f32(count - 1) * line_h + px
	first_line_y: f32
	switch style.valign.? or_else .Top {
	case .Top:    first_line_y = vis.y + pad_top
	case .Middle: first_line_y = bounds.y + (bounds.height - block_h) * 0.5
	}
	tx := vis.x + pad
	switch style.align.? or_else .Left {
	case .Left:
	case .Center: tx = vis.x + (vis.width - widest) * 0.5
	case .Right:  tx = vis.x + vis.width - pad - widest
	}
	a.lines = count
	a.text = {x = tx, y = first_line_y, width = widest, height = block_h}
	audit_overflow(&a, bounds)
	return a, true
}

// a11y_is_interactive reports whether a person can operate an element: it
// takes an action, is an editable field, or is a toggle.
@(private = "file")
audit_is_interactive :: proc(n: Resolved_A11y_Node) -> bool {
	return n.can_activate || n.is_toggle || .Editable in n.states || .Focusable in n.states
}

@(private = "file")
audit_write_rect :: proc(b: ^strings.Builder, r: dagda.Rect) {
	strings.write_string(b, "{\"x\":")
	driver.write_f32_exact(b, r.x)
	strings.write_string(b, ",\"y\":")
	driver.write_f32_exact(b, r.y)
	strings.write_string(b, ",\"width\":")
	driver.write_f32_exact(b, r.width)
	strings.write_string(b, ",\"height\":")
	driver.write_f32_exact(b, r.height)
	strings.write_byte(b, '}')
}

@(private = "file")
audit_write_a11y :: proc(b: ^strings.Builder, n: Resolved_A11y_Node) {
	strings.write_string(b, `"a11y":{"role":`)
	driver.write_json_string(b, audit_role_name(n.role))
	strings.write_string(b, `,"name":`)
	driver.write_json_string(b, n.name)
	fmt.sbprintf(b, `,"interactive":%v,"states":[`, audit_is_interactive(n))
	first := true
	for s in Accessibility_State {
		if s in n.states {
			if !first {
				strings.write_byte(b, ',')
			}
			first = false
			driver.write_json_string(b, strings.to_lower(fmt.tprint(s), context.temp_allocator))
		}
	}
	strings.write_string(b, "]}")
}

// Final_Script_Status says how far a --script got before the final frame:
// the verifier counts a scripted run as passed only when every step ran and
// passed, so an app that exits in the middle of its script never looks green.
Final_Script_Status :: struct {
	path:      string,
	steps:     int,
	completed: int, // steps that finished and passed
	passed:    bool,
}

// write_audit writes the audit of the current frame (see the file comment).
write_audit :: proc(h: ^Host, b: ^strings.Builder, script: ^Final_Script_Status = nil) -> bool {
	info, ok := host_view_info(h)
	if !ok {
		return false
	}
	ap := system_appearance()
	strings.write_string(b, `{"ok":true,"frame_serial":`)
	strings.write_u64(b, info.frame_serial)
	strings.write_string(b, `,"script":`)
	if script == nil {
		strings.write_string(b, "null")
	} else {
		strings.write_string(b, `{"path":`)
		driver.write_json_string(b, script.path)
		strings.write_string(b, `,"steps":`)
		strings.write_int(b, script.steps)
		strings.write_string(b, `,"completed":`)
		strings.write_int(b, script.completed)
		strings.write_string(b, `,"passed":`)
		strings.write_string(b, script.passed ? "true" : "false")
		strings.write_byte(b, '}')
	}
	strings.write_string(b, `,"window":{"width":`)
	driver.write_f32_exact(b, info.window.width)
	strings.write_string(b, `,"height":`)
	driver.write_f32_exact(b, info.window.height)
	strings.write_string(b, `},"appearance":{"color_scheme":`)
	driver.write_json_string(b, strings.to_lower(fmt.tprint(ap.color_scheme), context.temp_allocator))
	strings.write_string(b, `,"text_scale":`)
	driver.write_f32_exact(b, ap.text_scale)
	strings.write_string(b, `,"contrast":`)
	driver.write_json_string(b, strings.to_lower(fmt.tprint(ap.contrast), context.temp_allocator))
	strings.write_string(b, `},"elements":[`)
	first := true
	for el in h.frame.elements {
		if !a11y_is_exposed_element(el) {
			continue
		}
		if !first {
			strings.write_byte(b, ',')
		}
		first = false
		view := driver.element_view(h.frame, info, el)
		strings.write_string(b, `{"id":`)
		strings.write_u64(b, u64(el.info.id))
		strings.write_string(b, `,"role":`)
		driver.write_json_string(b, el.info.role)
		strings.write_string(b, `,"kind":`)
		driver.write_json_string(b, strings.to_lower(fmt.tprint(el.kind), context.temp_allocator))
		strings.write_string(b, `,"text":`)
		driver.write_json_string(b, el.text)
		fmt.sbprintf(b, `,"drawn":%v,`, view.visible)
		audit_write_a11y(b, a11y_resolve_element(h, el))
		strings.write_string(b, `,"text_fit":`)
		if a, measured := host_text_audit(h, el, view); measured {
			strings.write_string(b, `{"intent":`)
			driver.write_json_string(b, audit_intent_name(a.intent))
			if a.intent != .Unmeasured {
				strings.write_string(b, `,"text":`)
				audit_write_rect(b, a.text)
				strings.write_string(b, `,"px":`)
				driver.write_f32_exact(b, a.px)
				fmt.sbprintf(b, `,"lines":%d`, a.lines)
				strings.write_string(b, `,"overflow":{"left":`)
				driver.write_f32_exact(b, a.left)
				strings.write_string(b, `,"right":`)
				driver.write_f32_exact(b, a.right)
				strings.write_string(b, `,"top":`)
				driver.write_f32_exact(b, a.top)
				strings.write_string(b, `,"bottom":`)
				driver.write_f32_exact(b, a.bottom)
				strings.write_byte(b, '}')
			}
			strings.write_string(b, `,"box":`)
			audit_write_rect(b, a.box)
			strings.write_string(b, `,"clipped_by":`)
			if len(a.clipped_by) > 0 {
				driver.write_json_string(b, a.clipped_by)
			} else {
				strings.write_string(b, "null")
			}
			strings.write_byte(b, '}')
		} else {
			strings.write_string(b, "null")
		}
		strings.write_byte(b, '}')
	}
	// Menu bar titles and their items are interactive too. Their text is
	// elided by the host when it does not fit, so only names are checked.
	strings.write_string(b, `],"menus":[`)
	first = true
	for menu, mi in h.app.menus {
		if !first {
			strings.write_byte(b, ',')
		}
		first = false
		title := a11y_resolve_menu_bar_menu(h, mi)
		strings.write_string(b, `{"menu":`)
		strings.write_int(b, mi)
		strings.write_string(b, `,"item":null,"id":null,"role":null,"text":`)
		driver.write_json_string(b, menu.text)
		strings.write_byte(b, ',')
		audit_write_a11y(b, title)
		strings.write_byte(b, '}')
		for item, ii in menu.items {
			n := a11y_resolve_menu_item(h, item, mi, ii)
			strings.write_string(b, `,{"menu":`)
			strings.write_int(b, mi)
			strings.write_string(b, `,"item":`)
			strings.write_int(b, ii)
			strings.write_string(b, `,"id":`)
			strings.write_u64(b, u64(item.info.id))
			strings.write_string(b, `,"role":`)
			driver.write_json_string(b, item.info.role)
			strings.write_string(b, `,"text":`)
			driver.write_json_string(b, item.text)
			strings.write_byte(b, ',')
			audit_write_a11y(b, n)
			strings.write_byte(b, '}')
		}
	}
	strings.write_string(b, "]}\n")
	return true
}

// host_write_final_frame writes frame.png, tree.json and audit.json for the
// current frame into dir, creating it. It reports the first file it could not
// write on stderr.
host_write_final_frame :: proc(h: ^Host, dir: string, script: ^Final_Script_Status = nil) -> bool {
	if err := os.make_directory_all(dir); err != nil && !os.is_dir(dir) {
		fmt.eprintf("--final-frame %s: cannot create the directory: %v\n", dir, err)
		return false
	}
	info, ok := host_view_info(h)
	if !ok {
		fmt.eprintf("--final-frame %s: the window has no frame to write\n", dir)
		return false
	}
	path :: proc(dir, name: string) -> string {
		p, _ := filepath.join({dir, name}, context.temp_allocator)
		return p
	}
	b: strings.Builder
	strings.builder_init(&b)
	defer strings.builder_destroy(&b)
	driver.write_tree(&b, host_driver_frame(h)^, info)
	strings.write_byte(&b, '\n')
	if os.write_entire_file(path(dir, "tree.json"), b.buf[:]) != nil {
		fmt.eprintf("--final-frame: could not write %s\n", path(dir, "tree.json"))
		return false
	}
	strings.builder_reset(&b)
	if !write_audit(h, &b, script) || os.write_entire_file(path(dir, "audit.json"), b.buf[:]) != nil {
		fmt.eprintf("--final-frame: could not write %s\n", path(dir, "audit.json"))
		return false
	}
	png, captured := host_capture_png(h, {width = info.pixel_width, height = info.pixel_height})
	defer delete(png)
	if !captured || os.write_entire_file(path(dir, "frame.png"), png) != nil {
		fmt.eprintf("--final-frame: could not write %s\n", path(dir, "frame.png"))
		return false
	}
	return true
}
