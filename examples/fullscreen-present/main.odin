// fullscreen-present is a small VisiDeck-style presentation fixture for
// current-display borderless desktop fullscreen.
//
// Starts windowed on slide 3 with a visible menu bar and Present button.
// Activating Present (button or Slide -> Present menu item) enters Present
// mode, hides the menu bar, and calls sdlhost.request_fullscreen(handle, true).
// Pressing Escape exits Present mode, restores the menu bar, and calls
// sdlhost.request_fullscreen(handle, false), keeping the selected slide.
// Left/Right steps slides without re-issuing fullscreen requests.
// After two idle seconds in fullscreen the app requests a rebuild, which
// rechecks pointer_shape even without motion. Moving shows the cursor again.
//
// Requesting and observing fullscreen are reported separately on stdout:
//   READY
//   REQUEST fullscreen=1 slide=3
//   FULLSCREEN active=1 slide=3
//   REQUEST fullscreen=0 slide=3
//   FULLSCREEN active=0 slide=3
package main

import "core:fmt"
import "core:os"
import "core:sync"
import "core:thread"
import "core:time"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

SLIDE_ID :: dagda.Object_Id(1)
STATUS_ID :: dagda.Object_Id(2)
PRESENT_ID :: dagda.Object_Id(10)
MENU_PRESENT_ID :: dagda.Object_Id(11)

MIN_SLIDE :: 1
MAX_SLIDE :: 5
CANVAS_SIZE :: dagda.Size{width = 800, height = 500}

// The app owns the timeout. Its worker wakes the host only when the cursor
// should change. All SDL cursor calls remain on the host thread.
Idle_Pointer :: struct {
	mu: sync.Mutex,
	changed: sync.Cond,
	armed, hidden, stop: bool,
	last_activity: time.Tick,
	worker: ^thread.Thread,
}

Deck_State :: struct {
	idle:         Idle_Pointer,
	slide:        int,
	presenting:   bool,
	fullscreen:   bool,
	menus_hidden: bool,
	handle:       sdlhost.Rebuild_Handle,
	slide_buf:    [64]u8,
	status_buf:   [96]u8,
	elements:     [3]dagda.Canvas_Element,
	slide_items:  [1]sdlhost.Menu_Item,
	menus:        [1]sdlhost.Menu,
}

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^Deck_State)(user_data)
	mode := s.presenting ? "present" : "edit"
	slide_text := fmt.bprintf(s.slide_buf[:], "Slide %d", s.slide)
	status_text := fmt.bprintf(
		s.status_buf[:],
		"slide=%d mode=%s fullscreen=%d",
		s.slide,
		mode,
		s.fullscreen ? 1 : 0,
	)

	n := 0
	if s.presenting {
		s.elements[n] = {
			info   = {id = SLIDE_ID, role = "deck.slide"},
			kind   = .Label,
			text   = slide_text,
			bounds = {x = 60, y = 80, width = 680, height = 280},
		}
		n += 1
		s.elements[n] = {
			info   = {id = STATUS_ID, role = "deck.status"},
			kind   = .Label,
			text   = status_text,
			bounds = {x = 60, y = 400, width = 680, height = 48},
		}
		n += 1
	} else {
		s.elements[n] = {
			info   = {id = SLIDE_ID, role = "deck.slide"},
			kind   = .Label,
			text   = slide_text,
			bounds = {x = 60, y = 72, width = 680, height = 220},
		}
		n += 1
		s.elements[n] = {
			info   = {id = PRESENT_ID, role = "deck.present"},
			kind   = .Button,
			text   = "Present",
			bounds = {x = 60, y = 320, width = 200, height = 48},
		}
		n += 1
		s.elements[n] = {
			info   = {id = STATUS_ID, role = "deck.status"},
			kind   = .Label,
			text   = status_text,
			bounds = {x = 60, y = 400, width = 680, height = 48},
		}
		n += 1
	}
	return {size = CANVAS_SIZE, elements = s.elements[:n]}
}

begin_present :: proc(s: ^Deck_State) -> bool {
	if s.presenting {
		return false
	}
	s.presenting = true
	s.menus_hidden = true
	_ = sdlhost.request_fullscreen(s.handle, true)
	fmt.printf("REQUEST fullscreen=1 slide=%d\n", s.slide)
	_ = os.flush(os.stdout)
	return true
}

