#+test
package sdlhost

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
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

	// 4. Primary+C copies the exact link text ("Docs"), NEVER a URL.
	copy_ev := il_key_ev(sdl.K_C, il_primary_mod())
	_, _, _ = host_dispatch_key_event(&h, &copy_ev)
	copied, got_clip := clipboard_get(h.clipboard)
	defer if got_clip { delete(copied) }
	testing.expect(t, got_clip)
	testing.expect_value(t, copied, "Docs")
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

@(test)
test_inline_image_smooth_and_async_decode :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	defer sdl.Quit()

	surf := sdl.CreateSurface(500, 240, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	defer sdl.DestroySurface(surf)
	r := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)

	// Build a real 40x20 (2:1) PNG for async decode (no declared width/height on Image_Source).
	png_surf := sdl.CreateSurface(40, 20, .RGBA32)
	if !testing.expect(t, png_surf != nil) { return }
	defer sdl.DestroySurface(png_surf)
	ppx := ([^]u8)(png_surf.pixels)
	for py in 0 ..< 20 {
		for px in 0 ..< 40 {
			o := py * int(png_surf.pitch) + px * 4
			ppx[o + 0] = 30
			ppx[o + 1] = 210
			ppx[o + 2] = 170
			ppx[o + 3] = 255
		}
	}
	async_png, png_ok := surface_png(png_surf)
	if !testing.expect(t, png_ok) { return }
	defer delete(async_png)

	// Smooth 16x16 orange RGBA image + 40x20 async PNG (with magenta placeholder).
	smooth_rgba: [16 * 16 * 4]u8
	for i := 0; i < len(smooth_rgba); i += 4 {
		smooth_rgba[i + 0] = 240
		smooth_rgba[i + 1] = 140
		smooth_rgba[i + 2] = 30
		smooth_rgba[i + 3] = 255
	}
	sources := [2]Image_Source{
		{id = 601, format = .RGBA, width = 16, height = 16, bytes = smooth_rgba[:], sampling = .Smooth},
		{id = 602, format = .PNG, bytes = async_png, sampling = .Smooth, async = true, placeholder = {200, 60, 210, 255}},
	}

	a: IL_Test_App
	h: Host
	il_test_setup(&h, &a)
	defer il_test_cleanup(&h, &a)

	delete(a.msg_text)
	a.msg_text = strings.clone("Smooth \uFFFC Async \uFFFC")
	first_off := strings.index(a.msg_text, "\uFFFC")
	second_off := first_off + 3 + strings.index(a.msg_text[first_off + 3:], "\uFFFC")
	imgs := [2]dagda.Inline_Image{
		{id = IL_MSG_ID, start = first_off, end = first_off + 3, image_id = 601, width = 20, height = 20},
		{id = IL_MSG_ID, start = second_off, end = second_off + 3, image_id = 602}, // auto size -> 1:1 pending, 2:1 decoded
	}
	h.app.text_links = nil
	h.app.styled_texts = nil
	h.app.inline_images = imgs[:]
	h.app.images = sources[:]
	h.renderer = r
	h.viewport = {500, 240}

	if !font_init(&h.font) { return }
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, len(h.frame.inline_images), 2)
	// While async decode has not completed, async image uses neutral 1:1 aspect.
	pending_img := h.frame.inline_images[1]
	testing.expect(t, pending_img.has_bounds)
	testing.expect_value(t, pending_img.resolved_width, pending_img.resolved_height)

	// First draw paints smooth image (orange, texture == nil!) and queues async decode (paints magenta placeholder).
	host_draw(&h)
	_ = sdl.RenderPresent(r)

	px_bytes := ([^]u8)(surf.pixels)
	pitch := int(surf.pitch)
	sm := h.frame.inline_images[0]
	sx := int(sm.bounds.x + sm.bounds.width * 0.5)
	sy := int(sm.bounds.y + sm.bounds.height * 0.5)
	soff := sy * pitch + sx * 4
	testing.expect_value(t, px_bytes[soff + 0], u8(240))
	testing.expect_value(t, px_bytes[soff + 1], u8(140))
	testing.expect_value(t, px_bytes[soff + 2], u8(30))

	px0 := int(pending_img.bounds.x + pending_img.bounds.width * 0.5)
	py0 := int(pending_img.bounds.y + pending_img.bounds.height * 0.5)
	poff := py0 * pitch + px0 * 4
	testing.expect_value(t, px_bytes[poff + 0], u8(200))
	testing.expect_value(t, px_bytes[poff + 1], u8(60))
	testing.expect_value(t, px_bytes[poff + 2], u8(210))

	// Wait for worker decode, rebuild -> aspect updates to real 2:1 (40x20) and paints teal!
	testing.expect(t, image_async_wait(&h, 10 * time.Second))
	testing.expect(t, host_rebuild_frame(&h))
	decoded_img := h.frame.inline_images[1]
	testing.expect(t, decoded_img.has_bounds)
	testing.expect(t, decoded_img.resolved_width >= decoded_img.resolved_height * 1.9)
	host_draw(&h)
	_ = sdl.RenderPresent(r)

	dx := int(decoded_img.bounds.x + decoded_img.bounds.width * 0.5)
	dy := int(decoded_img.bounds.y + decoded_img.bounds.height * 0.5)
	doff := dy * pitch + dx * 4
	testing.expect_value(t, px_bytes[doff + 0], u8(30))
	testing.expect_value(t, px_bytes[doff + 1], u8(210))
	testing.expect_value(t, px_bytes[doff + 2], u8(170))
}

