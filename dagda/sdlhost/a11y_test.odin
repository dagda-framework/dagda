#+test
package sdlhost

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import "dagda:dagda"

@(test)
test_a11y_multibyte_offset_mapping :: proc(t: ^testing.T) {
	s := "café 😀!"
	testing.expect_value(t, len(s), 11)
	testing.expect_value(t, a11y_utf8_char_count(s), 7)
	testing.expect_value(t, a11y_byte_to_char_offset(s, 3), 3)
	testing.expect_value(t, a11y_byte_to_char_offset(s, 4), 3)
	testing.expect_value(t, a11y_byte_to_char_offset(s, 5), 4)
	testing.expect_value(t, a11y_byte_to_char_offset(s, 10), 6)
	testing.expect_value(t, a11y_char_to_byte_offset(s, 4), 5)
	testing.expect_value(t, a11y_char_to_byte_offset(s, 6), 10)
	testing.expect_value(t, a11y_char_at_offset(s, 3), i32('é'))
	testing.expect_value(t, a11y_char_at_offset(s, 5), i32('😀'))
	testing.expect_value(t, a11y_text_slice(s, 3, 6), "é 😀")
	testing.expect_value(t, a11y_text_slice(s, 4, -1), " 😀!")
}

@(test)
test_a11y_text_diff_multibyte :: proc(t: ^testing.T) {
	d1 := a11y_text_diff("caf!", "café!")
	testing.expect(t, !d1.has_delete && d1.has_insert)
	testing.expect_value(t, d1.ins_start_char, 3)
	testing.expect_value(t, d1.ins_len_char, 1)
	testing.expect_value(t, d1.ins_text, "é")

	d2 := a11y_text_diff("hi é—z", "hi okz")
	testing.expect(t, d2.has_delete && d2.has_insert)
	testing.expect_value(t, d2.del_start_char, 3)
	testing.expect_value(t, d2.del_len_char, 2)
	testing.expect_value(t, d2.del_text, "é—")
	testing.expect_value(t, d2.ins_start_char, 3)
	testing.expect_value(t, d2.ins_len_char, 2)
	testing.expect_value(t, d2.ins_text, "ok")
}

