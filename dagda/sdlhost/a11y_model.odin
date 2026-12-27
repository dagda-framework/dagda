package sdlhost

// One accessibility model for every desktop adapter (AT-SPI, NSAccessibility,
// UI Automation). Proposed for the shared contract in a11y.odin.
//
// Cost. The node list is rebuilt only when Host.frame_gen changes, and
// host_sync_driver_frame bumps that serial. It runs after every frame rebuild
// and whenever a menu, dropdown or colour popup opens or closes. Every other
// call is O(1) apart from a focus change, which touches two nodes. It compares
// focus, the focused field's selection and the window's active state, and
// allocates nothing.
//
// Content. Canvas elements come from the resolved frame, menus from the
// resolved driver overlay: the menu-bar titles, and for each open level a
// Menu container holding its items with their enabled, checked and
// highlighted (focused) state. Dropdown option rows and colour swatches are
// not yet modelled.

import sdl "vendor:sdl3"
import "dagda:dagda"

A11y_Node_Kind :: enum u8 {
	Element,       // canvas element; key.id is its Object_Id
	Menu_Bar_Item, // a menu-bar title (driver role "menu.title")
	Menu,          // an open menu level; key.id is its parent's id
	Menu_Item,     // an item of an open menu level
	// The command palette (#246), in its own kinds so no app Object_Id can
	// name one of its nodes.
	Palette,       // its container; key.id is PALETTE_A11Y_ID
	Palette_Field, // its search field; key.id is PALETTE_A11Y_ID
	Palette_Row,   // a row or group heading; key.id is the row's uid
	Text_Link,     // inline link/entity span inside a Label (#342); key.id is link.action_id
	Table_Column, // macOS AXColumn, keyed by its header ID
	Inline_Image, // inline image with alt text inside a Label; key.id is a11y_inline_image_id
}

// a11y_kind_is_palette reports a node of the open command palette.
a11y_kind_is_palette :: proc "contextless" (k: A11y_Node_Kind) -> bool {
	return k == .Palette || k == .Palette_Field || k == .Palette_Row
}

A11y_Key :: struct {
	id:   dagda.Object_Id,
	kind: A11y_Node_Kind,
}

A11y_Model_Node :: struct {
	using node: Resolved_A11y_Node,
	key:        A11y_Key,
	has_parent: bool,
	parent:     A11y_Key, // window when has_parent is false
	menu_index: int,      // Menu_Bar_Item: index into App.menus
}

A11y_Selection :: struct {
	active:    bool,
	id:        dagda.Object_Id,
	anchor:    int, // UTF-8 bytes
	caret:     int,
	readonly:  bool,            // read-only selectable label selection (#341)
	anchor_id: dagda.Object_Id, // anchor label ID when readonly (may differ from id across labels)
}

A11y_Change :: enum {
	Structure,     // nodes, names, values or states other than focus changed
	Focus,         // focus moved; old_focus/focus hold both ends
	Selection,     // caret or selection moved in the focused field
	Window_Active, // the window gained or lost keyboard focus
}
A11y_Changes :: bit_set[A11y_Change]

A11y_Model :: struct {
	built:         bool,
	serial:        u64,
	nodes:         [dynamic]A11y_Model_Node, // strings borrow h.frame / h.driver_frame / App
	window_active: bool,
	has_focus:     bool,
	focus:         A11y_Key,
	had_focus:     bool, // previous focus, valid after a .Focus change
	old_focus:     A11y_Key,
	selection:     A11y_Selection,
}

a11y_model_destroy :: proc(m: ^A11y_Model) {
	delete(m.nodes)
	m^ = {}
}

a11y_model_find :: proc "contextless" (m: ^A11y_Model, key: A11y_Key) -> ^A11y_Model_Node {
	for &n in m.nodes {
		if n.key == key {
			return &n
		}
	}
	return nil
}

a11y_is_exposed_element :: proc (el: dagda.Resolved_Element) -> bool {
	return !dagda.is_decoration(el.kind) && !el.window_overlay
}