@(test)
test_editable_mention_click_activates_and_drag_selects :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: IL_Test_App
	h: Host
	il_test_setup(&h, &a)
	defer il_test_cleanup(&h, &a)
	if !font_init(&h.font) { return }
	testing.expect(t, host_rebuild_frame(&h))

	bob, ok_bob := dagda.text_link_find_action(h.frame, IL_ACT_EDIT_BOB)
	testing.expect(t, ok_bob && bob.has_bounds)
	bx := bob.bounds.x + bob.bounds.width * 0.5
	by := bob.bounds.y + bob.bounds.height * 0.5

	// 1. Zero-movement click on @bob inside editable field activates it and places
	//    the caret beside @bob without selecting it.
	down := il_mouse_ev(.MOUSE_BUTTON_DOWN, bx, by)
	up := il_mouse_ev(.MOUSE_BUTTON_UP, bx, by)
	testing.expect(t, host_dispatch_mouse_event(&h, &down))
	testing.expect(t, host_dispatch_mouse_event(&h, &up))
	testing.expect_value(t, len(a.activated), 1)
	testing.expect_value(t, a.activated[0], IL_ACT_EDIT_BOB)
	testing.expect(t, !dagda.has_selection(&h.text_edit.session))
	testing.expect(t, h.text_edit.session.caret == 3 || h.text_edit.session.caret == 7)

	// 2. Drag across @bob inside editable field selects [3, 7) and does NOT activate it.
	dd := il_mouse_ev(.MOUSE_BUTTON_DOWN, bob.bounds.x + 1, by)
	dm := il_mouse_ev(.MOUSE_MOTION, bob.bounds.x + bob.bounds.width - 1, by, {.LEFT})
	du := il_mouse_ev(.MOUSE_BUTTON_UP, bob.bounds.x + bob.bounds.width - 1, by)
	testing.expect(t, host_dispatch_mouse_event(&h, &dd))
	testing.expect(t, host_dispatch_mouse_event(&h, &dm))
	testing.expect(t, host_dispatch_mouse_event(&h, &du))
	testing.expect_value(t, len(a.activated), 1) // unchanged
	testing.expect(t, dagda.has_selection(&h.text_edit.session))
	lo, hi := dagda.selection_bounds(&h.text_edit.session)
	testing.expect_value(t, lo, 3)
	testing.expect_value(t, hi, 7)
}

@(test)
test_hover_style_ignores_metric_fields :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: IL_Test_App
	h: Host
	il_test_setup(&h, &a)
	defer il_test_cleanup(&h, &a)
	a.links[0].hover_style = {
		bold        = true,
		italic      = true,
		font_size   = 42,
		font_family = "mono",
		color       = dagda.Color{255, 220, 90, 255},
		underline   = true,
	}
	if !font_init(&h.font) { return }
	testing.expect(t, host_rebuild_frame(&h))

	docs, ok := dagda.text_link_find_action(h.frame, IL_ACT_DOCS)
	testing.expect(t, ok && docs.has_bounds)
	testing.expect(t, docs.hover_style.bold == nil)
	testing.expect(t, docs.hover_style.italic == nil)
	testing.expect(t, docs.hover_style.font_size == nil)
	testing.expect(t, docs.hover_style.font_family == nil)
	testing.expect(t, docs.hover_style.color != nil)
	testing.expect_value(t, docs.hover_style.underline.? or_else false, true)

	el, _ := dagda.find(h.frame, IL_MSG_ID)
	style := dagda.label_style_of(h.frame, IL_MSG_ID)
	l_normal := label_build_styled_layout(&h.font, h.frame, el, style, LABEL_TEXT_COLOR, has_hovered_link = false)
	defer styled_text_layout_destroy(&l_normal)
	l_hover := label_build_styled_layout(&h.font, h.frame, el, style, LABEL_TEXT_COLOR, has_hovered_link = true, hovered_action_id = IL_ACT_DOCS)
	defer styled_text_layout_destroy(&l_hover)
	testing.expect_value(t, len(l_hover.runs), len(l_normal.runs))
	for i in 0 ..< min(len(l_normal.runs), len(l_hover.runs)) {
		testing.expect_value(t, l_hover.runs[i].x, l_normal.runs[i].x)
		testing.expect_value(t, l_hover.runs[i].width, l_normal.runs[i].width)
		testing.expect_value(t, l_hover.runs[i].px, l_normal.runs[i].px)
		testing.expect_value(t, l_hover.runs[i].style, l_normal.runs[i].style)
	}
}

