package driver

import "core:encoding/json"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import "dagda:dagda"

// Wire protocol: one UTF-8 JSON object per line.
// Requests:
//   {"op":"inspect"}                          -> list all resolved elements
//   {"op":"inspect","role":"counter.value"}   -> discover resolved elements by role
//   {"op":"invoke","id":2,"action":"activate"} -> invoke an advertised action by ID
//   {"op":"hit-test","x":120,"y":40}          -> topmost element at a window point, or null
// Replies:
//   {"ok":true,"elements":[...]}
//   {"ok":true,"id":2,"action":"activate"}
//   {"ok":false,"error":"Name"}

write_json_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		ch := s[i]
		switch ch {
		case '"':
			strings.write_string(b, "\\\"")
		case '\\':
			strings.write_string(b, "\\\\")
		case '\n':
			strings.write_string(b, "\\n")
		case '\r':
			strings.write_string(b, "\\r")
		case '\t':
			strings.write_string(b, "\\t")
		case:
			if ch < 0x20 {
				strings.write_string(b, "\\u00")
				hex := "0123456789abcdef"
				strings.write_byte(b, hex[ch >> 4])
				strings.write_byte(b, hex[ch & 0xf])
			} else {
				strings.write_byte(b, ch)
			}
		}
	}
	strings.write_byte(b, '"')
}