// a11y_current_focus reports what has keyboard focus: the highlighted item of
// an open menu, else the focused text field, else the focused element.
a11y_current_focus :: proc (h: ^Host) -> (A11y_Key, bool) {
	if palette_is_open(h) {
		// The highlighted row, as an open menu's; else the search field.
		if i := h.cmd_palette.highlighted; i >= 0 && i < len(h.cmd_palette.entries) {
			return {h.cmd_palette.entries[i].uid, .Palette_Row}, true
		}
		return {PALETTE_A11Y_ID, .Palette_Field}, true
	}
	if menu_is_open(&h.menu) {
		level := h.menu.depth
		if level > 0 && h.menu.sub[level - 1].has_highlighted {
			return {h.menu.sub[level - 1].highlighted_id, .Menu_Item}, true
		}
		if level == 0 && h.menu.has_highlighted {
			return {h.menu.highlighted_id, .Menu_Item}, true
		}
	}
	// A shown popover's highlighted item, as the palette's row (#346).
	if key, ok := popover_a11y_focus(h); ok {
		return key, true
	}
	if h.text_edit.focused {
		return {h.text_edit.active_id, .Element}, true
	}
	if h.focus.has_focus {
		if _, is_link := dagda.text_link_find_action(h.frame, h.focus.focused_id); is_link {
			return {h.focus.focused_id, .Text_Link}, true
		}
		return {h.focus.focused_id, .Element}, true
	}
	return {}, false
}

a11y_current_selection :: proc (h: ^Host) -> A11y_Selection {
	if h.text_edit.focused {
		return {active = true, id = h.text_edit.active_id, anchor = h.text_edit.session.anchor, caret = h.text_edit.session.caret}
	}
	if h.label_sel.active {
		return {
			active    = true,
			id        = h.label_sel.focus.id,
			anchor    = h.label_sel.anchor.offset,
			caret     = h.label_sel.focus.offset,
			readonly  = true,
			anchor_id = h.label_sel.anchor.id,
		}
	}
	return {}
}

// a11y_element_selection returns the directional (anchor, caret) byte offsets
// selected in element id: for the focused editable field, or for a selectable
// read-only label covered by the active label selection (#341).
a11y_element_selection :: proc(h: ^Host, id: dagda.Object_Id) -> (anchor: int, caret: int, ok: bool) {
	if h.text_edit.focused && h.text_edit.active_id == id {
		return h.text_edit.session.anchor, h.text_edit.session.caret, true
	}
	if s, e, has_sel := label_sel_range_for(h, id); has_sel {
		return s, e, true
	}
	return 0, 0, false
}

a11y_window_active :: proc(h: ^Host) -> bool {
	return h.window != nil && .INPUT_FOCUS in sdl.GetWindowFlags(h.window)
}

// a11y_model_update brings m up to date with h and reports what changed.
// The first call reports .Structure.
a11y_model_update :: proc(h: ^Host, m: ^A11y_Model) -> (changes: A11y_Changes) {
	if !m.built || m.serial != h.frame_gen {
		a11y_model_build(h, m)
		changes += {.Structure}
	}
	focus, has_focus := a11y_current_focus(h)
	if has_focus != m.has_focus || (has_focus && focus != m.focus) {
		if old := a11y_model_find(m, m.focus); m.has_focus && old != nil {
			old.states -= {.Focused}
		}
		if cur := a11y_model_find(m, focus); has_focus && cur != nil {
			cur.states += {.Focused}
		}
		m.had_focus, m.old_focus = m.has_focus, m.focus
		m.has_focus, m.focus = has_focus, focus
		changes += {.Focus}
	}
	sel := a11y_current_selection(h)
	if sel != m.selection {
		m.selection = sel
		changes += {.Selection}
	}
	if active := a11y_window_active(h); active != m.window_active {
		m.window_active = active
		changes += {.Window_Active}
	}
	return
}