exit_present :: proc(s: ^Deck_State) -> bool {
	if !s.presenting && !s.fullscreen {
		return false
	}
	s.presenting = false
	s.menus_hidden = false
	_ = sdlhost.request_fullscreen(s.handle, false)
	fmt.printf("REQUEST fullscreen=0 slide=%d\n", s.slide)
	_ = os.flush(os.stdout)
	return true
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate {
		return false
	}
	s := (^Deck_State)(user_data)
	if id == PRESENT_ID || id == MENU_PRESENT_ID {
		return begin_present(s)
	}
	return false
}

on_key :: proc(user_data: rawptr, key: sdlhost.Key, mods: sdlhost.Key_Mods, repeat: bool) -> bool {
	if mods != {} || repeat {
		return false
	}
	s := (^Deck_State)(user_data)
	#partial switch key {
	case .Left:
		if s.slide > MIN_SLIDE {
			s.slide -= 1
			return true
		}
	case .Right:
		if s.slide < MAX_SLIDE {
			s.slide += 1
			return true
		}
	case .Escape:
		return exit_present(s)
	}
	return false
}

reset_idle :: proc(s: ^Deck_State) {
	sync.mutex_guard(&s.idle.mu)
	s.idle.armed = s.fullscreen
	s.idle.hidden = false
	s.idle.last_activity = time.tick_now()
	sync.cond_signal(&s.idle.changed)
}

idle_timer :: proc(data: rawptr) {
	s := (^Deck_State)(data)
	idle := &s.idle
	sync.mutex_guard(&idle.mu)
	for !idle.stop {
		if !idle.armed {
			sync.cond_wait(&idle.changed, &idle.mu)
			continue
		}
		remaining := 2 * time.Second - time.tick_since(idle.last_activity)
		if remaining > 0 {
			sync.cond_wait_with_timeout(&idle.changed, &idle.mu, remaining)
			continue
		}
		idle.hidden, idle.armed = true, false
		_ = sdlhost.request_rebuild(s.handle)
	}
}

on_hover :: proc(data: rawptr, ev: sdlhost.Hover_Event) {
	s := (^Deck_State)(data)
	if s.fullscreen { reset_idle(s) }
}

pointer_shape :: proc(data: rawptr, ev: sdlhost.Hover_Event) -> sdlhost.Pointer_Shape {
	s := (^Deck_State)(data)
	sync.mutex_guard(&s.idle.mu)
	return s.idle.hidden ? .Hidden : .Auto
}

on_fullscreen :: proc(user_data: rawptr, fullscreen: bool) -> bool {
	s := (^Deck_State)(user_data)
	s.fullscreen = fullscreen
	reset_idle(s)
	fmt.printf("FULLSCREEN active=%d slide=%d\n", fullscreen ? 1 : 0, s.slide)
	_ = os.flush(os.stdout)
	return true
}

on_ready :: proc(user_data: rawptr, h: sdlhost.Rebuild_Handle) {
	s := (^Deck_State)(user_data)
	s.handle = h
	s.idle.worker = thread.create_and_start_with_data(s, idle_timer)
	fmt.println("READY")
	_ = os.flush(os.stdout)
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: fullscreen-present [--size WxH] [--control-stdin] [--socket PATH]")
		os.exit(2)
	}
	state := Deck_State{slide = 3}
	state.slide_items = {
		{info = {id = MENU_PRESENT_ID, role = "cmd.present"}, text = "Present", enabled = true},
	}
	state.menus = {
		{text = "Slide", items = state.slide_items[:]},
	}
	code := sdlhost.run({
		title         = "Fullscreen Present",
		width         = i32(CANVAS_SIZE.width),
		height        = i32(CANVAS_SIZE.height),
		user_data     = &state,
		canvas        = canvas,
		handle        = handle,
		on_key        = on_key,
		on_ready      = on_ready,
		on_fullscreen = on_fullscreen,
		on_hover      = on_hover,
		pointer_shape = pointer_shape,
		menus         = state.menus[:],
		menus_hidden  = &state.menus_hidden,
	}, opts)
	if state.idle.worker != nil {
		{
			sync.mutex_guard(&state.idle.mu)
			state.idle.stop = true
			sync.cond_signal(&state.idle.changed)
		}
		thread.destroy(state.idle.worker)
	}
	os.exit(code)
}
