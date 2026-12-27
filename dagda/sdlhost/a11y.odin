package sdlhost

import "core:unicode/utf8"
import "dagda:dagda"

// Accessibility_Role identifies the platform accessibility role of an element
// while keeping its app-defined driver role (Object_Info.role) untouched.
// .Auto infers a sensible role from Element_Kind and editability.
Accessibility_Role :: enum {
	Auto,
	Heading,
	Paragraph,
	Button,
	Text_Field,
	Label,
	Menu,
	Menu_Item,
	Link,
	Table,
	Column_Header,
	Row,
	Cell,
	Table_Header,
	Dialog,
	Combo_Box,
	List,
	List_Item,
	Status,
	Alert,
	Splitter,
	Navigation,
	Image, // an inline image with alt text, a child of its Label (appended last)
}

// Coordinates are logical indices in the complete application-owned ordering.
Accessibility_Table_Position :: struct {
	table_id: dagda.Object_Id,
	row, column, row_count, column_count: int,
	selected, multiple, has_selection: bool,
}

// Accessibility_Node attaches optional accessibility metadata to an element
// identified by its stable dagda.Object_Id. Borrowed under the same
// slice-borrowing contract as App.editable_text_targets and
// App.decoration_colors: keep backing arrays and name strings valid until
// sdlhost.run returns, and refresh entries only from the host-thread builder.
Accessibility_Node :: struct {
	id:    dagda.Object_Id,
	role:  Accessibility_Role,
	name:  string, // optional accessible name override
	level: int,    // optional heading level (e.g. 1..6) for .Heading
	parent: Maybe(dagda.Object_Id), // table for a header/row, row for a cell
	table: Accessibility_Table_Position,
}

// Accessibility_State represents platform-neutral accessibility states derived
// from the resolved frame, focus, text session, toggle buttons, and menus.
Accessibility_State :: enum {
	Enabled,
	Sensitive,
	Visible,
	Showing,
	Focusable,
	Focused,
	Editable,
	Single_Line,
	Multi_Line,
	Checked,
	Indeterminate,
	Disabled,
	Selectable_Text, // read-only label opted into selection (#341)
	Secure, // masked password field (#347); plain text is never exposed
}

Accessibility_State_Set :: bit_set[Accessibility_State]

// Resolved_A11y_Node is a platform-neutral snapshot of one accessible element
// derived from the resolved frame. Platform adapters (Linux AT-SPI2, and
// future macOS NSAccessibility / Windows UI Automation adapters) project from
// this model while keeping Object_Info.role intact for driver queries.
Resolved_A11y_Node :: struct {
	id:          dagda.Object_Id,
	role:        Accessibility_Role,
	driver_role: string,
	name:        string,
	value:       string,
	level:       int,
	bounds:      dagda.Rect,
	states:      Accessibility_State_Set,
	can_activate:  bool,
	is_toggle:     bool,
	is_menu_item:  bool,
	masked_length: int, // grapheme count when .Secure in states (#347); value is ""
	parent_id: Maybe(dagda.Object_Id),
	table: Accessibility_Table_Position,
}

@(private = "package")
a11y_find_node :: proc(nodes: []Accessibility_Node, id: dagda.Object_Id) -> (Accessibility_Node, bool) {
	for node in nodes {
		if node.id == id {
			return node, true
		}
	}
	return {}, false
}

@(private = "package")
a11y_effective_role :: proc(
	el: dagda.Resolved_Element,
	node: Accessibility_Node,
	editable: bool,
	multiline: bool,
) -> Accessibility_Role {
	if node.role != .Auto {
		return node.role
	}
	#partial switch el.kind {
	case .Button:
		return .Button
	case .Label:
		if editable {
			return multiline ? .Paragraph : .Text_Field
		}
		return .Label
	}
	return .Label
}

@(private = "package")
a11y_effective_name :: proc(
	el: dagda.Resolved_Element,
	node: Accessibility_Node,
	editable: bool,
	masked := false,
) -> string {
	if len(node.name) > 0 {
		return node.name
	}
	if editable || masked {
		return ""
	}
	return el.text
}