reply_error :: proc(name: string) -> string {
	b: strings.Builder
	strings.builder_init(&b)
	strings.write_string(&b, "{\"ok\":false,\"error\":")
	write_json_string(&b, name)
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

kind_name :: proc(kind: dagda.Element_Kind) -> string {
	switch kind {
	case .Label:
		return "label"
	case .Button:
		return "button"
	case .Frame:
		return "frame"
	case .Handle:
		return "handle"
	case .Rectangle: return "rectangle"
	case .Ellipse:    return "ellipse"
	case .Line:       return "line"
	case .Image:      return "image"
	case .Path:       return "path"
	case .Custom:       return "custom"
	}
	return "unknown"
}

action_name :: proc(action: dagda.Action) -> string {
	switch action {
	case .Activate:
		return "activate"
	}
	return ""
}

parse_action :: proc(name: string) -> (dagda.Action, bool) {
	if name == "activate" {
		return .Activate, true
	}
	return .Activate, false
}

write_f32_exact :: proc(b: ^strings.Builder, v: f32) {
	if v == 0 {
		strings.write_byte(b, '0')
		return
	}
	buf: [64]u8
	s := strconv.write_float(buf[:], f64(v), 'g', -1, 32)
	s = strings.trim_prefix(s, "+")
	strings.write_string(b, s)
}

// write_label_style adds "style" only when the element has an explicit
// Label_Style field, and within it only the explicit fields: an absent key
// means the host default. Existing consumers see no change for unstyled
// elements. Shape:
//   "style":{"box":"box"|"none","color":{"r":0,"g":0,"b":0,"a":255},
//            "font_size":40,"align":"left"|"center"|"right"|"justify","valign":"top"|"middle"|"bottom",
//            "inset":0}
// write_spelling adds "spelling":{"provider":...,"misspelled":[{"start","end",
// "word"}]} to a spell-checked field (#158): its misspelled words, as byte
// ranges of its committed text, and the checker that judged them. Fields that
// are not spell-checked omit the key.
write_spelling :: proc(b: ^strings.Builder, frame: dagda.Frame, el: dagda.Resolved_Element) {
	e, ok := dagda.spelling_of(frame, el.info.id)
	if !ok {
		return
	}
	strings.write_string(b, ",\"spelling\":{\"provider\":")
	write_json_string(b, e.provider)
	strings.write_string(b, ",\"misspelled\":[")
	for w, i in e.words {
		if i > 0 {
			strings.write_byte(b, ',')
		}
		strings.write_string(b, "{\"start\":")
		strings.write_int(b, w.start)
		strings.write_string(b, ",\"end\":")
		strings.write_int(b, w.end)
		strings.write_string(b, ",\"word\":")
		if w.start >= 0 && w.start <= w.end && w.end <= len(el.text) {
			write_json_string(b, el.text[w.start:w.end])
		} else {
			write_json_string(b, "")
		}
		strings.write_byte(b, '}')
	}
	strings.write_string(b, "]}")
}

write_label_style :: proc(b: ^strings.Builder, s: dagda.Label_Style) {
	if !dagda.label_style_is_set(s) {
		return
	}
	strings.write_string(b, ",\"style\":{")
	first := true
	key :: proc(b: ^strings.Builder, first: ^bool, name: string) {
		if !first^ {
			strings.write_byte(b, ',')
		}
		first^ = false
		write_json_string(b, name)
		strings.write_byte(b, ':')
	}
	if box, ok := s.box.?; ok {
		key(b, &first, "box")
		write_json_string(b, box == .None ? "none" : "box")
	}
	if c, ok := s.color.?; ok {
		key(b, &first, "color")
		strings.write_string(b, "{\"r\":")
		strings.write_uint(b, uint(c.r))
		strings.write_string(b, ",\"g\":")
		strings.write_uint(b, uint(c.g))
		strings.write_string(b, ",\"b\":")
		strings.write_uint(b, uint(c.b))
		strings.write_string(b, ",\"a\":")
		strings.write_uint(b, uint(c.a))
		strings.write_byte(b, '}')
	}
	if size, ok := dagda.label_style_font_size(s); ok {
		key(b, &first, "font_size")
		write_f32_exact(b, size)
	}
	if a, ok := s.align.?; ok {
		key(b, &first, "align")
		switch a {
		case .Left:   write_json_string(b, "left")
		case .Center: write_json_string(b, "center")
		case .Right:  write_json_string(b, "right")
		case .Justify: write_json_string(b, "justify")
		}
	}
	if v, ok := s.valign.?; ok {
		key(b, &first, "valign")
		write_json_string(b, v == .Top ? "top" : v == .Middle ? "middle" : "bottom")
	}
	if inset, ok := dagda.label_style_inset(s); ok {
		key(b, &first, "inset")
		write_f32_exact(b, inset)
	}
	strings.write_byte(b, '}')
}

// write_toggle_state adds "toggle":"off"|"on"|"mixed" only when the element
// has a resolved toggle state. Ordinary buttons and non-button elements omit
// the key so existing consumers see no change.
write_toggle_state :: proc(b: ^strings.Builder, toggle: Maybe(dagda.Toggle_State)) {
	state, ok := toggle.?
	if !ok {
		return
	}
	strings.write_string(b, ",\"toggle\":")
	switch state {
	case .Off:   write_json_string(b, "off")
	case .On:    write_json_string(b, "on")
	case .Mixed: write_json_string(b, "mixed")
	}
}

// write_menu_check adds "checked":true|false only for a menu item with a
// resolved checked state (see dagda.menu_check_of), enabled or not. Ordinary
// commands and other elements omit the key so existing consumers see no
// change.
write_menu_check :: proc(b: ^strings.Builder, table: []dagda.Menu_Check, el: dagda.Resolved_Element) {
	checked, ok := dagda.menu_check_lookup(table, el.info.id)
	if !ok {
		return
	}
	strings.write_string(b, checked ? ",\"checked\":true" : ",\"checked\":false")
}

// write_menu_tree adds "submenu":true for a menu item that opens a submenu
// and "menu_parent":<id> for an item inside one (see dagda.menu_tree_of).
// Top-level items without a submenu, and other elements, omit both keys.
write_menu_tree :: proc(b: ^strings.Builder, table: []dagda.Menu_Tree_Entry, el: dagda.Resolved_Element) {
	entry, ok := dagda.menu_tree_lookup(table, el.info.id)
	if !ok {
		return
	}
	if entry.submenu {
		strings.write_string(b, ",\"submenu\":true")
	}
	if entry.has_parent {
		fmt.sbprintf(b, ",\"menu_parent\":%d", u64(entry.parent))
	}
}

// write_menu_access_key adds "access_key":"<k>" for a menu title or menu item
// with an explicit mnemonic (see dagda.menu_access_key_of, #245).
write_menu_access_key :: proc(b: ^strings.Builder, table: []dagda.Menu_Access_Entry, el: dagda.Resolved_Element) {
	key, ok := dagda.menu_access_key_lookup(table, el.info.id)
	if !ok {
		return
	}
	k_buf := [1]u8{key}
	strings.write_string(b, ",\"access_key\":")
	write_json_string(b, string(k_buf[:]))
}

toggle_state_maybe :: proc(frame: dagda.Frame, el: dagda.Resolved_Element) -> Maybe(dagda.Toggle_State) {
	if el.kind != .Button {
		return nil
	}
	if state, ok := dagda.toggle_state_of(frame, el.info.id); ok {
		return state
	}
	return nil
}

// write_tooltip adds the element's tooltip and accessible name when it has a
// resolved tooltip: "accessible_name" (its text, or the tooltip when it has
// none) and "tooltip":{"text","shortcut","visible"}, plus "bounds" in logical
// window coordinates while shown. Elements without a tooltip are unchanged.
write_tooltip :: proc(b: ^strings.Builder, frame: dagda.Frame, el: dagda.Resolved_Element) {
	t, ok := dagda.tooltip_of(frame, el.info.id)
	if !ok {
		return
	}
	strings.write_string(b, ",\"accessible_name\":")
	write_json_string(b, dagda.accessible_name(frame, el))
	strings.write_string(b, ",\"tooltip\":{\"text\":")
	write_json_string(b, t.text)
	strings.write_string(b, ",\"shortcut\":")
	write_json_string(b, t.shortcut)
	strings.write_string(b, t.visible ? ",\"visible\":true" : ",\"visible\":false")
	if t.visible {
		strings.write_string(b, ",\"bounds\":{\"x\":")
		write_f32_exact(b, t.bounds.x)
		strings.write_string(b, ",\"y\":")
		write_f32_exact(b, t.bounds.y)
		strings.write_string(b, ",\"width\":")
		write_f32_exact(b, t.bounds.width)
		strings.write_string(b, ",\"height\":")
		write_f32_exact(b, t.bounds.height)
		strings.write_byte(b, '}')
	}
	strings.write_byte(b, '}')
}

// write_dropdown adds "dropdown":{"kind","expanded","enabled","selected"} to a
// control with a resolved dropdown (selected is an option ID or null; the
// value is the element's own text), and "option":{"dropdown","selected"} to
// each listed option. Other elements are unchanged.
write_dropdown :: proc(b: ^strings.Builder, frame: dagda.Frame, el: dagda.Resolved_Element) {
	if e, ok := dagda.dropdown_of(frame, el.info.id); ok {
		strings.write_string(b, ",\"dropdown\":{\"kind\":")
		write_json_string(b, e.kind == .Editable ? "editable" : "list")
		strings.write_string(b, e.expanded ? ",\"expanded\":true" : ",\"expanded\":false")
		strings.write_string(b, e.disabled ? ",\"enabled\":false" : ",\"enabled\":true")
		strings.write_string(b, ",\"selected\":")
		if sel, has := e.selected.?; has {
			strings.write_u64(b, u64(sel))
		} else {
			strings.write_string(b, "null")
		}
		strings.write_byte(b, '}')
		return
	}
	if !el.window_overlay {
		return
	}
	if e, _, selected, ok := dagda.dropdown_option_of(frame, el.info.id); ok {
		strings.write_string(b, ",\"option\":{\"dropdown\":")
		strings.write_u64(b, u64(e.id))
		strings.write_string(b, selected ? ",\"selected\":true}" : ",\"selected\":false}")
	}
}

// write_color_picker adds "color_picker":{"kind","expanded","enabled","value",
// "alpha"} to a picker control (value is "#RRGGBBAA" or null; while expanded
// also "view" and "draft") and "swatch":{"picker","color","selected"} to each
// listed swatch. Other elements are unchanged.
write_color_picker :: proc(b: ^strings.Builder, frame: dagda.Frame, el: dagda.Resolved_Element) {
	buf: [9]u8
	if e, ok := dagda.color_picker_of(frame, el.info.id); ok {
		strings.write_string(b, ",\"color_picker\":{\"kind\":")
		write_json_string(b, e.kind == .Full ? "full" : "palette")
		strings.write_string(b, e.expanded ? ",\"expanded\":true" : ",\"expanded\":false")
		strings.write_string(b, e.disabled ? ",\"enabled\":false" : ",\"enabled\":true")
		strings.write_string(b, e.alpha ? ",\"alpha\":true" : ",\"alpha\":false")
		strings.write_string(b, ",\"value\":")
		if v, has := e.value.?; has {
			write_json_string(b, dagda.color_hex(buf[:], v, true))
		} else {
			strings.write_string(b, "null")
		}
		if e.expanded {
			strings.write_string(b, ",\"view\":")
			write_json_string(b, e.view == .Custom ? "custom" : "palette")
			strings.write_string(b, ",\"draft\":")
			write_json_string(b, dagda.color_hex(buf[:], e.draft, true))
		}
		strings.write_byte(b, '}')
		return
	}
	if !el.window_overlay {
		return
	}
	if e, sw, selected, ok := dagda.color_swatch_of(frame, el.info.id); ok {
		strings.write_string(b, ",\"swatch\":{\"picker\":")
		strings.write_u64(b, u64(e.id))
		strings.write_string(b, ",\"color\":")
		write_json_string(b, dagda.color_hex(buf[:], sw.color, true))
		strings.write_string(b, selected ? ",\"selected\":true}" : ",\"selected\":false}")
	}
}

// write_source adds "source":{"file","line","column"} only when the frame's
// source table recorded a declaration site for this element (#168,
// dagda.Source_Location). Elements without one omit the key, so existing
// inspect consumers see no change. This shape is the schema other tools
// consume (e.g. `dagda verify`, #165).
// write_gradient adds "fill":{"kind":"linear"|"radial",...,"stops":[...]}
// when the frame carries a resolved gradient for this element (#264). Elements
// without a gradient omit the key, so existing inspect consumers see no change.
// write_gradient_value writes a gradient object. Stops are written in the
// order given, which for a resolved element gradient is already normalised.
write_gradient_value :: proc(b: ^strings.Builder, g: dagda.Gradient) {
	strings.write_string(b, "{\"kind\":")
	switch g.kind {
	case .Linear:
		write_json_string(b, "linear")
		strings.write_string(b, ",\"angle_degrees\":")
		write_f32_exact(b, g.angle_degrees)
	case .Radial:
		write_json_string(b, "radial")
		strings.write_string(b, ",\"center\":{\"x\":")
		write_f32_exact(b, g.center.x)
		strings.write_string(b, ",\"y\":")
		write_f32_exact(b, g.center.y)
		strings.write_string(b, "},\"radius\":")
		write_f32_exact(b, g.radius)
	}
	strings.write_string(b, ",\"stops\":[")
	buf: [9]u8
	for s, i in g.stops {
		if i > 0 {
			strings.write_byte(b, ',')
		}
		strings.write_string(b, "{\"position\":")
		write_f32_exact(b, s.position)
		strings.write_string(b, ",\"color\":")
		write_json_string(b, dagda.color_hex(buf[:], s.color, s.color.a < 255))
		strings.write_string(b, ",\"rgba\":[")
		strings.write_int(b, int(s.color.r))
		strings.write_byte(b, ',')
		strings.write_int(b, int(s.color.g))
		strings.write_byte(b, ',')
		strings.write_int(b, int(s.color.b))
		strings.write_byte(b, ',')
		strings.write_int(b, int(s.color.a))
		strings.write_string(b, "]}")
	}
	strings.write_string(b, "]}")
}

write_gradient :: proc(b: ^strings.Builder, frame: dagda.Frame, el: dagda.Resolved_Element) {
	g, ok := dagda.gradient_of(frame, el.info.id)
	if !ok {
		return
	}
	strings.write_string(b, ",\"fill\":")
	write_gradient_value(b, g)
}

// write_surface adds "surface":{"state", ...} when the frame carries a
// surface report for this element (#312). The key is omitted otherwise, so
// an app that sets no surface keeps its previous inspect JSON. pressed_offset
// is present only while that offset is applied. "chrome" names the Palette
// chrome surface ("bar", "popup", "highlight") for host chrome (#313).
// color, gradient, bevel and
// image and shadow are present when this state has a surface of its own
// and that part paints. shadow uses the same object as the element
// "shadow" key.
write_surface :: proc(b: ^strings.Builder, frame: dagda.Frame, el: dagda.Resolved_Element) {
	rep, ok := dagda.surface_report_of(frame, el.info.id)
	if !ok {
		return
	}
	strings.write_string(b, ",\"surface\":{\"state\":")
	write_json_string(b, dagda.surface_state_name(rep.state))
	if rep.chrome != .None {
		// #313: host chrome painted by a Palette chrome surface.
		strings.write_string(b, ",\"chrome\":")
		write_json_string(b, dagda.chrome_surface_slot_name(rep.chrome))
	}
	if p, has := rep.pressed_offset.?; has {
		strings.write_string(b, ",\"pressed_offset\":{\"x\":")
		write_f32_exact(b, p.x)
		strings.write_string(b, ",\"y\":")
		write_f32_exact(b, p.y)
		strings.write_byte(b, '}')
	}
	if rep.has_surface {
		strings.write_string(b, ",\"color\":")
		write_rgba(b, rep.surface.color)
		stops: [dagda.SURFACE_MAX_STOPS]dagda.Gradient_Stop
		if g, has_g := rep.surface.gradient.?; has_g {
			if ng, ok_n := dagda.gradient_normalize(g, stops[:]); ok_n {
				strings.write_string(b, ",\"gradient\":")
				write_gradient_value(b, ng)
			}
		}
		if bev, has_b := dagda.surface_bevel(rep.surface); has_b {
			strings.write_string(b, ",\"bevel\":{\"kind\":")
			write_json_string(b, bev.kind == .Inset ? "inset" : "raised")
			strings.write_string(b, ",\"width\":")
			write_f32_exact(b, bev.width)
			strings.write_string(b, ",\"light\":")
			write_rgba(b, bev.light)
			strings.write_string(b, ",\"dark\":")
			write_rgba(b, bev.dark)
			strings.write_byte(b, '}')
		}
		write_surface_image(b, rep.surface)
		if sh, has_sh := dagda.surface_shadow(rep.surface); has_sh {
			strings.write_string(b, ",\"shadow\":")
			write_shadow_value(b, sh)
		}
		if bb, has_bb := dagda.surface_backdrop_blur(rep.surface); has_bb {
			strings.write_string(b, ",\"backdrop_blur\":{\"radius\":")
			write_f32_exact(b, dagda.backdrop_blur_clamped_radius(bb))
			strings.write_string(b, ",\"tint\":")
			write_rgba(b, bb.tint)
			if fb, has_fb := bb.fallback.?; has_fb {
				strings.write_string(b, ",\"fallback\":")
				write_rgba(b, fb)
			}
			strings.write_byte(b, '}')
		}
	}
	strings.write_byte(b, '}')
}

// write_rgba writes {"r","g","b","a"} for c.
write_rgba :: proc(b: ^strings.Builder, c: dagda.Color) {
	strings.write_string(b, "{\"r\":")
	strings.write_uint(b, uint(c.r))
	strings.write_string(b, ",\"g\":")
	strings.write_uint(b, uint(c.g))
	strings.write_string(b, ",\"b\":")
	strings.write_uint(b, uint(c.b))
	strings.write_string(b, ",\"a\":")
	strings.write_uint(b, uint(c.a))
	strings.write_byte(b, '}')
}

// write_highlights adds "highlights":[{"start","end","text","background",
// "color"?,"background_radius"?,"background_padding"?}] for a styled Label
// whose spans set a background (#291, #460): the resolved, non-overlapping
// highlight ranges as committed UTF-8 byte ranges, after later spans override
// earlier ones. "color" is the explicit text colour over the range; absent,
// the text uses the element's default colour. "background_radius" and
// "background_padding" appear only when set. Elements without highlights omit
// the key.
write_highlights :: proc(b: ^strings.Builder, frame: dagda.Frame, el: dagda.Resolved_Element) {
	st, ok := dagda.styled_text_of(frame, el.info.id)
	if !ok || !dagda.text_style_spans_have_background(st.spans) {
		return
	}
	hls := make([dynamic]dagda.Text_Highlight, 0, 16, context.temp_allocator)
	defer delete(hls)
	dagda.text_highlights_resolve(st.spans, &hls, context.temp_allocator)
	strings.write_string(b, ",\"highlights\":[")
	for hl, i in hls {
		if i > 0 {
			strings.write_byte(b, ',')
		}
		strings.write_string(b, "{\"start\":")
		strings.write_int(b, hl.start)
		strings.write_string(b, ",\"end\":")
		strings.write_int(b, hl.end)
		strings.write_string(b, ",\"text\":")
		if hl.start >= 0 && hl.start <= hl.end && hl.end <= len(el.text) {
			write_json_string(b, el.text[hl.start:hl.end])
		} else {
			write_json_string(b, "")
		}
		strings.write_string(b, ",\"background\":")
		write_rgba(b, hl.background)
		if c, has := hl.color.?; has {
			strings.write_string(b, ",\"color\":")
			write_rgba(b, c)
		}
		if r, has := hl.background_radius.?; has {
			strings.write_string(b, ",\"background_radius\":")
			write_f32_exact(b, r)
		}
		if p, has := hl.background_padding.?; has {
			strings.write_string(b, ",\"background_padding\":")
			write_f32_exact(b, p)
		}
		strings.write_byte(b, '}')
	}
	strings.write_byte(b, ']')
}

// write_text_path adds "text_path":{"kind","path_length","placed_width",
// "scale","clipped","extent","canvas_extent"} when the frame carries a
// resolved curved-text placement for this element (#277). Elements without
// one omit the key.
write_text_path :: proc(b: ^strings.Builder, frame: dagda.Frame, el: dagda.Resolved_Element) {
	tp, ok := dagda.text_path_of(frame, el.info.id)
	if !ok {
		return
	}
	kind_str := "arc"
	switch tp.kind {
	case .Arc:      kind_str = "arc"
	case .Cubic:    kind_str = "cubic"
	case .Polyline: kind_str = "polyline"
	}
	strings.write_string(b, ",\"text_path\":{\"kind\":")
	write_json_string(b, kind_str)
	strings.write_string(b, ",\"path_length\":")
	write_f32_exact(b, tp.path_length)
	strings.write_string(b, ",\"placed_width\":")
	write_f32_exact(b, tp.placed_width)
	strings.write_string(b, ",\"scale\":")
	write_f32_exact(b, tp.scale)
	strings.write_string(b, tp.clipped ? ",\"clipped\":true" : ",\"clipped\":false")
	strings.write_string(b, ",\"extent\":{\"x\":")
	write_f32_exact(b, tp.extent_window.x)
	strings.write_string(b, ",\"y\":")
	write_f32_exact(b, tp.extent_window.y)
	strings.write_string(b, ",\"width\":")
	write_f32_exact(b, tp.extent_window.width)
	strings.write_string(b, ",\"height\":")
	write_f32_exact(b, tp.extent_window.height)
	strings.write_string(b, "},\"canvas_extent\":{\"x\":")
	write_f32_exact(b, tp.extent_canvas.x)
	strings.write_string(b, ",\"y\":")
	write_f32_exact(b, tp.extent_canvas.y)
	strings.write_string(b, ",\"width\":")
	write_f32_exact(b, tp.extent_canvas.width)
	strings.write_string(b, ",\"height\":")
	write_f32_exact(b, tp.extent_canvas.height)
	strings.write_string(b, "}}")
}

write_source :: proc(b: ^strings.Builder, frame: dagda.Frame, el: dagda.Resolved_Element) {
	when !dagda.SOURCE_LOCATIONS_ENABLED {
		return
	}
	s, ok := dagda.source_location_of(frame, el.info.id)
	if !ok {
		return
	}
	strings.write_string(b, ",\"source\":{\"file\":")
	write_json_string(b, s.file)
	strings.write_string(b, ",\"line\":")
	strings.write_int(b, s.line)
	strings.write_string(b, ",\"column\":")
	strings.write_int(b, s.column)
	strings.write_byte(b, '}')
}

write_resolved_element :: proc(b: ^strings.Builder, frame: dagda.Frame, el: dagda.Resolved_Element, full_selection := false) {
	mf, is_masked := dagda.masked_field_of(frame, el.info.id)
	strings.write_string(b, "{\"id\":")
	strings.write_u64(b, u64(el.info.id))
	strings.write_string(b, ",\"role\":")
	write_json_string(b, el.info.role)
	strings.write_string(b, ",\"kind\":")
	write_json_string(b, kind_name(el.kind))
	strings.write_string(b, ",\"text\":")
	write_json_string(b, is_masked ? "" : el.text)
	write_data_table(b, frame.data_tables, el.info.id, full_selection)
	strings.write_string(b, ",\"bounds\":{\"x\":")
	write_f32_exact(b, el.bounds.x)
	strings.write_string(b, ",\"y\":")
	write_f32_exact(b, el.bounds.y)
	strings.write_string(b, ",\"width\":")
	write_f32_exact(b, el.bounds.width)
	strings.write_string(b, ",\"height\":")
	write_f32_exact(b, el.bounds.height)
	strings.write_byte(b, '}')
	if frame.has_canvas {
		canvas := frame.transform.canvas
		// visible_canvas_bounds is the read-only intersection of
		// the element's canvas rectangle with the visible canvas
		// area (the zoomed region mapped back to canvas space when
		// el.zoomed, otherwise the full canvas sheet), or null when
		// that intersection has no area.
		cb := el.canvas_bounds
		vis_x, vis_w: f32
		vis_y, vis_h: f32
		if el.zoomed && frame.has_zoom && frame.zoom_transform.scale > 0 {
			zt := frame.zoom_transform
			zw := frame.zoom_clip_window
			cx0 := max((zw.x - zt.offset.x) / zt.scale, 0)
			cy0 := max((zw.y - zt.offset.y) / zt.scale, 0)
			cx1 := min((zw.x + zw.width - zt.offset.x) / zt.scale, canvas.width)
			cy1 := min((zw.y + zw.height - zt.offset.y) / zt.scale, canvas.height)
			ix0 := max(cb.x, cx0)
			iy0 := max(cb.y, cy0)
			ix1 := min(cb.x + cb.width, cx1)
			iy1 := min(cb.y + cb.height, cy1)
			vis_x, vis_w = ix0, ix1 - ix0
			vis_y, vis_h = iy0, iy1 - iy0
		} else {
			if cb.x >= 0 {
				remaining := canvas.width - cb.x
				if cb.width <= remaining {
					vis_x, vis_w = cb.x, cb.width
				} else {
					vis_x, vis_w = cb.x, remaining
				}
			} else {
				vis_x = 0
				vis_w = min(cb.width + cb.x, canvas.width)
			}
			if cb.y >= 0 {
				remaining := canvas.height - cb.y
				if cb.height <= remaining {
					vis_y, vis_h = cb.y, cb.height
				} else {
					vis_y, vis_h = cb.y, remaining
				}
			} else {
				vis_y = 0
				vis_h = min(cb.height + cb.y, canvas.height)
			}
		}
		strings.write_string(b, ",\"visible_canvas_bounds\":")
		if vis_w <= 0 || vis_h <= 0 {
			strings.write_string(b, "null")
		} else {
			strings.write_string(b, "{\"x\":")
			write_f32_exact(b, vis_x)
			strings.write_string(b, ",\"y\":")
			write_f32_exact(b, vis_y)
			strings.write_string(b, ",\"width\":")
			write_f32_exact(b, vis_w)
			strings.write_string(b, ",\"height\":")
			write_f32_exact(b, vis_h)
			strings.write_byte(b, '}')
		}
		strings.write_string(b, ",\"canvas_bounds\":{\"x\":")
		write_f32_exact(b, el.canvas_bounds.x)
		strings.write_string(b, ",\"y\":")
		write_f32_exact(b, el.canvas_bounds.y)
		strings.write_string(b, ",\"width\":")
		write_f32_exact(b, el.canvas_bounds.width)
		strings.write_string(b, ",\"height\":")
		write_f32_exact(b, el.canvas_bounds.height)
		strings.write_byte(b, '}')
	}
	write_source(b, frame, el)
	write_label_style(b, dagda.label_style_of(frame, el.info.id))
	write_field_style(b, frame, el)
	if !is_masked {
		write_spelling(b, frame, el)
		write_highlights(b, frame, el)
		write_text_links(b, frame, el)
		write_inline_images(b, frame, el)
	}
	// Only read-only labels are selectable, so a masked field never is.
	if dagda.text_selectable(frame, el.info.id) {
		strings.write_string(b, ",\"selectable\":true")
	}
	if is_masked {
		strings.write_string(b, ",\"masked\":true,\"text_length\":")
		strings.write_int(b, dagda.grapheme_count(el.text))
		strings.write_string(b, mf.revealed ? ",\"revealed\":true" : ",\"revealed\":false")
	}
	// "disabled":true only on a disabled button (#243); it offers no
	// actions, so invoke replies Unsupported_Action. Others omit the key.
	if el.disabled {
		strings.write_string(b, ",\"disabled\":true")
	}
	write_toggle_state(b, toggle_state_maybe(frame, el))
	write_menu_check(b, frame.menu_checks, el)
	write_menu_tree(b, frame.menu_tree, el)
	write_menu_access_key(b, frame.menu_access_keys, el)
	write_tooltip(b, frame, el)
	write_dropdown(b, frame, el)
	write_popover(b, frame, el)
	write_color_picker(b, frame, el)
	if angle := dagda.rotation_of(frame, el.info.id); angle != 0 {
		strings.write_string(b, ",\"rotation\":")
		write_f32_exact(b, angle)
	}
	write_gradient(b, frame, el)
	write_shadow(b, frame, el)
	write_text_path(b, frame, el)
	write_surface(b, frame, el)
	strings.write_string(b, ",\"actions\":[")
	first := true
	if .Activate in el.actions {
		if !first {
			strings.write_byte(b, ',')
		}
		write_json_string(b, action_name(.Activate))
		first = false
	}
	strings.write_string(b, "]}")
}

single_object :: proc(line: string) -> bool {
	t := json.make_tokenizer(line, .JSON, true)
	depth := 0
	started := false
	for {
		token, err := json.get_token(&t)
		if token.kind == .EOF {
			return started && depth == 0
		}
		if err != .None || token.kind == .Invalid || token.kind == .Ident {
			return false
		}
		if !started {
			if token.kind != .Open_Brace {
				return false
			}
			started = true
		} else if depth == 0 {
			return false
		}
		switch token.kind {
		case .Open_Brace, .Open_Bracket:
			depth += 1
		case .Close_Brace, .Close_Bracket:
			depth -= 1
			if depth < 0 {
				return false
			}
		case .EOF, .Invalid, .Ident:
			return false
		case .Null, .False, .True, .Infinity, .NaN, .Integer, .Float, .String, .Colon, .Comma:
		}
	}
}

// Request is one validated driver request: the whole line parsed once as a
// JSON object, with its top-level "op". Every router reads this value (the
// server, dispatch, dispatch_edits, registered host operations and an
// authorization gate), so they cannot disagree about which operation a line
// asks for, and no handler runs on a line that is not valid JSON.
Request :: struct {
	line:  string,      // the request line, borrowed
	op:    string,      // top-level "op", escapes decoded; borrowed from value
	obj:   json.Object, // the parsed object; borrowed from value
	value: json.Value,  // owned; release with request_destroy
}

// parse_request validates line completely and parses it once. ok is false
// (the request answers Malformed_Request and reaches no handler) for invalid
// UTF-8, anything that is not exactly one JSON object, a missing or
// non-string "op", and more than one top-level "op" (spelled alike or with
// different escapes), which would leave the operation ambiguous. JSON
// escapes are decoded: {"op":"capt\u0075re"} is a capture.
parse_request :: proc(line: string, allocator := context.allocator) -> (req: Request, ok: bool) {
	if !utf8.valid_string(line) || !single_top_level_op(line) {
		return {}, false
	}
	value, err := json.parse_string(line, .JSON, true, allocator)
	if err != .None {
		return {}, false
	}
	obj, is_obj := value.(json.Object)
	op, has_op := get_string(obj, "op")
	if !is_obj || !has_op {
		json.destroy_value(value, allocator)
		return {}, false
	}
	return {line = line, op = op, obj = obj, value = value}, true
}

request_destroy :: proc(req: ^Request) {
	json.destroy_value(req.value)
	req^ = {}
}

// single_top_level_op is the token pass parse_request runs before parsing:
// exactly one value, an object, with at most one top-level key that decodes
// to "op". The JSON parser keeps only one of two equal keys, so a duplicate
// has to be caught here.
@(private = "file")
single_top_level_op :: proc(line: string) -> bool {
	if !single_object(line) {
		return false
	}
	t := json.make_tokenizer(line, .JSON, true)
	depth := 0
	expect_key := false
	ops := 0
	for {
		token, err := json.get_token(&t)
		if token.kind == .EOF || err != .None {
			return ops <= 1
		}
		#partial switch token.kind {
		case .Open_Brace, .Open_Bracket:
			depth += 1
			expect_key = depth == 1 && token.kind == .Open_Brace
		case .Close_Brace, .Close_Bracket:
			depth -= 1
		case .Comma:
			expect_key = depth == 1
		case .String:
			if depth == 1 && expect_key && is_key_name(token.text, "op") {
				ops += 1
			}
			expect_key = false
		}
	}
}

