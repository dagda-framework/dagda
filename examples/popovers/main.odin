// popovers is the example for app-defined popovers (#346, docs/popovers.md).
//
// A message field completes @mentions: typing "@ann" opens a list of people
// at the caret. Typing goes on in the field while Up and Down move the
// highlight; Enter, Tab or a click inserts "@Name " and Escape closes the
// list until the next "@". The list is sized with sdlhost.measure_text.
//
// The "Ann's profile" button opens a profile card anchored to it. Keyboard
// focus moves into the card (its Message button) and returns to the
// profile button when the card closes: Escape, a press outside, or Close.
//
// The app prints one line per event, for tests/e2e_popovers.py:
//
//	READY field=<x>,<y> profile=<x>,<y>
//	COMMIT text=<quoted>
//	POPOVER id=<id> kind=<Highlight|Accept|Dismiss> item=<id> reason=<reason> origin=<origin>
//	MESSAGE origin=<origin>
package main

import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

FIELD_ID :: dagda.Object_Id(1)
HINT_ID :: dagda.Object_Id(2)
PROFILE_ID :: dagda.Object_Id(3)

MENTION_ID :: dagda.Object_Id(50)
CARD_ID :: dagda.Object_Id(60)
CARD_NAME_ID :: dagda.Object_Id(61)
CARD_MESSAGE_ID :: dagda.Object_Id(62)
CARD_CLOSE_ID :: dagda.Object_Id(63)
PERSON_BASE :: dagda.Object_Id(100)

SIZE :: dagda.Size{width = 640, height = 400}
FIELD_BOUNDS :: dagda.Rect{20, 60, 600, 44}
PROFILE_BOUNDS :: dagda.Rect{20, 300, 180, 40}

ROW_H :: f32(28)
ROW_PAD :: f32(4)
ROW_INSET :: f32(10)
ROW_FONT :: f32(15)
MAX_ROWS :: 5
TEXT_MAX :: 512

PEOPLE := [?]string{"Ann Lee", "Annika Berg", "Anand Rao", "Bob Stone", "Bea Kim", "Carl Ortiz"}

App_State :: struct {
	buf:          [TEXT_MAX]u8,
	text:         string,
	focused:      bool,
	caret:        int,
	dismissed_at: int, // the "@" whose list Escape closed, or -1
	card_open:    bool,
	// Matches of the current token: indexes into PEOPLE.
	matches:      [MAX_ROWS]int,
	n_matches:    int,
	token_at:     int,
	elements:     [3 + 3 + MAX_ROWS]dagda.Canvas_Element,
	editable:     [1]dagda.Object_Id,
	styles:       [MAX_ROWS + 1]dagda.Label_Style_Entry,
	popovers:     [1]dagda.Popover,
	content:      [MAX_ROWS]dagda.Object_Id,
	card_content: [3]dagda.Object_Id,
}

person_id :: proc(i: int) -> dagda.Object_Id {
	return PERSON_BASE + dagda.Object_Id(i)
}

set_text :: proc(app: ^App_State, text: string) -> bool {
	if len(text) > TEXT_MAX {
		return false
	}
	tmp: [TEXT_MAX]u8
	n := copy(tmp[:], text)
	copy(app.buf[:], tmp[:n])
	app.text = string(app.buf[:n])
	return true
}

// mention_token finds the "@" before the caret that starts the word the
// caret is in: at the start of the text or after a space, with no space
// between it and the caret.
mention_token :: proc(text: string, caret: int) -> (at: int, query: string, ok: bool) {
	c := clamp(caret, 0, len(text))
	for i := c - 1; i >= 0; i -= 1 {
		switch text[i] {
		case ' ', '\n', '\t':
			return 0, "", false
		case '@':
			if i == 0 || text[i - 1] == ' ' {
				return i, text[i + 1:c], true
			}
			return 0, "", false
		}
	}
	return 0, "", false
}

