// display-targets demonstrates multi-display presentation workflows (#297):
//   - sdlhost.displays() and sdlhost.window_display()
//   - sdlhost.open_window_on_display() and sdlhost.request_fullscreen_on_display()
//   - Multi_App.on_display_changed and App.on_display_changed
//   - Driver ops {"op":"displays"} and {"op":"display-sim", ...}
//
// Presenter stays on the primary display with speaker notes; Audience opens on
// the secondary display in desktop fullscreen (without speaker notes) and
// preserves the current slide if the projector is unplugged mid-show.
//
// Prints READY once started.
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

BTN_NEXT_ID     :: dagda.Object_Id(1)
BTN_OPEN_AUD_ID :: dagda.Object_Id(2)
BTN_AUD_FS_ID   :: dagda.Object_Id(3)
LBL_SLIDE_ID    :: dagda.Object_Id(10)
LBL_NOTES_ID    :: dagda.Object_Id(11)
LBL_STATUS_ID   :: dagda.Object_Id(12)
AUD_SLIDE_ID    :: dagda.Object_Id(20)
AUD_STATUS_ID   :: dagda.Object_Id(21)

Show_State :: struct {
	slide:           int,
	pres_id:         sdlhost.Window_Id,
	pres_handle:     sdlhost.Rebuild_Handle,
	aud_id:          sdlhost.Window_Id,
	aud_handle:      sdlhost.Rebuild_Handle,
	aud_open:        bool,
	aud_fullscreen:  bool,
	last_event:      string,
	last_event_buf:  [96]u8,
	pres_slide_buf:  [64]u8,
	pres_status_buf: [192]u8,
	aud_slide_buf:   [64]u8,
	aud_status_buf:  [128]u8,
	pres_elements:   [6]dagda.Canvas_Element,
	aud_elements:    [2]dagda.Canvas_Element,
}

set_last_event :: proc(s: ^Show_State, ev: sdlhost.Display_Event) {
	txt := fmt.bprintf(s.last_event_buf[:], "%v:%d", ev.kind, u32(ev.display))
	s.last_event = txt
}

first_secondary_display :: proc() -> (sdlhost.Display_Id, bool) {
	list := sdlhost.displays()
	defer sdlhost.displays_destroy(list)
	for d in list {
		if !d.primary {
			return d.id, true
		}
	}
	if len(list) > 0 {
		return list[0].id, true
	}
	return 0, false
}

presenter_canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^Show_State)(data)
	list := sdlhost.displays()
	disp_count := len(list)
	sdlhost.displays_destroy(list)

	session := sdlhost.current_window_session()
	pd, _ := sdlhost.window_display(session, s.pres_id)
	ad: sdlhost.Display_Id
	if s.aud_open {
		ad, _ = sdlhost.window_display(session, s.aud_id)
	}

	slide_txt := fmt.bprintf(s.pres_slide_buf[:], "Presenter Slide %d", s.slide)
	status_txt := fmt.bprintf(
		s.pres_status_buf[:],
		"displays=%d pres_disp=%d aud_disp=%d aud_fs=%v slide=%d last=%s",
		disp_count, u32(pd), u32(ad), s.aud_fullscreen, s.slide,
		len(s.last_event) > 0 ? s.last_event : "none",
	)
	s.pres_elements = {
		{info = {id = BTN_NEXT_ID, role = "presenter.next"}, kind = .Button, text = "Next Slide", bounds = {20, 20, 120, 32}},
		{info = {id = BTN_OPEN_AUD_ID, role = "presenter.open_audience"}, kind = .Button, text = "Open Audience", bounds = {152, 20, 150, 32}},
		{info = {id = BTN_AUD_FS_ID, role = "presenter.toggle_fullscreen"}, kind = .Button, text = "Audience Fullscreen", bounds = {314, 20, 170, 32}},
		{info = {id = LBL_SLIDE_ID, role = "presenter.slide"}, kind = .Label, text = slide_txt, bounds = {20, 68, 460, 28}},
		{info = {id = LBL_NOTES_ID, role = "presenter.notes"}, kind = .Label, text = "Speaker Notes: private cues", bounds = {20, 104, 460, 28}},
		{info = {id = LBL_STATUS_ID, role = "presenter.status"}, kind = .Label, text = status_txt, bounds = {20, 144, 560, 28}},
	}
	return {size = {600, 200}, elements = s.pres_elements[:]}
}

