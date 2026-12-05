// focus-restore is the smallest consumer of sdlhost.saved_text_focus and
// sdlhost.restore_text_focus: an editable slide headline whose canvas is
// replaced by a Present view (or simply hidden) and then brought back.
//
// The host drops a text session when its field leaves the frame. It
// remembers that field's ID and directional selection until another element
// takes focus, but it never restores it on its own. This app opts in
// explicitly: it records the saved focus together with its own slide
// selection when it leaves edit mode, and asks for restoration only when the
// same slide's headline comes back.
//
// Edit mode: slide N's headline (element ID 100+N) is editable. "Present"
// (button, or Slide -> Present in the menu bar) shows a read-only slide;
// Left/Right change slides while presenting; Escape returns to edit mode.
// "Hide" removes the headline from the canvas and "Show" brings it back.
//
// Set DAGDA_FOCUS_RESTORE=0 to run without the opt-in (the v0.3.5 behavior:
// typing after Escape goes nowhere until the field is clicked).
//
// stdout lines, for the acceptance test:
//   READY
//   SAVED slide=3 id=103 anchor=2 caret=2      (when leaving edit mode)
//   PRESENT slide=3
//   EDIT slide=3 restore=requested|skipped|off
//   COMMIT id=103 text=abXcd
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

HEADLINE_BASE :: dagda.Object_Id(100)
SLIDE_VIEW_ID :: dagda.Object_Id(1)
STATUS_ID :: dagda.Object_Id(2)
PRESENT_ID :: dagda.Object_Id(10)
TOGGLE_ID :: dagda.Object_Id(11)
MENU_PRESENT_ID :: dagda.Object_Id(20)

SLIDES :: 5
CANVAS_SIZE :: dagda.Size{width = 800, height = 500}

Mode :: enum {
	Edit,
	Present,
	Hidden,
}

Deck :: struct {
	headlines:      [SLIDES]string, // owned
	slide:          int, // 1-based, owned by the app in every mode
	mode:           Mode,
	menus_hidden:   bool,
	restore:        bool,
	// What the app saw when it left edit mode: the host's saved text focus
	// plus the app's own slide identity at that moment.
	saved:          sdlhost.Text_Focus,
	has_saved:      bool,
	saved_slide:    int,
	targets:        [SLIDES]dagda.Object_Id,
	status_buf:     [96]u8,
	elements:       [4]dagda.Canvas_Element,
	slide_items:    [1]sdlhost.Menu_Item,
	menus:          [1]sdlhost.Menu,
}

headline_id :: proc(slide: int) -> dagda.Object_Id {
	return HEADLINE_BASE + dagda.Object_Id(slide)
}

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	d := (^Deck)(user_data)
	n := 0
	switch d.mode {
	case .Present:
		d.elements[n] = {
			info   = {id = SLIDE_VIEW_ID, role = "deck.present.slide"},
			kind   = .Label,
			text   = d.headlines[d.slide - 1],
			bounds = {x = 60, y = 80, width = 680, height = 280},
		}
		n += 1
	case .Edit, .Hidden:
		if d.mode == .Edit {
			d.elements[n] = {
				info   = {id = headline_id(d.slide), role = "deck.headline"},
				kind   = .Label,
				text   = d.headlines[d.slide - 1],
				bounds = {x = 60, y = 72, width = 680, height = 64},
			}
			n += 1
		}
		d.elements[n] = {
			info   = {id = PRESENT_ID, role = "deck.present"},
			kind   = .Button,
			text   = "Present",
			bounds = {x = 60, y = 320, width = 200, height = 48},
		}
		n += 1
		d.elements[n] = {
			info   = {id = TOGGLE_ID, role = "deck.toggle"},
			kind   = .Button,
			text   = d.mode == .Hidden ? "Show" : "Hide",
			bounds = {x = 280, y = 320, width = 200, height = 48},
		}
		n += 1
	}
	d.elements[n] = {
		info   = {id = STATUS_ID, role = "deck.status"},
		kind   = .Label,
		text   = fmt.bprintf(d.status_buf[:], "slide=%d mode=%v", d.slide, d.mode),
		bounds = {x = 60, y = 400, width = 680, height = 48},
	}
	n += 1
	return {size = CANVAS_SIZE, elements = d.elements[:n]}
}

