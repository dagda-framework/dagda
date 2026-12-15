#+test
package sdlhost

import "core:fmt"
import "core:log"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(private = "file")
MF_Test_App :: struct {
	user:     string,
	user_buf: [128]u8,
	pass:     string,
	pass_buf: [128]u8,
	revealed: bool,
	elems:    [2]dagda.Canvas_Element,
	editable: [2]dagda.Object_Id,
	masked:   [1]dagda.Masked_Field,
	a11y:     [2]Accessibility_Node,
}

@(private = "file")
mf_copy :: proc(dst: []u8, src: string) -> string {
	n := min(len(src), len(dst))
	copy(dst[:n], src[:n])
	return string(dst[:n])
}

@(private = "file")
mf_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^MF_Test_App)(data)
	a.masked[0] = {id = 2, revealed = a.revealed}
	a.a11y[0] = {id = 1, role = .Text_Field, name = "Username"}
	a.a11y[1] = {id = 2, role = .Text_Field, name = "Password"}
	a.elems = {
		{info = {1, "form.user"}, kind = .Label, text = a.user, bounds = {20, 20, 360, 42}},
		{info = {2, "form.pass"}, kind = .Label, text = a.pass, bounds = {20, 80, 360, 42}},
	}
	return {size = {400, 160}, elements = a.elems[:]}
}

@(private = "file")
mf_commit :: proc(data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	a := (^MF_Test_App)(data)
	switch id {
	case 1:
		a.user = mf_copy(a.user_buf[:], text)
		return true
	case 2:
		a.pass = mf_copy(a.pass_buf[:], text)
		return true
	}
	return false
}

@(private = "file")
mf_make_host :: proc(t: ^testing.T, h: ^Host, a: ^MF_Test_App, with_renderer := false) -> (surface: ^sdl.Surface, ok: bool) {
	a.editable = {1, 2}
	a.masked = {{id = 2, revealed = a.revealed}}
	h.app = App{
		title                 = "Masked Test",
		width                 = 400,
		height                = 160,
		user_data             = a,
		canvas                = mf_canvas,
		text_edit             = {enabled = true, on_commit = mf_commit},
		editable_text_targets = a.editable[:],
		masked_fields         = a.masked[:],
		accessibility_nodes   = a.a11y[:],
	}
	h.viewport = {400, 160}
	h.clipboard = memory_clipboard_interface(&h.mem_clipboard)
	if with_renderer {
		surface = sdl.CreateSurface(400, 160, .RGBA32)
		if surface == nil {
			return nil, false
		}
		h.renderer = sdl.CreateSoftwareRenderer(surface)
		if h.renderer == nil {
			sdl.DestroySurface(surface)
			return nil, false
		}
		if !font_init(&h.font) {
			host_destroy_window_resources(h)
			sdl.DestroySurface(surface)
			return nil, false
		}
	}
	testing.expect(t, host_rebuild_frame(h))
	return surface, true
}

@(private = "file")
mf_primary_mod :: proc() -> sdl.Keymod {
	when ODIN_OS == .Darwin {
		return sdl.KMOD_LGUI
	} else {
		return sdl.KMOD_LCTRL
	}
}

