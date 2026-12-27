#+test
package sdlhost

import "core:fmt"
import "core:math"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

@(private = "file")
Menu_Test_App :: struct {
	builds:   int,
	elements: [2]dagda.Canvas_Element,
	editable: [2]dagda.Object_Id,
	a_text:   string,
	b_text:   string,
	file_it:  [3]Menu_Item,
	view_it:  [1]Menu_Item,
	menus:    [2]Menu,
	a_ctx_it: [2]Menu_Item,
	b_ctx_it: [2]Menu_Item,
	contexts: [2]Context_Menu,
}

@(private = "file")
menu_test_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	app := (^Menu_Test_App)(user_data)
	app.builds += 1
	app.elements = {
		{info = {id = 10, role = "slide.a"}, kind = .Label, text = app.a_text, bounds = {x = 40, y = 60, width = 380, height = 56}},
		{info = {id = 11, role = "slide.b"}, kind = .Label, text = app.b_text, bounds = {x = 40, y = 160, width = 380, height = 56}},
	}
	return {size = {width = 480, height = 300}, elements = app.elements[:]}
}

@(private = "file")
menu_test_setup_host :: proc(t: ^testing.T, h: ^Host, state: ^Menu_Test_App, viewport: dagda.Size, surface: ^sdl.Surface, renderer: ^sdl.Renderer) -> (ok: bool) {
	state.a_text = "abcd"
	state.b_text = "Beta"
	state.editable = {10, 11}
	state.file_it = {
		{info = {id = 100, role = "cmd.stamp"}, text = "Stamp", enabled = true},
		{info = {id = 101, role = "cmd.locked"}, text = "Locked", enabled = false},
		{info = {id = 102, role = "cmd.mark"}, text = "Mark", enabled = true},
	}
	state.view_it = {
		{info = {id = 103, role = "cmd.flip"}, text = "Flip", enabled = true},
	}
	state.menus = {
		{text = "File", items = state.file_it[:]},
		{text = "View", items = state.view_it[:]},
	}
	state.a_ctx_it = {
		{info = {id = 200, role = "slide.a.lock"}, text = "Lock A", enabled = false},
		{info = {id = 201, role = "slide.a.mark"}, text = "Mark A", enabled = true},
	}
	state.b_ctx_it = {
		{info = {id = 202, role = "slide.b.lock"}, text = "Lock B", enabled = false},
		{info = {id = 203, role = "slide.b.mark"}, text = "Mark B", enabled = true},
	}
	state.contexts = {
		{target_id = 10, items = state.a_ctx_it[:]},
		{target_id = 11, items = state.b_ctx_it[:]},
	}

	h.app = App{
		title                 = "Menu Test",
		width                 = i32(viewport.width),
		height                = i32(viewport.height),
		user_data             = state,
		canvas                = menu_test_canvas,
		text_edit             = {enabled = true},
		editable_text_targets = state.editable[:],
		menus                 = state.menus[:],
		context_menus         = state.contexts[:],
	}
	h.viewport = viewport
	h.renderer = renderer
	h.menu.highlighted = -1
	if !testing.expect(t, font_init(&h.font)) {
		h^ = {}
		return false
	}
	if !testing.expect(t, host_rebuild_frame(h)) {
		font_destroy(&h.font)
		h^ = {}
		return false
	}
	return true
}

@(private = "file")
read_px :: proc(surface: ^sdl.Surface, x, y: i32) -> [4]u8 {
	r, g, b, a: u8
	_ = sdl.ReadSurfacePixel(surface, x, y, &r, &g, &b, &a)
	return {r, g, b, a}
}

@(private = "file")
max_luminance_in_rect :: proc(surface: ^sdl.Surface, x0, y0, x1, y1: i32) -> int {
	best := 0
	for y in y0 ..< y1 {
		for x in x0 ..< x1 {
			p := read_px(surface, x, y)
			lum := int(p[0]) + int(p[1]) + int(p[2])
			if lum > best {
				best = lum
			}
		}
	}
	return best
}

@(private = "file")
has_caret_pixel_in_band :: proc(surface: ^sdl.Surface, x_center, y0, y1: i32) -> bool {
	for x in x_center - 2 ..= x_center + 2 {
		run := 0
		for y in y0 ..< y1 {
			if read_px(surface, x, y) == ([4]u8{240, 244, 250, 255}) {
				run += 1
				if run >= 12 { return true }
			} else {
				run = 0
			}
		}
	}
	return false
}

