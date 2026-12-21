#+test
package sdlhost

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

@(private = "file")
tray_make_solid_icon :: proc(w, h: int, col: dagda.Color, allocator := context.allocator) -> []u8 {
	buf := make([]u8, 4 * w * h, allocator)
	for i := 0; i < w * h; i += 1 {
		buf[4 * i + 0] = col.r
		buf[4 * i + 1] = col.g
		buf[4 * i + 2] = col.b
		buf[4 * i + 3] = col.a
	}
	return buf
}

// Unread badge compositing paints the badge color in the top-right corner of
// the base icon; alternate unread_icon replaces the icon directly; when no base
// icon is set and unread is true, a 16x16 badge surface is synthesized.
@(test)
test_tray_unread_badge_and_alternate_icon :: proc(t: ^testing.T) {
	base_px := tray_make_solid_icon(24, 24, {40, 80, 140, 255})
	defer delete(base_px)
	alt_px := tray_make_solid_icon(24, 24, {20, 190, 90, 255})
	defer delete(alt_px)

	cfg := Tray_Config{
		enabled = true,
		icon    = {id = 1, format = .RGBA, width = 24, height = 24, bytes = base_px},
		unread  = false,
	}

	// 1. Read state uses base icon unchanged.
	px1, w1, h1, k1 := tray_build_icon_pixels(&cfg)
	defer delete(px1)
	testing.expect_value(t, k1, Tray_Icon_Source_Kind.Icon)
	testing.expect_value(t, w1, 24)
	testing.expect_value(t, h1, 24)
	testing.expect_value(t, px1[0], u8(40))
	testing.expect_value(t, px1[1], u8(80))
	testing.expect_value(t, px1[2], u8(140))

	// 2. Unread state without unread_icon composites badge dot in top-right.
	cfg.unread = true
	px2, w2, h2, k2 := tray_build_icon_pixels(&cfg)
	defer delete(px2)
	testing.expect_value(t, k2, Tray_Icon_Source_Kind.Badge)
	testing.expect_value(t, w2, 24)
	testing.expect_value(t, h2, 24)
	// Bottom-left pixel stays base blue.
	bl := ((23 * 24) + 0) * 4
	testing.expect_value(t, px2[bl + 0], u8(40))
	testing.expect_value(t, px2[bl + 1], u8(80))
	testing.expect_value(t, px2[bl + 2], u8(140))
	// Top-right badge center pixel is painted with default red badge color.
	// radius = clamp(24*0.22, 2.5, ...) = 5.28, margin = 1.2 -> cx ~= 17.5, cy ~= 6.5.
	tr := (6 * 24 + 17) * 4
	testing.expect(t, px2[tr + 0] > 200, "badge red channel should dominate top-right")
	testing.expect(t, px2[tr + 1] < 100, "badge green channel should be low")
	testing.expect(t, px2[tr + 2] < 100, "badge blue channel should be low")

	// 3. Unread state with explicit alternate unread_icon uses it verbatim.
	cfg.unread_icon = {id = 2, format = .RGBA, width = 24, height = 24, bytes = alt_px}
	px3, w3, h3, k3 := tray_build_icon_pixels(&cfg)
	defer delete(px3)
	testing.expect_value(t, k3, Tray_Icon_Source_Kind.Unread_Icon)
	testing.expect_value(t, w3, 24)
	testing.expect_value(t, h3, 24)
	testing.expect_value(t, px3[0], u8(20))
	testing.expect_value(t, px3[1], u8(190))
	testing.expect_value(t, px3[2], u8(90))

	// 4. Unread with no base or alt icon synthesizes a 16x16 badge indicator.
	cfg.icon = {}
	cfg.unread_icon = {}
	px4, w4, h4, k4 := tray_build_icon_pixels(&cfg)
	defer delete(px4)
	testing.expect_value(t, k4, Tray_Icon_Source_Kind.Badge)
	testing.expect_value(t, w4, 16)
	testing.expect_value(t, h4, 16)
	has_nonzero := false
	for b in px4 {
		if b != 0 {
			has_nonzero = true
			break
		}
	}
	testing.expect(t, has_nonzero, "synthesized unread badge must draw non-zero pixels")
}

