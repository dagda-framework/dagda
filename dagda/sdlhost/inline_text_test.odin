#+test
package sdlhost

import "core:encoding/json"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

@(private = "file")
IL_MSG_ID       :: dagda.Object_Id(10)
@(private = "file")
IL_EDIT_ID      :: dagda.Object_Id(11)
@(private = "file")
IL_BTN_ID       :: dagda.Object_Id(12)
@(private = "file")
IL_ACT_DOCS     :: dagda.Object_Id(101)
@(private = "file")
IL_ACT_ALICE    :: dagda.Object_Id(102)
@(private = "file")
IL_ACT_EDIT_BOB :: dagda.Object_Id(103)
@(private = "file")
IL_IMG_ICON     :: u64(500)

@(private = "package")
IL_Test_App :: struct {
	msg_text:     string,
	edit_text:    string,
	msg_width:    f32,
	elements:     [3]dagda.Canvas_Element,
	selectable:   [1]dagda.Object_Id,
	editable:     [1]dagda.Object_Id,
	wrap:         [2]dagda.Object_Id,
	label_styles: [1]dagda.Label_Style_Entry,
	spans:        [1]dagda.Text_Style_Span,
	styled:       [1]dagda.Styled_Text_Entry,
	links:        [3]dagda.Text_Link,
	inline_imgs:  [1]dagda.Inline_Image,
	images:       [1]Image_Source,
	rgba_pixels:  [16 * 16 * 4]u8,
	activated:    [dynamic]dagda.Object_Id,
	commits:      int,
}

@(private = "file")
il_test_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^IL_Test_App)(data)
	w := a.msg_width > 0 ? a.msg_width : 460
	a.elements = {
		{info = {id = IL_MSG_ID, role = "msg.body"}, kind = .Label, text = a.msg_text, bounds = {20, 20, w, 90}},
		{info = {id = IL_EDIT_ID, role = "msg.composer"}, kind = .Label, text = a.edit_text, bounds = {20, 124, 460, 44}},
		{info = {id = IL_BTN_ID, role = "msg.send"}, kind = .Button, text = "Send", bounds = {20, 180, 90, 36}},
	}
	return {size = {500, 240}, elements = a.elements[:]}
}

@(private = "file")
il_test_handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	a := (^IL_Test_App)(data)
	if action != .Activate {
		return false
	}
	if id == IL_ACT_DOCS || id == IL_ACT_ALICE || id == IL_ACT_EDIT_BOB || id == IL_BTN_ID {
		append(&a.activated, id)
		return true
	}
	return false
}

@(private = "file")
il_test_commit :: proc(data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	a := (^IL_Test_App)(data)
	if id != IL_EDIT_ID {
		return false
	}
	delete(a.edit_text)
	a.edit_text = strings.clone(text)
	a.commits += 1
	// Keep link/image tables valid after edit if @bob was removed.
	if !strings.contains(a.edit_text, "@bob") {
		a.links[2] = {}
	}
	return true
}