@(test)
test_menu_rendering_two_scales :: proc(t: ^testing.T) {
	sync.mutex_lock(&sdl_test_mu)
	defer sync.mutex_unlock(&sdl_test_mu)

	viewport := dagda.Size{width = 480, height = 300}
	scales := [?]i32{1, 2}

	for scale in scales {
		out_w := i32(viewport.width) * scale
		out_h := i32(viewport.height) * scale
		surface := sdl.CreateSurface(out_w, out_h, .RGBA8888)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		renderer := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, renderer != nil) { return }
		defer sdl.DestroyRenderer(renderer)

		state: Menu_Test_App
		h: Host
		ok := menu_test_setup_host(t, &h, &state, viewport, surface, renderer)
		if !ok { return }
		defer {
			font_destroy_textures(&h.font)
			font_destroy(&h.font)
			text_edit_destroy(&h.text_edit)
			dagda.frame_destroy(&h.driver_frame)
			dagda.frame_destroy(&h.frame)
		}

		// Focus A (id=10) with caret at ab|cd (byte offset 2).
		testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 10, h.app.editable_text_targets))
		h.text_edit.session.anchor = 2
		h.text_edit.session.caret = 2

		a_el, a_found := dagda.find(h.frame, 10)
		b_el, b_found := dagda.find(h.frame, 11)
		if !testing.expect(t, a_found && b_found) { return }

		caret_x, caret_y, caret_px := text_edit_caret_pos(&h.text_edit, &h.font, h.frame, a_el.bounds, state.a_text, false)
		caret_px_x := i32(math.round(caret_x * f32(scale)))
		caret_y0 := i32(math.floor(caret_y * f32(scale)))
		caret_y1 := i32(math.ceil((caret_y + caret_px) * f32(scale)))

		b_y0 := i32(math.floor(b_el.bounds.y * f32(scale)))
		b_y1 := i32(math.ceil((b_el.bounds.y + b_el.bounds.height) * f32(scale)))

		// 1. Baseline draw: caret is visible on A at ab|cd and absent on B.
		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))
		testing.expect(t, has_caret_pixel_in_band(surface, caret_px_x, caret_y0, caret_y1), "A caret must be painted before menu opens")

		// 2. Open menu bar "File" with item 0 ("Stamp") highlighted.
		//    File dropdown sits at y=32..130, overlapping canvas element A's left edge.
		menu_open_bar(&h, 0, true)
		testing.expect_value(t, h.menu.highlighted, 0)
		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))

		popup := menu_popup_rect(&h)
		r0 := menu_popup_item_rect(&h, popup, 0) // Stamp (enabled, highlighted)
		r1 := menu_popup_item_rect(&h, popup, 1) // Locked (disabled)
		r2 := menu_popup_item_rect(&h, popup, 2) // Mark (enabled, unhighlighted)

		// Highlighted row background matches MENU_ITEM_HIGHLIGHT_BG; unhighlighted row matches MENU_POPUP_BG.
		hi_bg := read_px(surface, i32((r0.x + r0.width - 6) * f32(scale)), i32((r0.y + r0.height * 0.5) * f32(scale)))
		norm_bg := read_px(surface, i32((r2.x + r2.width - 6) * f32(scale)), i32((r2.y + r2.height * 0.5) * f32(scale)))
		testing.expect_value(t, hi_bg, [4]u8{MENU_ITEM_HIGHLIGHT_BG.r, MENU_ITEM_HIGHLIGHT_BG.g, MENU_ITEM_HIGHLIGHT_BG.b, 255})
		testing.expect_value(t, norm_bg, [4]u8{MENU_POPUP_BG.r, MENU_POPUP_BG.g, MENU_POPUP_BG.b, 255})

		// Disabled item ("Locked") text is visibly dimmer than enabled item ("Mark") text.
		dis_lum := max_luminance_in_rect(
			surface,
			i32((r1.x + 8) * f32(scale)),
			i32((r1.y + 4) * f32(scale)),
			i32((r1.x + 90) * f32(scale)),
			i32((r1.y + r1.height - 4) * f32(scale)),
		)
		en_lum := max_luminance_in_rect(
			surface,
			i32((r2.x + 8) * f32(scale)),
			i32((r2.y + 4) * f32(scale)),
			i32((r2.x + 90) * f32(scale)),
			i32((r2.y + r2.height - 4) * f32(scale)),
		)
		testing.expect(t, dis_lum > int(MENU_POPUP_BG.r) + int(MENU_POPUP_BG.g) + int(MENU_POPUP_BG.b) + 30, "disabled item text must be visible")
		testing.expect(t, en_lum > dis_lum + 80, "enabled item text must be visibly brighter than disabled item text")

		// 3. Open context menu on B anchored near bottom-right corner (460, 280):
		//    must clamp/clip inside the window, paint over the canvas, and preserve A's caret
		//    while never placing a caret on B.
		menu_open_context(&h, 1, {x = 460, y = 280}, false)
		ctx_popup := menu_popup_rect(&h)
		testing.expect(t, ctx_popup.x >= 0 && ctx_popup.y >= 0)
		testing.expect(t, ctx_popup.x + ctx_popup.width <= viewport.width)
		testing.expect(t, ctx_popup.y + ctx_popup.height <= viewport.height)

		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))
		// Popup interior paints MENU_POPUP_BG over the canvas.
		ctx_bg := read_px(surface, i32((ctx_popup.x + ctx_popup.width - 6) * f32(scale)), i32((ctx_popup.y + ctx_popup.height - 6) * f32(scale)))
		testing.expect_value(t, ctx_bg, [4]u8{MENU_POPUP_BG.r, MENU_POPUP_BG.g, MENU_POPUP_BG.b, 255})
		// A's caret is still at ab|cd (not lost or moved to B).
		testing.expect(t, has_caret_pixel_in_band(surface, caret_px_x, caret_y0, caret_y1), "A caret must remain at ab|cd while B context menu is open")
		testing.expect(t, !has_caret_pixel_in_band(surface, caret_px_x, b_y0, b_y1), "B must not acquire a caret while its context menu is open")

		// 4. Dismiss popup with Escape and verify A's caret stays at the exact same column.
		esc: sdl.Event
		esc.type = .KEY_DOWN
		esc.key.key = sdl.K_ESCAPE
		esc.key.down = true
		_, _, _ = host_dispatch_key_event(&h, &esc)
		testing.expect(t, !menu_is_open(&h.menu))
		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))
		testing.expect(t, has_caret_pixel_in_band(surface, caret_px_x, caret_y0, caret_y1), "A caret must stay at ab|cd after menu dismissal")
	}
}