// Tray menu items support checks (own or shared with App.menu_checks), submenus,
// separators, & mnemonics, cycle protection, and deduplication with App.menus.
@(test)
test_tray_menu_checks_submenus_and_dedup :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	defer sdl.Quit()

	ID_OPEN     :: dagda.Object_Id(100)
	ID_MUTE     :: dagda.Object_Id(101)
	ID_STATUS   :: dagda.Object_Id(102)
	ID_ONLINE   :: dagda.Object_Id(103)
	ID_AWAY     :: dagda.Object_Id(104)
	ID_QUIT     :: dagda.Object_Id(105)
	ID_CYCLE    :: dagda.Object_Id(106)

	State :: struct {
		elems:      [1]dagda.Canvas_Element,
		bar_items:  [2]Menu_Item,
		menus:      [1]Menu,
		checks:     [2]dagda.Menu_Check,
		tray_items: [5]Menu_Item,
		sub_items:  [3]Menu_Item,
		submenus:   [2]Submenu,
		tray:       Tray_Config,
		muted:      bool,
		away:       bool,
	}
	st: State
	st.elems[0] = {info = {id = 1, role = "app.label"}, kind = .Label, text = "Hello", bounds = {10, 40, 200, 30}}
	st.bar_items = {
		{info = {id = ID_MUTE, role = "tray.mute"}, text = "&Mute", enabled = true},
		{info = {id = ID_QUIT, role = "tray.quit"}, text = "&Quit", enabled = true},
	}
	st.menus = {{text = "&App", items = st.bar_items[:]}}
	st.checks = {
		{id = ID_MUTE, checked = false},
		{id = ID_AWAY, checked = true},
	}
	st.sub_items = {
		{info = {id = ID_ONLINE, role = "tray.status.online"}, text = "Online", enabled = true},
		{info = {id = ID_AWAY, role = "tray.status.away"}, text = "Away", enabled = true},
		{info = {id = ID_CYCLE, role = "tray.status.cycle"}, text = "Loop", enabled = true},
	}
	st.submenus = {
		{item_id = ID_STATUS, items = st.sub_items[:]},
		{item_id = ID_CYCLE, items = st.sub_items[:]}, // self-cycle back to sub_items
	}
	st.tray_items = {
		{info = {id = ID_OPEN, role = "tray.open"}, text = "&Open", enabled = true},
		{info = {id = ID_MUTE, role = "tray.mute"}, text = "&Mute", enabled = true},
		{info = {id = ID_STATUS, role = "tray.status"}, text = "Status", enabled = true},
		TRAY_SEPARATOR,
		{info = {id = ID_QUIT, role = "tray.quit"}, text = "&Quit", enabled = true},
	}
	st.tray = {
		enabled  = true,
		tooltip  = "Tray Unit",
		items    = st.tray_items[:],
		submenus = st.submenus[:],
	}

	build :: proc(ud: rawptr) -> dagda.Canvas {
		s := (^State)(ud)
		return {size = {320, 180}, elements = s.elems[:]}
	}

	h: Host
	h.app = {
		title       = "Tray Test",
		width       = 320,
		height      = 180,
		user_data   = &st,
		canvas      = build,
		menus       = st.menus[:],
		menu_checks = st.checks[:],
		tray        = &st.tray,
	}
	testing.expect(t, font_init(&h.font))
	defer font_destroy(&h.font)
	testing.expect(t, host_create_window_and_renderer("Tray Test", 320, 180, {.RESIZABLE}, 0, nil, &h.window, &h.renderer, &h.observed_display))
	host_init_window_resources(&h, true)
	defer host_destroy_window_resources(&h)
	host_tray_init(&h, string(sdl.GetCurrentVideoDriver()), true)
	testing.expect(t, host_rebuild_frame(&h))

	df := host_driver_frame(&h)^
	// ID_MUTE and ID_QUIT are shared between App.menus and App.tray: each must
	// appear exactly once in driver inspect.
	mute_count, quit_count, open_count, away_count := 0, 0, 0, 0
	for el in df.elements {
		switch el.info.id {
		case ID_MUTE:
			mute_count += 1
			testing.expect_value(t, el.text, "Mute") // & stripped
			testing.expect(t, .Activate in el.actions)
		case ID_QUIT:
			quit_count += 1
			testing.expect_value(t, el.text, "Quit")
		case ID_OPEN:
			open_count += 1
			testing.expect_value(t, el.text, "Open")
			testing.expect(t, .Activate in el.actions)
		case ID_AWAY:
			away_count += 1
		case ID_STATUS:
			// Submenu parent is not directly activatable.
			testing.expect(t, !(.Activate in el.actions))
		}
	}
	testing.expect_value(t, mute_count, 1)
	testing.expect_value(t, quit_count, 1)
	testing.expect_value(t, open_count, 1)
	testing.expect_value(t, away_count, 1)

	// Shared App.menu_checks applies to tray items (including submenu children).
	mute_chk, has_mute := dagda.menu_check_of(df, ID_MUTE)
	testing.expect(t, has_mute && !mute_chk)
	away_chk, has_away := dagda.menu_check_of(df, ID_AWAY)
	testing.expect(t, has_away && away_chk)

	// Submenu tree metadata is populated.
	st_tree, has_st := dagda.menu_tree_of(df, ID_STATUS)
	testing.expect(t, has_st && st_tree.submenu)
	away_tree, has_at := dagda.menu_tree_of(df, ID_AWAY)
	testing.expect(t, has_at && away_tree.has_parent && away_tree.parent == ID_STATUS)

	// "tray" driver op reports separator, tooltip, submenu, checkbox.
	tray_json := format_tray_reply(&h.tray, h.app.tray, h.app.menu_checks, h.app.submenus, !h.tray.window_hidden)
	defer delete(tray_json)
	testing.expect(t, strings.contains(tray_json, `"enabled":true`), tray_json)
	testing.expect(t, strings.contains(tray_json, `"tooltip":"Tray Unit"`), tray_json)
	testing.expect(t, strings.contains(tray_json, `{"separator":true}`), tray_json)
	testing.expect(t, strings.contains(tray_json, `"role":"tray.open"`), tray_json)
	testing.expect(t, strings.contains(tray_json, `"role":"tray.mute"`), tray_json)
	testing.expect(t, strings.contains(tray_json, `"role":"tray.status.away"`), tray_json)
}