@(test)
test_wrapped_link_reports_per_line_rects_and_primary_hit :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: IL_Test_App
	h: Host
	il_test_setup(&h, &a)
	defer il_test_cleanup(&h, &a)

	// Narrow width forces "clickable wrapped link" to split across 2 lines:
	// "Lead text here clickable" on line 0, "wrapped link tail" on line 1.
	delete(a.msg_text)
	a.msg_text = strings.clone("Lead text here clickable wrapped link tail")
	a.msg_width = 185
	start := strings.index(a.msg_text, "clickable wrapped link")
	a.links[0] = {
		id        = IL_MSG_ID,
		start     = start,
		end       = start + len("clickable wrapped link"),
		action_id = IL_ACT_DOCS,
		role      = "msg.link.wrapped",
		kind      = .Link,
		style     = {color = dagda.Color{100, 180, 255, 255}, underline = true},
	}
	a.links[1] = {}
	a.links[2] = {}
	h.app.text_links = a.links[:1]
	h.app.inline_images = nil
	h.app.styled_texts = nil

	if !font_init(&h.font) { return }
	testing.expect(t, host_rebuild_frame(&h))

	lk, ok := dagda.text_link_find_action(h.frame, IL_ACT_DOCS)
	testing.expect(t, ok && lk.has_bounds)
	testing.expect(t, len(lk.rects) >= 2)
	testing.expect_value(t, lk.bounds, lk.rects[0])
	testing.expect(t, lk.rects[1].y > lk.rects[0].y)

	// Clicking the centre of primary rect (lk.bounds == lk.rects[0]) activates the link.
	cx := lk.bounds.x + lk.bounds.width * 0.5
	cy := lk.bounds.y + lk.bounds.height * 0.5
	down := il_mouse_ev(.MOUSE_BUTTON_DOWN, cx, cy)
	up := il_mouse_ev(.MOUSE_BUTTON_UP, cx, cy)
	testing.expect(t, host_dispatch_mouse_event(&h, &down))
	testing.expect(t, host_dispatch_mouse_event(&h, &up))
	testing.expect_value(t, len(a.activated), 1)
	testing.expect_value(t, a.activated[0], IL_ACT_DOCS)

	// Accessibility node bounds match the first rect.
	el, _ := dagda.find(h.frame, IL_MSG_ID)
	an := a11y_resolve_text_link(&h, el, lk)
	testing.expect_value(t, an.bounds, lk.rects[0])
}

@(test)
test_inline_links_paragraph_cache_motion_reuse_and_perf :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: IL_Test_App
	h: Host
	il_test_setup(&h, &a)
	defer il_test_cleanup(&h, &a)
	h.perf.enabled = true
	if !font_init(&h.font) { return }
	testing.expect(t, host_rebuild_frame(&h))

	// Label with links (and no inline images) is cached in Paragraph_Cache.
	cached_found := false
	for field in h.font.paragraph_cache.fields {
		if field.id == IL_MSG_ID && len(field.lines) > 0 {
			cached_found = true
			break
		}
	}
	testing.expect(t, cached_found)

	// Pointer motion caches hit_test so hover_shape reuses the same result.
	docs, _ := dagda.text_link_find_action(h.frame, IL_ACT_DOCS)
	cx := docs.bounds.x + docs.bounds.width * 0.5
	cy := docs.bounds.y + docs.bounds.height * 0.5
	mv := il_mouse_ev(.MOUSE_MOTION, cx, cy)
	testing.expect(t, host_dispatch_mouse_event(&h, &mv))
	testing.expect(t, h.inline_text.hit_cache.valid)
	testing.expect_value(t, h.inline_text.hit_cache.point, dagda.Point{cx, cy})
	testing.expect(t, h.inline_text.hit_cache.ok)
	h.hover.point = {cx, cy}
	testing.expect_value(t, hover_shape(&h, {has_target = true, target_id = IL_MSG_ID, region = .Interior}), Pointer_Shape.Hand)
}

@(test)
test_disabled_parent_link_not_focusable_or_invokable :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: IL_Test_App
	h: Host
	il_test_setup(&h, &a)
	defer il_test_cleanup(&h, &a)
	if !font_init(&h.font) { return }
	testing.expect(t, host_rebuild_frame(&h))

	// Mark parent label IL_MSG_ID disabled directly on the resolved frame.
	for &el in h.frame.elements {
		if el.info.id == IL_MSG_ID {
			el.disabled = true
			break
		}
	}

	stops: [dynamic]dagda.Object_Id
	defer delete(stops)
	testing.expect(t, host_tab_stops(&h, &stops))
	for id in stops {
		testing.expect(t, id != IL_ACT_DOCS && id != IL_ACT_ALICE)
	}
	testing.expect(t, !is_focusable_id(h.frame, IL_ACT_DOCS))
	_, fstatus := host_focus_request_target(&h, IL_ACT_DOCS)
	testing.expect_value(t, fstatus, Focus_Request_Result.Disabled)

	docs, _ := dagda.text_link_find_action(h.frame, IL_ACT_DOCS)
	h.inline_text.hit_cache = {}
	_, hit := inline_link_hit_test(&h, {docs.bounds.x + docs.bounds.width * 0.5, docs.bounds.y + docs.bounds.height * 0.5})
	testing.expect(t, !hit)

	el, _ := dagda.find(h.frame, IL_MSG_ID)
	an := a11y_resolve_text_link(&h, el, docs)
	testing.expect(t, !an.can_activate)
	testing.expect(t, .Focusable not_in an.states)
	testing.expect(t, .Enabled not_in an.states)
}