@(test)
test_menu_one_popup_ime_precedence_and_driver_discovery :: proc(t: ^testing.T) {
	sync.mutex_lock(&sdl_test_mu)
	defer sync.mutex_unlock(&sdl_test_mu)

	viewport := dagda.Size{width = 480, height = 300}
	surface := sdl.CreateSurface(480, 300, .RGBA8888)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	renderer := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, renderer != nil) { return }
	defer sdl.DestroyRenderer(renderer)

	state: Menu_Test_App
	h: Host
	ok := menu_test_setup_host(t, &h, &state, viewport, surface, renderer)
	if !ok { return }
	defer {
		font_destroy_textures(&h.font)
		font_destroy(&h.font)
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}

	// Closed menu items are discoverable in host_driver_frame (with zero bounds),
	// and absent from h.frame (so they are never Tab stops).
	_, in_canvas := dagda.find(h.frame, 100)
	testing.expect(t, !in_canvas, "menu items must not be canvas/Tab elements")
	df := host_driver_frame(&h)
	stamp_el, stamp_ok := dagda.find(df^, 100)
	locked_el, locked_ok := dagda.find(df^, 101)
	testing.expect(t, stamp_ok && locked_ok)
	testing.expect_value(t, stamp_el.actions, dagda.Action_Set{.Activate})
	testing.expect_value(t, locked_el.actions, dagda.Action_Set{})
	testing.expect_value(t, stamp_el.bounds.width, f32(0))

	// One popup per window: opening File then context B replaces the open popup.
	menu_open_bar(&h, 0, true)
	testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.Menu_Bar)
	menu_open_context(&h, 1, {x = 120, y = 180}, false)
	testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.Context)
	testing.expect_value(t, h.menu.context_id, dagda.Object_Id(11))
	_ = menu_close(&h)

	// During live IME composition, F10, Alt+V, and Shift+F10 must NOT open menus.
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 10, h.app.editable_text_targets))
	h.text_edit.session.composing = true
	for shortcut in ([?]struct{ key: sdl.Keycode, mod: sdl.Keymod }{
		{sdl.K_F10, {}},
		{sdl.K_F10, sdl.KMOD_LSHIFT},
		{sdl.K_V, sdl.KMOD_LALT},
	}) {
		ev: sdl.Event
		ev.type = .KEY_DOWN
		ev.key.key = shortcut.key
		ev.key.mod = shortcut.mod
		ev.key.down = true
		consumed, _ := menu_handle_key_event(&h, &ev)
		testing.expect(t, !consumed, "menu shortcut must yield to active IME composition")
		testing.expect(t, !menu_is_open(&h.menu))
	}
	h.text_edit.session.composing = false

	// Shift+F10 targets focused row A even when mouse pointer is hovered over row B.
	b_el, _ := dagda.find(h.frame, 11)
	move_ev: sdl.Event
	move_ev.type = .MOUSE_MOTION
	move_ev.motion.x = b_el.bounds.x + 20
	move_ev.motion.y = b_el.bounds.y + 20
	_ = host_dispatch_mouse_event(&h, &move_ev)

	sf10: sdl.Event
	sf10.type = .KEY_DOWN
	sf10.key.key = sdl.K_F10
	sf10.key.mod = sdl.KMOD_LSHIFT
	sf10.key.down = true
	_, _, _ = host_dispatch_key_event(&h, &sf10)
	testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.Context)
	testing.expect_value(t, h.menu.context_id, dagda.Object_Id(10))
}

@(private = "file")
Menu_Comp_App :: struct {
	base:         Menu_Test_App,
	a_buf:        [64]u8,
	commits:      int,
	comp_starts:  int,
	comp_ends:    int,
	end_after_cm: bool,
	observed_host: ^Host,
	commit_with_snapshot: bool,
	refuse: bool,
	proposals: int,
}

@(private = "file")
menu_comp_commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	app := (^Menu_Comp_App)(user_data)
	app.proposals += 1
	if h := app.observed_host; h != nil {
		app.commit_with_snapshot = host_active_composition(h).active &&
			h.text_edit.has_composition_snapshot && h.text_edit.composition_snapshot == app.base.a_text
	}
	if app.refuse || id != 10 || len(new_text) > len(app.a_buf) {
		return false
	}
	app.base.a_text = string(app.a_buf[:copy(app.a_buf[:], new_text)])
	app.commits += 1
	return true
}

@(private = "file")
menu_comp_observe :: proc(user_data: rawptr, field_id: dagda.Object_Id, composing: bool) {
	app := (^Menu_Comp_App)(user_data)
	if field_id != 10 {
		return
	}
	if composing {
		app.comp_starts += 1
	} else {
		app.comp_ends += 1
		if app.commits > 0 {
			app.end_after_cm = true
		}
	}
}

@(private = "file")
menu_comp_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	app := (^Menu_Comp_App)(user_data)
	return menu_test_canvas(&app.base)
}

@(private = "file")
make_text_editing_ev :: proc(text: cstring) -> sdl.Event {
	ev: sdl.Event
	ev.type = .TEXT_EDITING
	ev.edit.text = text
	ev.edit.start = 0
	ev.edit.length = 1
	return ev
}

@(private = "file")
make_text_input_ev :: proc(text: cstring) -> sdl.Event {
	ev: sdl.Event
	ev.type = .TEXT_INPUT
	ev.text.text = text
	return ev
}