// a11y_resolve_element builds a platform-neutral Resolved_A11y_Node from a
// resolved frame element and live host state.
@(private = "package")
a11y_resolve_element :: proc(h: ^Host, el: dagda.Resolved_Element) -> Resolved_A11y_Node {
	node, _ := a11y_find_node(h.app.accessibility_nodes, el.info.id)
	return a11y_resolve_declared_element(h, el, node)
}

@(private = "package")
a11y_resolve_declared_element :: proc(h: ^Host, el: dagda.Resolved_Element, node: Accessibility_Node) -> Resolved_A11y_Node {
	masked := dagda.is_masked_field(h.frame, el.info.id)
	editable := text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, el.info.id)
	multiline := !masked && text_edit_is_multiline(h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets, el.info.id)
	role := a11y_effective_role(el, node, editable, multiline)
	name := a11y_effective_name(el, node, editable, masked)
	level := 0
	if role == .Heading {
		level = max(node.level, 0)
	}

	states := Accessibility_State_Set{.Enabled, .Sensitive, .Showing, .Visible}
	if el.disabled {
		// A disabled button (#243) is shown but neither enabled, sensitive
		// nor focusable, as a disabled menu item is.
		states = {.Disabled, .Showing, .Visible}
	} else if editable {
		states += {.Editable, .Focusable}
		states += multiline ? {.Multi_Line} : {.Single_Line}
	} else if is_focusable(el) {
		states += {.Focusable}
	} else if dagda.text_selectable(h.frame, el.info.id) {
		states += {.Selectable_Text}
	}
	if masked {
		states += {.Secure}
	}
	if (h.text_edit.focused && h.text_edit.active_id == el.info.id) ||
	   (!h.text_edit.focused && h.focus.has_focus && h.focus.focused_id == el.info.id) {
		states += {.Focused}
	}

	is_toggle := false
	if tstate, has_toggle := dagda.toggle_state_of(h.frame, el.info.id); has_toggle {
		is_toggle = true
		switch tstate {
		case .Off:
		case .On:
			states += {.Checked}
		case .Mixed:
			states += {.Indeterminate}
		}
	}

	return {
		id            = el.info.id,
		role          = role,
		driver_role   = el.info.role,
		name          = name,
		value         = (el.kind == .Label && !masked) ? el.text : "",
		level         = level,
		parent_id     = node.parent,
		table         = node.table,
		bounds        = el.bounds,
		states        = states,
		can_activate  = .Activate in el.actions,
		is_toggle     = is_toggle,
		masked_length = masked ? dagda.grapheme_count(el.text) : 0,
	}
}

// a11y_resolve_text_link builds a platform-neutral Resolved_A11y_Node for an
// inline link or entity span inside Label element el (#342). Uses the link's
// primary (first-line) rect so assistive activation points always land inside
// link text even when the link wraps across lines.
@(private = "package")
a11y_resolve_text_link :: proc(h: ^Host, el: dagda.Resolved_Element, link: dagda.Resolved_Text_Link) -> Resolved_A11y_Node {
	text := ""
	if link.start >= 0 && link.start <= link.end && link.end <= len(el.text) {
		text = el.text[link.start:link.end]
	}
	states := Accessibility_State_Set{.Showing, .Visible}
	if !el.disabled {
		states += {.Enabled, .Sensitive, .Focusable}
		if !h.text_edit.focused && h.focus.has_focus && h.focus.focused_id == link.action_id {
			states += {.Focused}
		}
	}
	bounds := el.bounds
	if primary, ok := dagda.text_link_primary_rect(link); ok {
		bounds = primary
	}
	return {
		id           = link.action_id,
		role         = .Link,
		driver_role  = len(link.role) > 0 ? link.role : el.info.role,
		name         = text,
		bounds       = bounds,
		states       = states,
		can_activate = !el.disabled,
	}
}