// Single-window close-to-tray lifecycle:
// - close_to_tray = false quits immediately on WINDOW_CLOSE_REQUESTED.
// - close_to_tray = true hides the window on WINDOW_CLOSE_REQUESTED, keeps
//   running, exposes tray items via inspect/invoke while hidden, reopens via
//   show_window(), and exits cleanly on quit_app().
// - on_close_request runs before close-to-tray (declining keeps window open).
@(test)
test_tray_single_window_close_to_tray_and_reopen :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)

	ID_OPEN :: dagda.Object_Id(100)
	ID_MUTE :: dagda.Object_Id(101)
	ID_QUIT :: dagda.Object_Id(102)

	// 1. close_to_tray = false must quit immediately on WINDOW_CLOSE_REQUESTED.
	{
		No_C2T :: struct {
			elems:      [1]dagda.Canvas_Element,
			tray_items: [1]Menu_Item,
			tray:       Tray_Config,
			builds:     int,
		}
		s := No_C2T{}
		s.elems[0] = {info = {id = 1, role = "main.lbl"}, kind = .Label, text = "No C2T", bounds = {10, 10, 120, 30}}
		s.tray_items[0] = {info = {id = ID_QUIT, role = "tray.quit"}, text = "Quit", enabled = true}
		s.tray = {enabled = true, close_to_tray = false, items = s.tray_items[:]}

		canvas_fn :: proc(ud: rawptr) -> dagda.Canvas {
			st := (^No_C2T)(ud)
			st.builds += 1
			return {size = {240, 120}, elements = st.elems[:]}
		}
		ready_fn :: proc(_: rawptr, _: Rebuild_Handle) {
			ev: sdl.Event
			ev.type = .WINDOW_CLOSE_REQUESTED
			_ = sdl.PushEvent(&ev)
		}
		rc := run({user_data = &s, canvas = canvas_fn, on_ready = ready_fn, tray = &s.tray}, {control_stdin = true})
		testing.expect_value(t, rc, 0)
		testing.expect(t, s.builds >= 1)
	}

	// 2. close_to_tray = true + on_close_request + driver inspect/invoke while hidden + reopen + quit.
	{
		if !sdl.Init({.VIDEO}) {
			return
		}
		defer sdl.Quit()

		Fix :: struct {
			elems:          [1]dagda.Canvas_Element,
			tray_items:     [4]Menu_Item,
			checks:         [1]dagda.Menu_Check,
			tray:           Tray_Config,
			muted:          bool,
			decline_once:   bool,
			close_asks:     int,
			vis_log:        [dynamic]bool,
			open_origins:   [dynamic]Action_Origin,
		}
		f: Fix
		defer delete(f.vis_log)
		defer delete(f.open_origins)
		f.decline_once = true
		f.elems[0] = {info = {id = 1, role = "main.status"}, kind = .Label, text = "Open", bounds = {10, 10, 160, 30}}
		f.checks[0] = {id = ID_MUTE, checked = false}
		f.tray_items = {
			{info = {id = ID_OPEN, role = "tray.open"}, text = "Open", enabled = true},
			{info = {id = ID_MUTE, role = "tray.mute"}, text = "Mute", enabled = true},
			TRAY_SEPARATOR,
			{info = {id = ID_QUIT, role = "tray.quit"}, text = "Quit", enabled = true},
		}
		f.tray = {
			enabled       = true,
			close_to_tray = true,
			tooltip       = "Active",
			items         = f.tray_items[:],
			menu_checks   = f.checks[:],
			on_window_visibility = proc(ud: rawptr, vis: bool) {
				fx := (^Fix)(ud)
				append(&fx.vis_log, vis)
			},
		}

		build_fn :: proc(ud: rawptr) -> dagda.Canvas {
			fx := (^Fix)(ud)
			fx.elems[0].text = fx.muted ? "Muted" : "Active"
			fx.checks[0].checked = fx.muted
			fx.tray.tooltip = fx.muted ? "Muted" : "Active"
			return {size = {260, 120}, elements = fx.elems[:]}
		}
		close_req_fn :: proc(ud: rawptr) -> bool {
			fx := (^Fix)(ud)
			fx.close_asks += 1
			if fx.decline_once {
				fx.decline_once = false
				return false
			}
			return true
		}
		handle_fn :: proc(ud: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
			if action != .Activate {
				return false
			}
			fx := (^Fix)(ud)
			switch id {
			case ID_OPEN:
				append(&fx.open_origins, current_action_origin())
				return show_window()
			case ID_MUTE:
				fx.muted = !fx.muted
				fx.checks[0].checked = fx.muted
				fx.tray.tooltip = fx.muted ? "Muted" : "Active"
				return true
			case ID_QUIT:
				quit_app()
				return true
			}
			return false
		}

		h: Host
		h.app = {
			title            = "C2T",
			width            = 260,
			height           = 120,
			user_data        = &f,
			canvas           = build_fn,
			handle           = handle_fn,
			on_close_request = close_req_fn,
			tray             = &f.tray,
		}
		prev_cb := callback_host
		callback_host = &h
		defer callback_host = prev_cb

		testing.expect(t, font_init(&h.font))
		defer font_destroy(&h.font)
		testing.expect(t, host_create_window_and_renderer("C2T", 260, 120, {.RESIZABLE}, 0, nil, &h.window, &h.renderer, &h.observed_display))
		host_init_window_resources(&h, true)
		defer host_destroy_window_resources(&h)
		host_tray_init(&h, string(sdl.GetCurrentVideoDriver()), true)
		testing.expect(t, host_rebuild_frame(&h))

		srv: driver.Server
		testing.expect_value(t, host_register_run_ops(&srv, &h), driver.Host_Op_Error.None)

		dispatch_single :: proc(srv: ^driver.Server, h: ^Host, line: string) -> string {
			prev_d := dispatch_host
			dispatch_host = h
			defer dispatch_host = prev_d
			da := Action_Dispatch{handler = h.app.handle, user_data = h.app.user_data, origin = .Driver, host = h}
			reply, applied := driver.server_dispatch_line(srv, host_driver_frame(h)^, action_dispatch_trampoline, &da, {}, false, line)
			if applied {
				_ = host_rebuild_cb(h)
			}
			return reply
		}

		running := true
		exit_code := 0

		// First WINDOW_CLOSE_REQUESTED is declined by on_close_request -> stays visible.
		host_handle_close_event(&h, .WINDOW_CLOSE_REQUESTED, &running, &exit_code)
		testing.expect(t, running && window_visible() && f.close_asks == 1)

		// Second WINDOW_CLOSE_REQUESTED is accepted -> hides to tray, keeps running!
		host_handle_close_event(&h, .WINDOW_CLOSE_REQUESTED, &running, &exit_code)
		testing.expect(t, running && !window_visible() && f.close_asks == 2)
		testing.expect_value(t, len(f.vis_log), 1)
		testing.expect_value(t, f.vis_log[0], false)

		// While hidden: windows op reports empty list, inspect returns ONLY tray items.
		r_win_hidden := dispatch_single(&srv, &h, `{"op":"windows"}`)
		defer delete(r_win_hidden)
		testing.expect(t, strings.contains(r_win_hidden, `"windows":[]`), r_win_hidden)

		r_insp_hidden := dispatch_single(&srv, &h, `{"op":"inspect"}`)
		defer delete(r_insp_hidden)
		testing.expect(t, strings.contains(r_insp_hidden, `"role":"tray.open"`), r_insp_hidden)
		testing.expect(t, strings.contains(r_insp_hidden, `"role":"tray.mute"`), r_insp_hidden)
		testing.expect(t, !strings.contains(r_insp_hidden, `"role":"main.status"`), r_insp_hidden)

		// While hidden: invoking Mute updates checked state & tooltip without reopening.
		r_mute := dispatch_single(&srv, &h, fmt.tprintf(`{{"op":"invoke","id":%d,"action":"activate"}}`, u64(ID_MUTE)))
		defer delete(r_mute)
		testing.expect(t, strings.contains(r_mute, `"ok":true`), r_mute)
		testing.expect(t, f.muted && !window_visible())

		r_tray_muted := dispatch_single(&srv, &h, `{"op":"tray"}`)
		defer delete(r_tray_muted)
		testing.expect(t, strings.contains(r_tray_muted, `"window_visible":false`), r_tray_muted)
		testing.expect(t, strings.contains(r_tray_muted, `"tooltip":"Muted"`), r_tray_muted)
		testing.expect(t, strings.contains(r_tray_muted, `"checked":true`), r_tray_muted)

		// While hidden: invoking Open reopens the window!
		r_open := dispatch_single(&srv, &h, fmt.tprintf(`{{"op":"invoke","id":%d,"action":"activate"}}`, u64(ID_OPEN)))
		defer delete(r_open)
		testing.expect(t, strings.contains(r_open, `"ok":true`), r_open)
		testing.expect(t, window_visible())
		testing.expect_value(t, len(f.vis_log), 2)
		testing.expect_value(t, f.vis_log[1], true)
		testing.expect_value(t, len(f.open_origins), 1)
		testing.expect_value(t, f.open_origins[0], Action_Origin.Driver)

		// After reopen: windows op lists window 1, main.status shows Muted.
		r_win_open := dispatch_single(&srv, &h, `{"op":"windows"}`)
		defer delete(r_win_open)
		testing.expect(t, strings.contains(r_win_open, `"active_window":1`), r_win_open)

		r_insp_open := dispatch_single(&srv, &h, `{"op":"inspect","role":"main.status"}`)
		defer delete(r_insp_open)
		testing.expect(t, strings.contains(r_insp_open, `"text":"Muted"`), r_insp_open)

		// Invoking Quit sets quit_requested cleanly.
		r_quit := dispatch_single(&srv, &h, fmt.tprintf(`{{"op":"invoke","id":%d,"action":"activate"}}`, u64(ID_QUIT)))
		defer delete(r_quit)
		testing.expect(t, strings.contains(r_quit, `"ok":true`), r_quit)
		testing.expect(t, h.quit_requested)
	}
}