@(test)
test_masked_field_copy_cut_disabled_paste_allowed :: proc(t: ^testing.T) {
	a: MF_Test_App
	a.pass = mf_copy(a.pass_buf[:], "S3cr3tPass!")
	h: Host
	_, ok := mf_make_host(t, &h, &a)
	testing.expect(t, ok)
	defer {
		memory_clipboard_destroy(&h.mem_clipboard)
		host_destroy_window_resources(&h)
		font_destroy(&h.font)
	}

	// Seed clipboard with a sentinel value.
	testing.expect(t, clipboard_set(h.clipboard, "prior-clipboard"))

	// Focus masked field and select all.
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 2, h.app.editable_text_targets))
	dagda.select_all(&h.text_edit.session, a.pass)

	// current_text_command_state reports masked = true.
	st := host_text_command_state(&h)
	testing.expect(t, st.has_field)
	testing.expect(t, st.has_selection)
	testing.expect(t, st.masked)

	// Primary+C must NOT overwrite clipboard.
	ev_copy: sdl.Event
	ev_copy.type = .KEY_DOWN
	ev_copy.key.key = sdl.K_C
	ev_copy.key.mod = mf_primary_mod()
	res_c := text_edit_handle_event(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, h.app.user_data, &ev_copy, h.app.editable_text_targets, h.clipboard)
	testing.expect(t, res_c.consumed)
	clip, has_clip := clipboard_get(h.clipboard)
	defer delete(clip)
	testing.expect(t, has_clip)
	testing.expect_value(t, clip, "prior-clipboard")

	// Primary+X must NOT overwrite clipboard and must NOT delete text.
	ev_cut: sdl.Event
	ev_cut.type = .KEY_DOWN
	ev_cut.key.key = sdl.K_X
	ev_cut.key.mod = mf_primary_mod()
	res_x := text_edit_handle_event(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, h.app.user_data, &ev_cut, h.app.editable_text_targets, h.clipboard)
	testing.expect(t, res_x.consumed)
	testing.expect(t, !res_x.needs_rebuild)
	testing.expect_value(t, a.pass, "S3cr3tPass!")
	clip2, _ := clipboard_get(h.clipboard)
	defer delete(clip2)
	testing.expect_value(t, clip2, "prior-clipboard")

	// Copy & Cut remain disabled even when revealed = true.
	a.revealed = true
	testing.expect(t, host_rebuild_frame(&h))
	dagda.select_all(&h.text_edit.session, a.pass)
	_ = host_invoke_text_command(&h, .Copy)
	_ = host_invoke_text_command(&h, .Cut)
	testing.expect_value(t, a.pass, "S3cr3tPass!")
	clip3, _ := clipboard_get(h.clipboard)
	defer delete(clip3)
	testing.expect_value(t, clip3, "prior-clipboard")

	// Primary+V (Paste) IS allowed and replaces selection.
	testing.expect(t, clipboard_set(h.clipboard, "PastedSecret99"))
	ev_paste: sdl.Event
	ev_paste.type = .KEY_DOWN
	ev_paste.key.key = sdl.K_V
	ev_paste.key.mod = mf_primary_mod()
	res_v := text_edit_handle_event(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, h.app.user_data, &ev_paste, h.app.editable_text_targets, h.clipboard)
	testing.expect(t, res_v.consumed)
	testing.expect(t, res_v.needs_rebuild)
	if res_v.has_pending_edit {
		dagda.edit_destroy(&h.text_edit.session, &res_v.pending_edit)
	}
	testing.expect_value(t, a.pass, "PastedSecret99")
}

@(test)
test_masked_field_pixels_bullets_reveal_and_preedit :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: MF_Test_App
	// 5 graphemes including accented char + combining mark + ZWJ emoji.
	a.pass = mf_copy(a.pass_buf[:], "aé" + "e\u0301" + "👨‍👩‍👧‍👦" + "z")
	h: Host
	surface, ok := mf_make_host(t, &h, &a, with_renderer = true)
	if !ok {
		return
	}
	defer {
		memory_clipboard_destroy(&h.mem_clipboard)
		host_destroy_window_resources(&h)
		font_destroy(&h.font)
		sdl.DestroySurface(surface)
	}

	h.caret_blink.hidden = true // deterministic frame without caret blink
	png_secret1, cap1 := host_capture_png(&h, {0, 0, 400, 160})
	testing.expect(t, cap1)
	defer delete(png_secret1)

	// A completely different 5-grapheme secret must produce BYTE-IDENTICAL pixels when masked!
	a.pass = mf_copy(a.pass_buf[:], "WWWW!")
	testing.expect(t, host_rebuild_frame(&h))
	png_secret2, cap2 := host_capture_png(&h, {0, 0, 400, 160})
	testing.expect(t, cap2)
	defer delete(png_secret2)
	testing.expect(t, len(png_secret1) == len(png_secret2) && string(png_secret1) == string(png_secret2),
		"two different 5-grapheme secrets must paint byte-identical masked bullets")

	// Toggling reveal = true must paint different pixels (the plain characters).
	a.revealed = true
	testing.expect(t, host_rebuild_frame(&h))
	png_revealed, cap3 := host_capture_png(&h, {0, 0, 400, 160})
	testing.expect(t, cap3)
	defer delete(png_revealed)
	testing.expect(t, string(png_revealed) != string(png_secret2),
		"revealed masked field must paint different pixels from bullet view")

	// Toggling reveal back to false restores byte-identical bullet pixels.
	a.revealed = false
	testing.expect(t, host_rebuild_frame(&h))
	png_hidden_again, cap4 := host_capture_png(&h, {0, 0, 400, 160})
	testing.expect(t, cap4)
	defer delete(png_hidden_again)
	testing.expect(t, string(png_hidden_again) == string(png_secret2),
		"hiding masked field again must restore exact bullet pixels")

	// IME preedit while hidden: two different 2-grapheme preedits must paint identical pixels.
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 2, h.app.editable_text_targets))
	testing.expect_value(t, dagda.begin_composition(&h.text_edit.session, "ab", 0, 2), dagda.Edit_Error.None)
	png_pre1, cap5 := host_capture_png(&h, {0, 0, 400, 160})
	testing.expect(t, cap5)
	defer delete(png_pre1)

	testing.expect_value(t, dagda.begin_composition(&h.text_edit.session, "W9", 0, 2), dagda.Edit_Error.None)
	png_pre2, cap6 := host_capture_png(&h, {0, 0, 400, 160})
	testing.expect(t, cap6)
	defer delete(png_pre2)
	testing.expect(t, string(png_pre1) == string(png_pre2),
		"IME preedit in hidden masked field must render masked bullets identically for same grapheme count")
	_ = dagda.cancel_composition(&h.text_edit.session)
}