@(test)
test_inline_minor_fixes_decor_selection_baseline_order_and_overlap :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) { return }
	defer sdl.Quit()

	surf := sdl.CreateSurface(500, 240, .RGBA32)
	if !testing.expect(t, surf != nil) { return }
	defer sdl.DestroySurface(surf)
	r := sdl.CreateSoftwareRenderer(surf)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)

	a: IL_Test_App
	h: Host
	il_test_setup(&h, &a)
	defer il_test_cleanup(&h, &a)

	// 1. Strikethrough + underline span covering text AND inline image:
	//    image pixels must stay pure green (40,220,90) with NO magenta bar across them.
	//    Also select "STRIKE" on a dark selection with dark text -> strikethrough switches to light ink.
	delete(a.msg_text)
	a.msg_text = strings.clone("STRIKE \uFFFC")
	a.links = {}
	a.spans = {{start = 0, end = len(a.msg_text), style = {
		strikethrough = true,
		underline     = true,
		color         = dagda.Color{240, 40, 220, 255},
	}}}
	a.styled = {{id = IL_MSG_ID, spans = a.spans[:]}}
	a.inline_imgs = {{id = IL_MSG_ID, start = 7, end = 10, image_id = IL_IMG_ICON, width = 20, height = 20}}
	h.app.text_links = nil
	h.app.inline_images = a.inline_imgs[:]
	h.app.styled_texts = a.styled[:]
	h.renderer = r
	h.viewport = {500, 240}
	if !font_init(&h.font) { return }
	testing.expect(t, host_rebuild_frame(&h))
	host_draw(&h)
	_ = sdl.RenderPresent(r)

	img := h.frame.inline_images[0]
	testing.expect(t, img.has_bounds)
	px_bytes := ([^]u8)(surf.pixels)
	pitch := int(surf.pitch)
	// Every pixel inside the 20x20 inline image must be pure green (no magenta strikethrough/underline!).
	ix0 := int(img.bounds.x) + 1
	iy0 := int(img.bounds.y) + 1
	ix1 := int(img.bounds.x + img.bounds.width) - 1
	iy1 := int(img.bounds.y + img.bounds.height) - 1
	for py in iy0 ..< iy1 {
		for px in ix0 ..< ix1 {
			o := py * pitch + px * 4
			testing.expect_value(t, px_bytes[o + 0], u8(40))
			testing.expect_value(t, px_bytes[o + 1], u8(220))
			testing.expect_value(t, px_bytes[o + 2], u8(90))
		}
	}

	// Verify inline image sits on the line's baseline (bottom == line_y + ascender).
	el, _ := dagda.find(h.frame, IL_MSG_ID)
	lstyle := dagda.label_style_of(h.frame, IL_MSG_ID)
	lay := label_build_styled_layout(&h.font, h.frame, el, lstyle, LABEL_TEXT_COLOR)
	defer styled_text_layout_destroy(&lay)
	testing.expect(t, len(lay.lines) > 0)
	baseline := lay.first_line_y + lay.lines[0].y + lay.lines[0].ascender
	testing.expect(t, abs((img.bounds.y + img.bounds.height) - baseline) < 0.01)

	// 2. Selection strikethrough colour: dark red text (40, 10, 10) selected on dark selection (20, 20, 30)
	//    must switch strikethrough bar to bright white editing_ink (255, 255, 255).
	pal := dagda.Palette{field_selection = dagda.Color{20, 20, 30, 255}}
	h.app.palette = &pal
	a.spans[0].style = {strikethrough = true, color = dagda.Color{40, 10, 10, 255}}
	testing.expect(t, host_rebuild_frame(&h))
	h.label_sel.active = true
	h.label_sel.anchor = {id = IL_MSG_ID, offset = 0}
	h.label_sel.focus = {id = IL_MSG_ID, offset = 6}
	host_draw(&h)
	_ = sdl.RenderPresent(r)
	white_bar := 0
	for py in 20 ..< 60 {
		row_w := 0
		for px in 24 ..< 110 {
			o := py * pitch + px * 4
			if px_bytes[o + 0] > 230 && px_bytes[o + 1] > 230 && px_bytes[o + 2] > 230 {
				row_w += 1
			}
		}
		if row_w > white_bar { white_bar = row_w }
	}
	testing.expect(t, white_bar >= 40)

	// 3. Inline image overlapping a valid link on the same element is rejected,
	//    and images are ordered by element declaration order (not numeric ID).
	Decl_Scene :: struct {
		els:  [2]dagda.Canvas_Element,
		lks:  [1]dagda.Text_Link,
		imgs: [3]dagda.Inline_Image,
	}
	ds := Decl_Scene{
		els = {
			{info = {id = 200, role = "first"}, kind = .Label, text = "A \uFFFC B \uFFFC", bounds = {10, 10, 200, 30}},
			{info = {id = 50, role = "second"}, kind = .Label, text = "C \uFFFC", bounds = {10, 50, 200, 30}},
		},
		// Link covers first \uFFFC on element 200 ([2, 5)).
		lks = {{id = 200, start = 2, end = 5, action_id = 900, role = "lk"}},
		imgs = {
			{id = 50, start = 2, end = 5, image_id = IL_IMG_ICON},  // valid (second declared element, lower ID)
			{id = 200, start = 2, end = 5, image_id = IL_IMG_ICON}, // overlaps link [2,5) -> rejected!
			{id = 200, start = 8, end = 11, image_id = IL_IMG_ICON}, // valid (first declared element, higher ID)
		},
	}
	decl_canvas :: proc(ud: rawptr) -> dagda.Canvas {
		s := (^Decl_Scene)(ud)
		return {size = {300, 120}, elements = s.els[:]}
	}
	h2: Host
	h2.viewport = {300, 120}
	h2.app = App{
		title         = "Order",
		width         = 300,
		height        = 120,
		user_data     = &ds,
		canvas        = decl_canvas,
		text_links    = ds.lks[:],
		inline_images = ds.imgs[:],
		images        = a.images[:],
	}
	defer {
		font_destroy(&h2.font)
		host_destroy_window_resources(&h2)
	}
	if !font_init(&h2.font) { return }
	testing.expect(t, host_rebuild_frame(&h2))
	testing.expect_value(t, len(h2.frame.inline_images), 2)
	// Declaration order: element 200 was declared BEFORE element 50!
	testing.expect_value(t, h2.frame.inline_images[0].id, dagda.Object_Id(200))
	testing.expect_value(t, h2.frame.inline_images[0].start, 8)
	testing.expect_value(t, h2.frame.inline_images[1].id, dagda.Object_Id(50))
}