// Multi-window close-to-tray: closing the last window keeps Window_Session
// running, inspect/invoke/tray work with zero open windows, Open reopens a
// window, and Quit ends the session cleanly.
@(test)
test_tray_multiwindow_close_to_tray_and_reopen :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	defer sdl.Quit()

	ID_OPEN :: dagda.Object_Id(200)
	ID_MUTE :: dagda.Object_Id(201)
	ID_QUIT :: dagda.Object_Id(202)

	App_Ctx :: struct {
		elems:      [1]dagda.Canvas_Element,
		tray_items: [3]Menu_Item,
		checks:     [1]dagda.Menu_Check,
		tray:       Tray_Config,
		muted:      bool,
		reopens:    int,
	}
	ctx: App_Ctx
	ctx.elems[0] = {info = {id = 1, role = "win.state"}, kind = .Label, text = "Ready", bounds = {10, 10, 160, 30}}
	ctx.checks[0] = {id = ID_MUTE, checked = false}
	ctx.tray_items = {
		{info = {id = ID_OPEN, role = "tray.open"}, text = "Open", enabled = true},
		{info = {id = ID_MUTE, role = "tray.mute"}, text = "Mute", enabled = true},
		{info = {id = ID_QUIT, role = "tray.quit"}, text = "Quit", enabled = true},
	}
	ctx.tray = {
		enabled       = true,
		close_to_tray = true,
		tooltip       = "Multi Tray",
		items         = ctx.tray_items[:],
		menu_checks   = ctx.checks[:],
	}

	make_win :: proc(c: ^App_Ctx) -> App {
		build :: proc(ud: rawptr) -> dagda.Canvas {
			ac := (^App_Ctx)(ud)
			ac.elems[0].text = ac.muted ? "Muted" : "Unmuted"
			return {size = {240, 120}, elements = ac.elems[:]}
		}
		return {title = "Main", width = 240, height = 120, user_data = c, canvas = build}
	}

	shared_handle :: proc(ud: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
		if action != .Activate {
			return false
		}
		ac := (^App_Ctx)(ud)
		switch id {
		case ID_OPEN:
			if sess := current_window_session(); sess != nil {
				if window_count(sess) == 0 {
					_, _, ok := open_window(sess, make_win(ac))
					if ok {
						ac.reopens += 1
					}
					return ok
				}
				return show_window()
			}
		case ID_MUTE:
			ac.muted = !ac.muted
			ac.checks[0].checked = ac.muted
			return true
		case ID_QUIT:
			quit_app()
			return true
		}
		return false
	}

	sess: Window_Session
	sess.next_id = 1
	sess.running = true
	sess.headless = true
	sess.app = {
		user_data          = &ctx,
		on_shared_action   = shared_handle,
		last_window_policy = .Quit, // close_to_tray overrides Quit when enabled
		tray               = &ctx.tray,
	}
	prev_sess := active_window_session
	active_window_session = &sess
	defer {
		active_window_session = prev_sess
		for i := len(sess.windows) - 1; i >= 0; i -= 1 {
			multi_window_destroy(sess.windows[i])
		}
		delete(sess.windows)
		tray_destroy(&sess.tray)
		display_sim_destroy(&sess.display_sim)
	}

	testing.expect_value(t, multi_register_host_ops(&sess), driver.Host_Op_Error.None)
	multi_tray_init(&sess)

	wid1, _, ok1 := open_window(&sess, make_win(&ctx))
	testing.expect(t, ok1)
	testing.expect_value(t, window_count(&sess), 1)

	dispatch_multi :: proc(sess: ^Window_Session, line: string) -> string {
		prev_h, prev_cb, prev_wid := dispatch_host, callback_host, active_dispatch_window_id
		defer {
			dispatch_host, callback_host, active_dispatch_window_id = prev_h, prev_cb, prev_wid
			sess.routed_slot = nil
		}
		multi_dispatch_enter(sess)
		reply, applied, rctx, rebuild := driver.server_dispatch_line_routed(&sess.srv, sess, multi_window_resolve, line)
		if applied && rebuild != nil {
			_ = rebuild(rctx)
		}
		multi_dispatch_leave(sess)
		return reply
	}

	// Close the only window -> session MUST stay running because close_to_tray is true!
	testing.expect(t, close_window(&sess, wid1))
	testing.expect_value(t, window_count(&sess), 0)
	testing.expect(t, sess.running, "run_multi must keep running with close_to_tray=true")

	// With zero open windows: tray, inspect, and invoke all work.
	r_tray := dispatch_multi(&sess, `{"op":"tray"}`)
	defer delete(r_tray)
	testing.expect(t, strings.contains(r_tray, `"window_visible":false`), r_tray)

	r_insp := dispatch_multi(&sess, `{"op":"inspect","role":"tray.mute"}`)
	defer delete(r_insp)
	testing.expect(t, strings.contains(r_insp, `"checked":false`), r_insp)

	r_mute := dispatch_multi(&sess, fmt.tprintf(`{{"op":"invoke","id":%d,"action":"activate"}}`, u64(ID_MUTE)))
	defer delete(r_mute)
	testing.expect(t, strings.contains(r_mute, `"ok":true`), r_mute)
	testing.expect(t, ctx.muted)

	// Reopen window from tray via driver invoke.
	r_open := dispatch_multi(&sess, fmt.tprintf(`{{"op":"invoke","id":%d,"action":"activate"}}`, u64(ID_OPEN)))
	defer delete(r_open)
	testing.expect(t, strings.contains(r_open, `"ok":true`), r_open)
	testing.expect_value(t, window_count(&sess), 1)
	testing.expect_value(t, ctx.reopens, 1)

	r_win_state := dispatch_multi(&sess, `{"op":"inspect","role":"win.state"}`)
	defer delete(r_win_state)
	testing.expect(t, strings.contains(r_win_state, `"text":"Muted"`), r_win_state)

	// Quit via tray stops session cleanly.
	r_quit := dispatch_multi(&sess, fmt.tprintf(`{{"op":"invoke","id":%d,"action":"activate"}}`, u64(ID_QUIT)))
	defer delete(r_quit)
	testing.expect(t, strings.contains(r_quit, `"ok":true`), r_quit)
	testing.expect(t, !sess.running)
}

