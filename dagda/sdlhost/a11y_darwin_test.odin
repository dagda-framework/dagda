#+test
#+build darwin
package sdlhost

import "core:testing"
import "dagda:dagda"

@(test)
test_a11y_inactive_without_cocoa :: proc(t: ^testing.T) {
	// Under the dummy driver the host has no Cocoa window: init is a no-op
	// and every hook is safe to call.
	h: Host
	a11y_init(&h)
	testing.expect(t, !h.a11y.active)
	a11y_sync(&h)
	a11y_poll(&h)
	a11y_destroy(&h)
	testing.expect(t, !h.a11y.active && !h.a11y.rebuild_failed)
}

@(test)
test_a11y_darwin_selectable_label_contract_and_selection :: proc(t: ^testing.T) {
	a: LS_Test_App
	h: Host
	ls_test_setup(&h, &a)
	m: A11y_Model
	defer {
		a11y_model_destroy(&m)
		font_destroy(&h.font)
		host_destroy_window_resources(&h)
	}
	if !font_init(&h.font) {
		return
	}
	testing.expect(t, host_rebuild_frame(&h))

	// Select across labels 10 and 12.
	testing.expect_value(t, host_apply_label_selection(&h, 10, 6, 12, 5), Text_Select_Result.Ok)
	_ = a11y_model_update(&h, &m)

	n10 := a11y_model_find(&m, {10, .Element}) // selectable read-only label
	n11 := a11y_model_find(&m, {11, .Element}) // non-selectable read-only label
	n12 := a11y_model_find(&m, {12, .Element}) // selectable read-only label
	n14 := a11y_model_find(&m, {14, .Element}) // editable field
	testing.expect(t, n10 != nil && n11 != nil && n12 != nil && n14 != nil)
	if n10 == nil || n11 == nil || n12 == nil || n14 == nil {
		return
	}

	// Role stays AXStaticText (not AXTextField) on selectable read-only labels.
	testing.expect_value(t, mac_role(n10), Mac_Role.Static_Text)
	testing.expect_value(t, mac_role(n11), Mac_Role.Static_Text)
	testing.expect_value(t, mac_role(n14), Mac_Role.Text_Field)

	// Selectable read-only labels allow reading AXSelectedText & AXSelectedTextRange,
	// while refusing write setters (read-only).
	allow_sel_text, gov_sel_text := contract_allows(n10, "accessibilitySelectedText")
	allow_sel_range, gov_sel_range := contract_allows(n10, "accessibilitySelectedTextRange")
	allow_set_val, gov_set_val := contract_allows(n10, "setAccessibilityValue:")
	testing.expect(t, allow_sel_text && gov_sel_text)
	testing.expect(t, allow_sel_range && gov_sel_range)
	testing.expect(t, !allow_set_val && gov_set_val)
	testing.expect(t, !attribute_settable(n10, "AXValue"))
	testing.expect(t, !attribute_settable(n10, "AXSelectedText"))

	// Non-selectable read-only label still refuses text selection selectors.
	allow_11, gov_11 := contract_allows(n11, "accessibilitySelectedText")
	testing.expect(t, !allow_11 && gov_11)

	// selection_of reports the exact selected UTF-8 byte ranges for both labels.
	a10, c10, ok10 := selection_of(&h, 10)
	a12, c12, ok12 := selection_of(&h, 12)
	_, _, ok11 := selection_of(&h, 11)
	testing.expect(t, ok10 && ok12 && !ok11)
	testing.expect_value(t, n10.value[a10:c10], "world\nSecond paragraph here")
	testing.expect_value(t, n12.value[a12:c12], "Alpha")
}

@(test)
test_a11y_darwin_inline_link_role_and_actions :: proc(t: ^testing.T) {
	a: IL_Test_App
	h: Host
	il_test_setup(&h, &a)
	m: A11y_Model
	defer {
		a11y_model_destroy(&m)
		il_test_cleanup(&h, &a)
	}
	if !font_init(&h.font) {
		return
	}
	testing.expect(t, host_rebuild_frame(&h))
	_ = a11y_model_update(&h, &m)

	parent := a11y_model_find(&m, {10, .Element})
	link := a11y_model_find(&m, {101, .Text_Link})
	mention := a11y_model_find(&m, {102, .Text_Link})
	testing.expect(t, parent != nil && link != nil && mention != nil)
	if parent == nil || link == nil || mention == nil {
		return
	}

	testing.expect(t, link.has_parent && link.parent == A11y_Key{10, .Element})
	testing.expect_value(t, mac_role(link), Mac_Role.Link)
	testing.expect_value(t, mac_role(mention), Mac_Role.Link)
	testing.expect_value(t, link.name, "Docs")
	testing.expect_value(t, mention.name, "@alice")
	testing.expect(t, link.bounds.width > 0 && link.bounds.height > 0)

	press_ok, press_gov := contract_allows(link, "accessibilityPerformPress")
	focus_ok, focus_gov := contract_allows(link, "setAccessibilityFocused:")
	testing.expect(t, press_ok && press_gov)
	testing.expect(t, focus_ok && focus_gov)

	// Focus and activate through the accessibility action path reach the same App.handle.
	a11y_apply_request(&h, {kind = .Focus, key = {101, .Text_Link}}, link)
	testing.expect(t, h.focus.has_focus && h.focus.focused_id == 101)
	_ = a11y_model_update(&h, &m)
	testing.expect(t, m.has_focus && m.focus == A11y_Key{101, .Text_Link})

	link = a11y_model_find(&m, {101, .Text_Link})
	a11y_apply_request(&h, {kind = .Press, key = {101, .Text_Link}}, link)
	testing.expect_value(t, len(a.activated), 1)
	if len(a.activated) == 1 {
		testing.expect_value(t, a.activated[0], dagda.Object_Id(101))
	}
}