@(test)
test_menu_open_over_composition_both_orderings :: proc(t: ^testing.T) {
	sync.mutex_lock(&sdl_test_mu)
	defer sync.mutex_unlock(&sdl_test_mu)

	viewport := dagda.Size{width = 480, height = 300}
	surface := sdl.CreateSurface(480, 300, .RGBA8888)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	renderer := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, renderer != nil) { return }
	defer sdl.DestroyRenderer(renderer)

	setup_comp_host :: proc(t: ^testing.T, h: ^Host, state: ^Menu_Comp_App, viewport: dagda.Size, surface: ^sdl.Surface, renderer: ^sdl.Renderer) -> (ok: bool) {
		state^ = {}
		ok = menu_test_setup_host(t, h, &state.base, viewport, surface, renderer)
		if !ok {
			h^ = {}
			return false
		}
		state.base.a_text = string(state.a_buf[:copy(state.a_buf[:], "abcd")])
		h.app.user_data = state
		h.app.canvas = menu_comp_canvas
		h.app.text_edit = {enabled = true, on_commit = menu_comp_commit}
		h.app.on_composition = menu_comp_observe
		if !testing.expect(t, host_rebuild_frame(h)) {
			h^ = {}
			return false
		}
		// Focus A (id=10), select "cd" (bytes 2..4), start composition "하".
		testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 10, h.app.editable_text_targets))
		h.text_edit.session.anchor = 2
		h.text_edit.session.caret = 4
		pre_ev := make_text_editing_ev("하")
		testing.expect(t, host_dispatch_text_event(h, &pre_ev))
		testing.expect_value(t, state.comp_starts, 1)
		testing.expect_value(t, state.comp_ends, 0)
		testing.expect_value(t, state.commits, 0)
		// Open B's context menu over active composition on A.
		menu_open_context(h, 1, {x = 120, y = 180}, false)
		testing.expect(t, menu_is_open(&h.menu))
		return true
	}

	teardown_host :: proc(h: ^Host) {
		font_destroy_textures(&h.font)
		font_destroy(&h.font)
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}

	esc_ev: sdl.Event
	esc_ev.type = .KEY_DOWN
	esc_ev.key.key = sdl.K_ESCAPE
	esc_ev.key.down = true

	// Ordering 1: Escape closes popup first; active composition survives and finishes once with "한", then "|".
	{
		state: Menu_Comp_App
		h: Host
		ok := setup_comp_host(t, &h, &state, viewport, surface, renderer)
		if !ok { return }
		defer teardown_host(&h)

		_, _, _ = host_dispatch_key_event(&h, &esc_ev)
		testing.expect(t, !menu_is_open(&h.menu))
		testing.expect_value(t, state.comp_starts, 1)
		testing.expect_value(t, state.comp_ends, 0)
		testing.expect_value(t, state.commits, 0)

		fin_ev := make_text_input_ev("한")
		testing.expect(t, host_dispatch_text_event(&h, &fin_ev))
		testing.expect_value(t, state.base.a_text, "ab한")
		testing.expect_value(t, state.commits, 1)
		testing.expect_value(t, state.comp_ends, 1)
		testing.expect(t, state.end_after_cm)

		mark_ev := make_text_input_ev("|")
		testing.expect(t, host_dispatch_text_event(&h, &mark_ev))
		testing.expect_value(t, state.base.a_text, "ab한|")
	}

	// Ordering 2: IME final "한" arrives while popup is still open -> commits "ab한" once,
	// ends composition once, suppresses subsequent ordinary typing while popup stays open,
	// then Escape + "|" produces "ab한|".
	{
		state: Menu_Comp_App
		h: Host
		ok := setup_comp_host(t, &h, &state, viewport, surface, renderer)
		if !ok { return }
		defer teardown_host(&h)

		fin_ev := make_text_input_ev("한")
		testing.expect(t, host_dispatch_text_event(&h, &fin_ev))
		testing.expect_value(t, state.base.a_text, "ab한")
		testing.expect_value(t, state.commits, 1)
		testing.expect_value(t, state.comp_ends, 1)
		testing.expect(t, state.end_after_cm)
		testing.expect(t, menu_is_open(&h.menu), "IME final must not unexpectedly destroy popup state before dismissal")

		// Composition is now over; ordinary typing while popup is open must be suppressed.
		noise_ev := make_text_input_ev("Z")
		testing.expect(t, host_dispatch_text_event(&h, &noise_ev))
		testing.expect_value(t, state.base.a_text, "ab한")
		testing.expect_value(t, state.commits, 1)

		_, _, _ = host_dispatch_key_event(&h, &esc_ev)
		testing.expect(t, !menu_is_open(&h.menu))

		mark_ev := make_text_input_ev("|")
		testing.expect(t, host_dispatch_text_event(&h, &mark_ev))
		testing.expect_value(t, state.base.a_text, "ab한|")
	}

	// Ordering 3: IME cancellation (empty TEXT_EDITING) arrives while popup is open ->
	// ends composition once with zero writer commits, suppresses ordinary typing while open,
	// then Escape + "|" replaces preserved selection "cd" -> "ab|".
	{
		state: Menu_Comp_App
		h: Host
		ok := setup_comp_host(t, &h, &state, viewport, surface, renderer)
		if !ok { return }
		defer teardown_host(&h)

		cancel_ev := make_text_editing_ev("")
		testing.expect(t, host_dispatch_text_event(&h, &cancel_ev))
		testing.expect_value(t, state.base.a_text, "abcd")
		testing.expect_value(t, state.commits, 0)
		testing.expect_value(t, state.comp_ends, 1)

		noise_ev := make_text_input_ev("Z")
		testing.expect(t, host_dispatch_text_event(&h, &noise_ev))
		testing.expect_value(t, state.commits, 0)

		_, _, _ = host_dispatch_key_event(&h, &esc_ev)
		testing.expect(t, !menu_is_open(&h.menu))

		mark_ev := make_text_input_ev("|")
		testing.expect(t, host_dispatch_text_event(&h, &mark_ev))
		testing.expect_value(t, state.base.a_text, "ab|")
	}

	// Replay the native Cocoa Return sequence using SDL's event queue.
	// With the popup open, clearing first would also suppress the final.
	if !testing.expect(t, sdl.InitSubSystem({.EVENTS})) { return }
	defer sdl.QuitSubSystem({.EVENTS})
	cases := [?]struct{popup, refuse: bool}{{false, false}, {true, false}, {true, true}}
	for c in cases {
		state: Menu_Comp_App
		h: Host
		ok := setup_comp_host(t, &h, &state, viewport, surface, renderer)
		if !ok { return }
		defer teardown_host(&h)
		state.observed_host = &h
		state.refuse = c.refuse
		if !c.popup {
			_, _, _ = host_dispatch_key_event(&h, &esc_ev)
		}
		clear := make_text_editing_ev("")
		final := make_text_input_ev("かっこ")
		clear.edit.windowID, final.text.windowID = 1, 1
		testing.expect(t, sdl.PushEvent(&final))
		next: sdl.Event
		dispatched, has_next := host_dispatch_queued_text_event(&h, &clear, "cocoa", &next)
		testing.expect(t, dispatched && !has_next)
		testing.expect_value(t, state.proposals, 1)
		testing.expect(t, state.commit_with_snapshot)
		testing.expect_value(t, state.comp_ends, 1)
		testing.expect_value(t, state.end_after_cm, !c.refuse)
		testing.expect_value(t, state.commits, c.refuse ? 0 : 1)
		testing.expect_value(t, state.base.a_text, c.refuse ? "abcd" : "abかっこ")
		testing.expect(t, !h.text_edit.has_composition_snapshot)
		if !c.popup {
			marker := make_text_input_ev("|")
			testing.expect(t, host_dispatch_text_event(&h, &marker))
			testing.expect_value(t, state.base.a_text, "abかっこ|")
		}
	}

	// A clear alone ends the session in the same dispatch. Neither a focus
	// change nor another window's text may be consumed as part of a commit.
	for kind in ([3]sdl.EventType{.FIRST, .WINDOW_FOCUS_LOST, .TEXT_INPUT}) {
		state: Menu_Comp_App
		h: Host
		ok := setup_comp_host(t, &h, &state, viewport, surface, renderer)
		if !ok { return }
		defer teardown_host(&h)
		clear := make_text_editing_ev("")
		clear.edit.windowID = 1
		if kind != .FIRST {
			unrelated := make_text_input_ev("X")
			unrelated.text.windowID = 2
			unrelated.type = kind
			testing.expect(t, sdl.PushEvent(&unrelated))
		}
		next: sdl.Event
		dispatched, has_next := host_dispatch_queued_text_event(&h, &clear, "cocoa", &next)
		testing.expect(t, dispatched)
		testing.expect_value(t, has_next, kind != .FIRST)
		testing.expect_value(t, next.type, kind)
		testing.expect_value(t, state.comp_ends, 1)
		testing.expect_value(t, state.proposals, 0)
		testing.expect_value(t, state.base.a_text, "abcd")
	}

}

