// notifications demonstrates system notifications, unread badges, and window
// attention requests (#348).
//
// Controls:
//   - Post notification / Post with image / Withdraw latest
//   - Badge +1 / Badge dot / Clear badge
//   - Flash briefly / Flash until focused / Cancel flash
//
// stdout: READY on startup, then event lines for automated tests.
package main

import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

ID_HEADER           :: dagda.Object_Id(1)
ID_POST             :: dagda.Object_Id(2)
ID_POST_IMAGE       :: dagda.Object_Id(3)
ID_WITHDRAW         :: dagda.Object_Id(4)
ID_BADGE_INC        :: dagda.Object_Id(5)
ID_BADGE_DOT        :: dagda.Object_Id(6)
ID_BADGE_CLEAR      :: dagda.Object_Id(7)
ID_FLASH_BRIEF      :: dagda.Object_Id(8)
ID_FLASH_FOCUS      :: dagda.Object_Id(9)
ID_FLASH_CANCEL     :: dagda.Object_Id(10)
ID_STATUS           :: dagda.Object_Id(11)
ID_ACTIVATED        :: dagda.Object_Id(12)
ID_BADGE_STATUS     :: dagda.Object_Id(13)
ID_ATTENTION_STATUS :: dagda.Object_Id(14)

WIN_W :: f32(628)
WIN_H :: f32(360)

App_State :: struct {
	post_seq:        int,
	last_id_buf:     [64]u8,
	last_id_len:     int,
	activated_count: int,
	activated_buf:   [128]u8,
	activated_len:   int,
	status_buf:      [192]u8,
	status_len:      int,
	badge_count:     int,
	badge_buf:       [64]u8,
	attention_mode:  sdlhost.Attention_Mode,
	attention_buf:   [64]u8,
	image_path:      string,
	elements:        [14]dagda.Canvas_Element,
	label_styles:    [5]dagda.Label_Style_Entry,
}

set_status :: proc(st: ^App_State, format: string, args: ..any) {
	s := fmt.bprintf(st.status_buf[:], format, ..args)
	st.status_len = len(s)
}

resolve_image_path :: proc(st: ^App_State) -> string {
	if len(st.image_path) > 0 {
		return st.image_path
	}
	if env_p, ok := os.lookup_env("DAGDA_NOTIFICATION_IMAGE", context.allocator); ok {
		if len(env_p) > 0 {
			st.image_path = env_p
			return st.image_path
		}
		delete(env_p)
	}
	rel := "assets/brand/app-icon/dagda-d-256.png"
	if os.exists(rel) {
		if abs, err := filepath.abs(rel, context.allocator); err == nil {
			st.image_path = abs
			return st.image_path
		}
	}
	return rel
}

