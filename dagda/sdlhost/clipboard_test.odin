#+test
package sdlhost

import "core:bytes"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(private = "file")
TEST_PNG_BYTES := [?]u8{0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 'I', 'H', 'D', 'R'}

@(private = "file")
TEST_JPEG_BYTES := [?]u8{0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 'J', 'F', 'I', 'F', 0x00, 0x01, 0xff, 0xd9}

@(test)
test_memory_clipboard_mime_and_text_exclusivity :: proc(t: ^testing.T) {
	mc: Memory_Clipboard
	defer memory_clipboard_destroy(&mc)
	cb := memory_clipboard_interface(&mc)

	// Empty initially; outside host callback public helpers return false/nil.
	testing.expect(t, !clipboard_has_data(cb, MIME_IMAGE_PNG))
	testing.expect(t, !has_clipboard_data(MIME_IMAGE_PNG))
	out_nil, ok_nil := clipboard_data(MIME_IMAGE_PNG)
	testing.expect(t, !ok_nil && out_nil == nil)

	// Reject empty/invalid MIME types or empty payloads.
	testing.expect(t, !clipboard_set_data(cb, "", TEST_PNG_BYTES[:]))
	testing.expect(t, !clipboard_set_data(cb, "image/png\x00bad", TEST_PNG_BYTES[:]))
	testing.expect(t, !clipboard_set_data(cb, MIME_IMAGE_PNG, nil))

	// Seed PNG bytes (with embedded NUL bytes) and verify exact round-trip.
	testing.expect(t, clipboard_set_data(cb, MIME_IMAGE_PNG, TEST_PNG_BYTES[:]))
	testing.expect(t, clipboard_has_data(cb, MIME_IMAGE_PNG))
	testing.expect(t, !clipboard_has_data(cb, MIME_IMAGE_JPEG))

	got_png, ok_png := clipboard_get_data(cb, MIME_IMAGE_PNG)
	testing.expect(t, ok_png)
	defer delete(got_png)
	testing.expect(t, bytes.equal(got_png, TEST_PNG_BYTES[:]))

	// Missing MIME returns nil, false.
	got_missing, ok_missing := clipboard_get_data(cb, MIME_IMAGE_JPEG)
	testing.expect(t, !ok_missing && got_missing == nil)

	// Seed JPEG bytes replaces PNG.
	testing.expect(t, clipboard_set_data(cb, MIME_IMAGE_JPEG, TEST_JPEG_BYTES[:]))
	testing.expect(t, clipboard_has_data(cb, MIME_IMAGE_JPEG))
	testing.expect(t, !clipboard_has_data(cb, MIME_IMAGE_PNG))
	got_jpg, ok_jpg := clipboard_get_data(cb, MIME_IMAGE_JPEG)
	testing.expect(t, ok_jpg)
	defer delete(got_jpg)
	testing.expect(t, bytes.equal(got_jpg, TEST_JPEG_BYTES[:]))

	// Setting UTF-8 text clears binary MIME data; setting binary data clears text.
	testing.expect(t, clipboard_set(cb, "hello utf8"))
	testing.expect(t, !clipboard_has_data(cb, MIME_IMAGE_JPEG))
	txt, ok_txt := clipboard_get(cb)
	testing.expect(t, ok_txt && txt == "hello utf8")
	delete(txt)

	testing.expect(t, clipboard_set_data(cb, MIME_IMAGE_PNG, TEST_PNG_BYTES[:]))
	txt2, ok_txt2 := clipboard_get(cb)
	testing.expect(t, !ok_txt2 && len(txt2) == 0)

	// Allocation failure when setting MIME data preserves previous text intact.
	testing.expect(t, clipboard_set(cb, "previous"))
	prev_alloc := mc.allocator
	mc.allocator = mem.nil_allocator()
	testing.expect(t, !memory_clipboard_set_data(&mc, MIME_IMAGE_PNG, TEST_PNG_BYTES[:]))
	mc.allocator = prev_alloc
	testing.expect_value(t, mc.text, "previous")
	testing.expect(t, !clipboard_has_data(cb, MIME_IMAGE_PNG))
}

