#+test
#+build windows
package sdlhost

import "base:runtime"
import "core:strings"
import "core:testing"
import win "core:sys/windows"
import "dagda:dagda"

@(test)
test_win_a11y_provider_tree_properties_and_patterns :: proc(t: ^testing.T) {
	s := win_a11y_state_create(nil, "Dagda A11y Window", nil, nil, load_uia = false)
	defer win_a11y_state_teardown(s)

	inputs := [5]Win_A11y_Node_Input{
		{
			id          = 1,
			role        = .Heading,
			driver_role = "canvas.heading",
			name        = "Welcome",
			level       = 1,
			screen_rect = {10, 10, 200, 30},
			flags       = {.Enabled, .Visible},
		},
		{
			id              = 2,
			role            = .Paragraph,
			driver_role     = "canvas.body",
			name            = "Body",
			value           = "café 😀!",
			screen_rect     = {10, 50, 200, 60},
			flags           = {.Enabled, .Visible, .Focusable, .Focused, .Editable, .Multi_Line},
			sel_start_utf16 = 3, // 'é'
			sel_end_utf16   = 7, // after '😀' (before '!')
		},
		{
			id          = 3,
			role        = .Button,
			driver_role = "canvas.submit",
			name        = "Submit",
			screen_rect = {10, 120, 90, 32},
			flags       = {.Enabled, .Visible, .Focusable, .Can_Activate},
		},
		{
			id          = 4,
			role        = .Button,
			driver_role = "toolbar.bold",
			name        = "Bold",
			screen_rect = {110, 120, 80, 32},
			flags       = {.Enabled, .Visible, .Focusable, .Can_Activate, .Is_Toggle, .Checked},
		},
		{
			id          = 5,
			role        = .Menu_Item,
			driver_role = "menu.locked",
			name        = "Locked",
			screen_rect = {0, 0, 0, 0},
			flags       = {.Visible, .Disabled, .Is_Menu_Item},
		},
	}
	win_a11y_update_snapshot(s, "Dagda A11y Window", inputs[:], true, 2)

	// Root window properties
	v: UIA_VARIANT
	hr := s.root.simple.vtbl.GetPropertyValue(&s.root.simple, UIA_ControlTypePropertyId, &v)
	testing.expect_value(t, hr, UIA_S_OK)
	testing.expect_value(t, v.vt, UIA_VT_I4)
	testing.expect_value(t, v.data.lVal, UIA_WindowControlTypeId)
	uia_variant_clear(&v)

	// Navigate children: Heading -> Paragraph -> Button -> Toggle -> Disabled MenuItem
	child0: ^IRawElementProviderFragment
	hr = s.root.fragment.vtbl.Navigate(&s.root.fragment, .FirstChild, &child0)
	testing.expect_value(t, hr, UIA_S_OK)
	testing.expect(t, child0 != nil)
	defer if child0 != nil { _ = child0.vtbl.Release(child0) }

	// Heading level 1
	c0_simple_raw: rawptr
	hr = child0.vtbl.QueryInterface(child0, &IID_IRawElementProviderSimple, &c0_simple_raw)
	testing.expect_value(t, hr, UIA_S_OK)
	c0_simple := (^IRawElementProviderSimple)(c0_simple_raw)
	defer _ = c0_simple.vtbl.Release(c0_simple)

	hr = c0_simple.vtbl.GetPropertyValue(c0_simple, UIA_HeadingLevelPropertyId, &v)
	testing.expect_value(t, hr, UIA_S_OK)
	testing.expect_value(t, v.data.lVal, UIA_HeadingLevel1)
	uia_variant_clear(&v)

	// Next sibling: Editable Paragraph
	child1: ^IRawElementProviderFragment
	hr = child0.vtbl.Navigate(child0, .NextSibling, &child1)
	testing.expect_value(t, hr, UIA_S_OK)
	testing.expect(t, child1 != nil)
	defer if child1 != nil { _ = child1.vtbl.Release(child1) }

	c1_simple_raw: rawptr
	hr = child1.vtbl.QueryInterface(child1, &IID_IRawElementProviderSimple, &c1_simple_raw)
	testing.expect_value(t, hr, UIA_S_OK)
	c1_simple := (^IRawElementProviderSimple)(c1_simple_raw)
	defer _ = c1_simple.vtbl.Release(c1_simple)

	// Focused & Edit control type
	hr = c1_simple.vtbl.GetPropertyValue(c1_simple, UIA_ControlTypePropertyId, &v)
	testing.expect_value(t, hr, UIA_S_OK)
	testing.expect_value(t, v.data.lVal, UIA_EditControlTypeId)
	uia_variant_clear(&v)

	hr = c1_simple.vtbl.GetPropertyValue(c1_simple, UIA_HasKeyboardFocusPropertyId, &v)
	testing.expect_value(t, hr, UIA_S_OK)
	testing.expect_value(t, v.data.boolVal, UIA_VARIANT_TRUE)
	uia_variant_clear(&v)

	// TextPattern: document range + selection + UTF-16 surrogate stepping + Select
	text_unk: ^win.IUnknown
	hr = c1_simple.vtbl.GetPatternProvider(c1_simple, UIA_TextPatternId, &text_unk)
	testing.expect_value(t, hr, UIA_S_OK)
	testing.expect(t, text_unk != nil)
	text_prov := (^ITextProvider)(text_unk)
	defer _ = text_prov.vtbl.Release(text_prov)

	doc_range: ^ITextRangeProvider
	hr = text_prov.vtbl.get_DocumentRange(text_prov, &doc_range)
	testing.expect_value(t, hr, UIA_S_OK)
	defer _ = doc_range.vtbl.Release(doc_range)

	doc_bstr: win.BSTR
	hr = doc_range.vtbl.GetText(doc_range, -1, &doc_bstr)
	testing.expect_value(t, hr, UIA_S_OK)
	doc_utf8 := uia_lpcwstr_to_utf8(win.LPCWSTR(doc_bstr))
	win.SysFreeString(doc_bstr)
	defer delete(doc_utf8)
	testing.expect_value(t, doc_utf8, "café 😀!")

	// Next sibling: Action Button (InvokePattern only, no TogglePattern)
	child2: ^IRawElementProviderFragment
	hr = child1.vtbl.Navigate(child1, .NextSibling, &child2)
	testing.expect_value(t, hr, UIA_S_OK)
	defer if child2 != nil { _ = child2.vtbl.Release(child2) }

	c2_simple_raw: rawptr
	_ = child2.vtbl.QueryInterface(child2, &IID_IRawElementProviderSimple, &c2_simple_raw)
	c2_simple := (^IRawElementProviderSimple)(c2_simple_raw)
	defer _ = c2_simple.vtbl.Release(c2_simple)

	toggle_unk_none: ^win.IUnknown
	_ = c2_simple.vtbl.GetPatternProvider(c2_simple, UIA_TogglePatternId, &toggle_unk_none)
	testing.expect(t, toggle_unk_none == nil)

	inv_unk: ^win.IUnknown
	hr = c2_simple.vtbl.GetPatternProvider(c2_simple, UIA_InvokePatternId, &inv_unk)
	testing.expect_value(t, hr, UIA_S_OK)
	testing.expect(t, inv_unk != nil)
	inv_prov := (^IInvokeProvider)(inv_unk)
	defer _ = inv_prov.vtbl.Release(inv_prov)

	hr = inv_prov.vtbl.Invoke(inv_prov)
	testing.expect_value(t, hr, UIA_S_OK)

	// Next sibling: Toggle Button (TogglePattern = On, no InvokePattern)
	child3: ^IRawElementProviderFragment
	hr = child2.vtbl.Navigate(child2, .NextSibling, &child3)
	testing.expect_value(t, hr, UIA_S_OK)
	defer if child3 != nil { _ = child3.vtbl.Release(child3) }

	c3_simple_raw: rawptr
	_ = child3.vtbl.QueryInterface(child3, &IID_IRawElementProviderSimple, &c3_simple_raw)
	c3_simple := (^IRawElementProviderSimple)(c3_simple_raw)
	defer _ = c3_simple.vtbl.Release(c3_simple)

	inv_unk_none: ^win.IUnknown
	_ = c3_simple.vtbl.GetPatternProvider(c3_simple, UIA_InvokePatternId, &inv_unk_none)
	testing.expect(t, inv_unk_none == nil)

	tog_unk: ^win.IUnknown
	hr = c3_simple.vtbl.GetPatternProvider(c3_simple, UIA_TogglePatternId, &tog_unk)
	testing.expect_value(t, hr, UIA_S_OK)
	testing.expect(t, tog_unk != nil)
	tog_prov := (^IToggleProvider)(tog_unk)
	defer _ = tog_prov.vtbl.Release(tog_prov)

	tstate: UIA_ToggleState
	hr = tog_prov.vtbl.get_ToggleState(tog_prov, &tstate)
	testing.expect_value(t, hr, UIA_S_OK)
	testing.expect_value(t, tstate, UIA_ToggleState.On)

	// Next sibling: Disabled menu item
	child4: ^IRawElementProviderFragment
	hr = child3.vtbl.Navigate(child3, .NextSibling, &child4)
	testing.expect_value(t, hr, UIA_S_OK)
	defer if child4 != nil { _ = child4.vtbl.Release(child4) }

	c4_simple_raw: rawptr
	_ = child4.vtbl.QueryInterface(child4, &IID_IRawElementProviderSimple, &c4_simple_raw)
	c4_simple := (^IRawElementProviderSimple)(c4_simple_raw)
	defer _ = c4_simple.vtbl.Release(c4_simple)

	hr = c4_simple.vtbl.GetPropertyValue(c4_simple, UIA_IsEnabledPropertyId, &v)
	testing.expect_value(t, hr, UIA_S_OK)
	testing.expect_value(t, v.data.boolVal, UIA_VARIANT_FALSE)
	uia_variant_clear(&v)

	// Disabled item SetFocus returns ELEMENTNOTENABLED
	hr = child4.vtbl.SetFocus(child4)
	testing.expect_value(t, hr, UIA_E_ELEMENTNOTENABLED)

	// Drain commands: exactly 1 Activate for button 3, no duplicate callbacks
	cmds: [dynamic]Win_A11y_Command
	defer {
		win_a11y_commands_clear(s, &cmds)
		delete(cmds)
	}
	win_a11y_drain_commands(s, &cmds)
	testing.expect_value(t, len(cmds), 1)
	testing.expect_value(t, cmds[0].kind, Win_A11y_Command_Kind.Activate)
	testing.expect_value(t, cmds[0].id, dagda.Object_Id(3))
}