build_canvas :: proc(ud: rawptr) -> dagda.Canvas {
	st := (^App_State)(ud)
	vp, has_vp := sdlhost.current_viewport()
	win := has_vp ? vp : dagda.Size{WIN_W, WIN_H}

	margin: f32 = 20
	gap: f32 = 12
	btn_h: f32 = 36
	col_w := max(math.floor((win.width - 2 * margin - 2 * gap) / 3), 140)

	status_text := st.status_len > 0 ? string(st.status_buf[:st.status_len]) : "Status: ready"
	activated_text := st.activated_len > 0 ? string(st.activated_buf[:st.activated_len]) : "Activated: none"

	b := sdlhost.unread_badge()
	badge_text: string
	switch b.kind {
	case .None:  badge_text = fmt.bprintf(st.badge_buf[:], "Badge: none")
	case .Count: badge_text = fmt.bprintf(st.badge_buf[:], "Badge: count %d", b.count)
	case .Dot:   badge_text = fmt.bprintf(st.badge_buf[:], "Badge: dot")
	}

	attn_text: string
	switch st.attention_mode {
	case .Cancel:        attn_text = fmt.bprintf(st.attention_buf[:], "Attention: none")
	case .Briefly:       attn_text = fmt.bprintf(st.attention_buf[:], "Attention: briefly")
	case .Until_Focused: attn_text = fmt.bprintf(st.attention_buf[:], "Attention: until focused")
	}

	y := margin
	st.elements[0] = {
		info   = {id = ID_HEADER, role = "notifications.header"},
		kind   = .Label,
		text   = "System Notifications, Badge & Attention",
		bounds = {margin, y, win.width - 2 * margin, 32},
	}
	st.label_styles[0] = {
		id    = ID_HEADER,
		style = {box = .None, inset = 0, font_size = 20, align = .Left, valign = .Middle},
	}
	y += 44

	// Row 1: Notification actions.
	st.elements[1] = {info = {id = ID_POST, role = "notifications.post"}, kind = .Button, text = "Post notification", bounds = {margin, y, col_w, btn_h}}
	st.elements[2] = {info = {id = ID_POST_IMAGE, role = "notifications.post_image"}, kind = .Button, text = "Post with image", bounds = {margin + col_w + gap, y, col_w, btn_h}}
	st.elements[3] = {info = {id = ID_WITHDRAW, role = "notifications.withdraw"}, kind = .Button, text = "Withdraw latest", bounds = {margin + 2 * (col_w + gap), y, col_w, btn_h}}
	y += btn_h + gap

	// Row 2: Unread badge actions.
	st.elements[4] = {info = {id = ID_BADGE_INC, role = "badge.increment"}, kind = .Button, text = "Badge +1", bounds = {margin, y, col_w, btn_h}}
	st.elements[5] = {info = {id = ID_BADGE_DOT, role = "badge.dot"}, kind = .Button, text = "Badge dot", bounds = {margin + col_w + gap, y, col_w, btn_h}}
	st.elements[6] = {info = {id = ID_BADGE_CLEAR, role = "badge.clear"}, kind = .Button, text = "Clear badge", bounds = {margin + 2 * (col_w + gap), y, col_w, btn_h}}
	y += btn_h + gap

	// Row 3: Window attention actions.
	st.elements[7] = {info = {id = ID_FLASH_BRIEF, role = "attention.briefly"}, kind = .Button, text = "Flash briefly", bounds = {margin, y, col_w, btn_h}}
	st.elements[8] = {info = {id = ID_FLASH_FOCUS, role = "attention.until_focused"}, kind = .Button, text = "Flash until focused", bounds = {margin + col_w + gap, y, col_w, btn_h}}
	st.elements[9] = {info = {id = ID_FLASH_CANCEL, role = "attention.cancel"}, kind = .Button, text = "Cancel flash", bounds = {margin + 2 * (col_w + gap), y, col_w, btn_h}}
	y += btn_h + 20

	// Status rows.
	row_w := win.width - 2 * margin
	st.elements[10] = {info = {id = ID_STATUS, role = "notifications.status"}, kind = .Label, text = status_text, bounds = {margin, y, row_w, 30}}
	st.label_styles[1] = {id = ID_STATUS, style = {font_size = 14, align = .Left, valign = .Middle}}
	y += 38

	st.elements[11] = {info = {id = ID_ACTIVATED, role = "notifications.activated"}, kind = .Label, text = activated_text, bounds = {margin, y, row_w, 30}}
	st.label_styles[2] = {id = ID_ACTIVATED, style = {font_size = 14, align = .Left, valign = .Middle}}
	y += 38

	half_w := math.floor((row_w - gap) / 2)
	st.elements[12] = {info = {id = ID_BADGE_STATUS, role = "badge.status"}, kind = .Label, text = badge_text, bounds = {margin, y, half_w, 30}}
	st.label_styles[3] = {id = ID_BADGE_STATUS, style = {font_size = 14, align = .Left, valign = .Middle}}

	st.elements[13] = {info = {id = ID_ATTENTION_STATUS, role = "attention.status"}, kind = .Label, text = attn_text, bounds = {margin + half_w + gap, y, half_w, 30}}
	st.label_styles[4] = {id = ID_ATTENTION_STATUS, style = {font_size = 14, align = .Left, valign = .Middle}}

	return {
		size     = {win.width, max(win.height, y + 46)},
		elements = st.elements[:],
	}
}