// The "tray" op requires .Inspect scope under driver.Policy.
@(test)
test_tray_driver_permissions :: proc(t: ^testing.T) {
	h: Host
	srv: driver.Server
	srv.policy = {enabled = true}
	testing.expect_value(t, host_register_tray_op(&srv, &h), driver.Host_Op_Error.None)

	client_no_scope := driver.Client_Conn{authenticated = true, scopes = {.Capture}}
	r_denied, _ := driver.server_dispatch_line(&srv, {}, nil, nil, {}, false, `{"op":"tray"}`, &client_no_scope)
	defer delete(r_denied)
	testing.expect(t, strings.contains(r_denied, `"Permission_Denied"`), r_denied)

	client_inspect := driver.Client_Conn{authenticated = true, scopes = {.Inspect}}
	r_ok, _ := driver.server_dispatch_line(&srv, {}, nil, nil, {}, false, `{"op":"tray"}`, &client_inspect)
	defer delete(r_ok)
	testing.expect(t, strings.contains(r_ok, `"ok":true`), r_ok)
}

// Native SDL3 tray smoke test: attempts real SDL_CreateTray on the active video
// driver. Under dummy/offscreen drivers SDL_CreateTray returns nil; the test
// verifies the driver model still operates and skips only the real-tray click
// assertion with a clear reason. On a real desktop backend (e.g. macOS cocoa),
// it also exercises SDL_ClickTrayEntry -> handle with .Local origin.
@(test)
test_tray_native_smoke_when_supported :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		return
	}
	defer sdl.Quit()

	ID_PING :: dagda.Object_Id(300)

	Native_Fix :: struct {
		elems:      [1]dagda.Canvas_Element,
		tray_items: [1]Menu_Item,
		checks:     [1]dagda.Menu_Check,
		tray:       Tray_Config,
		pings:      int,
		last_orig:  Action_Origin,
	}
	f: Native_Fix
	icon_px := tray_make_solid_icon(16, 16, {80, 140, 220, 255})
	defer delete(icon_px)
	f.elems[0] = {info = {id = 1, role = "n.lbl"}, kind = .Label, text = "Native", bounds = {10, 10, 100, 30}}
	f.checks[0] = {id = ID_PING, checked = false}
	f.tray_items[0] = {info = {id = ID_PING, role = "tray.ping"}, text = "Ping", enabled = true}
	f.tray = {
		enabled     = true,
		icon        = {id = 1, format = .RGBA, width = 16, height = 16, bytes = icon_px},
		tooltip     = "Native Smoke",
		items       = f.tray_items[:],
		menu_checks = f.checks[:],
	}

	build :: proc(ud: rawptr) -> dagda.Canvas {
		fx := (^Native_Fix)(ud)
		return {size = {200, 100}, elements = fx.elems[:]}
	}
	handle :: proc(ud: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
		if action != .Activate || id != ID_PING {
			return false
		}
		fx := (^Native_Fix)(ud)
		fx.pings += 1
		fx.checks[0].checked = (fx.pings % 2) == 1
		fx.tray.unread = fx.checks[0].checked.? or_else false
		fx.tray.tooltip = fx.tray.unread ? "Native Unread" : "Native Smoke"
		fx.last_orig = current_action_origin()
		return true
	}

	h: Host
	h.app = {
		title     = "Native Tray",
		width     = 200,
		height    = 100,
		user_data = &f,
		canvas    = build,
		handle    = handle,
		tray      = &f.tray,
	}
	testing.expect(t, font_init(&h.font))
	defer font_destroy(&h.font)
	testing.expect(t, host_create_window_and_renderer("Native Tray", 200, 100, {.RESIZABLE}, 0, nil, &h.window, &h.renderer, &h.observed_display))
	host_init_window_resources(&h, true)
	defer host_destroy_window_resources(&h)

	vdrv := string(sdl.GetCurrentVideoDriver())
	// headless=false attempts real SDL_CreateTray.
	host_tray_init(&h, vdrv, false)
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, h.tray.active, "tray driver model must be active regardless of video driver")

	// Verify driver JSON is valid JSON in every environment.
	reply := format_tray_reply(&h.tray, h.app.tray, h.app.menu_checks, h.app.submenus, !h.tray.window_hidden)
	defer delete(reply)
	parsed, jerr := json.parse_string(reply)
	testing.expect(t, jerr == .None, reply)
	json.destroy_value(parsed)

	if h.tray.native == nil {
		// Under dummy/offscreen video drivers SDL_CreateTray returns nil.
		// Driver model already verified above; skip only the real-tray click check.
		return
	}

	// Real native tray created: click its native SDL_TrayEntry and verify it
	// reaches App.handle with .Local origin and updates unread icon & tooltip.
	testing.expect_value(t, len(h.tray.synced_items), 1)
	entry := h.tray.synced_items[0].entry
	testing.expect(t, entry != nil)
	if entry != nil {
		sdl.ClickTrayEntry(entry)
		running := true
		exit_code := 0
		host_tray_drain_clicks(&h, &running, &exit_code)
		testing.expect(t, running && exit_code == 0)
		testing.expect_value(t, f.pings, 1)
		testing.expect_value(t, f.last_orig, Action_Origin.Local)
		testing.expect_value(t, h.tray.icon_source, Tray_Icon_Source_Kind.Badge)
		testing.expect_value(t, h.tray.synced_tooltip, "Native Unread")
		testing.expect(t, sdl.GetTrayEntryChecked(entry))
	}
}