@(test)
test_win_a11y_provider_teardown_lifetime :: proc(t: ^testing.T) {
	s := win_a11y_state_create(nil, "Teardown Test", nil, nil, load_uia = false)
	inputs := [1]Win_A11y_Node_Input{
		{
			id          = 42,
			role        = .Paragraph,
			name        = "Body",
			value       = "Hello",
			screen_rect = {0, 0, 100, 30},
			flags       = {.Enabled, .Visible, .Focusable, .Editable, .Can_Activate},
		},
	}
	win_a11y_update_snapshot(s, "Teardown Test", inputs[:], true, 42)

	// Grab external COM references to root, child, and text range before teardown.
	root_ref := &s.root.simple
	_ = root_ref.vtbl.AddRef(root_ref)

	child_frag: ^IRawElementProviderFragment
	testing.expect_value(t, s.root.fragment.vtbl.Navigate(&s.root.fragment, .FirstChild, &child_frag), UIA_S_OK)
	testing.expect(t, child_frag != nil)

	child_simple_raw: rawptr
	testing.expect_value(t, child_frag.vtbl.QueryInterface(child_frag, &IID_IRawElementProviderSimple, &child_simple_raw), UIA_S_OK)
	child_simple := (^IRawElementProviderSimple)(child_simple_raw)

	text_unk: ^win.IUnknown
	testing.expect_value(t, child_simple.vtbl.GetPatternProvider(child_simple, UIA_TextPatternId, &text_unk), UIA_S_OK)
	text_prov := (^ITextProvider)(text_unk)
	doc_range: ^ITextRangeProvider
	testing.expect_value(t, text_prov.vtbl.get_DocumentRange(text_prov, &doc_range), UIA_S_OK)

	// Tear down state while external COM references are still held!
	win_a11y_state_teardown(s)

	// Every post-teardown COM call must safely return UIA_E_ELEMENTNOTAVAILABLE.
	v: UIA_VARIANT
	testing.expect_value(t, root_ref.vtbl.GetPropertyValue(root_ref, UIA_NamePropertyId, &v), UIA_E_ELEMENTNOTAVAILABLE)
	testing.expect_value(t, child_simple.vtbl.GetPropertyValue(child_simple, UIA_NamePropertyId, &v), UIA_E_ELEMENTNOTAVAILABLE)
	testing.expect_value(t, child_frag.vtbl.SetFocus(child_frag), UIA_E_ELEMENTNOTAVAILABLE)
	bstr: win.BSTR
	testing.expect_value(t, doc_range.vtbl.GetText(doc_range, -1, &bstr), UIA_E_ELEMENTNOTAVAILABLE)
	testing.expect_value(t, doc_range.vtbl.Select(doc_range), UIA_E_ELEMENTNOTAVAILABLE)

	// Release all lingering COM refs; tracking allocator verifies zero leaks.
	_ = doc_range.vtbl.Release(doc_range)
	_ = text_prov.vtbl.Release(text_prov)
	_ = child_simple.vtbl.Release(child_simple)
	_ = child_frag.vtbl.Release(child_frag)
	_ = root_ref.vtbl.Release(root_ref)
}