@(private = "package")
il_test_setup :: proc(h: ^Host, a: ^IL_Test_App) {
	// Message: "Read Docs and @alice now"
	//           012345678901234567890123
	//           "Docs" = [5, 9), "@alice" = [14, 20)
	// Editable: "Hi @bob \uFFFC!"
	//            012345678..11 11
	//            "@bob" = [3, 7), "\uFFFC" = [8, 11)
	a.msg_text = strings.clone("Read Docs and @alice now")
	a.edit_text = strings.clone("Hi @bob \uFFFC!")
	a.msg_width = 460
	for i := 0; i < len(a.rgba_pixels); i += 4 {
		a.rgba_pixels[i + 0] = 40
		a.rgba_pixels[i + 1] = 220
		a.rgba_pixels[i + 2] = 90
		a.rgba_pixels[i + 3] = 255
	}
	a.images = {{id = IL_IMG_ICON, format = .RGBA, width = 16, height = 16, bytes = a.rgba_pixels[:]}}
	a.selectable = {IL_MSG_ID}
	a.editable = {IL_EDIT_ID}
	a.wrap = {IL_MSG_ID, IL_EDIT_ID}
	a.label_styles = {{id = IL_MSG_ID, style = {align = .Left, valign = .Top, font_size = 18}}}
	a.spans = {{start = 0, end = 4, style = {strikethrough = true}}}
	a.styled = {{id = IL_MSG_ID, spans = a.spans[:]}}
	a.links = {
		{
			id          = IL_MSG_ID,
			start       = 5,
			end         = 9,
			action_id   = IL_ACT_DOCS,
			role        = "msg.link.docs",
			kind        = .Link,
			style       = {color = dagda.Color{100, 180, 255, 255}, underline = true},
			hover_style = {color = dagda.Color{255, 220, 100, 255}},
		},
		{
			id          = IL_MSG_ID,
			start       = 14,
			end         = 20,
			action_id   = IL_ACT_ALICE,
			role        = "msg.mention.alice",
			kind        = .Entity,
			style       = {color = dagda.Color{140, 230, 170, 255}, bold = true},
			hover_style = {underline = true},
		},
		{
			id        = IL_EDIT_ID,
			start     = 3,
			end       = 7,
			action_id = IL_ACT_EDIT_BOB,
			role      = "composer.mention.bob",
			kind      = .Entity,
			style     = {color = dagda.Color{140, 230, 170, 255}, bold = true},
		},
	}
	a.inline_imgs = {{id = IL_EDIT_ID, start = 8, end = 11, image_id = IL_IMG_ICON}}

	h.viewport = {500, 240}
	h.clipboard = memory_clipboard_interface(&h.mem_clipboard)
	h.app = App{
		title                   = "Inline Text Test",
		width                   = 500,
		height                  = 240,
		user_data               = a,
		canvas                  = il_test_canvas,
		handle                  = il_test_handle,
		text_edit               = {enabled = true, on_commit = il_test_commit},
		editable_text_targets   = a.editable[:],
		selectable_text_targets = a.selectable[:],
		wrap_text_targets       = a.wrap[:],
		label_styles            = a.label_styles[:],
		styled_texts            = a.styled[:],
		text_links              = a.links[:],
		inline_images           = a.inline_imgs[:],
		images                  = a.images[:],
	}
}

@(private = "package")
il_test_cleanup :: proc(h: ^Host, a: ^IL_Test_App) {
	font_destroy(&h.font)
	host_destroy_window_resources(h)
	delete(a.msg_text)
	delete(a.edit_text)
	delete(a.activated)
}

@(private = "file")
il_mouse_ev :: proc(kind: sdl.EventType, x, y: f32, state: sdl.MouseButtonFlags = {}, clicks: u8 = 1) -> sdl.Event {
	ev: sdl.Event
	ev.type = kind
	if kind == .MOUSE_MOTION {
		ev.motion.x = x
		ev.motion.y = y
		ev.motion.state = state
	} else {
		ev.button.x = x
		ev.button.y = y
		ev.button.button = sdl.BUTTON_LEFT
		ev.button.clicks = clicks
	}
	return ev
}

@(private = "file")
il_key_ev :: proc(key: sdl.Keycode, mod: sdl.Keymod = {}) -> sdl.Event {
	ev: sdl.Event
	ev.type = .KEY_DOWN
	ev.key.key = key
	ev.key.mod = mod
	return ev
}

@(private = "file")
il_primary_mod :: proc() -> sdl.Keymod {
	when ODIN_OS == .Darwin {
		return sdl.KMOD_LGUI
	} else {
		return sdl.KMOD_LCTRL
	}
}