when #config(DAGDA_INLINE_BENCH, false) {
	@(private = "file")
	CHAT_MSG_COUNT :: 2000

	@(private = "file")
	Chat_Bench :: struct {
		texts:    [CHAT_MSG_COUNT]string,
		elements: [CHAT_MSG_COUNT]dagda.Canvas_Element,
		links:    [CHAT_MSG_COUNT]dagda.Text_Link,
	}

	@(private = "file")
	chat_bench_canvas :: proc(data: rawptr) -> dagda.Canvas {
		b := (^Chat_Bench)(data)
		return {size = {600, f32(CHAT_MSG_COUNT * 28 + 16)}, elements = b.elements[:]}
	}

	@(test)
	bench_chat_2000_links :: proc(t: ^testing.T) {
		b := new(Chat_Bench)
		defer {
			for s in b.texts { delete(s) }
			free(b)
		}
		for i in 0 ..< CHAT_MSG_COUNT {
			s := fmt.aprintf("Message %04d: check Docs for details", i)
			b.texts[i] = s
			id := dagda.Object_Id(i + 1)
			b.elements[i] = {
				info   = {id = id, role = "chat.msg"},
				kind   = .Label,
				text   = s,
				bounds = {12, f32(i * 28), 560, 24},
			}
			docs_idx := strings.index(s, "Docs")
			b.links[i] = {
				id          = id,
				start       = docs_idx,
				end         = docs_idx + 4,
				action_id   = dagda.Object_Id(10000 + i),
				role        = "chat.link",
				kind        = .Link,
				style       = {color = dagda.Color{104, 184, 255, 255}, underline = true},
				hover_style = {color = dagda.Color{255, 224, 112, 255}, underline = true},
			}
		}

		h := Host{app = {
			title      = "Chat 2000 bench",
			width      = 600,
			height     = 800,
			user_data  = b,
			canvas     = chat_bench_canvas,
			text_links = b.links[:],
		}}
		h.menu.highlighted = -1
		h.perf.enabled = true
		if !testing.expect(t, sdl.Init({.VIDEO})) { return }
		defer sdl.Quit()
		if !testing.expect(t, sdl.CreateWindowAndRenderer("Chat 2000 bench", 600, 800, {.HIDDEN}, &h.window, &h.renderer)) { return }
		defer sdl.DestroyWindow(h.window)
		defer sdl.DestroyRenderer(h.renderer)
		h.ime_window = h.window
		h.viewport = {width = 600, height = 800}
		if !testing.expect(t, font_init(&h.font)) { return }
		defer {
			font_destroy(&h.font)
			inline_text_destroy(&h.inline_text)
			perf_destroy(&h.perf)
			dagda.frame_destroy(&h.frame)
			dagda.frame_destroy(&h.driver_frame)
			delete(h.styled_texts)
			delete(h.styled_text_spans)
			delete(h.styled_text_aligns)
		}

		t0 := time.tick_now()
		if !testing.expect(t, host_rebuild_frame(&h)) { return }
		cold_rebuild_ms := time.duration_milliseconds(time.tick_since(t0))

		tr0 := time.tick_now()
		_ = host_resolve_inline_texts(&h)
		resolve_ms := time.duration_milliseconds(time.tick_since(tr0))

		tb0 := time.tick_now()
		host_layout_inline_text_bounds(&h)
		bounds_ms := time.duration_milliseconds(time.tick_since(tb0))

		tw0 := time.tick_now()
		for _ in 0 ..< 5 {
			_ = host_rebuild_frame(&h)
		}
		warm_rebuild_ms := time.duration_milliseconds(time.tick_since(tw0)) / 5.0
		perf_resolve_us := h.perf.pending.resolve_us
		perf_total_us := h.perf.pending.total_us

		tren0 := time.tick_now()
		for _ in 0 ..< 5 {
			_ = host_render(&h)
		}
		warm_render_ms := time.duration_milliseconds(time.tick_since(tren0)) / 5.0

		first_link := h.frame.text_links[0]
		lx := first_link.bounds.x + first_link.bounds.width * 0.5
		ly := first_link.bounds.y + first_link.bounds.height * 0.5
		tm0 := time.tick_now()
		for i in 0 ..< 200 {
			ev: sdl.Event
			ev.type = .MOUSE_MOTION
			ev.motion.x = (i % 2 == 0) ? lx : (lx + 100)
			ev.motion.y = ly
			h.hover.point = {ev.motion.x, ev.motion.y}
			h.hover.has_point = true
			h.hover.pending = true
			_ = host_dispatch_mouse_event(&h, &ev)
			_ = hover_flush(&h)
		}
		motion_us := time.duration_microseconds(time.tick_since(tm0)) / 200.0

		fmt.printf(
			"BENCH_CHAT_2000: cold_rebuild=%.2fms resolve=%.2fms bounds=%.2fms warm_rebuild=%.2fms warm_render=%.2fms motion=%.1fus perf_resolve=%dus perf_total=%dus\n",
			cold_rebuild_ms, resolve_ms, bounds_ms, warm_rebuild_ms, warm_render_ms, motion_us, perf_resolve_us, perf_total_us,
		)
	}
}