@(test)
test_windows_ime_accept_and_ordinary_input :: proc(t: ^testing.T) {
	sync.mutex_lock(&sdl_test_mu)
	defer sync.mutex_unlock(&sdl_test_mu)
	if !testing.expect(t, sdl.InitSubSystem({.EVENTS})) { return }
	defer sdl.QuitSubSystem({.EVENTS})

	state: Menu_Comp_App
	state.base.a_text = "Alpha Title"
	targets := [?]dagda.Object_Id{10}
	h: Host
	h.viewport = {width = 480, height = 300}
	h.app = {
		user_data = &state, canvas = menu_comp_canvas, editable_text_targets = targets[:],
		text_edit = {enabled = true, on_commit = menu_comp_commit}, on_composition = menu_comp_observe,
	}
	state.observed_host = &h
	defer {
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.frame)
		dagda.frame_destroy(&h.driver_frame)
	}
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	if !testing.expect(t, text_edit_focus_id(&h.text_edit, nil, nil, h.frame, h.app.text_edit, 10, targets[:])) { return }
	h.text_edit.session.anchor, h.text_edit.session.caret = len("Alpha "), len("Alpha Title")

	next: sdl.Event
	for marked in ([?]cstring{"に", "にほ", "日本"}) {
		edit := make_text_editing_ev(marked)
		edit.edit.windowID = 1
		ok, pending := host_dispatch_queued_text_event(&h, &edit, "windows", &next)
		testing.expect(t, ok && !pending)
	}
	testing.expect_value(t, state.comp_starts, 1)
	testing.expect_value(t, state.comp_ends, 0)
	testing.expect_value(t, state.proposals, 0)
	testing.expect_value(t, state.base.a_text, "Alpha Title")

	// Microsoft IME clears its marked text immediately before the whole candidate.
	clear := make_text_editing_ev("")
	final := make_text_input_ev("日本")
	clear.edit.windowID, final.text.windowID = 1, 1
	testing.expect(t, sdl.PushEvent(&final))
	ok, pending := host_dispatch_queued_text_event(&h, &clear, "windows", &next)
	testing.expect(t, ok && !pending)
	testing.expect_value(t, state.proposals, 1)
	testing.expect_value(t, state.commits, 1)
	testing.expect_value(t, state.base.a_text, "Alpha 日本")
	testing.expect(t, state.commit_with_snapshot && state.end_after_cm)
	testing.expect_value(t, state.comp_ends, 1)

	// Two adjacent ordinary text inputs must reach the writer separately.
	first := make_text_input_ev("a")
	second := make_text_input_ev("b")
	testing.expect(t, sdl.PushEvent(&second))
	ok, pending = host_dispatch_queued_text_event(&h, &first, "windows", &next)
	testing.expect(t, ok && !pending)
	testing.expect_value(t, state.base.a_text, "Alpha 日本a")
	testing.expect_value(t, state.proposals, 2)
	if !testing.expect(t, sdl.PeepEvents(&second, 1, .GETEVENT, .FIRST, .LAST) == 1) { return }
	ok, pending = host_dispatch_queued_text_event(&h, &second, "windows", &next)
	testing.expect(t, ok && !pending)
	testing.expect_value(t, state.base.a_text, "Alpha 日本ab")
	testing.expect_value(t, state.proposals, 3)
	testing.expect_value(t, state.commits, 3)
	testing.expect_value(t, state.comp_ends, 1)
}

@(private = "file")
menu_960_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	app := (^Menu_Test_App)(user_data)
	app.elements = {
		{info = {id = 10, role = "slide.a"}, kind = .Label, text = app.a_text, bounds = {x = 80, y = 120, width = 800, height = 60}},
		{info = {id = 11, role = "slide.b"}, kind = .Label, text = app.b_text, bounds = {x = 80, y = 220, width = 800, height = 60}},
	}
	return {size = {width = 960, height = 540}, elements = app.elements[:]}
}

@(test)
test_menu_driver_hit_test_letterbox_1200x540 :: proc(t: ^testing.T) {
	sync.mutex_lock(&sdl_test_mu)
	defer sync.mutex_unlock(&sdl_test_mu)

	// 960x540 canvas fitted in a 1200x540 window leaves a 120px left letterbox [0, 120).
	viewport := dagda.Size{width = 1200, height = 540}
	surface := sdl.CreateSurface(1200, 540, .RGBA8888)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	renderer := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, renderer != nil) { return }
	defer sdl.DestroyRenderer(renderer)

	state: Menu_Test_App
	h: Host
	ok := menu_test_setup_host(t, &h, &state, viewport, surface, renderer)
	if !ok { return }
	defer {
		font_destroy_textures(&h.font)
		font_destroy(&h.font)
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	h.app.canvas = menu_960_canvas
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	testing.expect(t, h.frame.has_canvas && h.frame.transform.offset.x == 120)

	// Open File menu: Stamp (id=100) sits at x=[10, 186), y=[36, 66), crossing into the left letterbox.
	menu_open_bar(&h, 0, false)
	df := host_driver_frame(&h)
	stamp_el, stamp_found := dagda.find(df^, 100)
	if !testing.expect(t, stamp_found) { return }
	testing.expect(t, stamp_el.bounds.x < 120 && stamp_el.bounds.width > 0 && stamp_el.bounds.height > 0)

	// Query a point strictly inside both Stamp and the left letterbox (x < 120).
	px := stamp_el.bounds.x + 12
	py := stamp_el.bounds.y + stamp_el.bounds.height * 0.5
	testing.expect(t, px < h.frame.transform.offset.x, "test point must lie in the left letterbox")
	req := fmt.tprintf(`{{"op":"hit-test","x":%g,"y":%g}}`, px, py)

	open_reply, _ := driver.dispatch(df^, nil, nil, req)
	defer delete(open_reply)
	testing.expect_value(t, open_reply, `{"ok":true,"id":100}`)

	// A letterbox point outside the popup still misses.
	miss_reply, _ := driver.dispatch(df^, nil, nil, `{"op":"hit-test","x":40,"y":300}`)
	defer delete(miss_reply)
	testing.expect_value(t, miss_reply, `{"ok":true,"id":null}`)

	// After dismissal, the exact same letterbox point returns null.
	_ = menu_close(&h)
	closed_reply, _ := driver.dispatch(host_driver_frame(&h)^, nil, nil, req)
	defer delete(closed_reply)
	testing.expect_value(t, closed_reply, `{"ok":true,"id":null}`)
}