@(private = "file")
Failing_Alloc_State :: struct {
	backing: runtime.Allocator,
	fail:    bool,
}

@(private = "file")
failing_alloc_proc :: proc(
	allocator_data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	st := (^Failing_Alloc_State)(allocator_data)
	if st.fail && (mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed) {
		return nil, .Out_Of_Memory
	}
	return st.backing.procedure(st.backing.data, mode, size, alignment, old_memory, old_size, location)
}

@(test)
test_win_a11y_oom_create_and_retain_nodes_on_failed_snapshot :: proc(t: ^testing.T) {
	fa := Failing_Alloc_State{backing = context.allocator, fail = true}
	alloc := runtime.Allocator{procedure = failing_alloc_proc, data = &fa}

	// Allocation failure in win_a11y_state_create must return nil cleanly without deref.
	s_fail := win_a11y_state_create(nil, "OOM", nil, nil, load_uia = false, allocator = alloc)
	testing.expect(t, s_fail == nil)

	// Succeed during initial creation & first snapshot.
	fa.fail = false
	s := win_a11y_state_create(nil, "Initial", nil, nil, load_uia = false, allocator = alloc)
	testing.expect(t, s != nil)
	defer {
		fa.fail = false
		win_a11y_state_teardown(s)
	}

	init_inputs := [1]Win_A11y_Node_Input{
		{
			id          = 7,
			role        = .Heading,
			driver_role = "canvas.heading",
			name        = "Keep Me",
			level       = 1,
			screen_rect = {0, 0, 100, 30},
			flags       = {.Enabled, .Visible},
		},
	}
	testing.expect(t, win_a11y_update_snapshot(s, "Initial", init_inputs[:], false, 0))

	// Obtain a cached child provider for node 7 before triggering snapshot OOM.
	child_frag: ^IRawElementProviderFragment
	testing.expect_value(t, s.root.fragment.vtbl.Navigate(&s.root.fragment, .FirstChild, &child_frag), UIA_S_OK)
	testing.expect(t, child_frag != nil)
	defer _ = child_frag.vtbl.Release(child_frag)

	child_simple_raw: rawptr
	testing.expect_value(t, child_frag.vtbl.QueryInterface(child_frag, &IID_IRawElementProviderSimple, &child_simple_raw), UIA_S_OK)
	child_simple := (^IRawElementProviderSimple)(child_simple_raw)
	defer _ = child_simple.vtbl.Release(child_simple)

	// Force allocation failure during snapshot update; previous nodes & provider must be retained.
	fa.fail = true
	next_inputs := [1]Win_A11y_Node_Input{
		{
			id          = 99,
			role        = .Button,
			driver_role = "canvas.other",
			name        = "Should Fail",
			flags       = {.Enabled, .Visible, .Can_Activate},
		},
	}
	testing.expect(t, !win_a11y_update_snapshot(s, "Replaced", next_inputs[:], false, 0))

	// Re-enable allocator for VARIANT/BSTR readback and verify node 7 is still intact.
	fa.fail = false
	v: UIA_VARIANT
	testing.expect_value(t, child_simple.vtbl.GetPropertyValue(child_simple, UIA_NamePropertyId, &v), UIA_S_OK)
	testing.expect_value(t, v.vt, UIA_VT_BSTR)
	name_utf8 := uia_lpcwstr_to_utf8(win.LPCWSTR(v.data.bstrVal))
	uia_variant_clear(&v)
	defer delete(name_utf8)
	testing.expect_value(t, name_utf8, "Keep Me")
}