// update_matches lists the people whose first or last name starts with the
// query, ignoring case.
update_matches :: proc(app: ^App_State) {
	app.n_matches = 0
	app.token_at = -1
	if !app.focused {
		return
	}
	at, query, ok := mention_token(app.text, app.caret)
	if !ok || at == app.dismissed_at {
		return
	}
	app.token_at = at
	q := strings.to_lower(query, context.temp_allocator)
	for name, i in PEOPLE {
		if app.n_matches == MAX_ROWS {
			break
		}
		lower := strings.to_lower(name, context.temp_allocator)
		hit := strings.has_prefix(lower, q)
		if sp := strings.index_byte(lower, ' '); sp >= 0 && strings.has_prefix(lower[sp + 1:], q) {
			hit = true
		}
		if hit {
			app.matches[app.n_matches] = i
			app.n_matches += 1
		}
	}
}

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	app := (^App_State)(user_data)
	update_matches(app)
	n := 0
	add :: proc(app: ^App_State, n: ^int, el: dagda.Canvas_Element) {
		app.elements[n^] = el
		n^ += 1
	}
	add(app, &n, {info = {id = HINT_ID, role = "popovers.hint"}, kind = .Label, text = "Type @ann to mention someone", bounds = {20, 16, 600, 32}})
	add(app, &n, {info = {id = FIELD_ID, role = "message.field"}, kind = .Label, text = app.text, bounds = FIELD_BOUNDS})
	add(app, &n, {info = {id = PROFILE_ID, role = "profile.button"}, kind = .Button, text = "Ann's profile", bounds = PROFILE_BOUNDS})
	n_styles := 0
	n_popovers := 0
	if app.n_matches > 0 {
		// Size the list with the public text measurement API (#339).
		w := f32(0)
		for k in 0 ..< app.n_matches {
			w = max(w, sdlhost.measure_text(PEOPLE[app.matches[k]], ROW_FONT).width)
		}
		w = math.ceil(w) + 2 * ROW_INSET + 2 * ROW_PAD
		for k in 0 ..< app.n_matches {
			id := person_id(app.matches[k])
			add(app, &n, {info = {id = id, role = "mention.option"}, kind = .Label, text = PEOPLE[app.matches[k]],
				bounds = {ROW_PAD, ROW_PAD + f32(k) * ROW_H, w - 2 * ROW_PAD, ROW_H}})
			app.styles[n_styles] = {id = id, style = {box = .None, font_size = ROW_FONT, align = .Left, valign = .Middle, inset = ROW_INSET}}
			n_styles += 1
			app.content[k] = id
		}
		app.popovers[0] = {
			info      = {id = MENTION_ID, role = "mention.popover"},
			anchor    = .Caret,
			anchor_id = FIELD_ID,
			side      = .Below,
			size      = {w, f32(app.n_matches) * ROW_H + 2 * ROW_PAD},
			content   = app.content[:app.n_matches],
			items     = app.content[:app.n_matches],
		}
		n_popovers = 1
	} else if app.card_open {
		add(app, &n, {info = {id = CARD_NAME_ID, role = "card.name"}, kind = .Label, text = "Ann Lee, Design", bounds = {12, 10, 196, 28}})
		add(app, &n, {info = {id = CARD_MESSAGE_ID, role = "card.message"}, kind = .Button, text = "Message", bounds = {12, 48, 94, 34}})
		add(app, &n, {info = {id = CARD_CLOSE_ID, role = "card.close"}, kind = .Button, text = "Close", bounds = {114, 48, 94, 34}})
		app.styles[n_styles] = {id = CARD_NAME_ID, style = {box = .None, font_size = ROW_FONT, align = .Left, valign = .Middle, inset = 0}}
		n_styles += 1
		app.card_content = {CARD_NAME_ID, CARD_MESSAGE_ID, CARD_CLOSE_ID}
		app.popovers[0] = {
			info      = {id = CARD_ID, role = "profile.card"},
			anchor    = .Element,
			anchor_id = PROFILE_ID,
			side      = .Above,
			size      = {220, 94},
			content   = app.card_content[:],
		}
		n_popovers = 1
	}
	// Unused slots: no ID, so they style nothing.
	for i in n_styles ..< len(app.styles) {
		app.styles[i] = {id = max(dagda.Object_Id)}
	}
	if n_popovers == 0 {
		app.popovers[0] = {}
	}
	return {size = SIZE, elements = app.elements[:n]}
}