@(private = "file")
a11y_model_build :: proc(h: ^Host, m: ^A11y_Model) {
	m.built = true
	m.serial = h.frame_gen
	clear(&m.nodes)
	for el in h.frame.elements {
		if a11y_is_exposed_element(el) {
			n := A11y_Model_Node{node = a11y_resolve_element(h, el), key = {el.info.id, .Element}}
			if parent, ok := n.node.parent_id.?; ok {
				n.has_parent, n.parent = true, {parent, .Element}
			}
			popover_a11y_adjust(h, &n) // #346
			append(&m.nodes, n)
			when ODIN_OS == .Darwin {
				if n.role == .Column_Header {
					column := n
					column.key.kind = .Table_Column
					column.parent = {n.table.table_id, .Element}
					column.can_activate = false
					append(&m.nodes, column)
				}
			}
			if el.kind == .Label && len(h.frame.text_links) > 0 {
				for link in h.frame.text_links {
					if link.id != el.info.id {
						continue
					}
					append(&m.nodes, A11y_Model_Node{
						node       = a11y_resolve_text_link(h, el, link),
						key        = {link.action_id, .Text_Link},
						has_parent = true,
						parent     = {el.info.id, .Element},
					})
				}
			}
			if el.kind == .Label && len(h.frame.inline_images) > 0 && !dagda.is_masked_field(h.frame, el.info.id) {
				for img in h.frame.inline_images {
					if img.id != el.info.id || !a11y_inline_image_exposed(img) {
						continue
					}
					inode := a11y_resolve_inline_image(h, el, img)
					append(&m.nodes, A11y_Model_Node{
						node       = inode,
						key        = {inode.id, .Inline_Image},
						has_parent = true,
						parent     = {el.info.id, .Element},
					})
				}
			}
		}
	}

	// Menu-bar titles, from the resolved driver overlay (synthetic IDs that
	// are stable while App.menus is).
	title_index := 0
	for el in h.driver_frame.elements {
		if !el.window_overlay || el.info.role != "menu.title" {
			continue
		}
		open := h.menu.kind == .Menu_Bar && h.menu.menu_index == title_index
		append(&m.nodes, A11y_Model_Node{
			node = {
				id = el.info.id, role = .Menu, driver_role = el.info.role, name = el.text,
				bounds = el.bounds, can_activate = !open,
				states = {.Enabled, .Sensitive, .Visible, .Showing},
			},
			key = {el.info.id, .Menu_Bar_Item},
			menu_index = title_index,
		})
		title_index += 1
	}

	// Open menu levels: a Menu container per level, then its items. Bounds
	// and enabled/checked state come from the driver overlay.
	if menu_is_open(&h.menu) {
		for level in 0 ..= h.menu.depth {
			container := A11y_Model_Node{
				node = {role = .Menu, bounds = menu_level_rect(h, level), states = {.Enabled, .Sensitive, .Visible, .Showing}},
			}
			if level == 0 {
				if h.menu.kind == .Menu_Bar {
					title := a11y_title_key(m, h.menu.menu_index)
					container.key = {title.id, .Menu}
					container.has_parent, container.parent = true, title
					container.name = h.app.menus[h.menu.menu_index].text
				} else {
					container.key = {h.menu.context_id, .Menu}
				}
			} else {
				parent := h.menu.sub[level - 1].parent_id
				container.key = {parent, .Menu}
				container.has_parent, container.parent = true, {parent, .Menu_Item}
			}
			container.id = container.key.id
			append(&m.nodes, container)
			for item in menu_level_items(h, level) {
				n := a11y_resolve_menu_item(h, item)
				if el, ok := dagda.find(h.driver_frame, item.info.id); ok {
					n.bounds = el.bounds
				}
				if menu_item_is_submenu(h, item.info.id) {
					n.can_activate = false // opens a level; never a command
				}
				append(&m.nodes, A11y_Model_Node{node = n, key = {item.info.id, .Menu_Item}, has_parent = true, parent = container.key})
			}
		}
	}

	a11y_model_add_palette(h, m)

	// Keep the previously reported focus on the new nodes; the caller's
	// delta step then moves it, so a focus change that arrives with a
	// rebuild is still reported as .Focus.
	for &n in m.nodes {
		n.states -= {.Focused}
	}
	if m.has_focus {
		if n := a11y_model_find(m, m.focus); n != nil {
			n.states += {.Focused}
		}
	}
}

@(private = "file")
a11y_title_key :: proc(m: ^A11y_Model, menu_index: int) -> A11y_Key {
	for n in m.nodes {
		if n.key.kind == .Menu_Bar_Item && n.menu_index == menu_index {
			return n.key
		}
	}
	return {}
}