@(test)
test_inline_links_hover_click_and_selectable_drag_vs_click :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: IL_Test_App
	h: Host
	il_test_setup(&h, &a)
	defer il_test_cleanup(&h, &a)
	if !font_init(&h.font) {
		return
	}
	testing.expect(t, host_rebuild_frame(&h))

	// Both links on IL_MSG_ID resolved with bounds.
	docs, ok_docs := dagda.text_link_find_action(h.frame, IL_ACT_DOCS)
	alice, ok_alice := dagda.text_link_find_action(h.frame, IL_ACT_ALICE)
	testing.expect(t, ok_docs && docs.has_bounds && docs.bounds.width > 0 && docs.bounds.height > 0)
	testing.expect(t, ok_alice && alice.has_bounds && alice.bounds.width > 0 && alice.bounds.height > 0)

	docs_cx := docs.bounds.x + docs.bounds.width * 0.5
	docs_cy := docs.bounds.y + docs.bounds.height * 0.5

	// 1. Hover over link -> Hand cursor + hovered state; over non-link text -> Text cursor.
	move_link := il_mouse_ev(.MOUSE_MOTION, docs_cx, docs_cy)
	testing.expect(t, host_dispatch_mouse_event(&h, &move_link))
	testing.expect(t, h.inline_text.has_hovered)
	testing.expect_value(t, h.inline_text.hovered_action_id, IL_ACT_DOCS)
	h.hover.point = {docs_cx, docs_cy}
	testing.expect_value(t, hover_shape(&h, {has_target = true, target_id = IL_MSG_ID, region = .Interior}), Pointer_Shape.Hand)

	// Move to "Read" (left of "Docs") -> Text cursor (selectable label), not hovered on link.
	read_x := docs.bounds.x - 20
	move_plain := il_mouse_ev(.MOUSE_MOTION, read_x, docs_cy)
	testing.expect(t, host_dispatch_mouse_event(&h, &move_plain))
	testing.expect(t, !h.inline_text.has_hovered)
	h.hover.point = {read_x, docs_cy}
	testing.expect_value(t, hover_shape(&h, {has_target = true, target_id = IL_MSG_ID, region = .Interior}), Pointer_Shape.Text)

	// 2. Click WITHOUT drag on "Docs" in a selectable label activates the link and leaves no selection.
	down := il_mouse_ev(.MOUSE_BUTTON_DOWN, docs_cx, docs_cy)
	up := il_mouse_ev(.MOUSE_BUTTON_UP, docs_cx, docs_cy)
	testing.expect(t, host_dispatch_mouse_event(&h, &down))
	testing.expect(t, host_dispatch_mouse_event(&h, &up))
	testing.expect_value(t, len(a.activated), 1)
	testing.expect_value(t, a.activated[0], IL_ACT_DOCS)
	testing.expect(t, !label_sel_has_selection(&h))

	// 3. Press on "Docs" + DRAG across "Docs" selects text and does NOT activate the link.
	drag_down := il_mouse_ev(.MOUSE_BUTTON_DOWN, docs.bounds.x + 1, docs_cy)
	drag_move := il_mouse_ev(.MOUSE_MOTION, docs.bounds.x + docs.bounds.width - 1, docs_cy, {.LEFT})
	drag_up := il_mouse_ev(.MOUSE_BUTTON_UP, docs.bounds.x + docs.bounds.width - 1, docs_cy)
	testing.expect(t, host_dispatch_mouse_event(&h, &drag_down))
	testing.expect(t, host_dispatch_mouse_event(&h, &drag_move))
	testing.expect(t, host_dispatch_mouse_event(&h, &drag_up))
	testing.expect_value(t, len(a.activated), 1) // unchanged!
	testing.expect(t, label_sel_has_selection(&h))

	// 4. Primary+C copies the link text ("Docs" or substring inside it), NEVER a URL.
	copy_ev := il_key_ev(sdl.K_C, il_primary_mod())
	_, _, _ = host_dispatch_key_event(&h, &copy_ev)
	copied, got_clip := clipboard_get(h.clipboard)
	defer if got_clip { delete(copied) }
	testing.expect(t, got_clip)
	testing.expect(t, len(copied) > 0)
	testing.expect(t, strings.contains("Docs", copied))
	testing.expect(t, !strings.contains(copied, "https://"))
}