@(test)
test_on_paste_routing_unfocused_vs_focused_text_field :: proc(t: ^testing.T) {
	Paste_App :: struct {
		field_text:    string,
		elements:      [2]dagda.Canvas_Element,
		editable_ids:  [1]dagda.Object_Id,
		paste_calls:   int,
		pasted_mime:   string,
		pasted_bytes:  []u8,
	}

	build_canvas :: proc(data: rawptr) -> dagda.Canvas {
		a := (^Paste_App)(data)
		a.elements = {
			{info = {id = 1, role = "editor.title"}, kind = .Label, text = a.field_text, bounds = {20, 20, 260, 40}},
			{info = {id = 2, role = "editor.canvas"}, kind = .Rectangle, bounds = {20, 80, 260, 120}},
		}
		return {size = {320, 220}, elements = a.elements[:]}
	}

	on_commit :: proc(data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
		a := (^Paste_App)(data)
		if id != 1 {
			return false
		}
		delete(a.field_text)
		a.field_text = strings.clone(new_text)
		return true
	}

	on_paste :: proc(data: rawptr) -> bool {
		a := (^Paste_App)(data)
		a.paste_calls += 1
		if has_clipboard_data(MIME_IMAGE_PNG) {
			if raw, ok := clipboard_data(MIME_IMAGE_PNG); ok {
				delete(a.pasted_bytes)
				a.pasted_bytes = raw
				a.pasted_mime = MIME_IMAGE_PNG
				return true
			}
		}
		return false
	}

	app_state := Paste_App{
		field_text   = strings.clone("Title"),
		editable_ids = {1},
	}
	defer {
		delete(app_state.field_text)
		delete(app_state.pasted_bytes)
	}

	h: Host
	h.viewport = {320, 220}
	h.clipboard = memory_clipboard_interface(&h.mem_clipboard)
	h.app = {
		user_data             = &app_state,
		canvas                = build_canvas,
		text_edit             = {enabled = true, on_commit = on_commit},
		editable_text_targets = app_state.editable_ids[:],
		on_paste              = on_paste,
	}
	defer {
		memory_clipboard_destroy(&h.mem_clipboard)
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	testing.expect(t, host_rebuild_frame(&h))

	paste_ev: sdl.Event
	paste_ev.type = .KEY_DOWN
	paste_ev.key.key = sdl.K_V
	paste_ev.key.mod = primary_modifier()

	// 1. No text field focused: primary+V invokes App.on_paste and reads PNG bytes.
	testing.expect(t, clipboard_set_data(h.clipboard, MIME_IMAGE_PNG, TEST_PNG_BYTES[:]))
	needs_rebuild, has_pe, pe := host_dispatch_key_event(&h, &paste_ev)
	if has_pe {
		dagda.edit_destroy(&h.text_edit.session, &pe)
	}
	testing.expect(t, needs_rebuild)
	testing.expect_value(t, app_state.paste_calls, 1)
	testing.expect_value(t, app_state.pasted_mime, MIME_IMAGE_PNG)
	testing.expect(t, bytes.equal(app_state.pasted_bytes, TEST_PNG_BYTES[:]))

	// 2. Focus editable field and seed UTF-8 text: primary+V pastes into field, NOT on_paste.
	click_down: sdl.Event
	click_down.type = .MOUSE_BUTTON_DOWN
	click_down.button.button = sdl.BUTTON_LEFT
	click_down.button.clicks = 1
	click_down.button.x = 40
	click_down.button.y = 40
	testing.expect(t, host_dispatch_mouse_event(&h, &click_down))
	testing.expect(t, h.text_edit.focused)

	testing.expect(t, clipboard_set(h.clipboard, " pasted"))
	needs_rebuild2, has_pe2, pe2 := host_dispatch_key_event(&h, &paste_ev)
	if has_pe2 {
		dagda.edit_destroy(&h.text_edit.session, &pe2)
	}
	testing.expect(t, needs_rebuild2)
	testing.expect_value(t, app_state.paste_calls, 1)
	testing.expect(t, strings.contains(app_state.field_text, "pasted"))
}

@(private = "file")
test_static_png_cb :: proc "c" (userdata: rawptr, mime_type: cstring, size: ^uint) -> rawptr {
	_ = userdata
	_ = mime_type
	if size != nil {
		size^ = len(TEST_PNG_BYTES)
	}
	return &TEST_PNG_BYTES[0]
}

@(private = "file")
test_static_jpeg_cb :: proc "c" (userdata: rawptr, mime_type: cstring, size: ^uint) -> rawptr {
	_ = userdata
	_ = mime_type
	if size != nil {
		size^ = len(TEST_JPEG_BYTES)
	}
	return &TEST_JPEG_BYTES[0]
}

@(test)
test_desktop_sdl_clipboard_mime_roundtrip :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO}), "SDL_Init(VIDEO)") {
		return
	}
	defer {
		_ = sdl.ClearClipboardData()
		sdl.Quit()
	}

	// Zero Clipboard uses SDL3 desktop clipboard read APIs directly.
	// Seed SDL3 directly using static immutable callbacks (no heap alloc/cleanup).
	cb: Clipboard
	png_mimes := [1]cstring{"image/png"}
	testing.expect(t, sdl.SetClipboardData(test_static_png_cb, nil, nil, raw_data(png_mimes[:]), 1))
	testing.expect(t, clipboard_has_data(cb, MIME_IMAGE_PNG))
	testing.expect(t, !clipboard_has_data(cb, MIME_IMAGE_JPEG))

	got_png, ok_png := clipboard_get_data(cb, MIME_IMAGE_PNG)
	testing.expect(t, ok_png)
	defer delete(got_png)
	testing.expect(t, bytes.equal(got_png, TEST_PNG_BYTES[:]))

	// Overwrite with JPEG and verify exact bytes and PNG absence.
	jpg_mimes := [1]cstring{"image/jpeg"}
	testing.expect(t, sdl.SetClipboardData(test_static_jpeg_cb, nil, nil, raw_data(jpg_mimes[:]), 1))
	testing.expect(t, clipboard_has_data(cb, MIME_IMAGE_JPEG))
	testing.expect(t, !clipboard_has_data(cb, MIME_IMAGE_PNG))
	got_jpg, ok_jpg := clipboard_get_data(cb, MIME_IMAGE_JPEG)
	testing.expect(t, ok_jpg)
	defer delete(got_jpg)
	testing.expect(t, bytes.equal(got_jpg, TEST_JPEG_BYTES[:]))

	// Desktop clipboard_set_data is intentionally unsupported (read-only desktop API).
	testing.expect(t, !clipboard_set_data(cb, MIME_IMAGE_PNG, TEST_PNG_BYTES[:]))
}