@(private = "file")
has_context_outline_pixel :: proc(surface: ^sdl.Surface, x0, x1, y_center: i32) -> bool {
	for y in y_center - 2 ..= y_center + 2 {
		for x in x0 ..< x1 {
			p := read_px(surface, x, y)
			if p == {MENU_CONTEXT_OUTLINE.r, MENU_CONTEXT_OUTLINE.g, MENU_CONTEXT_OUTLINE.b, 255} {
				return true
			}
		}
	}
	return false
}

@(private = "file")
Outline_Test_App :: struct {
	base:      Menu_Test_App,
	b_y:       f32,
	include_b: bool,
}

@(private = "file")
outline_test_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	app := (^Outline_Test_App)(user_data)
	app.base.elements[0] = {info = {id = 10, role = "slide.a"}, kind = .Label, text = app.base.a_text, bounds = {x = 40, y = 60, width = 380, height = 56}}
	if app.include_b {
		app.base.elements[1] = {info = {id = 11, role = "slide.b"}, kind = .Label, text = app.base.b_text, bounds = {x = 40, y = app.b_y, width = 380, height = 56}}
		return {size = {width = 480, height = 300}, elements = app.base.elements[:2]}
	}
	return {size = {width = 480, height = 300}, elements = app.base.elements[:1]}
}

@(test)
test_menu_context_outline_two_scales :: proc(t: ^testing.T) {
	sync.mutex_lock(&sdl_test_mu)
	defer sync.mutex_unlock(&sdl_test_mu)

	viewport := dagda.Size{width = 480, height = 300}
	scales := [?]i32{1, 2}

	for scale in scales {
		out_w := i32(viewport.width) * scale
		out_h := i32(viewport.height) * scale
		surface := sdl.CreateSurface(out_w, out_h, .RGBA8888)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		renderer := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, renderer != nil) { return }
		defer sdl.DestroyRenderer(renderer)

		state := Outline_Test_App{b_y = 160, include_b = true}
		h: Host
		ok := menu_test_setup_host(t, &h, &state.base, viewport, surface, renderer)
		if !ok { return }
		defer {
			font_destroy_textures(&h.font)
			font_destroy(&h.font)
			text_edit_destroy(&h.text_edit)
			dagda.frame_destroy(&h.driver_frame)
			dagda.frame_destroy(&h.frame)
		}
		h.app.user_data = &state
		h.app.canvas = outline_test_canvas
		if !testing.expect(t, host_rebuild_frame(&h)) { return }

		// Caret at ab|cd on A.
		testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 10, h.app.editable_text_targets))
		h.text_edit.session.anchor = 2
		h.text_edit.session.caret = 2

		a_el, _ := dagda.find(h.frame, 10)
		b_el, _ := dagda.find(h.frame, 11)
		caret_x, caret_y, caret_px := text_edit_caret_pos(&h.text_edit, &h.font, h.frame, a_el.bounds, state.base.a_text, false)
		caret_px_x := i32(math.round(caret_x * f32(scale)))
		caret_y0 := i32(math.floor(caret_y * f32(scale)))
		caret_y1 := i32(math.ceil((caret_y + caret_px) * f32(scale)))

		// Probe the left segment of B's top border (away from the popup placed on the right).
		probe_x0 := i32(50 * scale)
		probe_x1 := i32(120 * scale)
		old_b_top_y := i32((b_el.bounds.y - 2) * f32(scale))

		// 1. Before opening B's context menu: no context outline on B.
		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))
		testing.expect(t, !has_context_outline_pixel(surface, probe_x0, probe_x1, old_b_top_y), "B must not be outlined before context menu opens")
		testing.expect(t, has_caret_pixel_in_band(surface, caret_px_x, caret_y0, caret_y1))

		// 2. Secondary-click B (on its right side so popup does not cover the left outline probe):
		//    B is outlined, A keeps its ab|cd caret.
		rc_ev: sdl.Event
		rc_ev.type = .MOUSE_BUTTON_DOWN
		rc_ev.button.button = sdl.BUTTON_RIGHT
		rc_ev.button.down = true
		rc_ev.button.x = b_el.bounds.x + 240
		rc_ev.button.y = b_el.bounds.y + 20
		testing.expect(t, host_dispatch_mouse_event(&h, &rc_ev))
		testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.Context)
		testing.expect_value(t, h.menu.context_id, dagda.Object_Id(11))

		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))
		testing.expect(t, has_context_outline_pixel(surface, probe_x0, probe_x1, old_b_top_y), "B must show context outline while its popup is open")
		testing.expect(t, has_caret_pixel_in_band(surface, caret_px_x, caret_y0, caret_y1), "A caret must remain intact while B is outlined")

		// 3. Rebuild moves B downward (y: 160 -> 200): outline follows B's current bounds.
		state.b_y = 200
		testing.expect(t, host_rebuild_frame(&h))
		new_b_top_y := i32((200 - 2) * scale)
		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))
		testing.expect(t, !has_context_outline_pixel(surface, probe_x0, probe_x1, old_b_top_y), "outline must clear from B's previous bounds after rebuild")
		testing.expect(t, has_context_outline_pixel(surface, probe_x0, probe_x1, new_b_top_y), "outline must follow B's current bounds after rebuild")

		// 4. Switching target to A clears B's outline and outlines A.
		menu_open_context(&h, 0, {x = 280, y = 80}, false)
		a_top_y := i32((a_el.bounds.y - 2) * f32(scale))
		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))
		testing.expect(t, !has_context_outline_pixel(surface, probe_x0, probe_x1, new_b_top_y), "switching target must clear B's outline")
		testing.expect(t, has_context_outline_pixel(surface, probe_x0, probe_x1, a_top_y), "new target A must be outlined")

		// 5. Closing popup clears the outline.
		_ = menu_close(&h)
		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))
		testing.expect(t, !has_context_outline_pixel(surface, probe_x0, probe_x1, a_top_y), "closing popup must clear outline")

		// 6. Reopen on B, then drop B from canvas on rebuild: popup closes and outline clears.
		menu_open_context(&h, 1, {x = 280, y = 210}, false)
		state.include_b = false
		testing.expect(t, host_rebuild_frame(&h))
		testing.expect(t, !menu_is_open(&h.menu), "losing target row on rebuild must close context popup")
		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))
		testing.expect(t, !has_context_outline_pixel(surface, probe_x0, probe_x1, new_b_top_y), "losing target row must clear outline")
	}
}