@(test)
test_masked_field_caret_click_and_word_privacy :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: MF_Test_App
	a.pass = mf_copy(a.pass_buf[:], "hello world")
	h: Host
	surface, ok := mf_make_host(t, &h, &a, with_renderer = true)
	if !ok {
		return
	}
	defer {
		memory_clipboard_destroy(&h.mem_clipboard)
		host_destroy_window_resources(&h)
		font_destroy(&h.font)
		sdl.DestroySurface(surface)
	}

	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 2, h.app.editable_text_targets))
	testing.expect_value(t, h.text_edit.session.caret, len(a.pass))

	// Word-left while hidden must jump all the way to 0 (not stop at "world") so spaces aren't leaked.
	ev: sdl.Event
	ev.type = .KEY_DOWN
	ev.key.key = sdl.K_LEFT
	when ODIN_OS == .Darwin {
		ev.key.mod = sdl.KMOD_LALT
	} else {
		ev.key.mod = sdl.KMOD_LCTRL
	}
	res := text_edit_handle_event(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, h.app.user_data, &ev, h.app.editable_text_targets, h.clipboard)
	testing.expect(t, res.consumed)
	testing.expect_value(t, h.text_edit.session.caret, 0)

	// Click past the right edge of bullets lands at end; click at left edge lands at 0.
	el, found := dagda.find(h.frame, 2)
	testing.expect(t, found)
	_ = text_edit_click_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 2, el.bounds.x + el.bounds.width - 2, h.app.editable_text_targets)
	testing.expect_value(t, h.text_edit.session.caret, len(a.pass))
	_ = text_edit_click_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 2, el.bounds.x + 1, h.app.editable_text_targets)
	testing.expect_value(t, h.text_edit.session.caret, 0)
}

