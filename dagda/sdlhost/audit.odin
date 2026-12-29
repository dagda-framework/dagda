package sdlhost

import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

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
	case .Table_Header: return "table_header"
	case .Table: return "table"
	case .Column_Header: return "column_header"
	case .Row: return "row"
	case .Cell: return "cell"
	case .Auto:       return "auto"
	case .Heading:    return "heading"
	case .Paragraph:  return "paragraph"
	case .Button:     return "button"
	case .Text_Field: return "text_field"
	case .Label:      return "label"
	case .Menu:       return "menu"
	case .Menu_Item:  return "menu_item"
	case .Link:       return "link"
	case .Dialog:     return "dialog"
	case .Combo_Box:  return "combo_box"
	case .List:       return "list"
	case .List_Item:  return "list_item"
	case .Status:     return "status"
	case .Alert:      return "alert"
	case .Splitter:   return "splitter"
	case .Navigation: return "navigation"
	case .Image:      return "image"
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
audit_lines :: proc(h: ^Host, text: string, px: f32, weight := dagda.Font_Weight.Regular) -> (widest: f32, count: int) {
	start := 0
	for i := 0; i <= len(text); i += 1 {
		if i < len(text) && text[i] != '\n' && text[i] != '\r' {
			continue
		}
		widest = max(widest, font_measure_width(&h.font, text[start:i], px, weight))
		count += 1
		if i < len(text) && text[i] == '\r' && i + 1 < len(text) && text[i + 1] == '\n' {
			i += 1
		}
		start = i + 1
	}
	return
}

// The paint origin is the top of the ascender box. Measure the em around
// the fitted cap centre instead, so tall ascenders do not imply overflow.
@(private = "file")
audit_optical_em_y :: proc(font: ^Font, ty, px, scale_y: f32) -> f32 {
	if !font.loaded { return ty }
	cap := font_cap_height(font, u32(max(math.round(px * scale_y), 1)), {}) / scale_y
	return ty + font_ascender_face(font, px, {}) - (cap + px) * 0.5
}