get_string :: proc(obj: json.Object, key: string) -> (string, bool) {
	v, ok := obj[key]
	if !ok {
		return "", false
	}
	s, is_str := v.(json.String)
	return string(s), is_str
}

parse_exact_u64_token :: proc(kind: json.Token_Kind, text: string) -> (u64, bool) {
	if kind != .Integer || len(text) == 0 {
		return 0, false
	}
	for i in 0 ..< len(text) {
		if text[i] < '0' || text[i] > '9' {
			return 0, false
		}
	}
	val, ok := strconv.parse_u64(text)
	return val, ok
}

is_key_name :: proc(token_text: string, target_key: string) -> bool {
	value, err := json.parse_string(token_text, .JSON, true)
	if err != .None {
		return false
	}
	defer json.destroy_value(value)
	s, ok := value.(json.String)
	return ok && string(s) == target_key
}

// extract_top_level_u64 parses a top-level unsigned 64-bit integer field directly
// from the original JSON token text so the full u64 range [0, max(u64)] round-trips
// without signed i64 overflow or float rounding, and any out-of-range or non-integer
// value is rejected before reaching the application handler.
extract_top_level_u64 :: proc(line: string, target_key: string) -> (val: u64, found: bool, ok: bool) {
	t := json.make_tokenizer(line, .JSON, true)
	depth := 0
	key_matches := false
	pending := false
	for {
		token, err := json.get_token(&t)
		if token.kind == .EOF {
			return val, found, found
		}
		if err != .None {
			return 0, false, false
		}
		if pending {
			if depth == 1 {
				parsed, valid := parse_exact_u64_token(token.kind, token.text)
				if !valid {
					return 0, true, false
				}
				val = parsed
				found = true
			}
			pending = false
		}
		switch token.kind {
		case .Open_Brace, .Open_Bracket:
			depth += 1
		case .Close_Brace, .Close_Bracket:
			depth -= 1
		case .String:
			if depth == 1 {
				key_matches = is_key_name(token.text, target_key)
			}
		case .Colon:
			if depth == 1 && key_matches {
				pending = true
			}
			key_matches = false
		case .Null, .False, .True, .Infinity, .NaN, .Integer, .Float, .Ident, .Comma, .EOF, .Invalid:
		}
	}
}