// a11y_open_menu_bar opens App.menus[index] as a press on its title does.
a11y_open_menu_bar :: proc(h: ^Host, index: int) -> bool {
	// Traced by menu_index: a menu title has no element id or revision.
	trace_assistive_menu(h, "a11y_menu_open", index)
	defer trace_assistive_done(h)
	if index < 0 || index >= menu_bar_count(h) || menu_is_composing(h) {
		trace_assistive_refused(h, index >= 0 && index < menu_bar_count(h) ? "composing" : "not_activatable")
		return false
	}
	menu_open_bar(h, index, true)
	return menu_is_open(&h.menu)
}

// a11y_activate_menu_item closes the menu and activates an enabled command
// item of an open level, as a pointer release on it does.
a11y_activate_menu_item :: proc(h: ^Host, id: dagda.Object_Id) -> bool {
	trace_assistive(h, "a11y_menu_activate", id)
	defer trace_assistive_done(h)
	if !menu_is_open(&h.menu) || menu_item_is_submenu(h, id) {
		trace_assistive_refused(h, "not_activatable")
		return false
	}
	for level in 0 ..= h.menu.depth {
		for item in menu_level_items(h, level) {
			if item.info.id != id {
				continue
			}
			if !item.enabled {
				trace_assistive_refused(h, "disabled")
				return false
			}
			// Closes the menu, then performs the row: a spelling row of a
			// field's menu through spell_choose, any other through App.handle.
			if !menu_choose_item(h, id, .Local) {
				trace_assistive_refused(h, "not_activatable")
				return false
			}
			if !host_rebuild_frame(h) {
				h.a11y.rebuild_failed = true
				return false
			}
			return true
		}
	}
	trace_assistive_refused(h, "not_activatable")
	return false
}

// The command palette and shortcut sheet (#246): a Menu container named for
// the surface, holding the search field (a single-line text field whose
// value is the query) and one Menu_Item per row, with group headings as
// Headings. Its nodes have kinds of their own (Palette, Palette_Field,
// Palette_Row), so an app element can never pass for one whatever its id. A
// row's id is its uid: what it runs and shows, not where it sits, so a
// request queued before the list changed reaches the same row or none.
PALETTE_A11Y_ID :: dagda.Object_Id(1)

@(private = "file")
a11y_model_add_palette :: proc(h: ^Host, m: ^A11y_Model) {
	if !palette_is_open(h) {
		return
	}
	p := &h.cmd_palette
	shown := Accessibility_State_Set{.Enabled, .Sensitive, .Visible, .Showing}
	container := A11y_Model_Node{
		node = {
			id = PALETTE_A11Y_ID, role = .Menu, driver_role = "palette",
			name = p.surface == .Keymap ? "Keyboard Shortcuts" : "Command Palette",
			bounds = palette_rect(h), states = shown,
		},
		key = {PALETTE_A11Y_ID, .Palette},
	}
	append(&m.nodes, container)
	append(&m.nodes, A11y_Model_Node{
		node = {
			id = PALETTE_A11Y_ID, role = .Text_Field, driver_role = "palette.query",
			name = palette_placeholder(h), value = palette_query(h),
			bounds = palette_field_rect(h), states = shown + {.Focusable, .Single_Line},
		},
		key = {PALETTE_A11Y_ID, .Palette_Field},
		has_parent = true, parent = container.key,
	})
	for e, i in p.entries {
		id := e.uid
		bounds := palette_row_rect(h, i)
		states := Accessibility_State_Set{.Visible}
		if bounds.width > 0 {
			states += {.Showing}
		}
		if e.kind == .Group {
			append(&m.nodes, A11y_Model_Node{
				node = {id = id, role = .Heading, driver_role = "palette.group", name = e.label, level = 2, bounds = bounds, states = states + {.Enabled}},
				key = {id, .Palette_Row}, has_parent = true, parent = container.key,
			})
			continue
		}
		if e.enabled {
			states += {.Enabled, .Sensitive, .Focusable}
		} else {
			states += {.Disabled}
		}
		// The binding is the row's value, so a screen reader reads "Save,
		// Ctrl+S"; a disabled row's value is its reason.
		value := e.keys
		if !e.enabled && len(e.reason) > 0 {
			value = e.reason
		}
		append(&m.nodes, A11y_Model_Node{
			node = {
				id = id, role = .Menu_Item, driver_role = "palette.row", name = e.label, value = value,
				bounds = bounds, states = states, can_activate = e.enabled,
			},
			key = {id, .Palette_Row}, has_parent = true, parent = container.key,
		})
	}
}