// host_text_audit measures where el's text is laid out, with the geometry
// the host paints it with. ok is false for an element with no text or that
// paints nothing.
host_text_audit :: proc(h: ^Host, el: dagda.Resolved_Element, view: driver.Element_View) -> (a: Text_Audit, ok: bool) {
	if len(el.text) == 0 || !view.visible || (el.kind != .Label && el.kind != .Button) {
		return {}, false
	}
	bounds := el.bounds
	_, scale_y := host_render_scale(h)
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
		if dagda.is_masked_field(h.frame, el.info.id) {
			multiline = false
		}
		if multiline {
			tx, ty, px, line_h, _, _ := text_edit_multiline_layout(h.frame, bounds, el.zoomed, el.info.id)
			widest, count := audit_lines(h, el.text, px)
			a.px, a.lines = px, count
			a.text = {x = tx, y = ty, width = widest, height = f32(count - 1) * line_h + px}
		} else {
			tx, ty, px := text_edit_layout(h.frame, bounds, el.zoomed, el.info.id, &h.font, scale_y)
			a.px, a.lines = px, 1
			measured := el.text
			m_buf: [192]u8
			m_owned := false
			if dagda.is_masked_hidden(h.frame, el.info.id) {
				measured, m_owned = masked_display_buf(el.text, m_buf[:])
			}
			defer if m_owned { delete(measured) }
			a.text = {x = tx, y = audit_optical_em_y(&h.font, ty, px, scale_y), width = font_measure_width(&h.font, measured, px), height = px}
		}
		audit_overflow(&a, bounds)
		return a, true
	}
	if el.has_clip && !el.window_overlay {
		a.intent = .Scrolls
	}
	text_scale := frame_text_scale(h.frame, el.zoomed)

	if el.kind == .Button {
		lay := button_text_layout(h, el, bounds, text_scale, scale_y)
		if lay.is_trigger {
			// The chevron slot is not room for the value.
			a.box.width = max(min(a.box.x + a.box.width, lay.chevron.x) - a.box.x, 0)
		}
		a.px, a.lines = lay.px, 1
		a.text = lay.text
		a.text.y = audit_optical_em_y(&h.font, lay.text.y, lay.px, scale_y)
		audit_overflow(&a, bounds)
		return a, true
	}

	// A read-only label, as label_draw lays it out.
	style := host_label_style_of(h, el.info.id)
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
		// An explicit inset applies as label_build_styled_layout applies it.
		override_pad_x: Maybe(f32)
		if inset, ok := dagda.label_style_inset(style); ok {
			override_pad_x = inset * frame_canvas_scale(h.frame, el.zoomed)
		}
		layout := styled_text_layout_build(&h.font, h.frame, bounds, el.text, rich, {}, default_px = default_px,
			default_align = style.align.? or_else dagda.Label_H_Align.Left, default_valign = default_valign, scale_y = scale_y,
			override_pad_x = override_pad_x, base_weight = style.weight.? or_else .Regular)
		defer styled_text_layout_destroy(&layout)
		a.px, a.lines = layout.base_px, len(layout.lines)
		for ln in layout.lines {
			a.px = max(a.px, ln.max_px)
		}
		a.text = {x = layout.text_x + layout.min_x, y = layout.first_line_y, width = max(layout.max_x - layout.min_x, 0), height = layout.total_height}
		if layout.device_baseline {
			a.text.height = layout.lines[0].max_px
			a.text.y += layout.lines[0].ascender - (layout.optical_cap_height + a.text.height) * 0.5
		}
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
	pad_x, explicit_inset := label_inset_x(h.frame, style, el.zoomed)
	pad_y := max(12 * text_scale, el.zoomed ? 3 : 8)
	a.px = px
	weight := style.weight.? or_else .Regular
	if !label_is_multiline(el.text) {
		tw := font_measure_width(&h.font, el.text, px, weight)
		tx := label_single_line_x(bounds, tw, style, pad_x, explicit_inset)
		ty: f32
		switch style.valign.? or_else .Middle {
		case .Top:    ty = bounds.y + min(pad_y, max((bounds.height - px) * 0.5, 0))
		case .Middle:
			ty = optical_text_y(&h.font, bounds, px, scale_y = scale_y)
			ty = audit_optical_em_y(&h.font, ty, px, scale_y)
		case .Bottom: ty = label_bottom_line_y(bounds, px, pad_y)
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
	widest, count := audit_lines(h, el.text, px, weight)
	block_h := f32(count - 1) * line_h + px
	first_line_y: f32
	switch style.valign.? or_else .Top {
	case .Top:    first_line_y = vis.y + pad_top
	case .Middle: first_line_y = bounds.y + (bounds.height - block_h) * 0.5
	case .Bottom: first_line_y = vis.y + vis.height - pad_top - f32(count) * line_h
	}
	tx := vis.x + pad
	switch style.align.? or_else .Left {
	case .Left, .Justify:
	case .Center: tx = vis.x + (vis.width - widest) * 0.5
	case .Right:  tx = vis.x + vis.width - pad - widest
	}
	a.lines = count
	a.text = {x = tx, y = first_line_y, width = widest, height = block_h}
	audit_overflow(&a, bounds)
	return a, true
}

// Highlight_Audit is one painted piece of a text highlight (#291) as dagda
// verify checks it: the text colour and the highlight as they meet on screen
// (a translucent highlight composited over the element's own backdrop), the
// WCAG 2 contrast ratio between them, and the ratio WCAG AA asks for at the
// run's size and weight (3 for large text, 4.5 otherwise).
Highlight_Audit :: struct {
	start, end: int,
	color:      sdl.Color,
	background: sdl.Color,
	contrast:   f64,
	required:   f64,
}

// relative_luminance is WCAG 2's relative luminance of an sRGB colour.
@(private = "package")
relative_luminance :: proc(c: sdl.Color) -> f64 {
	linear :: proc(byte: u8) -> f64 {
		s := f64(byte) / 255
		return s <= 0.04045 ? s / 12.92 : math.pow((s + 0.055) / 1.055, 2.4)
	}
	return 0.2126*linear(c.r) + 0.7152*linear(c.g) + 0.0722*linear(c.b)
}

// contrast_ratio is WCAG 2's contrast ratio of two opaque colours, 1 to 21.
@(private = "package")
contrast_ratio :: proc(a, b: sdl.Color) -> f64 {
	la, lb := relative_luminance(a) + 0.05, relative_luminance(b) + 0.05
	return max(la, lb) / min(la, lb)
}

// composite_over paints top over an opaque under (source-over), opaque result.
@(private = "package")
composite_over :: proc(top, under: sdl.Color) -> sdl.Color {
	if top.a == 255 {
		return top
	}
	a := f64(top.a) / 255
	mixc :: proc(t, u: u8, a: f64) -> u8 {
		return u8(math.round(f64(t) * a + f64(u) * (1 - a)))
	}
	return {mixc(top.r, under.r, a), mixc(top.g, under.g, a), mixc(top.b, under.b, a), 255}
}

// host_text_colors is the default text colour of the Label el and the opaque
// colour its text is painted over, as label_draw and text_edit_draw choose
// them (a gradient backdrop is approximated by the plain fill).
@(private = "package")
host_text_colors :: proc(h: ^Host, el: dagda.Resolved_Element) -> (text, backdrop: sdl.Color) {
	pal := host_palette(h)
	page := to_sdl_color(pal.background.? or_else dagda.Color{22, 25, 32, 255})
	if h.frame.has_canvas && !el.window_overlay {
		page = to_sdl_color(pal.sheet.? or_else dagda.Color{26, 31, 42, 255})
	}
	page.a = 255
	if text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, el.info.id) {
		focused := h.text_edit.focused && h.text_edit.active_id == el.info.id
		base_bg := focused ? sdl.Color{34, 41, 56, 255} : sdl.Color{31, 36, 47, 255}
		field: Field_Editing_Colors
		for entry in h.app.field_editing_colors {
			if entry.id == el.info.id && (entry.text != nil || entry.background != nil || entry.border != nil) {
				field = entry
				break
			}
		}
		palette := editing_field_palette(host_editing_colors(h), LABEL_TEXT_COLOR, base_bg, field)
		if dagda.field_box_of(h.frame, el.info.id) == .None {
			return palette.text, page
		}
		return palette.text, composite_over(palette.background, page)
	}
	style := host_label_style_of(h, el.info.id)
	text = LABEL_TEXT_COLOR
	if c, ok := pal.label_text.?; ok { text = to_sdl_color(c) }
	if c, ok := style.color.?; ok { text = to_sdl_color(c) }
	backdrop = page
	if (style.box.? or_else .Box) == .Box {
		backdrop = composite_over(to_sdl_color(pal.label_fill.? or_else dagda.Color{31, 36, 47, 255}), page)
	}
	return
}