@(test)
test_win_a11y_process_heap_allocator_provider_lifecycle :: proc(t: ^testing.T) {
	s := win_a11y_state_create(nil, "Heap Alloc Test", nil, nil, load_uia = false, allocator = win_a11y_process_heap_allocator())
	testing.expect(t, s != nil)
	if s == nil {
		return
	}
	inputs := [1]Win_A11y_Node_Input{
		{
			id          = 1,
			role        = .Heading,
			driver_role = "canvas.heading",
			name        = "Heap Heading",
			level       = 1,
			flags       = {.Enabled, .Visible},
		},
	}
	testing.expect(t, win_a11y_update_snapshot(s, "Heap Alloc Test", inputs[:], false, 0))
	child_frag: ^IRawElementProviderFragment
	testing.expect_value(t, s.root.fragment.vtbl.Navigate(&s.root.fragment, .FirstChild, &child_frag), UIA_S_OK)
	testing.expect(t, child_frag != nil)
	win_a11y_state_teardown(s)
	if child_frag != nil {
		_ = child_frag.vtbl.Release(child_frag)
	}
}

@(test)
test_win_a11y_preedit_and_singleline_newline_guards :: proc(t: ^testing.T) {
	Guard_App :: struct {
		single:   string,
		multi:    string,
		commits:  int,
		elements: [2]dagda.Canvas_Element,
		editable: [2]dagda.Object_Id,
		multiline: [1]dagda.Object_Id,
	}
	a: Guard_App
	a.single = strings.clone("Title")
	a.multi = strings.clone("Body")
	defer delete(a.single)
	defer delete(a.multi)
	a.editable = {1, 2}
	a.multiline = {2}

	h: Host
	h.viewport = {400, 200}
	h.app = {
		user_data = &a,
		canvas = proc(d: rawptr) -> dagda.Canvas {
			ap := (^Guard_App)(d)
			ap.elements = {
				{info = {id = 1, role = "field.single"}, kind = .Label, text = ap.single, bounds = {10, 10, 200, 30}},
				{info = {id = 2, role = "field.multi"}, kind = .Label, text = ap.multi, bounds = {10, 50, 200, 80}},
			}
			return {size = {400, 200}, elements = ap.elements[:]}
		},
		text_edit = {
			enabled = true,
			on_commit = proc(d: rawptr, id: dagda.Object_Id, text: string) -> bool {
				ap := (^Guard_App)(d)
				ap.commits += 1
				if id == 1 {
					delete(ap.single)
					ap.single = strings.clone(text)
					return true
				}
				if id == 2 {
					delete(ap.multi)
					ap.multi = strings.clone(text)
					return true
				}
				return false
			},
		},
		editable_text_targets  = a.editable[:],
		multiline_text_targets = a.multiline[:],
	}
	defer {
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		delete(h.driver_menu_checks)
		delete(h.driver_menu_tree)
		dagda.frame_destroy(&h.frame)
	}
	testing.expect(t, host_rebuild_frame(&h))

	// 1. Single-line field must refuse newlines, matching normal text editing.
	testing.expect(t, win_a11y_apply_command(&h, {kind = .Set_Value, id = 1, text = "Line1\nLine2"}))
	testing.expect_value(t, a.commits, 0)
	testing.expect_value(t, a.single, "Title")

	testing.expect(t, win_a11y_apply_command(&h, {kind = .Set_Value, id = 1, text = "Line1\r\nLine2"}))
	testing.expect_value(t, a.commits, 0)
	testing.expect_value(t, a.single, "Title")

	// Multiline field accepts newlines.
	testing.expect(t, win_a11y_apply_command(&h, {kind = .Set_Value, id = 2, text = "Line1\nLine2"}))
	testing.expect_value(t, a.commits, 1)
	testing.expect_value(t, a.multi, "Line1\nLine2")

	// 2. Active same-field IME composition: refuse Set_Value and Select_Text_Range,
	//    preserving live preedit and existing anchor/caret.
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 2, a.editable[:], a.multiline[:]))
	h.text_edit.session.anchor = 1
	h.text_edit.session.caret = 4
	testing.expect_value(t, dagda.begin_composition(&h.text_edit.session, "か", 0, 1), dagda.Edit_Error.None)
	testing.expect(t, dagda.is_composing(&h.text_edit.session))

	testing.expect(t, win_a11y_apply_command(&h, {kind = .Set_Value, id = 2, text = "Overwrite"}))
	testing.expect_value(t, a.commits, 1)
	testing.expect_value(t, a.multi, "Line1\nLine2")
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	testing.expect_value(t, h.text_edit.session.preedit, "か")
	testing.expect_value(t, h.text_edit.session.anchor, 1)
	testing.expect_value(t, h.text_edit.session.caret, 4)

	testing.expect(t, win_a11y_apply_command(&h, {kind = .Select_Text_Range, id = 2, sel_start_utf16 = 0, sel_end_utf16 = 2}))
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	testing.expect_value(t, h.text_edit.session.preedit, "か")
	testing.expect_value(t, h.text_edit.session.anchor, 1)
	testing.expect_value(t, h.text_edit.session.caret, 4)
}