say :: proc(format: string, args: ..any) {
	fmt.printf(format, ..args)
	fmt.println()
	_ = os.flush(os.stdout)
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	app := (^App_State)(user_data)
	switch id {
	case PROFILE_ID:
		app.card_open = !app.card_open
		return true
	case CARD_MESSAGE_ID:
		say("MESSAGE origin=%v", sdlhost.current_action_origin())
		app.card_open = false
		return true
	case CARD_CLOSE_ID:
		app.card_open = false
		return true
	}
	return false
}

commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	app := (^App_State)(user_data)
	if id != FIELD_ID || !set_text(app, new_text) {
		return false
	}
	say("COMMIT text=%q", app.text)
	return true
}

selection :: proc(user_data: rawptr, sel: sdlhost.Text_Selection) -> bool {
	app := (^App_State)(user_data)
	focused := sel.active && sel.id == FIELD_ID
	changed := focused != app.focused || sel.caret != app.caret
	app.focused = focused
	app.caret = sel.caret
	if app.dismissed_at >= 0 {
		// A new "@" (or none) ends the dismissal.
		at, _, ok := mention_token(app.text, app.caret)
		if !ok || at != app.dismissed_at {
			app.dismissed_at = -1
		}
	}
	return changed
}

on_popover :: proc(user_data: rawptr, ev: sdlhost.Popover_Event) -> bool {
	app := (^App_State)(user_data)
	say("POPOVER id=%d kind=%v item=%d reason=%v origin=%v", u64(ev.popover_id), ev.kind, u64(ev.item_id), ev.reason, sdlhost.current_action_origin())
	switch ev.kind {
	case .Highlight:
		return false
	case .Dismiss:
		if ev.popover_id == CARD_ID {
			app.card_open = false
		} else {
			app.dismissed_at = app.token_at
		}
		return true
	case .Accept:
		i := int(ev.item_id - PERSON_BASE)
		at := app.token_at
		if ev.popover_id != MENTION_ID || i < 0 || i >= len(PEOPLE) || at < 0 {
			return false
		}
		caret := clamp(app.caret, at, len(app.text))
		inserted := fmt.tprintf("@%s ", PEOPLE[i])
		text := strings.concatenate({app.text[:at], inserted, app.text[caret:]}, context.temp_allocator)
		if !set_text(app, text) {
			return false
		}
		say("COMMIT text=%q", app.text)
		app.caret = at + len(inserted)
		_ = sdlhost.request_text_selection(FIELD_ID, app.caret, app.caret)
		return true
	}
	return false
}

main :: proc() {
	app := new(App_State)
	app.dismissed_at = -1
	app.token_at = -1
	app.editable = {FIELD_ID}
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: popovers [--size WxH] [--control-stdin] [--socket PATH] [--snap PNG]")
		os.exit(2)
	}
	say("READY field=%d,%d profile=%d,%d",
		int(FIELD_BOUNDS.x + 40), int(FIELD_BOUNDS.y + FIELD_BOUNDS.height / 2),
		int(PROFILE_BOUNDS.x + PROFILE_BOUNDS.width / 2), int(PROFILE_BOUNDS.y + PROFILE_BOUNDS.height / 2))
	os.exit(sdlhost.run({
		title                 = "Dagda — Popovers",
		width                 = i32(SIZE.width),
		height                = i32(SIZE.height),
		user_data             = app,
		canvas                = canvas,
		handle                = handle,
		text_edit             = {enabled = true, on_commit = commit},
		editable_text_targets = app.editable[:],
		on_text_selection     = selection,
		label_styles          = app.styles[:],
		popovers              = app.popovers[:],
		on_popover            = on_popover,
	}, opts))
}