// host_highlight_audit appends one Highlight_Audit per run piece of each
// highlight of the styled Label el (#291), measured from the same layout the
// host paints, so each piece has a single text colour, size and weight.
// Curved text paints no highlights and reports none.
@(private = "package")
host_highlight_audit :: proc(h: ^Host, el: dagda.Resolved_Element, out: ^[dynamic]Highlight_Audit) {
	if el.kind != .Label || len(el.text) == 0 {
		return
	}
	rich, has_rich := dagda.styled_text_of(h.frame, el.info.id)
	if !has_rich || !dagda.text_style_spans_have_background(rich.spans) {
		return
	}
	if _, is_path := dagda.text_path_of(h.frame, el.info.id); is_path {
		return
	}
	hls := make([dynamic]dagda.Text_Highlight, 0, 16, context.temp_allocator)
	defer delete(hls)
	dagda.text_highlights_resolve(rich.spans, &hls, context.temp_allocator)
	if len(hls) == 0 {
		return
	}
	text_col, backdrop := host_text_colors(h, el)
	// The layout the host paints with: an editable field uses the field
	// layout (text_edit_draw); a read-only label inherits its Label_Style
	// size and alignment (label_draw), so a 12-point label is judged at 12
	// points, not at the default 24.
	layout: Styled_Text_Layout
	if text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, el.info.id) {
		layout = styled_text_layout_build(&h.font, h.frame, el.bounds, el.text, rich, text_col)
	} else {
		style := host_label_style_of(h, el.info.id)
		zoomed := frame_element_zoomed(h.frame, el.info.id)
		default_px: f32 = 0
		if size, ok := dagda.label_style_font_size(style); ok {
			default_px = size * frame_canvas_scale(h.frame, zoomed)
		}
		default_valign := dagda.Label_V_Align.Top
		if dagda.label_style_is_set(style) {
			default_valign = style.valign.? or_else (label_is_multiline(el.text) ? dagda.Label_V_Align.Top : dagda.Label_V_Align.Middle)
		}
		_, scale_y := host_render_scale(h)
		layout = styled_text_layout_build(&h.font, h.frame, el.bounds, el.text, rich, text_col,
			default_px = default_px, default_align = style.align.? or_else dagda.Label_H_Align.Left, default_valign = default_valign, scale_y = scale_y,
			base_weight = style.weight.? or_else .Regular)
	}
	defer styled_text_layout_destroy(&layout)
	for run in layout.runs {
		if run.is_preedit {
			continue
		}
		for hl in hls {
			a, b := max(hl.start, run.byte_start), min(hl.end, run.byte_end)
			if a >= b {
				continue
			}
			bg := composite_over(to_sdl_color(hl.background), backdrop)
			fg := composite_over(run.color, bg)
			bold := run.style.style == .Bold || run.style.style == .Bold_Italic
			// WCAG large text: 18pt (24 logical points), or 14pt (18.67) bold.
			large := run.px >= 24 || (bold && run.px >= 18.66)
			piece := Highlight_Audit{start = a, end = b, color = fg, background = bg, contrast = contrast_ratio(fg, bg), required = large ? 3 : 4.5}
			if n := len(out); n > 0 {
				last := &out[n - 1]
				if last.end == a && last.color == piece.color && last.background == piece.background && last.required == piece.required {
					last.end = b
					continue
				}
			}
			append(out, piece)
		}
	}
}