// a11y_inline_image_id is the stable accessibility ID of the inline image
// starting at byte_start in Label element_id: a salted hash, so it names no
// element, link action or image draw entry.
@(private = "package")
a11y_inline_image_id :: proc(element_id: dagda.Object_Id, byte_start: int) -> dagda.Object_Id {
	h: u64 = 14695981039346656037
	mix :: proc(h: ^u64, v: u64) {
		h^ ~= v
		h^ *= 1099511628211
	}
	mix(&h, 0x4131315F494D4147) // "A11Y_IMG"
	mix(&h, u64(element_id))
	mix(&h, u64(byte_start))
	return dagda.Object_Id(h)
}

// a11y_inline_image_exposed reports whether img is exposed as a child image
// node of its Label: it has alt text. An image without alt is decorative.
@(private = "package")
a11y_inline_image_exposed :: proc(img: dagda.Resolved_Inline_Image) -> bool {
	return len(img.alt) > 0
}

// a11y_resolve_inline_image builds a platform-neutral Resolved_A11y_Node for
// an inline image with alt text inside Label element el: an image named by
// its alt, at the image's laid-out bounds, neither focusable nor activatable.
@(private = "package")
a11y_resolve_inline_image :: proc(h: ^Host, el: dagda.Resolved_Element, img: dagda.Resolved_Inline_Image) -> Resolved_A11y_Node {
	states := Accessibility_State_Set{.Showing, .Visible}
	if !el.disabled {
		states += {.Enabled}
	}
	bounds := el.bounds
	if img.has_bounds {
		bounds = img.bounds
	}
	return {
		id          = a11y_inline_image_id(el.info.id, img.start),
		role        = .Image,
		driver_role = el.info.role,
		name        = img.alt,
		bounds      = bounds,
		states      = states,
		parent_id   = el.info.id,
	}
}

// a11y_resolve_menu_bar_menu builds a platform-neutral Resolved_A11y_Node for
// a top-level menu bar entry, using its resolved bar title rect when visible.
@(private = "package")
a11y_resolve_menu_bar_menu :: proc(h: ^Host, menu_idx: int) -> Resolved_A11y_Node {
	if h == nil || menu_idx < 0 || menu_idx >= len(h.app.menus) {
		return {}
	}
	states := Accessibility_State_Set{.Enabled, .Sensitive, .Visible}
	bounds: dagda.Rect
	if menu_bar_visible(h) {
		states += {.Showing}
		bounds = menu_bar_title_rect(h, menu_idx)
	}
	return {
		role   = .Menu,
		name   = h.app.menus[menu_idx].text,
		bounds = bounds,
		states = states,
	}
}

// a11y_resolve_menu_item builds a platform-neutral Resolved_A11y_Node for a
// menu item, using the resolved menu overlay bounds, showing, and highlighted
// focus state when its menu popup is open, plus disabled and checked states.
@(private = "package")
a11y_resolve_menu_item :: proc(h: ^Host, item: Menu_Item, menu_idx := -1, item_idx := -1) -> Resolved_A11y_Node {
	states := Accessibility_State_Set{.Visible}
	bounds: dagda.Rect
	is_open := menu_idx >= 0 && item_idx >= 0 && h != nil &&
	           h.menu.kind == .Menu_Bar && h.menu.menu_index == menu_idx
	if is_open {
		popup := menu_level_rect(h, 0)
		bounds = menu_level_item_rect(h, 0, popup, item_idx)
		if bounds.width > 0 && bounds.height > 0 {
			states += {.Showing}
		}
		if item.enabled {
			hi, has_hi, _ := menu_level_highlight(h, 0)
			if has_hi && hi == item_idx {
				states += {.Focused}
			}
		}
	}
	if item.enabled {
		states += {.Enabled, .Sensitive, .Focusable}
	} else {
		states += {.Disabled}
	}
	checked, has_check := menu_item_checked(h, item.info.id)
	if has_check && checked {
		states += {.Checked}
	}
	return {
		id           = item.info.id,
		role         = .Menu_Item,
		driver_role  = item.info.role,
		name         = item.text,
		bounds       = bounds,
		states       = states,
		can_activate = item.enabled,
		is_toggle    = has_check,
		is_menu_item = true,
	}
}