@(test)
test_masked_field_no_leaks_in_trace_audit_a11y_spell_inspector :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	secret := "MyUn1queP@ssw0rd!"
	a: MF_Test_App
	a.user = mf_copy(a.user_buf[:], "alice")
	a.pass = mf_copy(a.pass_buf[:], secret)
	h: Host
	surface, ok := mf_make_host(t, &h, &a, with_renderer = true)
	if !ok {
		return
	}
	defer {
		memory_clipboard_destroy(&h.mem_clipboard)
		host_destroy_window_resources(&h)
		font_destroy(&h.font)
		sdl.DestroySurface(surface)
	}

	// 1. Accessibility model marks secure and hides value/name.
	el, found := dagda.find(h.frame, 2)
	testing.expect(t, found)
	rn := a11y_resolve_element(&h, el)
	testing.expect(t, .Secure in rn.states)
	testing.expect_value(t, rn.value, "")
	testing.expect_value(t, rn.masked_length, dagda.grapheme_count(secret))
	testing.expect_value(t, rn.name, "Password")

	// 2. Spell checker skips masked field even if listed as target.
	spell_targets := [1]dagda.Object_Id{2}
	h.app.spell_check.targets = spell_targets[:]
	testing.expect(t, !spell_is_target(&h, 2))

	// 3. Audit JSON never contains plain text and marks "secure".
	ab: strings.Builder
	strings.builder_init(&ab)
	defer strings.builder_destroy(&ab)
	testing.expect(t, write_audit(&h, &ab))
	audit_str := strings.to_string(ab)
	testing.expect(t, !strings.contains(audit_str, secret), "audit.json leaked secret")
	testing.expect(t, !strings.contains(audit_str, "MyUn1que"), "audit.json leaked secret prefix")
	testing.expect(t, strings.contains(audit_str, `"masked":true,"text_length":17,"revealed":false`))
	testing.expect(t, strings.contains(audit_str, `"secure"`))

	// 4. Trace recorder redacts keystrokes, TEXT_INPUT, TEXT_EDITING, commit callback, and driver input requests.
	tmp_dir, _ := os.temp_dir(context.temp_allocator)
	trace_path, _ := filepath.join({tmp_dir, fmt.tprintf("dagda-masked-trace-%d.jsonl", os.get_pid())}, context.temp_allocator)
	defer os.remove(trace_path)

	tracer: Tracer
	testing.expect(t, tracer_open(&tracer, trace_path))
	tracer.h = &h
	wrapped := tracer_wrap_app(&tracer, h.app)
	h.app = wrapped
	prev_tracer := tracer_active
	tracer_active = &tracer
	defer {
		tracer_active = prev_tracer
		tracer_close(&tracer)
	}

	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 2, h.app.editable_text_targets))

	// Printable key_down while focused in masked field
	kd: sdl.Event
	kd.type = .KEY_DOWN
	kd.key.key = sdl.K_Q
	trace_input(&tracer, &kd)
	trace_input_done(&tracer)

	// TEXT_INPUT while focused in masked field
	ti: sdl.Event
	ti.type = .TEXT_INPUT
	ti.text.text = "MyUn1queP@ssw0rd!"
	trace_input(&tracer, &ti)
	// Also invoke traced on_commit directly
	_ = h.app.text_edit.on_commit(h.app.user_data, 2, secret)
	trace_input_done(&tracer)

	// TEXT_EDITING preedit while focused in masked field
	te_ev: sdl.Event
	te_ev.type = .TEXT_EDITING
	te_ev.edit.text = "PreeditSecret!"
	te_ev.edit.start = 0
	te_ev.edit.length = 14
	trace_input(&tracer, &te_ev)
	trace_input_done(&tracer)

	// Driver input request targeting focused masked field
	obs := tracer_observer(&tracer)
	obs.request(obs.ctx, `{"op":"input","kind":"text","text":"DriverSecretText!"}`)
	obs.reply(obs.ctx, `{"op":"input","kind":"text","text":"DriverSecretText!"}`, `{"ok":true}`, true)
	obs.request(obs.ctx, `{"op":"commit","id":2,"edit":"set_text","argument":{"kind":"text","text":"CommitSecretText!"}}`)
	obs.reply(obs.ctx, `{"op":"commit","id":2}`, `{"ok":true}`, true)

	tracer_finish(&tracer)
	data, rerr := os.read_entire_file(trace_path, context.allocator)
	testing.expect_value(t, rerr, nil)
	defer delete(data)
	trace_str := string(data)
	testing.expect(t, !strings.contains(trace_str, secret), "trace leaked secret")
	testing.expect(t, !strings.contains(trace_str, "PreeditSecret"), "trace leaked preedit secret")
	testing.expect(t, !strings.contains(trace_str, "DriverSecretText"), "trace leaked driver input secret")
	testing.expect(t, !strings.contains(trace_str, "CommitSecretText"), "trace leaked driver commit secret")
	testing.expect(t, !strings.contains(trace_str, `"key":"Q"`), "trace leaked printable key in masked field")
	testing.expect(t, strings.contains(trace_str, `"[redacted]"`))

	// 5. Edit trace redacts text_hex and preedit_hex.
	et_path, _ := filepath.join({tmp_dir, fmt.tprintf("dagda-masked-edit-trace-%d.log", os.get_pid())}, context.temp_allocator)
	defer os.remove(et_path)
	h.edit_trace.path = strings.clone(et_path)
	edit_trace_frame(&h)
	et_data, et_err := os.read_entire_file(et_path, context.allocator)
	testing.expect_value(t, et_err, nil)
	defer delete(et_data)
	et_str := string(et_data)
	testing.expect(t, strings.contains(et_str, "text_hex=redacted"))
	testing.expect(t, strings.contains(et_str, "preedit_hex=redacted"))
	edit_trace_destroy(&h.edit_trace)

	// 6. Inspector (when compiled in) never leaks secret text.
	when INSPECTOR_ENABLED {
		lines := inspector_lines(&h, 2)
		for ln in lines {
			testing.expect(t, !strings.contains(ln.value, secret), "inspector leaked secret")
		}
	}
}