@(test)
test_a11y_resolved_tree_roles_states_and_driver_roles :: proc(t: ^testing.T) {
	A11y_Test_App :: struct {
		elements:  [5]dagda.Canvas_Element,
		editable:  [2]dagda.Object_Id,
		multiline: [1]dagda.Object_Id,
		toggles:   [1]dagda.Toggle_Button,
		nodes:     [3]Accessibility_Node,
		items:     [2]Menu_Item,
		menus:     [1]Menu,
		checks:    [1]dagda.Menu_Check,
	}
	a: A11y_Test_App
	a.editable = {2, 3}
	a.multiline = {2}
	a.toggles = {{id = 5, state = .On}}
	a.nodes = {
		{id = 1, role = .Heading, level = 1},
		{id = 2, role = .Paragraph, name = "Body paragraph"},
		{id = 3, role = .Text_Field, name = "Title field"},
	}
	a.items = {
		{info = {id = 10, role = "menu.grid"}, text = "Show Grid", enabled = true},
		{info = {id = 11, role = "menu.disabled"}, text = "Locked", enabled = false},
	}
	a.menus = {{text = "View", items = a.items[:]}}
	a.checks = {{id = 10, checked = true}}

	h: Host
	h.viewport = {400, 260}
	h.app = {
		user_data              = &a,
		canvas                 = proc(d: rawptr) -> dagda.Canvas {
			ap := (^A11y_Test_App)(d)
			ap.elements = {
				{info = {id = 1, role = "canvas.heading"}, kind = .Label, text = "Heading", bounds = {20, 40, 200, 32}},
				{info = {id = 2, role = "canvas.body"}, kind = .Label, text = "Hello café", bounds = {20, 80, 200, 60}},
				{info = {id = 3, role = "canvas.title"}, kind = .Label, text = "Sub", bounds = {20, 150, 200, 32}},
				{info = {id = 4, role = "canvas.submit"}, kind = .Button, text = "Submit", bounds = {20, 190, 90, 32}},
				{info = {id = 5, role = "toolbar.bold"}, kind = .Button, text = "Bold", bounds = {120, 190, 80, 32}},
			}
			return {size = {400, 260}, elements = ap.elements[:]}
		},
		text_edit              = {enabled = true},
		editable_text_targets  = a.editable[:],
		multiline_text_targets = a.multiline[:],
		toggle_buttons         = a.toggles[:],
		accessibility_nodes    = a.nodes[:],
		menus                  = a.menus[:],
		menu_checks            = a.checks[:],
	}
	defer {
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		delete(h.driver_menu_checks)
		dagda.frame_destroy(&h.frame)
		delete(h.toggle_buttons)
	}
	testing.expect(t, host_rebuild_frame(&h))

	el_h, _ := dagda.find(h.frame, 1)
	rh := a11y_resolve_element(&h, el_h)
	testing.expect_value(t, rh.role, Accessibility_Role.Heading)
	testing.expect_value(t, rh.level, 1)
	testing.expect_value(t, rh.name, "Heading")
	testing.expect_value(t, rh.driver_role, "canvas.heading")

	el_p, _ := dagda.find(h.frame, 2)
	rp := a11y_resolve_element(&h, el_p)
	testing.expect_value(t, rp.role, Accessibility_Role.Paragraph)
	testing.expect_value(t, rp.name, "Body paragraph")
	testing.expect_value(t, rp.value, "Hello café")
	testing.expect(t, .Editable in rp.states && .Multi_Line in rp.states && .Focusable in rp.states)

	el_t, _ := dagda.find(h.frame, 3)
	rt := a11y_resolve_element(&h, el_t)
	testing.expect_value(t, rt.role, Accessibility_Role.Text_Field)
	testing.expect(t, .Editable in rt.states && .Single_Line in rt.states)

	el_b, _ := dagda.find(h.frame, 5)
	rb := a11y_resolve_element(&h, el_b)
	testing.expect(t, rb.is_toggle && .Checked in rb.states)

	mi0 := a11y_resolve_menu_item(&h, a.items[0], 0, 0)
	testing.expect_value(t, mi0.role, Accessibility_Role.Menu_Item)
	testing.expect(t, .Checked in mi0.states && .Enabled in mi0.states && mi0.can_activate && mi0.is_toggle)
	// Closed menu item has zero overlay bounds and is not .Showing.
	testing.expect(t, .Showing not_in mi0.states && mi0.bounds.width == 0 && mi0.bounds.height == 0)

	mi1 := a11y_resolve_menu_item(&h, a.items[1], 0, 1)
	testing.expect(t, .Disabled in mi1.states && .Enabled not_in mi1.states && !mi1.can_activate)

	// Open the menu overlay: visible open menu items get resolved bounds, .Showing, and highlight .Focused.
	h.menu.kind = .Menu_Bar
	h.menu.menu_index = 0
	h.menu.has_highlighted = true
	h.menu.highlighted = 0
	h.menu.highlighted_id = a.items[0].info.id
	mi0_open := a11y_resolve_menu_item(&h, a.items[0], 0, 0)
	testing.expect(t, .Showing in mi0_open.states && .Focused in mi0_open.states)
	testing.expect(t, mi0_open.bounds.width > 0 && mi0_open.bounds.height > 0)
	mi1_open := a11y_resolve_menu_item(&h, a.items[1], 0, 1)
	testing.expect(t, .Showing in mi1_open.states && .Disabled in mi1_open.states && .Focused not_in mi1_open.states)
	testing.expect(t, mi1_open.bounds.width > 0 && mi1_open.bounds.height > 0)

	mb := a11y_resolve_menu_bar_menu(&h, 0)
	testing.expect_value(t, mb.role, Accessibility_Role.Menu)
	testing.expect(t, .Showing in mb.states && mb.bounds.width > 0 && mb.bounds.height > 0)
}