@(private = "file")
Rebuild_Menu_App :: struct {
	base:      Menu_Test_App,
	include_b: bool,
	activations: int,
	last_id:     dagda.Object_Id,
}

@(private = "file")
rebuild_menu_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	app := (^Rebuild_Menu_App)(user_data)
	app.base.elements[0] = {info = {id = 10, role = "slide.a"}, kind = .Label, text = app.base.a_text, bounds = {x = 40, y = 60, width = 380, height = 56}}
	if app.include_b {
		app.base.elements[1] = {info = {id = 11, role = "slide.b"}, kind = .Label, text = app.base.b_text, bounds = {x = 40, y = 160, width = 380, height = 56}}
		return {size = {width = 480, height = 300}, elements = app.base.elements[:2]}
	}
	return {size = {width = 480, height = 300}, elements = app.base.elements[:1]}
}

@(private = "file")
rebuild_menu_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	app := (^Rebuild_Menu_App)(user_data)
	if action != .Activate {
		return false
	}
	app.activations += 1
	app.last_id = id
	return true
}

@(test)
test_menu_rebuild_reconciles_ids_while_open :: proc(t: ^testing.T) {
	sync.mutex_lock(&sdl_test_mu)
	defer sync.mutex_unlock(&sdl_test_mu)

	viewport := dagda.Size{width = 480, height = 300}
	surface := sdl.CreateSurface(480, 300, .RGBA8888)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	renderer := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, renderer != nil) { return }
	defer sdl.DestroyRenderer(renderer)

	state := Rebuild_Menu_App{include_b = true}
	h: Host
	ok := menu_test_setup_host(t, &h, &state.base, viewport, surface, renderer)
	if !ok { return }
	defer {
		font_destroy_textures(&h.font)
		font_destroy(&h.font)
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	h.app.user_data = &state
	h.app.canvas = rebuild_menu_canvas
	h.app.handle = rebuild_menu_handle
	if !testing.expect(t, host_rebuild_frame(&h)) { return }

	enter_ev: sdl.Event
	enter_ev.type = .KEY_DOWN
	enter_ev.key.key = sdl.K_RETURN
	enter_ev.key.down = true

	// Open B's context menu (target_id=11 at contexts[1]) with first enabled item highlighted (id=203 at b_ctx_it[1]).
	menu_open_context(&h, 1, {x = 120, y = 180}, true)
	testing.expect_value(t, h.menu.context_index, 1)
	testing.expect_value(t, h.menu.highlighted, 1)
	testing.expect_value(t, h.menu.highlighted_id, dagda.Object_Id(203))

	// 1. Move target_id=11 from contexts[1] to contexts[0] AND move item 203 from index 1 to index 0.
	state.base.contexts[0], state.base.contexts[1] = state.base.contexts[1], state.base.contexts[0]
	state.base.b_ctx_it[0], state.base.b_ctx_it[1] = state.base.b_ctx_it[1], state.base.b_ctx_it[0]
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.Context)
	testing.expect_value(t, h.menu.context_index, 0)
	testing.expect_value(t, h.menu.highlighted, 0)
	testing.expect_value(t, h.menu.highlighted_id, dagda.Object_Id(203))

	// 2. Replace item 203 at the same index (0) with a different enabled ID (299):
	//    highlight must clear so Enter does nothing and popup stays open.
	state.base.b_ctx_it[0].info.id = 299
	state.base.b_ctx_it[0].text = "Replaced B"
	state.base.b_ctx_it[0].enabled = true
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.Context)
	testing.expect_value(t, h.menu.highlighted, -1)
	testing.expect(t, !h.menu.has_highlighted)
	_, _, _ = host_dispatch_key_event(&h, &enter_ev)
	testing.expect_value(t, state.activations, 0)
	testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.Context)

	// 3. Highlight 299, then disable it on rebuild: highlight clears and Enter does nothing.
	menu_set_highlight(&h, state.base.b_ctx_it[:], 0)
	testing.expect_value(t, h.menu.highlighted_id, dagda.Object_Id(299))
	state.base.b_ctx_it[0].enabled = false
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, h.menu.highlighted, -1)
	_, _, _ = host_dispatch_key_event(&h, &enter_ev)
	testing.expect_value(t, state.activations, 0)
	testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.Context)

	// 4. Context-menu binding for target 11 disappears (target_id updated to 999): popup closes.
	state.base.contexts[0].target_id = 999
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.None)

	// 5. Restore binding for 11, reopen, then remove row 11 from canvas: popup closes.
	state.base.contexts[0].target_id = 11
	state.base.b_ctx_it[0].enabled = true
	testing.expect(t, host_rebuild_frame(&h))
	menu_open_context(&h, 0, {x = 120, y = 180}, true)
	testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.Context)
	state.include_b = false
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.None)
}

@(private = "file")
Title_Collision_App :: struct {
	base:         Menu_Test_App,
	extra_active: bool,
	extra_id:     dagda.Object_Id,
	elements:     [3]dagda.Canvas_Element,
}