@(test)
test_inline_links_tab_focus_enter_and_driver_invoke :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: IL_Test_App
	h: Host
	il_test_setup(&h, &a)
	defer il_test_cleanup(&h, &a)
	if !font_init(&h.font) {
		return
	}
	testing.expect(t, host_rebuild_frame(&h))

	// Tab order: IL_ACT_DOCS -> IL_ACT_ALICE -> IL_EDIT_ID -> IL_ACT_EDIT_BOB -> IL_BTN_ID -> wrap to IL_ACT_DOCS.
	expected_order := [?]dagda.Object_Id{IL_ACT_DOCS, IL_ACT_ALICE, IL_EDIT_ID, IL_ACT_EDIT_BOB, IL_BTN_ID, IL_ACT_DOCS}
	for want in expected_order {
		tab_ev := il_key_ev(sdl.K_TAB)
		_, _, _ = host_dispatch_key_event(&h, &tab_ev)
		got, ok := host_focused_id(&h)
		testing.expect(t, ok)
		testing.expect_value(t, got, want)
	}

	// Currently focused on IL_ACT_DOCS: driver {"op":"focus"} reports element_kind "link".
	req, parsed := driver.parse_request(`{"op":"focus"}`)
	testing.expect(t, parsed)
	defer driver.request_destroy(&req)
	focus_reply, _ := host_focus_op(&h, h.frame, req)
	defer delete(focus_reply)
	testing.expect(t, strings.contains(focus_reply, `"element_kind":"link"`))
	testing.expect(t, strings.contains(focus_reply, `"role":"msg.link.docs"`))

	// Space on a focused link does NOT activate it.
	space_dn := il_key_ev(sdl.K_SPACE)
	space_up := space_dn
	space_up.type = .KEY_UP
	_, _, _ = host_dispatch_key_event(&h, &space_dn)
	_, _, _ = host_dispatch_key_event(&h, &space_up)
	testing.expect_value(t, len(a.activated), 0)

	// Enter on a focused link activates it via dagda.invoke -> App.handle.
	enter_ev := il_key_ev(sdl.K_RETURN)
	_, _, _ = host_dispatch_key_event(&h, &enter_ev)
	testing.expect_value(t, len(a.activated), 1)
	testing.expect_value(t, a.activated[0], IL_ACT_DOCS)

	// Driver invoke reaches the exact same handler for both URL and mention.
	d := Action_Dispatch{handler = h.app.handle, user_data = h.app.user_data, origin = .Driver, host = &h}
	rep, applied := driver.dispatch(host_driver_frame(&h)^, action_dispatch_trampoline, &d, `{"op":"invoke","id":102,"action":"activate"}`)
	defer delete(rep)
	testing.expect(t, applied)
	testing.expect(t, strings.contains(rep, `"ok":true`))
	testing.expect_value(t, len(a.activated), 2)
	testing.expect_value(t, a.activated[1], IL_ACT_ALICE)
}

@(test)
test_inline_image_wraps_at_two_widths_and_selects_as_one_char :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: IL_Test_App
	h: Host
	il_test_setup(&h, &a)
	defer il_test_cleanup(&h, &a)
	if !font_init(&h.font) {
		return
	}

	// Put a wrapped paragraph with an inline image in IL_MSG_ID.
	delete(a.msg_text)
	a.msg_text = strings.clone("Alpha beta gamma \uFFFC delta")
	img_start := strings.index(a.msg_text, "\uFFFC")
	a.links = {}
	a.inline_imgs = {{id = IL_MSG_ID, start = img_start, end = img_start + 3, image_id = IL_IMG_ICON, width = 24, height = 24}}
	h.app.text_links = nil
	h.app.inline_images = a.inline_imgs[:]

	// Wide width (460pt): inline image sits on line 0.
	a.msg_width = 460
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, len(h.frame.inline_images), 1)
	wide_img := h.frame.inline_images[0]
	testing.expect(t, wide_img.has_bounds)
	testing.expect_value(t, wide_img.resolved_width, f32(24))
	testing.expect_value(t, wide_img.resolved_height, f32(24))

	// Narrow width (140pt): inline image wraps onto a lower visual line.
	a.msg_width = 140
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, len(h.frame.inline_images), 1)
	narrow_img := h.frame.inline_images[0]
	testing.expect(t, narrow_img.has_bounds)
	testing.expect(t, narrow_img.bounds.y > wide_img.bounds.y + 10)

	// Hit-testing left half vs right half of the inline image yields start vs end (one character).
	el, _ := dagda.find(h.frame, IL_MSG_ID)
	mid_y := narrow_img.bounds.y + narrow_img.bounds.height * 0.5
	hl, ok_l := text_hit_test_element(&h.font, h.frame, el, narrow_img.bounds.x + 2, mid_y)
	hr, ok_r := text_hit_test_element(&h.font, h.frame, el, narrow_img.bounds.x + narrow_img.bounds.width - 2, mid_y)
	testing.expect(t, ok_l && hl.inside_run)
	testing.expect(t, ok_r && hr.inside_run)
	testing.expect_value(t, hl.offset, img_start)
	testing.expect_value(t, hr.offset, img_start + 3)
	testing.expect_value(t, hl.char_offset, img_start)
	testing.expect_value(t, hr.char_offset, img_start)
}