when ODIN_OS == .Linux {
@(test)
test_a11y_sync_idle_dirty_tracking_temp_allocator_and_oom :: proc(t: ^testing.T) {
	A11y_Sync_App :: struct {
		elements: [2]dagda.Canvas_Element,
		title:    string,
	}
	a: A11y_Sync_App
	a.title = "First"

	h: Host
	h.viewport = {320, 140}
	h.app = {
		user_data = &a,
		canvas    = proc(d: rawptr) -> dagda.Canvas {
			ap := (^A11y_Sync_App)(d)
			ap.elements = {
				{info = {id = 1, role = "h1"}, kind = .Label, text = ap.title, bounds = {10, 10, 160, 30}},
				{info = {id = 2, role = "btn"}, kind = .Button, text = "OK", bounds = {10, 50, 80, 30}},
			}
			return {size = {320, 140}, elements = ap.elements[:]}
		},
	}
	defer {
		a11y_destroy(&h)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	testing.expect(t, host_rebuild_frame(&h))

	// Simulate an active a11y state without a live D-Bus connection (conn == nil)
	// so we can verify dirty tracking, temp_allocator preservation, and OOM.
	h.a11y.active = true
	a11y_sync(&h)
	testing.expect_value(t, h.a11y.sync_scans, 1)

	// Allocate caller-owned temporary string on context.temp_allocator; repeated
	// unchanged idle a11y_sync calls must NOT invalidate it and must NOT rescan.
	caller_tmp := strings.clone("caller-temp-data", context.temp_allocator)
	for _ in 0 ..< 10 {
		a11y_sync(&h)
	}
	testing.expect_value(t, h.a11y.sync_scans, 1)
	testing.expect_value(t, caller_tmp, "caller-temp-data")

	// Rebuild increments frame_gen -> triggers exactly one rescan.
	a.title = "Second"
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, h.a11y.sync_scans, 2)
	testing.expect_value(t, caller_tmp, "caller-temp-data")

	// Focused editable field: idle a11y_sync with unchanged caret/anchor bytes
	// performs ZERO dagda.find / byte-to-codepoint conversions.
	h.app.text_edit = {
		enabled   = true,
		on_commit = proc(user_data: rawptr, id: dagda.Object_Id, text: string) -> bool {
			_ = user_data; _ = id; _ = text
			return false // refuse commit
		},
	}
	editable := [1]dagda.Object_Id{1}
	h.app.editable_text_targets = editable[:]
	h.text_edit.focused = true
	h.text_edit.active_id = 1
	h.text_edit.session.allocator = context.allocator
	h.text_edit.session.caret = 3
	h.text_edit.session.anchor = 3
	a11y_sync(&h)
	conv_after_focus := h.a11y.caret_conversions
	testing.expect(t, conv_after_focus >= 1)
	for _ in 0 ..< 10 {
		a11y_sync(&h)
	}
	testing.expect_value(t, h.a11y.caret_conversions, conv_after_focus)
	testing.expect_value(t, h.a11y.sync_scans, 2)

	// App on_commit refusal leaves text and caret unchanged.
	testing.expect(t, !a11y_apply_text_replace(&h, 1, 0, 6, "Refused"))
	testing.expect_value(t, a.title, "Second")
	testing.expect_value(t, h.text_edit.session.caret, 3)

	// Active IME composition refuses accessibility text mutation.
	_ = dagda.begin_composition(&h.text_edit.session, "に", 0, 1)
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	testing.expect(t, !a11y_apply_text_replace(&h, 1, 0, 6, "DuringIME"))
	_ = dagda.cancel_composition(&h.text_edit.session)
	text_edit_destroy(&h.text_edit)

	// OOM during a11y_snapshot_capture fails cleanly with zero leaks.
	Budget_Alloc :: struct {
		backing: runtime.Allocator,
		limit:   int,
		count:   int,
	}
	budget_proc :: proc(allocator_data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc: runtime.Source_Code_Location) -> ([]byte, mem.Allocator_Error) {
		b := (^Budget_Alloc)(allocator_data)
		if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
			if b.count >= b.limit {
				return nil, .Out_Of_Memory
			}
			b.count += 1
		}
		return b.backing.procedure(b.backing.data, mode, size, alignment, old_memory, old_size, loc)
	}
	for limit in 0 ..< 8 {
		ba := Budget_Alloc{backing = context.allocator, limit = limit}
		old_alloc := context.allocator
		context.allocator = mem.Allocator{procedure = budget_proc, data = &ba}
		ok := a11y_snapshot_capture(&h)
		context.allocator = old_alloc
		if ok {
			break
		}
	}
}

@(test)
test_a11y_linux_atspi_kit_role_numbers :: proc(t: ^testing.T) {
	Case :: struct {
		role:     Accessibility_Role,
		want_id:  u32,
		want_str: string,
	}
	cases := [?]Case{
		{.Dialog,     16,  "dialog"},
		{.Combo_Box,  11,  "combo box"},
		{.List,       31,  "list"},
		{.List_Item,  32,  "list item"},
		{.Status,     101, "notification"},
		{.Alert,      2,   "alert"},
		{.Splitter,   53,  "split pane"},
		{.Navigation, 110, "landmark"},
	}
	for c in cases {
		got_id, got_str := a11y_atspi_role(Resolved_A11y_Node{role = c.role})
		testing.expectf(t, got_id == c.want_id, "AT-SPI role %v: expected %d, got %d", c.role, c.want_id, got_id)
		testing.expectf(t, got_str == c.want_str, "AT-SPI role name %v: expected %q, got %q", c.role, c.want_str, got_str)
	}
}
}