@(test)
test_tray_start_hidden_fallback_policy :: proc(t: ^testing.T) {
	cfg := Tray_Config{enabled = true, start_hidden = true}
	fake_native := (^sdl.Tray)(rawptr(uintptr(0x1)))

	// Disabled or start_hidden=false -> never starts hidden.
	cfg_off := Tray_Config{enabled = true, start_hidden = false}
	st_dummy := Tray_State{active = true, video_driver = "dummy"}
	testing.expect(t, !tray_should_start_hidden(&cfg_off, &st_dummy, false))
	testing.expect(t, !tray_should_start_hidden(nil, &st_dummy, false))

	// --snap / --tree headless capture -> never hides the window frame.
	testing.expect(t, !tray_should_start_hidden(&cfg, &st_dummy, true))

	// Headless video drivers (dummy, offscreen) -> keep hidden so driver tests
	// can exercise the start-hidden lifecycle without a real tray daemon.
	testing.expect(t, tray_should_start_hidden(&cfg, &st_dummy, false))
	st_offscreen := Tray_State{active = true, video_driver = "offscreen"}
	testing.expect(t, tray_should_start_hidden(&cfg, &st_offscreen, false))

	// Real desktop video drivers with a native tray -> start hidden.
	st_wayland_ok := Tray_State{active = true, video_driver = "wayland", native = fake_native}
	testing.expect(t, tray_should_start_hidden(&cfg, &st_wayland_ok, false))
	st_win_ok := Tray_State{active = true, video_driver = "windows", native = fake_native}
	testing.expect(t, tray_should_start_hidden(&cfg, &st_win_ok, false))

	// Real desktop video driver where SDL_CreateTray failed (e.g. GNOME without
	// an AppIndicator extension) -> fall back to showing the window.
	st_wayland_no_tray := Tray_State{active = true, video_driver = "wayland", native = nil}
	testing.expect(t, !tray_should_start_hidden(&cfg, &st_wayland_no_tray, false))
	st_x11_no_tray := Tray_State{active = true, video_driver = "x11", native = nil}
	testing.expect(t, !tray_should_start_hidden(&cfg, &st_x11_no_tray, false))

	// format_tray_reply reports start_hidden accurately.
	reply := format_tray_reply(&st_dummy, &cfg, nil, nil, false)
	defer delete(reply)
	testing.expect(t, strings.contains(reply, `"start_hidden":true`), reply)
	testing.expect(t, strings.contains(reply, `"window_visible":false`), reply)
}