@(test)
test_editable_field_atomic_entity_caret_and_deletion :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: IL_Test_App
	h: Host
	il_test_setup(&h, &a)
	defer il_test_cleanup(&h, &a)
	if !font_init(&h.font) {
		return
	}
	testing.expect(t, host_rebuild_frame(&h))

	// Focus editable field IL_EDIT_ID ("Hi @bob \uFFFC!"):
	// "@bob" is atomic .Entity [3, 7), "\uFFFC" is inline image [8, 11).
	testing.expect(t, host_set_keyboard_focus(&h, IL_EDIT_ID))
	testing.expect(t, h.text_edit.focused)

	// Place caret at 7 (right after "@bob"), press Left -> jumps directly to 3 (before "@bob").
	dagda.set_caret(&h.text_edit.session, a.edit_text, 7, false)
	left := il_key_ev(sdl.K_LEFT)
	_, _, _ = host_dispatch_key_event(&h, &left)
	testing.expect_value(t, h.text_edit.session.caret, 3)

	// Press Right -> jumps directly to 7 (after "@bob").
	right := il_key_ev(sdl.K_RIGHT)
	_, _, _ = host_dispatch_key_event(&h, &right)
	testing.expect_value(t, h.text_edit.session.caret, 7)

	// Move right past space (8), then Right -> jumps across "\uFFFC" inline image to 11.
	_, _, _ = host_dispatch_key_event(&h, &right)
	testing.expect_value(t, h.text_edit.session.caret, 8)
	_, _, _ = host_dispatch_key_event(&h, &right)
	testing.expect_value(t, h.text_edit.session.caret, 11)

	// Backspace at 7 deletes the ENTIRE "@bob" entity in one commit.
	dagda.set_caret(&h.text_edit.session, a.edit_text, 7, false)
	bs := il_key_ev(sdl.K_BACKSPACE)
	rebuild, has_edit, pending := host_dispatch_key_event(&h, &bs)
	testing.expect(t, rebuild)
	testing.expect(t, host_rebuild_frame(&h))
	if has_edit {
		text_edit_apply_committed(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, &pending, h.app.editable_text_targets, h.app.multiline_text_targets)
	}
	testing.expect_value(t, a.edit_text, "Hi  \uFFFC!")
	testing.expect_value(t, a.commits, 1)

	// Delete-forward at 4 (before "\uFFFC") deletes the entire 3-byte inline image in one commit.
	// Re-bind inline image at the new offset [4, 7).
	a.inline_imgs[0] = {id = IL_EDIT_ID, start = 4, end = 7, image_id = IL_IMG_ICON}
	testing.expect(t, host_rebuild_frame(&h))
	dagda.set_caret(&h.text_edit.session, a.edit_text, 4, false)
	del := il_key_ev(sdl.K_DELETE)
	rebuild2, has_edit2, pending2 := host_dispatch_key_event(&h, &del)
	testing.expect(t, rebuild2)
	a.inline_imgs[0] = {}
	testing.expect(t, host_rebuild_frame(&h))
	if has_edit2 {
		text_edit_apply_committed(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, &pending2, h.app.editable_text_targets, h.app.multiline_text_targets)
	}
	testing.expect_value(t, a.edit_text, "Hi  !")
	testing.expect_value(t, a.commits, 2)
}