// a11y_is_interactive reports whether a person can operate an element: it
// takes an action, is an editable field, or is a toggle.
@(private = "file")
audit_is_interactive :: proc(n: Resolved_A11y_Node) -> bool {
	return n.can_activate || n.is_toggle || .Editable in n.states || .Focusable in n.states
}

@(private = "package")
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
	strings.write_byte(b, '}')
	audit_write_skin(h, b)
	strings.write_string(b, `,"elements":[`)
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
		mf, is_masked := dagda.masked_field_of(h.frame, el.info.id)
		strings.write_string(b, `{"id":`)
		strings.write_u64(b, u64(el.info.id))
		strings.write_string(b, `,"role":`)
		driver.write_json_string(b, el.info.role)
		strings.write_string(b, `,"kind":`)
		driver.write_json_string(b, strings.to_lower(fmt.tprint(el.kind), context.temp_allocator))
		strings.write_string(b, `,"text":`)
		driver.write_json_string(b, is_masked ? "" : el.text)
		if is_masked {
			strings.write_string(b, `,"masked":true,"text_length":`)
			strings.write_int(b, dagda.grapheme_count(el.text))
			strings.write_string(b, mf.revealed ? `,"revealed":true` : `,"revealed":false`)
		}
		fmt.sbprintf(b, `,"drawn":%v,`, view.visible)
		audit_write_a11y(b, a11y_resolve_element(h, el))
		if view.visible && !is_masked {
			audit_write_highlights(h, b, el)
		}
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
	strings.write_byte(b, ']')
	audit_write_chrome_text(h, b) // #313
	strings.write_string(b, "}\n")
	return true
}

// audit_write_highlights adds "highlights":[{"start","end","color",
// "background","contrast","required"}] for an element whose text has
// highlights (#291); others omit the key.
@(private = "file")
audit_write_highlights :: proc(h: ^Host, b: ^strings.Builder, el: dagda.Resolved_Element) {
	pieces := make([dynamic]Highlight_Audit, 0, 16, context.temp_allocator)
	defer delete(pieces)
	host_highlight_audit(h, el, &pieces)
	if len(pieces) == 0 {
		return
	}
	strings.write_string(b, `,"highlights":[`)
	for p, i in pieces {
		if i > 0 {
			strings.write_byte(b, ',')
		}
		strings.write_string(b, `{"start":`)
		strings.write_int(b, p.start)
		strings.write_string(b, `,"end":`)
		strings.write_int(b, p.end)
		strings.write_string(b, `,"color":`)
		driver.write_rgba(b, {p.color.r, p.color.g, p.color.b, p.color.a})
		strings.write_string(b, `,"background":`)
		driver.write_rgba(b, {p.background.r, p.background.g, p.background.b, p.background.a})
		// Rounded down, so a ratio just under what is required never reads as enough.
		fmt.sbprintf(b, `,"contrast":%.2f,"required":%.1f}`, math.floor(p.contrast * 100) / 100, p.required)
	}
	strings.write_byte(b, ']')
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
	png, captured := host_capture_png(h, {width = info.pixel_width, height = info.pixel_height})
	defer delete(png)
	if !captured || os.write_entire_file(path(dir, "frame.png"), png) != nil {
		fmt.eprintf("--final-frame: could not write %s\n", path(dir, "frame.png"))
		return false
	}
	strings.builder_reset(&b)
	if !write_audit(h, &b, script) || os.write_entire_file(path(dir, "audit.json"), b.buf[:]) != nil {
		fmt.eprintf("--final-frame: could not write %s\n", path(dir, "audit.json"))
		return false
	}
	return true
}