// A masked field (#347) never carries inline links or images (#342): the host
// drops them at resolution, so the caret moves by grapheme over bullets, Tab
// skips the mention, and driver inspect reports neither link roles nor text.
@(test)
test_masked_field_drops_inline_links_and_atomic_ranges :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: IL_Test_App
	h: Host
	il_test_setup(&h, &a)
	defer il_test_cleanup(&h, &a)
	masked := [1]dagda.Masked_Field{{id = IL_EDIT_ID}}
	h.app.masked_fields = masked[:]
	if !font_init(&h.font) {
		return
	}
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, dagda.is_masked_hidden(h.frame, IL_EDIT_ID))
	for link in h.frame.text_links {
		testing.expect(t, link.id != IL_EDIT_ID)
	}
	testing.expect_value(t, len(h.frame.inline_images), 0)
	testing.expect(t, !dagda.text_has_atomic_ranges(h.frame, IL_EDIT_ID))

	// Caret right after "@bob" moves one grapheme left, not across the mention.
	testing.expect(t, host_set_keyboard_focus(&h, IL_EDIT_ID))
	dagda.set_caret(&h.text_edit.session, a.edit_text, 7, false)
	left := il_key_ev(sdl.K_LEFT)
	_, _, _ = host_dispatch_key_event(&h, &left)
	testing.expect_value(t, h.text_edit.session.caret, 6)

	// The message label keeps its links; the masked composer exposes none.
	rep, _ := driver.dispatch(host_driver_frame(&h)^, nil, nil, `{"op":"inspect"}`)
	defer delete(rep)
	testing.expect(t, strings.contains(rep, `"role":"msg.link.docs"`))
	testing.expect(t, !strings.contains(rep, `composer.mention.bob`))
	testing.expect(t, !strings.contains(rep, `@bob`))
}