@(test)
test_strikethrough_and_inline_image_pixels_1x_and_2x :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	defer sdl.Quit()

	for scale in ([2]int{1, 2}) {
		w, ht := 500 * scale, 240 * scale
		surf := sdl.CreateSurface(i32(w), i32(ht), .RGBA32)
		if surf == nil {
			continue
		}
		defer sdl.DestroySurface(surf)
		r := sdl.CreateSoftwareRenderer(surf)
		if r == nil {
			continue
		}
		defer sdl.DestroyRenderer(r)

		a: IL_Test_App
		h: Host
		il_test_setup(&h, &a)
		defer il_test_cleanup(&h, &a)

		// Bright magenta strikethrough on "STRIKE" + solid green 20x20 inline image.
		delete(a.msg_text)
		a.msg_text = strings.clone("STRIKE \uFFFC")
		a.links = {}
		a.spans = {{start = 0, end = 6, style = {strikethrough = true, color = dagda.Color{240, 40, 220, 255}}}}
		a.styled = {{id = IL_MSG_ID, spans = a.spans[:]}}
		a.inline_imgs = {{id = IL_MSG_ID, start = 7, end = 10, image_id = IL_IMG_ICON, width = 20, height = 20}}
		h.app.text_links = nil
		h.app.inline_images = a.inline_imgs[:]
		h.app.styled_texts = a.styled[:]
		h.renderer = r
		h.viewport = {500, 240}

		if !font_init(&h.font) {
			return
		}
		testing.expect(t, host_rebuild_frame(&h))
		host_draw(&h)
		_ = sdl.RenderPresent(r)

		// Verify strikethrough drew magenta pixels in the mid-line band of "STRIKE".
		// And verify inline image drew green pixels (40, 220, 90) inside img.bounds!
		testing.expect_value(t, len(h.frame.inline_images), 1)
		img := h.frame.inline_images[0]
		testing.expect(t, img.has_bounds)

		px_bytes := ([^]u8)(surf.pixels)
		pitch := int(surf.pitch)
		magenta_count := 0
		for py in (20 * scale) ..< (60 * scale) {
			for px in (24 * scale) ..< (110 * scale) {
				off := py * pitch + px * 4
				if px_bytes[off + 0] > 200 && px_bytes[off + 1] < 80 && px_bytes[off + 2] > 180 {
					magenta_count += 1
				}
			}
		}
		testing.expect(t, magenta_count > 10 * scale)

		// Sample center of inline image bounds.
		cx := int((img.bounds.x + img.bounds.width * 0.5) * f32(scale))
		cy := int((img.bounds.y + img.bounds.height * 0.5) * f32(scale))
		off := cy * pitch + cx * 4
		testing.expect_value(t, px_bytes[off + 0], u8(40))
		testing.expect_value(t, px_bytes[off + 1], u8(220))
		testing.expect_value(t, px_bytes[off + 2], u8(90))
	}
}

@(test)
test_a11y_exposes_inline_links_and_actions :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: IL_Test_App
	h: Host
	il_test_setup(&h, &a)
	defer il_test_cleanup(&h, &a)
	if !font_init(&h.font) {
		return
	}
	testing.expect(t, host_rebuild_frame(&h))

	m: A11y_Model
	defer a11y_model_destroy(&m)
	_ = a11y_model_update(&h, &m)

	docs_node := a11y_model_find(&m, {IL_ACT_DOCS, .Text_Link})
	testing.expect(t, docs_node != nil)
	if docs_node != nil {
		testing.expect_value(t, docs_node.role, Accessibility_Role.Link)
		testing.expect_value(t, docs_node.name, "Docs")
		testing.expect_value(t, docs_node.driver_role, "msg.link.docs")
		testing.expect(t, docs_node.can_activate)
		testing.expect(t, .Focusable in docs_node.states)
		testing.expect(t, docs_node.has_parent)
		testing.expect_value(t, docs_node.parent, A11y_Key{IL_MSG_ID, .Element})
		when ODIN_OS == .Darwin {
			testing.expect_value(t, mac_role(docs_node), Mac_Role.Link)
		}
	}

	// Assistive focus moves focus to the link node.
	a11y_apply_request(&h, {kind = .Focus, key = {IL_ACT_DOCS, .Text_Link}}, docs_node)
	_ = a11y_model_update(&h, &m)
	testing.expect(t, m.has_focus)
	testing.expect_value(t, m.focus, A11y_Key{IL_ACT_DOCS, .Text_Link})

	// Assistive press activates the link through App.handle.
	docs_node = a11y_model_find(&m, {IL_ACT_DOCS, .Text_Link})
	a11y_apply_request(&h, {kind = .Press, key = {IL_ACT_DOCS, .Text_Link}}, docs_node)
	testing.expect_value(t, len(a.activated), 1)
	testing.expect_value(t, a.activated[0], IL_ACT_DOCS)
}