@(test)
test_control_drop_parse_and_dispatch :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO}), "SDL_Init(VIDEO)") {
		return
	}
	defer sdl.Quit()

	// Parse valid coordinates including paths with spaces.
	x, y, path, ok := parse_control_drop("120.5 85.25 /tmp/my folder/photo 1.png\r")
	testing.expect(t, ok)
	testing.expect_value(t, x, f32(120.5))
	testing.expect_value(t, y, f32(85.25))
	testing.expect_value(t, path, "/tmp/my folder/photo 1.png")

	// Reject malformed lines.
	_, _, _, ok_bad1 := parse_control_drop("120")
	_, _, _, ok_bad2 := parse_control_drop("abc 10 /tmp/a.png")
	_, _, _, ok_bad3 := parse_control_drop("10 20   ")
	testing.expect(t, !ok_bad1 && !ok_bad2 && !ok_bad3)

	// Queue via push_sdl_file_drop and drain through host_dispatch_drop_event.
	Drop_Check :: struct {
		elements:   [2]dagda.Canvas_Element,
		hover_hits: int,
		drop_calls: int,
		got_path:   string,
		got_target: dagda.Object_Id,
		got_point:  dagda.Point,
		in_canvas:  bool,
		has_target: bool,
	}

	dc_canvas :: proc(data: rawptr) -> dagda.Canvas {
		d := (^Drop_Check)(data)
		d.elements = {
			{info = {id = 10, role = "drop.zone"}, kind = .Rectangle, bounds = {50, 40, 200, 120}},
			{info = {id = 11, role = "drop.other"}, kind = .Rectangle, bounds = {10, 10, 20, 20}},
		}
		return {size = {300, 200}, elements = d.elements[:]}
	}

	dc_hover :: proc(data: rawptr, ev: Drop_Hover_Event) -> bool {
		d := (^Drop_Check)(data)
		d.hover_hits += 1
		return false
	}

	dc_drop :: proc(data: rawptr, ev: File_Drop_Event) -> bool {
		d := (^Drop_Check)(data)
		d.drop_calls += 1
		if len(ev.paths) > 0 {
			delete(d.got_path)
			d.got_path = strings.clone(ev.paths[0])
		}
		d.got_target = ev.target_id
		d.got_point = ev.point
		d.in_canvas = ev.in_canvas
		d.has_target = ev.has_target
		return true
	}

	dc: Drop_Check
	defer delete(dc.got_path)

	h: Host
	h.viewport = {300, 200}
	h.app = {
		user_data     = &dc,
		canvas        = dc_canvas,
		on_drop_hover = dc_hover,
		on_file_drop  = dc_drop,
	}
	defer {
		host_clear_control_cstrs(&h)
		delete(h.queued_control_cstrs)
		host_clear_control_drops(&h)
		delete(h.queued_control_drops)
		drop_destroy(&h.drop)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	testing.expect(t, host_rebuild_frame(&h))

	// All-or-nothing: when SDL rejects pushing the synthetic drop event, no
	// drop events remain queued and queued_control_drops is cleaned up.
	sdl.FlushEvents(.FIRST, .LAST)
	reject_all := proc "c" (data: rawptr, ev: ^sdl.Event) -> bool {
		_ = data
		_ = ev
		return false
	}
	sdl.SetEventFilter(reject_all, nil)
	testing.expect(t, !push_sdl_file_drop(&h, 10, 20, "rejected.png"))
	sdl.SetEventFilter(nil, nil)
	testing.expect_value(t, len(h.queued_control_drops), 0)
	testing.expect(t, !sdl.HasEvent(.DROP_BEGIN))
	testing.expect(t, !sdl.HasEvent(.DROP_FILE))
	testing.expect(t, !sdl.HasEvent(sdl.EventType(h.control_drop_event_type)))

	// Successful queue + dispatch through host_dispatch_control_drop_event.
	testing.expect(t, push_sdl_file_drop(&h, 150, 100, "/tmp/my folder/photo 1.png"))
	testing.expect_value(t, len(h.queued_control_drops), 1)
	ev: sdl.Event
	for sdl.PollEvent(&ev) {
		if h.control_drop_event_type != 0 && u32(ev.type) == h.control_drop_event_type {
			testing.expect(t, host_dispatch_control_drop_event(&h, &ev))
		}
	}
	testing.expect_value(t, len(h.queued_control_drops), 0)

	testing.expect_value(t, dc.drop_calls, 1)
	testing.expect(t, dc.hover_hits >= 1)
	testing.expect_value(t, dc.got_path, "/tmp/my folder/photo 1.png")
	testing.expect(t, dc.in_canvas && dc.has_target)
	testing.expect_value(t, dc.got_target, dagda.Object_Id(10))
	testing.expect_value(t, dc.got_point, dagda.Point{150, 100})
}