// A field with a per-field font size (#355) lays out, hovers, hit-tests and
// activates its mention at its own size, and the driver frame reports the
// scaled link rect.
@(test)
test_field_font_size_scales_mention_rect_and_click :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	measure :: proc(t: ^testing.T, size: f32) -> (rect, img: dagda.Rect, ok: bool) {
		a: IL_Test_App
		h: Host
		il_test_setup(&h, &a)
		defer il_test_cleanup(&h, &a)
		styles := [1]dagda.Field_Style{{id = IL_EDIT_ID, font_size = size}}
		if size > 0 {
			h.app.field_styles = styles[:]
		}
		if !font_init(&h.font) {
			return
		}
		testing.expect(t, host_rebuild_frame(&h))
		if size > 0 {
			got, has := dagda.field_font_size_of(h.frame, IL_EDIT_ID)
			testing.expect(t, has && got == size)
		}
		bob, ok_bob := dagda.text_link_find_action(h.frame, IL_ACT_EDIT_BOB)
		testing.expect(t, ok_bob && bob.has_bounds)
		if !ok_bob || !bob.has_bounds {
			return
		}
		// The driver frame shares the same resolved links, so inspect/tree
		// report this rect.
		drv, ok_drv := dagda.text_link_find_action(host_driver_frame(&h)^, IL_ACT_EDIT_BOB)
		testing.expect(t, ok_drv && drv.bounds == bob.bounds)
		for im in h.frame.inline_images {
			if im.id == IL_EDIT_ID && im.has_bounds {
				img = im.bounds
			}
		}

		bx := bob.bounds.x + bob.bounds.width * 0.5
		by := bob.bounds.y + bob.bounds.height * 0.5
		_ = inline_link_update_hover(&h, {bx, by}, false)
		testing.expect(t, h.inline_text.has_hovered && h.inline_text.hovered_action_id == IL_ACT_EDIT_BOB)
		down := il_mouse_ev(.MOUSE_BUTTON_DOWN, bx, by)
		up := il_mouse_ev(.MOUSE_BUTTON_UP, bx, by)
		testing.expect(t, host_dispatch_mouse_event(&h, &down))
		testing.expect(t, host_dispatch_mouse_event(&h, &up))
		testing.expect_value(t, len(a.activated), 1)
		if len(a.activated) == 1 {
			testing.expect_value(t, a.activated[0], IL_ACT_EDIT_BOB)
		}
		testing.expect(t, !dagda.has_selection(&h.text_edit.session))
		testing.expect(t, h.text_edit.session.caret == 3 || h.text_edit.session.caret == 7)
		// Just past the mention's right edge the caret lands after it, and a
		// click there activates nothing.
		ax := bob.bounds.x + bob.bounds.width + 1
		d2 := il_mouse_ev(.MOUSE_BUTTON_DOWN, ax, by)
		u2 := il_mouse_ev(.MOUSE_BUTTON_UP, ax, by)
		_ = host_dispatch_mouse_event(&h, &d2)
		_ = host_dispatch_mouse_event(&h, &u2)
		testing.expect_value(t, len(a.activated), 1)
		testing.expect_value(t, h.text_edit.session.caret, 7)
		return bob.bounds, img, true
	}
	base, base_img, ok0 := measure(t, 0)
	small, small_img, ok1 := measure(t, 14)
	large, large_img, ok2 := measure(t, 32)
	if !ok0 || !ok1 || !ok2 {
		return
	}
	// Width and height follow the font size (default 24 at scale 1).
	testing.expectf(t, small.width < base.width && base.width < large.width, "widths %v %v %v", small.width, base.width, large.width)
	testing.expectf(t, small.height < base.height && base.height < large.height, "heights %v %v %v", small.height, base.height, large.height)
	ratio := large.width / small.width
	testing.expectf(t, ratio > 1.9 && ratio < 2.7, "32/14 width ratio %v", ratio)
	// The inline image auto-sizes from the run's ascender, so it follows too.
	testing.expectf(t, small_img.height < base_img.height && base_img.height < large_img.height, "image heights %v %v %v", small_img.height, base_img.height, large_img.height)

	// Changing only the field's font size between rebuilds must not reuse the
	// cached link rects from the old size.
	{
		a: IL_Test_App
		h: Host
		il_test_setup(&h, &a)
		defer il_test_cleanup(&h, &a)
		styles := [1]dagda.Field_Style{{id = IL_EDIT_ID, font_size = 14}}
		h.app.field_styles = styles[:]
		if !font_init(&h.font) {
			return
		}
		testing.expect(t, host_rebuild_frame(&h))
		r1, _ := dagda.text_link_find_action(h.frame, IL_ACT_EDIT_BOB)
		styles[0].font_size = 32
		testing.expect(t, host_rebuild_frame(&h))
		r2, _ := dagda.text_link_find_action(h.frame, IL_ACT_EDIT_BOB)
		testing.expectf(t, r1.bounds == small && r2.bounds == large, "rebuilt rects %v -> %v, want %v -> %v", r1.bounds, r2.bounds, small, large)
	}
}