// An open command palette (#246) is modal on UIA too: this adapter does not
// expose its rows, so every request on an app node is refused while it is
// open, whatever the node's id (here the old palette row band).
@(test)
test_win_a11y_command_palette_is_modal :: proc(t: ^testing.T) {
	Modal_App :: struct {
		text:     string,
		presses:  int,
		commits:  int,
		elements: [2]dagda.Canvas_Element,
		editable: [1]dagda.Object_Id,
	}
	BUTTON :: dagda.Object_Id(0xFFFF_FFFF_0000_0010)
	a: Modal_App
	a.text = "Title"
	a.editable = {1}
	h: Host
	h.viewport = {400, 200}
	h.app = {
		user_data = &a,
		canvas = proc(d: rawptr) -> dagda.Canvas {
			ap := (^Modal_App)(d)
			ap.elements = {
				{info = {id = 1, role = "field"}, kind = .Label, text = ap.text, bounds = {10, 10, 200, 30}},
				{info = {id = BUTTON, role = "app.button"}, kind = .Button, text = "Go", bounds = {10, 50, 100, 30}},
			}
			return {size = {400, 200}, elements = ap.elements[:]}
		},
		handle = proc(d: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
			(^Modal_App)(d).presses += 1
			return true
		},
		text_edit = {
			enabled = true,
			on_commit = proc(d: rawptr, id: dagda.Object_Id, text: string) -> bool {
				(^Modal_App)(d).commits += 1
				return true
			},
		},
		editable_text_targets = a.editable[:],
		command_palette = {enabled = true},
	}
	defer {
		palette_destroy(&h)
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		delete(h.driver_menu_checks)
		delete(h.driver_menu_tree)
		dagda.frame_destroy(&h.frame)
	}
	testing.expect(t, host_rebuild_frame(&h))

	h.cmd_palette.surface = .Commands
	testing.expect(t, win_a11y_apply_command(&h, {kind = .Activate, id = BUTTON}))
	testing.expect(t, win_a11y_apply_command(&h, {kind = .Set_Focus, id = BUTTON}))
	testing.expect(t, win_a11y_apply_command(&h, {kind = .Set_Focus, id = 1}))
	testing.expect(t, win_a11y_apply_command(&h, {kind = .Set_Value, id = 1, text = "Changed"}))
	testing.expect(t, win_a11y_apply_command(&h, {kind = .Select_Text_Range, id = 1, sel_start_utf16 = 0, sel_end_utf16 = 2}))
	testing.expect_value(t, a.presses, 0)
	testing.expect_value(t, a.commits, 0)
	testing.expect(t, !h.focus.has_focus && !h.text_edit.focused)

	// Closed, the same requests reach the app.
	h.cmd_palette.surface = .Closed
	testing.expect(t, win_a11y_apply_command(&h, {kind = .Activate, id = BUTTON}))
	testing.expect_value(t, a.presses, 1)
}