// The exact largest finite f32, widened to f64. A rounded
// decimal cutoff would reject that last representable value.
max_f32_widened :: proc() -> f64 {
	return f64(transmute(f32)u32(0x7F7FFFFF))
}

// parse_f32_token converts an original JSON number token to a
// finite f32 without going through the parser's integer value,
// so huge integer tokens cannot wrap before conversion. Valid
// fractional and exponent forms are accepted; anything outside
// the finite f32 range is rejected.
parse_f32_token :: proc(kind: json.Token_Kind, text: string) -> (f32, bool) {
	if kind != .Integer && kind != .Float {
		return 0, false
	}
	val, ok := strconv.parse_f64(text)
	if !ok || val != val || val > max_f32_widened() || val < -max_f32_widened() {
		return 0, false
	}
	return f32(val), true
}

extract_top_level_f32 :: proc(line: string, target_key: string) -> (val: f32, found: bool, ok: bool) {
	t := json.make_tokenizer(line, .JSON, true)
	depth := 0
	key_matches := false
	pending := false
	for {
		token, err := json.get_token(&t)
		if token.kind == .EOF {
			return val, found, found
		}
		if err != .None {
			return 0, false, false
		}
		if pending {
			if depth == 1 {
				parsed, valid := parse_f32_token(token.kind, token.text)
				if !valid {
					return 0, true, false
				}
				val = parsed
				found = true
			}
			pending = false
		}
		switch token.kind {
		case .Open_Brace, .Open_Bracket:
			depth += 1
		case .Close_Brace, .Close_Bracket:
			depth -= 1
		case .String:
			if depth == 1 {
				key_matches = is_key_name(token.text, target_key)
			}
		case .Colon:
			if depth == 1 && key_matches {
				pending = true
			}
			key_matches = false
		case .Null, .False, .True, .Infinity, .NaN, .Integer, .Float, .Ident, .Comma, .EOF, .Invalid:
		}
	}
}