// An inline image with no image (image_id 0, or an ID no source names) draws
// the missing-image mark in the text colour instead of the font's empty box,
// reports missing to drivers with its alt, and a real image beside it still
// draws and is not missing.
@(test)
test_missing_inline_image_draws_mark_and_reports_alt :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	defer sdl.Quit()
	surf := sdl.CreateSurface(500, 240, .RGBA32)
	if surf == nil { return }
	defer sdl.DestroySurface(surf)
	r := sdl.CreateSoftwareRenderer(surf)
	if r == nil { return }
	defer sdl.DestroyRenderer(r)

	a: IL_Test_App
	h: Host
	il_test_setup(&h, &a)
	defer il_test_cleanup(&h, &a)
	// "A \uFFFC B \uFFFC": a missing image at [2, 5), the test icon at [8, 11).
	delete(a.msg_text)
	a.msg_text = strings.clone("A \uFFFC B \uFFFC")
	a.links = {}
	a.spans = {{start = 0, end = len(a.msg_text), style = {color = dagda.Color{200, 30, 30, 255}}}}
	a.styled = {{id = IL_MSG_ID, spans = a.spans[:]}}
	imgs := [2]dagda.Inline_Image{
		{id = IL_MSG_ID, start = 2, end = 5, image_id = 0, width = 24, height = 24, alt = "Build status"},
		{id = IL_MSG_ID, start = 8, end = 11, image_id = IL_IMG_ICON, width = 24, height = 24},
	}
	h.app.text_links = nil
	h.app.inline_images = imgs[:]
	h.app.styled_texts = a.styled[:]
	h.renderer = r
	h.viewport = {500, 240}
	if !font_init(&h.font) { return }
	testing.expect(t, host_rebuild_frame(&h))
	_ = sdl.SetRenderDrawColor(r, 255, 255, 255, 255)
	_ = sdl.RenderClear(r)
	host_draw(&h)
	_ = sdl.RenderPresent(r)

	testing.expect_value(t, len(h.frame.inline_images), 2)
	if len(h.frame.inline_images) != 2 { return }
	missing := h.frame.inline_images[0]
	present := h.frame.inline_images[1]
	testing.expect(t, missing.missing)
	testing.expect(t, !present.missing)
	testing.expect_value(t, missing.alt, "Build status")

	// The mark is drawn in the text's red (blended at 60% over the dark
	// window), inside the image's bounds.
	px_bytes := ([^]u8)(surf.pixels)
	pitch := int(surf.pitch)
	reddish := 0
	b := missing.bounds
	for py in int(b.y) ..< int(b.y + b.height) {
		for px in int(b.x) ..< int(b.x + b.width) {
			off := py * pitch + px * 4
			if int(px_bytes[off]) > int(px_bytes[off + 1]) + 60 && int(px_bytes[off]) > int(px_bytes[off + 2]) + 60 {
				reddish += 1
			}
		}
	}
	testing.expect(t, reddish > 20)

	rep, _ := driver.dispatch(host_driver_frame(&h)^, nil, nil, `{"op":"inspect","id":10}`)
	defer delete(rep)
	testing.expect(t, strings.contains(rep, `"alt":"Build status","missing":true`))
	testing.expect(t, strings.count(rep, `"missing":true`) == 1)
}

// An inline image with alt text is a child image node of its label, named by
// its alt, at its bounds, neither focusable nor pressable; an image without
// alt is decorative and has no node.
@(test)
test_a11y_exposes_inline_image_alt :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: IL_Test_App
	h: Host
	il_test_setup(&h, &a)
	defer il_test_cleanup(&h, &a)
	delete(a.msg_text)
	a.msg_text = strings.clone("A \uFFFC B \uFFFC")
	imgs := [2]dagda.Inline_Image{
		{id = IL_MSG_ID, start = 2, end = 5, image_id = 0, width = 20, height = 20, alt = "Build status"},
		{id = IL_MSG_ID, start = 8, end = 11, image_id = IL_IMG_ICON, width = 20, height = 20},
	}
	h.app.text_links = nil
	h.app.inline_images = imgs[:]
	if !font_init(&h.font) { return }
	testing.expect(t, host_rebuild_frame(&h))

	m: A11y_Model
	defer a11y_model_destroy(&m)
	_ = a11y_model_update(&h, &m)

	id := a11y_inline_image_id(IL_MSG_ID, 2)
	node := a11y_model_find(&m, {id, .Inline_Image})
	testing.expect(t, node != nil)
	if node == nil { return }
	testing.expect_value(t, node.role, Accessibility_Role.Image)
	testing.expect_value(t, node.name, "Build status")
	testing.expect(t, node.has_parent && node.parent == A11y_Key{IL_MSG_ID, .Element})
	testing.expect(t, !a11y_node_can_focus(node))
	testing.expect(t, !a11y_node_can_press(node))
	testing.expect_value(t, node.bounds, h.frame.inline_images[0].bounds)
	// The ID names no element.
	_, clash := dagda.find(h.frame, id)
	testing.expect(t, !clash)
	when ODIN_OS == .Darwin {
		testing.expect_value(t, mac_role(node), Mac_Role.Image)
	}
	// The image without alt has no node.
	testing.expect(t, a11y_model_find(&m, {a11y_inline_image_id(IL_MSG_ID, 8), .Inline_Image}) == nil)
	images := 0
	for n in m.nodes {
		if n.key.kind == .Inline_Image { images += 1 }
	}
	testing.expect_value(t, images, 1)
}