// leave_edit runs on the host thread while the headline may still be focused
// (menu activation keeps the text session; a button click has just ended it,
// and the host still remembers it).
leave_edit :: proc(d: ^Deck, to: Mode) -> bool {
	if d.mode != .Edit {
		return false
	}
	d.saved, d.has_saved = sdlhost.saved_text_focus()
	d.has_saved = d.has_saved && d.saved.id == headline_id(d.slide)
	d.saved_slide = d.slide
	if d.has_saved {
		fmt.printf("SAVED slide=%d id=%d anchor=%d caret=%d\n", d.slide, d.saved.id, d.saved.anchor, d.saved.caret)
	} else {
		fmt.printf("SAVED slide=%d none\n", d.slide)
	}
	d.mode = to
	d.menus_hidden = to == .Present
	if to == .Present {
		fmt.printf("PRESENT slide=%d\n", d.slide)
	}
	_ = os.flush(os.stdout)
	return true
}

// enter_edit asks the host to restore typing only when the app's own
// selection still names the slide whose headline was focused. After
// navigating to another slide during Present, nothing is restored even
// though that slide also has a headline field.
enter_edit :: proc(d: ^Deck) -> bool {
	if d.mode == .Edit {
		return false
	}
	d.mode = .Edit
	d.menus_hidden = false
	outcome := "off"
	if d.restore {
		outcome = "skipped"
		if d.has_saved && d.saved_slide == d.slide && sdlhost.restore_text_focus(d.saved.id) {
			outcome = "requested"
		}
	}
	d.has_saved = false
	fmt.printf("EDIT slide=%d restore=%s\n", d.slide, outcome)
	_ = os.flush(os.stdout)
	return true
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate {
		return false
	}
	d := (^Deck)(user_data)
	switch id {
	case PRESENT_ID, MENU_PRESENT_ID:
		return leave_edit(d, .Present)
	case TOGGLE_ID:
		if d.mode == .Hidden {
			return enter_edit(d)
		}
		return leave_edit(d, .Hidden)
	}
	return false
}

on_key :: proc(user_data: rawptr, key: sdlhost.Key, mods: sdlhost.Key_Mods, repeat: bool) -> bool {
	d := (^Deck)(user_data)
	if d.mode != .Present || mods != {} {
		return false
	}
	#partial switch key {
	case .Left:
		if d.slide > 1 {
			d.slide -= 1
			return true
		}
	case .Right:
		if d.slide < SLIDES {
			d.slide += 1
			return true
		}
	case .Escape:
		if !repeat {
			return enter_edit(d)
		}
	}
	return false
}

on_commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	d := (^Deck)(user_data)
	if d.mode != .Edit || id != headline_id(d.slide) || !dagda.valid_single_line(new_text) {
		return false
	}
	cloned, err := strings.clone(new_text)
	if err != nil {
		return false
	}
	delete(d.headlines[d.slide - 1])
	d.headlines[d.slide - 1] = cloned
	fmt.printf("COMMIT id=%d text=%s\n", id, new_text)
	_ = os.flush(os.stdout)
	return true
}

on_ready :: proc(user_data: rawptr, h: sdlhost.Rebuild_Handle) {
	fmt.println("READY")
	_ = os.flush(os.stdout)
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: focus-restore [--size WxH] [--control-stdin] [--socket PATH]")
		os.exit(2)
	}
	d := Deck{slide = 3, restore = os.get_env("DAGDA_FOCUS_RESTORE", context.temp_allocator) != "0"}
	for i in 0 ..< SLIDES {
		d.headlines[i] = i == 2 ? strings.clone("abcd") : fmt.aprintf("Slide %d", i + 1)
		d.targets[i] = headline_id(i + 1)
	}
	d.slide_items = {
		{info = {id = MENU_PRESENT_ID, role = "cmd.present"}, text = "Present", enabled = true},
	}
	d.menus = {{text = "Slide", items = d.slide_items[:]}}
	rc := sdlhost.run({
		title                 = "Focus Restore",
		width                 = i32(CANVAS_SIZE.width),
		height                = i32(CANVAS_SIZE.height),
		user_data             = &d,
		canvas                = canvas,
		handle                = handle,
		on_key                = on_key,
		on_ready              = on_ready,
		text_edit             = {enabled = true, on_commit = on_commit},
		editable_text_targets = d.targets[:],
		menus                 = d.menus[:],
		menus_hidden          = &d.menus_hidden,
	}, opts)
	for s in d.headlines {
		delete(s)
	}
	os.exit(rc)
}