// --- Deliberate UTF-8 byte offset <-> AT-SPI character (Unicode scalar) offset mapping ---

a11y_utf8_char_count :: proc(s: string) -> int {
	return utf8.rune_count_in_string(s)
}

a11y_byte_to_char_offset :: proc(s: string, byte_offset: int) -> int {
	if byte_offset <= 0 {
		return 0
	}
	target := min(byte_offset, len(s))
	chars := 0
	pos := 0
	for pos < target {
		_, size := utf8.decode_rune_in_string(s[pos:])
		if size <= 0 || pos + size > target {
			break
		}
		pos += size
		chars += 1
	}
	return chars
}

a11y_char_to_byte_offset :: proc(s: string, char_offset: int) -> int {
	if char_offset <= 0 {
		return 0
	}
	chars := 0
	pos := 0
	for pos < len(s) && chars < char_offset {
		_, size := utf8.decode_rune_in_string(s[pos:])
		if size <= 0 {
			break
		}
		pos += size
		chars += 1
	}
	return pos
}

a11y_char_to_grapheme_byte_offset :: proc(s: string, char_offset: int) -> int {
	return dagda.clamp_grapheme_boundary(s, a11y_char_to_byte_offset(s, char_offset))
}

a11y_char_at_offset :: proc(s: string, char_offset: int) -> i32 {
	if char_offset < 0 {
		return 0
	}
	byte_pos := a11y_char_to_byte_offset(s, char_offset)
	if byte_pos >= len(s) {
		return 0
	}
	r, size := utf8.decode_rune_in_string(s[byte_pos:])
	if size <= 0 {
		return 0
	}
	return i32(r)
}

a11y_text_slice :: proc(s: string, start_char: int, end_char: int) -> string {
	total := a11y_utf8_char_count(s)
	sc := clamp(start_char, 0, total)
	ec := end_char < 0 ? total : clamp(end_char, 0, total)
	if ec <= sc {
		return ""
	}
	return s[a11y_char_to_byte_offset(s, sc):a11y_char_to_byte_offset(s, ec)]
}

A11y_Text_Diff :: struct {
	has_delete:     bool,
	del_start_char: int,
	del_len_char:   int,
	del_text:       string,
	has_insert:     bool,
	ins_start_char: int,
	ins_len_char:   int,
	ins_text:       string,
}

a11y_text_diff :: proc(old_text: string, new_text: string) -> A11y_Text_Diff {
	if old_text == new_text {
		return {}
	}
	prefix_bytes := 0
	prefix_chars := 0
	for prefix_bytes < len(old_text) && prefix_bytes < len(new_text) {
		ro, so := utf8.decode_rune_in_string(old_text[prefix_bytes:])
		rn, sn := utf8.decode_rune_in_string(new_text[prefix_bytes:])
		if so <= 0 || sn <= 0 || ro != rn || so != sn {
			break
		}
		prefix_bytes += so
		prefix_chars += 1
	}

	old_end := len(old_text)
	new_end := len(new_text)
	for old_end > prefix_bytes && new_end > prefix_bytes {
		ro, so := utf8.decode_last_rune_in_string(old_text[prefix_bytes:old_end])
		rn, sn := utf8.decode_last_rune_in_string(new_text[prefix_bytes:new_end])
		if so <= 0 || sn <= 0 || ro != rn || so != sn {
			break
		}
		old_end -= so
		new_end -= sn
	}

	diff: A11y_Text_Diff
	if old_end > prefix_bytes {
		diff.has_delete = true
		diff.del_start_char = prefix_chars
		diff.del_text = old_text[prefix_bytes:old_end]
		diff.del_len_char = a11y_utf8_char_count(diff.del_text)
	}
	if new_end > prefix_bytes {
		diff.has_insert = true
		diff.ins_start_char = prefix_chars
		diff.ins_text = new_text[prefix_bytes:new_end]
		diff.ins_len_char = a11y_utf8_char_count(diff.ins_text)
	}
	return diff
}