audience_canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^Show_State)(data)
	session := sdlhost.current_window_session()
	ad, _ := sdlhost.window_display(session, s.aud_id)
	slide_txt := fmt.bprintf(s.aud_slide_buf[:], "Audience Slide %d", s.slide)
	status_txt := fmt.bprintf(s.aud_status_buf[:], "disp=%d fs=%v", u32(ad), s.aud_fullscreen)
	s.aud_elements = {
		{info = {id = AUD_SLIDE_ID, role = "audience.slide"}, kind = .Label, text = slide_txt, bounds = {20, 24, 400, 36}},
		{info = {id = AUD_STATUS_ID, role = "audience.status"}, kind = .Label, text = status_txt, bounds = {20, 72, 400, 28}},
	}
	return {size = {480, 160}, elements = s.aud_elements[:]}
}

audience_on_fullscreen :: proc(data: rawptr, fullscreen: bool) -> bool {
	s := (^Show_State)(data)
	s.aud_fullscreen = fullscreen
	if s.pres_handle.id != 0 {
		_ = sdlhost.request_rebuild(s.pres_handle)
	}
	return true
}

presenter_handle :: proc(data: rawptr, id: dagda.Object_Id, _: dagda.Action) -> bool {
	s := (^Show_State)(data)
	session := sdlhost.current_window_session()
	switch id {
	case BTN_NEXT_ID:
		s.slide += 1
		if s.aud_open {
			_ = sdlhost.request_rebuild(s.aud_handle)
		}
		return true
	case BTN_OPEN_AUD_ID:
		if s.aud_open || session == nil {
			return false
		}
		target, _ := first_secondary_display()
		wid, wh, ok := sdlhost.open_window_on_display(session, {
			title         = "Dagda — Audience",
			width         = 480,
			height        = 160,
			user_data     = s,
			canvas        = audience_canvas,
			on_fullscreen = audience_on_fullscreen,
		}, target)
		if !ok {
			return false
		}
		s.aud_id = wid
		s.aud_handle = wh
		s.aud_open = true
		if target != 0 {
			_ = sdlhost.request_fullscreen_on_display(wh, true, target)
		}
		return true
	case BTN_AUD_FS_ID:
		if !s.aud_open {
			return false
		}
		target, _ := first_secondary_display()
		_ = sdlhost.request_fullscreen_on_display(s.aud_handle, !s.aud_fullscreen, target)
		return true
	}
	return false
}

on_display_changed :: proc(data: rawptr, session: ^sdlhost.Window_Session, ev: sdlhost.Display_Event) {
	_ = session
	s := (^Show_State)(data)
	set_last_event(s, ev)
	if s.pres_handle.id != 0 {
		_ = sdlhost.request_rebuild(s.pres_handle)
	}
	if s.aud_open && s.aud_handle.id != 0 {
		_ = sdlhost.request_rebuild(s.aud_handle)
	}
}

on_window_closed :: proc(data: rawptr, wid: sdlhost.Window_Id, remaining: int) {
	_ = remaining
	s := (^Show_State)(data)
	if wid == s.aud_id {
		s.aud_open = false
		s.aud_fullscreen = false
		s.aud_id = 0
		s.aud_handle = {}
		if s.pres_handle.id != 0 {
			_ = sdlhost.request_rebuild(s.pres_handle)
		}
	}
}

on_start :: proc(data: rawptr, session: ^sdlhost.Window_Session) -> bool {
	s := (^Show_State)(data)
	wid, wh, ok := sdlhost.open_window(session, {
		title     = "Dagda — Presenter",
		width     = 600,
		height    = 200,
		user_data = s,
		canvas    = presenter_canvas,
		handle    = presenter_handle,
	})
	if !ok {
		return false
	}
	s.pres_id = wid
	s.pres_handle = wh
	fmt.println("READY")
	return true
}

main :: proc() {
	s := new(Show_State)
	s.slide = 1
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: display-targets [--control-stdin] [--socket PATH]")
		os.exit(2)
	}
	os.exit(sdlhost.run_multi({
		user_data          = s,
		on_start           = on_start,
		on_window_closed   = on_window_closed,
		on_display_changed = on_display_changed,
	}, opts))
}