@(test)
test_masked_field_secure_input_lifecycle :: proc(t: ^testing.T) {
	a: MF_Test_App
	h: Host
	_, ok := mf_make_host(t, &h, &a)
	testing.expect(t, ok)
	defer {
		memory_clipboard_destroy(&h.mem_clipboard)
		host_destroy_window_resources(&h)
		font_destroy(&h.font)
	}

	// Initially unfocused: secure input off.
	host_sync_masked_input(&h)
	testing.expect(t, !h.secure_input.active)

	// Focus normal field (1): secure input stays off.
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 1, h.app.editable_text_targets))
	host_sync_masked_input(&h)
	testing.expect(t, !h.secure_input.active)

	// Focus masked field (2): secure input turns on.
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 2, h.app.editable_text_targets))
	host_sync_masked_input(&h)
	testing.expect(t, h.secure_input.active)

	// Window focus lost: secure input turns off.
	h.caret_blink.unfocused = true
	host_sync_masked_input(&h)
	testing.expect(t, !h.secure_input.active)

	// Window focus regained while masked field still focused: secure input turns back on.
	h.caret_blink.unfocused = false
	host_sync_masked_input(&h)
	testing.expect(t, h.secure_input.active)

	// Blur: secure input turns off.
	_ = text_edit_blur(&h.text_edit, nil)
	host_sync_masked_input(&h)
	testing.expect(t, !h.secure_input.active)

	// On macOS, also verify the real Carbon EnableSecureEventInput / DisableSecureEventInput API balances cleanly.
	when ODIN_OS == .Darwin {
		if secure_input_os_enable() {
			defer secure_input_os_disable()
			testing.expect(t, secure_input_os_is_enabled(), "Carbon IsSecureEventInputEnabled should be true after EnableSecureEventInput")
		}
	}
}