handle_action :: proc(ud: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate {
		return false
	}
	st := (^App_State)(ud)
	switch id {
	case ID_POST, ID_POST_IMAGE:
		st.post_seq += 1
		id_str := fmt.bprintf(st.last_id_buf[:], "alert-%d", st.post_seq)
		st.last_id_len = len(id_str)
		body_buf: [96]u8
		body := fmt.bprintf(body_buf[:], "Notification #%d from Dagda.", st.post_seq)
		img := id == ID_POST_IMAGE ? resolve_image_path(st) : ""
		err := sdlhost.post_notification({
			id         = id_str,
			title      = id == ID_POST_IMAGE ? "Build finished (icon)" : "Build finished",
			body       = body,
			image_path = img,
		})
		if err == .None {
			set_status(st, "Status: posted %s", id_str)
			fmt.printf("POSTED %s\n", id_str)
		} else {
			set_status(st, "Status: error: %s", sdlhost.notification_error_string(err))
			fmt.printf("POST_ERROR %v\n", err)
		}
		return true

	case ID_WITHDRAW:
		if st.last_id_len == 0 {
			set_status(st, "Status: nothing to withdraw")
			return true
		}
		last_id := string(st.last_id_buf[:st.last_id_len])
		err := sdlhost.withdraw_notification(last_id)
		if err == .None {
			set_status(st, "Status: withdrew %s", last_id)
			fmt.printf("WITHDREW %s\n", last_id)
		} else {
			set_status(st, "Status: withdraw error: %s", sdlhost.notification_error_string(err))
		}
		return true

	case ID_BADGE_INC:
		st.badge_count += 1
		ok := sdlhost.set_unread_badge({kind = .Count, count = st.badge_count})
		set_status(st, ok ? "Status: badge set to %d" : "Status: badge update unsupported", st.badge_count)
		return true

	case ID_BADGE_DOT:
		ok := sdlhost.set_unread_badge({kind = .Dot})
		set_status(st, ok ? "Status: badge set to dot" : "Status: badge update unsupported")
		return true

	case ID_BADGE_CLEAR:
		st.badge_count = 0
		_ = sdlhost.set_unread_badge({kind = .None})
		set_status(st, "Status: badge cleared")
		return true

	case ID_FLASH_BRIEF:
		st.attention_mode = .Briefly
		ok := sdlhost.request_attention(.Briefly)
		set_status(st, ok ? "Status: flashing briefly" : "Status: flash unsupported")
		return true

	case ID_FLASH_FOCUS:
		st.attention_mode = .Until_Focused
		ok := sdlhost.request_attention(.Until_Focused)
		set_status(st, ok ? "Status: flashing until focused" : "Status: flash unsupported")
		return true

	case ID_FLASH_CANCEL:
		st.attention_mode = .Cancel
		_ = sdlhost.request_attention(.Cancel)
		set_status(st, "Status: flash cancelled")
		return true
	}
	return false
}

on_notification :: proc(ud: rawptr, ev: sdlhost.Notification_Event) -> bool {
	st := (^App_State)(ud)
	st.activated_count += 1
	s := fmt.bprintf(st.activated_buf[:], "Activated: %s (%d)", ev.id, st.activated_count)
	st.activated_len = len(s)
	set_status(st, "Status: activated %s", ev.id)
	fmt.printf("ACTIVATED %s\n", ev.id)
	return true
}

on_ready :: proc(ud: rawptr, handle: sdlhost.Rebuild_Handle) {
	_, _ = ud, handle
	fmt.println("READY")
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		os.exit(2)
	}
	st: App_State
	app := sdlhost.App{
		title           = "Dagda Notifications",
		width           = i32(WIN_W),
		height          = i32(WIN_H),
		user_data       = &st,
		canvas          = build_canvas,
		handle          = handle_action,
		on_ready        = on_ready,
		label_styles    = st.label_styles[:],
		on_notification = on_notification,
	}
	code := sdlhost.run(app, opts)
	delete(st.image_path)
	os.exit(code)
}