// dispatch handles one newline-delimited JSON request against a resolved
// dagda.Frame and Action_Handler. It returns the owned JSON reply line
// (caller deletes) and whether an action was applied (so the host can rebuild
// and redraw the frame).
dispatch :: proc(
	frame: dagda.Frame,
	handler: dagda.Action_Handler,
	user_data: rawptr,
	line: string,
) -> (reply: string, applied: bool) {
	req, ok := parse_request(line)
	if !ok {
		return reply_error("Malformed_Request"), false
	}
	defer request_destroy(&req)
	return dispatch_op(frame, handler, user_data, req)
}

// dispatch_op is dispatch for a request parse_request already validated.
dispatch_op :: proc(
	frame: dagda.Frame,
	handler: dagda.Action_Handler,
	user_data: rawptr,
	req: Request,
) -> (reply: string, applied: bool) {
	obj, op, line := req.obj, req.op, req.line
	switch op {
	case "inspect":
		full_selection, valid_full := obj["full_selection"].(json.Boolean)
		if "full_selection" in obj && !valid_full { return reply_error("Malformed_Request"), false }
		role_val, has_role_key := obj["role"]
		b: strings.Builder
		strings.builder_init(&b)

		if !has_role_key {
			strings.write_string(&b, "{\"ok\":true,\"elements\":[")
			for el, i in frame.elements {
				if i > 0 {
					strings.write_byte(&b, ',')
				}
				write_resolved_element(&b, frame, el, bool(full_selection))
			}
			strings.write_string(&b, "]}")
			return strings.to_string(b), false
		}

		role_str, is_str := role_val.(json.String)
		if !is_str {
			strings.builder_destroy(&b)
			return reply_error("Malformed_Request"), false
		}

		// Emit each match directly from the frame role walk, in declaration
		// order: top-level elements matching role_target, and any inline links
		// whose own role matches role_target (reporting the link itself). A
		// missing role is Unknown_Role.
		strings.write_string(&b, "{\"ok\":true,\"elements\":[")
		emitted := 0
		role_target := string(role_str)
		for el in frame.elements {
			if el.info.role == role_target {
				if emitted > 0 {
					strings.write_byte(&b, ',')
				}
				write_resolved_element(&b, frame, el, bool(full_selection))
				emitted += 1
			}
			write_matching_link_roles(&b, frame, el, role_target, &emitted)
		}
		if emitted == 0 {
			strings.builder_destroy(&b)
			return reply_error("Unknown_Role"), false
		}
		strings.write_string(&b, "]}")
		return strings.to_string(b), false

	case "hit-test":
		// Read-only: coordinates are logical window coordinates,
		// the same space inspect reports as bounds. Delegates to
		// dagda.hit_test, so a query answers exactly what a
		// pointer press would hit without touching focus,
		// actions, or application state. ID 0 is a valid hit.
		x, _, ok_x := extract_top_level_f32(line, "x")
		y, _, ok_y := extract_top_level_f32(line, "y")
		if !ok_x || !ok_y {
			return reply_error("Malformed_Request"), false
		}
		b: strings.Builder
		strings.builder_init(&b)
		strings.write_string(&b, "{\"ok\":true,\"id\":")
		if hit_id, hit := dagda.hit_test(frame, {x = x, y = y}); hit {
			strings.write_u64(&b, u64(hit_id))
		} else {
			strings.write_string(&b, "null")
		}
		strings.write_byte(&b, '}')
		return strings.to_string(b), false

	case "invoke":
		raw_id, _, ok_id := extract_top_level_u64(line, "id")
		act_str, ok_act := get_string(obj, "action")
		if !ok_id || !ok_act {
			return reply_error("Malformed_Request"), false
		}
		id := dagda.Object_Id(raw_id)
		act, valid_act := parse_action(act_str)
		if !valid_act {
			return reply_error("Unknown_Action"), false
		}
		res := dagda.invoke(frame, id, act, handler, user_data)
		switch res {
		case .Applied:
			b: strings.Builder
			strings.builder_init(&b)
			strings.write_string(&b, "{\"ok\":true,\"id\":")
			strings.write_u64(&b, u64(id))
			strings.write_string(&b, ",\"action\":")
			write_json_string(&b, action_name(act))
			strings.write_byte(&b, '}')
			return strings.to_string(b), true
		case .Unknown_Object:
			return reply_error("Unknown_Object"), false
		case .Unsupported_Action:
			return reply_error("Unsupported_Action"), false
		case .Not_Handled:
			return reply_error("Not_Handled"), false
		}
	}

	return reply_error("Unknown_Operation"), false
}