@(test)
test_masked_field_gpu_parity :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	gpu := os.get_env("DAGDA_GPU_RENDERER", context.temp_allocator)
	if len(gpu) == 0 {
		log.infof("skipped: set DAGDA_GPU_RENDERER (and SDL_VIDEODRIVER) to compare a GPU renderer")
		return
	}
	if !sdl.Init({.VIDEO}) {
		log.warnf("skipped: SDL_Init(VIDEO) failed: %s", sdl.GetError())
		return
	}
	defer sdl.Quit()

	mf_px_at :: proc(s: ^sdl.Surface, x, y: i32) -> [4]u8 {
		r, g, b, a: u8
		_ = sdl.ReadSurfacePixel(s, x, y, &r, &g, &b, &a)
		return {r, g, b, a}
	}

	render_on :: proc(h: ^Host, a: ^MF_Test_App, r: ^sdl.Renderer, secret: string) -> bool {
		a.pass = mf_copy(a.pass_buf[:], secret)
		a.editable = {1, 2}
		a.masked = {{id = 2, revealed = false}}
		h.app = App{
			title                 = "Masked GPU",
			width                 = 400,
			height                = 160,
			user_data             = a,
			canvas                = mf_canvas,
			text_edit             = {enabled = true, on_commit = mf_commit},
			editable_text_targets = a.editable[:],
			masked_fields         = a.masked[:],
			accessibility_nodes   = a.a11y[:],
		}
		h.viewport = {400, 160}
		h.renderer = r
		h.caret_blink.hidden = true
		if !font_init(&h.font) {
			return false
		}
		if !host_rebuild_frame(h) {
			font_destroy(&h.font)
			return false
		}
		host_draw(h)
		_ = sdl.FlushRenderer(r)
		return true
	}

	for scale in 1 ..= 2 {
		w := i32(400 * scale)
		h_px := i32(160 * scale)

		// Software reference.
		surface := sdl.CreateSurface(w, h_px, .RGBA8888)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		sw := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, sw != nil) { return }
		h1: Host
		a1: MF_Test_App
		if !render_on(&h1, &a1, sw, "S3cr3") { sdl.DestroyRenderer(sw); return }
		h1.renderer = nil
		host_destroy_window_resources(&h1)
		font_destroy(&h1.font)
		sdl.DestroyRenderer(sw)

		// GPU renderer on a hidden window of the exact pixel size.
		window := sdl.CreateWindow("masked-gpu", w, h_px, {.HIDDEN})
		if window == nil {
			log.warnf("skipped: CreateWindow: %s", sdl.GetError())
			return
		}
		defer sdl.DestroyWindow(window)
		cname := strings.clone_to_cstring(gpu, context.temp_allocator)
		gr := sdl.CreateRenderer(window, cname)
		if gr == nil {
			log.warnf("skipped: CreateRenderer(%s): %s", gpu, sdl.GetError())
			return
		}
		defer sdl.DestroyRenderer(gr)
		ow, oh: i32
		testing.expect(t, sdl.GetCurrentRenderOutputSize(gr, &ow, &oh))
		if !testing.expectf(t, ow == w && oh == h_px, "GPU output %dx%d, want %dx%d", ow, oh, w, h_px) { return }

		h2: Host
		a2: MF_Test_App
		if !render_on(&h2, &a2, gr, "S3cr3") { return }
		defer {
			h2.renderer = nil
			host_destroy_window_resources(&h2)
			font_destroy(&h2.font)
		}
		area := sdl.Rect{0, 0, w, h_px}
		read1 := sdl.RenderReadPixels(gr, &area)
		if !testing.expectf(t, read1 != nil, "RenderReadPixels: %s", sdl.GetError()) { return }
		defer sdl.DestroySurface(read1)

		// Compare GPU vs software in the masked field region (20..380, 80..122).
		x0, y0 := i32(20 * scale), i32(80 * scale)
		x1, y1 := i32(380 * scale), i32(122 * scale)
		max_diff := 0
		diff_px := 0
		for y in y0 ..< y1 {
			for x in x0 ..< x1 {
				pa := mf_px_at(surface, x, y)
				pb := mf_px_at(read1, x, y)
				if pa != pb {
					diff_px += 1
					for c in 0 ..< 4 {
						d := abs(int(pa[c]) - int(pb[c]))
						if d > max_diff { max_diff = d }
					}
				}
			}
		}
		// Anti-aliased glyph edges may differ by up to 3 levels between CPU and GPU (#319).
		testing.expectf(t, max_diff <= 3, "%s %dx masked region max channel diff=%d (diff_px=%d), want <= 3", gpu, scale, max_diff, diff_px)

		// A different 5-grapheme secret on the same GPU renderer must produce 0 pixel diffs.
		h3: Host
		a3: MF_Test_App
		if !render_on(&h3, &a3, gr, "WWWW!") { return }
		defer {
			h3.renderer = nil
			host_destroy_window_resources(&h3)
			font_destroy(&h3.font)
		}
		read2 := sdl.RenderReadPixels(gr, &area)
		if !testing.expectf(t, read2 != nil, "RenderReadPixels 2: %s", sdl.GetError()) { return }
		defer sdl.DestroySurface(read2)
		secret_diffs := 0
		for y in y0 ..< y1 {
			for x in x0 ..< x1 {
				if mf_px_at(read1, x, y) != mf_px_at(read2, x, y) {
					secret_diffs += 1
				}
			}
		}
		testing.expectf(t, secret_diffs == 0, "%s %dx: two different 5-grapheme secrets differed by %d pixels", gpu, scale, secret_diffs)
		log.infof("%s %dx masked field parity: max_channel_diff=%d (diff_px=%d/%d), cross-secret diffs=%d",
			gpu, scale, max_diff, diff_px, (x1 - x0) * (y1 - y0), secret_diffs)
	}
}