@(private = "file")
title_collision_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	app := (^Title_Collision_App)(user_data)
	app.elements[0] = {info = {id = 10, role = "slide.a"}, kind = .Label, text = app.base.a_text, bounds = {x = 40, y = 60, width = 380, height = 56}}
	app.elements[1] = {info = {id = 11, role = "slide.b"}, kind = .Label, text = app.base.b_text, bounds = {x = 40, y = 160, width = 380, height = 56}}
	if app.extra_active {
		app.elements[2] = {info = {id = app.extra_id, role = "app.high"}, kind = .Button, text = "High", bounds = {x = 40, y = 230, width = 120, height = 40}}
		return {size = {width = 480, height = 300}, elements = app.elements[:3]}
	}
	return {size = {width = 480, height = 300}, elements = app.elements[:2]}
}

@(test)
test_menu_title_generated_id_collision_on_rebuild :: proc(t: ^testing.T) {
	sync.mutex_lock(&sdl_test_mu)
	defer sync.mutex_unlock(&sdl_test_mu)

	viewport := dagda.Size{width = 480, height = 300}
	surface := sdl.CreateSurface(480, 300, .RGBA8888)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	renderer := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, renderer != nil) { return }
	defer sdl.DestroyRenderer(renderer)

	state: Title_Collision_App
	h: Host
	ok := menu_test_setup_host(t, &h, &state.base, viewport, surface, renderer)
	if !ok { return }
	defer {
		font_destroy_textures(&h.font)
		font_destroy(&h.font)
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	h.app.user_data = &state
	h.app.canvas = title_collision_canvas
	if !testing.expect(t, host_rebuild_frame(&h)) { return }

	find_title :: proc(frame: dagda.Frame, text: string) -> (dagda.Resolved_Element, int) {
		found: dagda.Resolved_Element
		count := 0
		for el in frame.elements {
			if el.info.role == "menu.title" && el.text == text {
				found = el
				count += 1
			}
		}
		return found, count
	}

	orig_file, orig_count := find_title(host_driver_frame(&h)^, "File")
	testing.expect_value(t, orig_count, 1)
	testing.expect(t, orig_file.bounds.width > 0 && orig_file.bounds.height > 0)

	// Introduce a high-valued app element using the exact previously generated title ID.
	state.extra_active = true
	state.extra_id = orig_file.info.id
	testing.expect(t, host_rebuild_frame(&h))

	df := host_driver_frame(&h)^
	// App element owns orig_file.info.id cleanly.
	high_el, high_found := dagda.find(df, orig_file.info.id)
	testing.expect(t, high_found)
	testing.expect_value(t, high_el.info.role, "app.high")

	// "File" title is rediscovered by role "menu.title" + text with a new non-colliding ID.
	new_file, new_count := find_title(df, "File")
	testing.expect_value(t, new_count, 1)
	testing.expect(t, new_file.info.id != orig_file.info.id, "generated title ID must step past colliding app ID")
	testing.expect(t, new_file.bounds.width > 0 && new_file.bounds.height > 0)

	// Every ID in the driver frame is unique.
	for a, i in df.elements {
		for b in df.elements[i + 1:] {
			testing.expect(t, a.info.id != b.info.id, "driver frame must have no duplicate IDs")
		}
	}
}

@(test)
test_menu_bar_hover_switching :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	state: Menu_Comp_App
	h: Host
	ok := menu_test_setup_host(t, &h, &state.base, {480, 300}, nil, nil)
	if !ok { return }
	defer {
		font_destroy(&h.font)
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	move :: proc(h: ^Host, x, y: f32) -> bool {
		ev: sdl.Event
		ev.type = .MOUSE_MOTION
		ev.motion.x, ev.motion.y = x, y
		return host_dispatch_mouse_event(h, &ev)
	}
	view := menu_bar_title_rect(&h, 1)
	x, y := view.x + view.width / 2, view.y + view.height / 2
	before := state.base.builds
	testing.expect(t, move(&h, x, y))
	testing.expect(t, !menu_is_open(&h.menu))
	testing.expect_value(t, state.base.builds, before)

	// Switch with a real preedit over the selected "cd" in field A.
	h.app.user_data = &state
	h.app.canvas = menu_comp_canvas
	h.app.text_edit.on_commit = menu_comp_commit
	h.app.on_composition = menu_comp_observe
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, 10, h.app.editable_text_targets))
	h.text_edit.session.anchor, h.text_edit.session.caret = 2, 4
	preedit := make_text_editing_ev("하")
	testing.expect(t, host_dispatch_text_event(&h, &preedit))
	menu_open_bar(&h, 0, true)
	before = state.base.builds
	testing.expect(t, move(&h, x, y))
	testing.expect_value(t, h.menu.menu_index, 1)
	testing.expect_value(t, h.menu.highlighted, -1)
	testing.expect_value(t, state.base.builds, before + 1)
	testing.expect(t, move(&h, x, y))     // same title
	testing.expect(t, move(&h, 478, y))   // empty bar
	testing.expect(t, move(&h, 478, 280)) // canvas
	testing.expect_value(t, h.menu.menu_index, 1)
	testing.expect_value(t, state.base.builds, before + 1)

	escape: sdl.Event
	escape.type, escape.key.key = .KEY_DOWN, sdl.K_ESCAPE
	_, _, _ = host_dispatch_key_event(&h, &escape)
	testing.expect(t, !menu_is_open(&h.menu))
	testing.expect_value(t, state.comp_starts, 1)
	testing.expect_value(t, state.comp_ends, 0)
	testing.expect_value(t, state.commits, 0)
	final := make_text_input_ev("한")
	testing.expect(t, host_dispatch_text_event(&h, &final))
	testing.expect_value(t, state.base.a_text, "ab한")
	testing.expect_value(t, state.commits, 1)
	testing.expect_value(t, state.comp_ends, 1)
	testing.expect(t, state.end_after_cm)

	menu_open_context(&h, 1, {120, 180}, false)
	before = state.base.builds
	testing.expect(t, move(&h, x, y))
	testing.expect_value(t, h.menu.kind, Menu_Popup_Kind.Context)
	testing.expect_value(t, h.menu.context_id, dagda.Object_Id(11))
	testing.expect_value(t, state.base.builds, before)

	menu_open_bar(&h, 0, false)
	hidden := true
	h.app.menus_hidden = &hidden
	testing.expect(t, move(&h, x, y))
	testing.expect_value(t, h.menu.menu_index, 0)
	testing.expect_value(t, state.base.builds, before)
}
