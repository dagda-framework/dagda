#+test
package sdlhost

import "core:strings"
import "core:mem"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// #218: word boundaries (UAX #29 via kb_text_shape), skipping whitespace and
// punctuation, on grapheme boundaries, across lines.
@(test)
test_word_logical_boundaries :: proc(t: ^testing.T) {
	idx :: strings.index
	s := "Quarterly review — café notes"
	notes, cafe, review := idx(s, "notes"), idx(s, "café"), idx(s, "review")
	testing.expect_value(t, text_prev_word_start(s, len(s)), notes)
	testing.expect_value(t, text_prev_word_start(s, notes), cafe)
	testing.expect_value(t, text_prev_word_start(s, cafe), review) // skips " — "
	testing.expect_value(t, text_prev_word_start(s, review), 0)
	testing.expect_value(t, text_prev_word_start(s, 0), 0)
	testing.expect_value(t, text_prev_word_start(s, notes + 2), notes) // inside a word
	testing.expect_value(t, text_next_word_end(s, 0), len("Quarterly"))
	testing.expect_value(t, text_next_word_end(s, len("Quarterly")), review + len("review"))
	testing.expect_value(t, text_next_word_end(s, review + len("review")), cafe + len("café"))
	testing.expect_value(t, text_next_word_end(s, len(s)), len(s))

	// A decomposed é (e + U+0301) stays inside its word.
	d := "café x"
	testing.expect_value(t, text_next_word_end(d, 0), len("café"))
	testing.expect_value(t, text_prev_word_start(d, len("café")), 0)
	testing.expect_value(t, text_prev_word_start(d, len("cafe")), 0) // never splits the cluster

	// Punctuation runs are skipped; numbers with separators are one word.
	p := "Hello,  world!! v2.5"
	testing.expect_value(t, text_next_word_end(p, len("Hello")), idx(p, "world") + len("world"))
	testing.expect_value(t, text_next_word_end(p, idx(p, "!!")), len(p))
	testing.expect_value(t, text_prev_word_start(p, len(p)), idx(p, "v2.5"))
	testing.expect_value(t, text_prev_word_start(p, idx(p, "!!")), idx(p, "world"))

	// Arabic words; hard lines are boundaries.
	a := "مرحبا بالعالم"
	testing.expect_value(t, text_prev_word_start(a, len(a)), idx(a, "بالعالم"))
	testing.expect_value(t, text_next_word_end(a, 0), len("مرحبا"))
	m := "ab\n  cd"
	testing.expect_value(t, text_prev_word_start(m, idx(m, "cd")), 0)
	testing.expect_value(t, text_next_word_end(m, 2), len(m))
}

@(test)
test_word_chord_commands :: proc(t: ^testing.T) {
	Case :: struct {
		key:    sdl.Keycode,
		mod:    sdl.Keymod,
		cmd:    Text_Edit_Command,
		extend: bool,
	}
	when ODIN_OS == .Darwin {
		W :: sdl.KMOD_LALT
		WHOLE :: sdl.KMOD_LGUI
	} else {
		W :: sdl.KMOD_LCTRL
		WHOLE :: sdl.KMOD_LCTRL
	}
	cases := [?]Case{
		{sdl.K_LEFT, W, .Word_Left, false},
		{sdl.K_RIGHT, W | sdl.KMOD_LSHIFT, .Word_Right, true},
		{sdl.K_BACKSPACE, W, .Delete_Word_Backward, false},
		{sdl.K_DELETE, W, .Delete_Word_Forward, false},
		{sdl.K_HOME, WHOLE, .Text_Start, false},
		{sdl.K_END, WHOLE | sdl.KMOD_RSHIFT, .Text_End, true},
		// Paragraphs (#270): Ctrl+Up/Down, Option+Up/Down on macOS.
		{sdl.K_UP, W, .Paragraph_Backward, false},
		{sdl.K_DOWN, W, .Paragraph_Forward, false},
		{sdl.K_UP, W | sdl.KMOD_LSHIFT, .Paragraph_Backward, true},
		{sdl.K_DOWN, W | sdl.KMOD_RSHIFT, .Paragraph_Forward, true},
		{sdl.K_UP, W | sdl.KMOD_LGUI, .None, false},
		{sdl.K_DOWN, sdl.KMOD_LCTRL | sdl.KMOD_LALT, .None, false},
		{sdl.K_UP, sdl.KMOD_LSHIFT, .None, false},
		// Not editing chords: plain keys, extra modifiers, AltGr (Ctrl+Alt).
		{sdl.K_LEFT, {}, .None, false},
		{sdl.K_LEFT, sdl.KMOD_LCTRL | sdl.KMOD_LALT, .None, false},
		{sdl.K_BACKSPACE, W | sdl.KMOD_LSHIFT, .None, false},
		{sdl.K_A, W, .None, false},
	}
	for c in cases {
		cmd, extend := text_edit_chord_command(c.key, c.mod)
		testing.expectf(t, cmd == c.cmd && extend == c.extend, "%v %v: got %v %v, want %v %v", c.key, c.mod, cmd, extend, c.cmd, c.extend)
	}
	when ODIN_OS == .Darwin {
		cmd, _ := text_edit_chord_command(sdl.K_UP, sdl.KMOD_LGUI)
		testing.expect_value(t, cmd, Text_Edit_Command.Text_Start)
		cmd, _ = text_edit_chord_command(sdl.K_LEFT, sdl.KMOD_LCTRL)
		testing.expect_value(t, cmd, Text_Edit_Command.None)
		// Command+Up/Down stay text start/end; Ctrl+Up/Down are not paragraphs.
		cmd, _ = text_edit_chord_command(sdl.K_DOWN, sdl.KMOD_LGUI | sdl.KMOD_LSHIFT)
		testing.expect_value(t, cmd, Text_Edit_Command.Text_End)
		cmd, _ = text_edit_chord_command(sdl.K_UP, sdl.KMOD_LCTRL)
		testing.expect_value(t, cmd, Text_Edit_Command.None)
	} else {
		// Alt+Up/Down is not a paragraph chord outside macOS.
		cmd, _ := text_edit_chord_command(sdl.K_UP, sdl.KMOD_LALT)
		testing.expect_value(t, cmd, Text_Edit_Command.None)
		cmd, _ = text_edit_chord_command(sdl.K_LEFT, sdl.KMOD_LALT)
		testing.expect_value(t, cmd, Text_Edit_Command.None)
	}
	key, mod, _, ok := parse_editing_control_key("word+shift+left")
	testing.expect(t, ok && key == sdl.K_LEFT)
	testing.expect_value(t, mod, W | sdl.KMOD_LSHIFT)
	key, mod, _, ok = parse_editing_control_key("paragraph+shift+down")
	testing.expect(t, ok && key == sdl.K_DOWN)
	testing.expect_value(t, mod, W | sdl.KMOD_LSHIFT)
	_, _, _, ok = parse_editing_control_key("word+q")
	testing.expect(t, !ok)
}

@(private = "file")
WT_SINGLE :: dagda.Object_Id(1)
@(private = "file")
WT_MULTI :: dagda.Object_Id(2)

@(private = "file")
WT_App :: struct {
	single:      string,
	single_buf:  [128]u8,
	multi:       string,
	multi_buf:   [256]u8,
	prev:        [256]u8,
	prev_len:    int,
	prev_id:     dagda.Object_Id,
	commits:     int,
	undos:       int,
	key_calls:   int,
	elements:    [2]dagda.Canvas_Element,
	editable:    [2]dagda.Object_Id,
	multiline:   [1]dagda.Object_Id,
}

@(private = "file")
wt_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^WT_App)(data)
	a.elements = {
		{info = {id = WT_SINGLE, role = "word.single"}, kind = .Label, text = a.single, bounds = {20, 20, 600, 40}},
		{info = {id = WT_MULTI, role = "word.multi"}, kind = .Label, text = a.multi, bounds = {20, 80, 600, 120}},
	}
	return {size = {640, 240}, elements = a.elements[:]}
}

@(private = "file")
wt_set :: proc(a: ^WT_App, id: dagda.Object_Id, text: string) {
	if id == WT_SINGLE {
		n := copy(a.single_buf[:], text)
		a.single = string(a.single_buf[:n])
	} else {
		n := copy(a.multi_buf[:], text)
		a.multi = string(a.multi_buf[:n])
	}
}

@(private = "file")
wt_commit :: proc(data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	a := (^WT_App)(data)
	old := id == WT_SINGLE ? a.single : a.multi
	a.prev_len = copy(a.prev[:], old)
	a.prev_id = id
	a.commits += 1
	wt_set(a, id, text)
	return true
}

@(private = "file")
wt_undo :: proc(data: rawptr, id: dagda.Object_Id) -> bool {
	a := (^WT_App)(data)
	if a.prev_id != id || a.prev_len < 0 {
		return false
	}
	a.undos += 1
	tmp: [256]u8
	n := copy(tmp[:], a.prev[:a.prev_len])
	wt_set(a, id, string(tmp[:n]))
	a.prev_len = -1
	return true
}

@(private = "file")
wt_key :: proc(h: ^Host, key: sdl.Keycode, mod: sdl.Keymod) {
	ev: sdl.Event
	ev.type = .KEY_DOWN
	ev.key.key = key
	ev.key.mod = mod
	rebuild, has_pending, pending := host_dispatch_key_event(h, &ev)
	if rebuild {
		if host_rebuild_frame(h) && has_pending {
			text_edit_apply_committed(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, &pending, h.app.editable_text_targets, h.app.multiline_text_targets)
			return
		}
	}
	if has_pending {
		dagda.edit_destroy(&h.text_edit.session, &pending)
	}
}

// #218 through the host's key dispatch, as the run loop applies it: word
// movement and Shift selection, a word deleted with one undo, Ctrl+Home/End
// in a multiline field, visual order on a mixed Arabic/Latin line (and
// logical order when the app asks for logical arrows), IME precedence, and
// App.on_key never seeing a consumed chord.
@(test)
test_word_keys_through_host :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	when ODIN_OS == .Darwin {
		W :: sdl.KMOD_LALT
		WHOLE :: sdl.KMOD_LGUI
	} else {
		W :: sdl.KMOD_LCTRL
		WHOLE :: sdl.KMOD_LCTRL
	}
	a: WT_App
	single := "Quarterly review — café notes"
	multi := "Hello مرحبا بالعالم world\nnaïve 日本 test"
	wt_set(&a, WT_SINGLE, single)
	wt_set(&a, WT_MULTI, multi)
	a.editable = {WT_SINGLE, WT_MULTI}
	a.multiline = {WT_MULTI}
	h: Host
	h.viewport = {640, 240}
	h.app = App{
		user_data              = &a,
		canvas                 = wt_canvas,
		text_edit              = {enabled = true, on_commit = wt_commit, on_undo = wt_undo},
		editable_text_targets  = a.editable[:],
		multiline_text_targets = a.multiline[:],
		on_key = proc(data: rawptr, key: Key, mods: Key_Mods, repeat: bool) -> bool {
			(^WT_App)(data).key_calls += 1
			return false
		},
	}
	if !testing.expect(t, font_init(&h.font) && host_rebuild_frame(&h)) {
		return
	}
	defer {
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		font_destroy(&h.font)
	}
	caret :: proc(h: ^Host) -> int { return h.text_edit.session.caret }
	anchor :: proc(h: ^Host) -> int { return h.text_edit.session.anchor }
	idx :: strings.index

	// Single line: word Left from the end, Shift extends, Right returns.
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, WT_SINGLE, a.editable[:], a.multiline[:]))
	wt_key(&h, sdl.K_END, {})
	testing.expect_value(t, caret(&h), len(single))
	wt_key(&h, sdl.K_LEFT, W)
	testing.expect_value(t, caret(&h), idx(single, "notes"))
	wt_key(&h, sdl.K_LEFT, W | sdl.KMOD_LSHIFT)
	testing.expect_value(t, caret(&h), idx(single, "café"))
	testing.expect_value(t, anchor(&h), idx(single, "notes"))
	wt_key(&h, sdl.K_LEFT, W | sdl.KMOD_LSHIFT)
	testing.expect_value(t, caret(&h), idx(single, "review")) // skipped " — "
	wt_key(&h, sdl.K_RIGHT, W)
	testing.expect_value(t, caret(&h), len("Quarterly review"))
	testing.expect_value(t, anchor(&h), caret(&h))

	// Word Backspace deletes "review" back to its start as one edit; one
	// undo restores the text.
	wt_key(&h, sdl.K_BACKSPACE, W)
	testing.expect_value(t, a.single, "Quarterly  — café notes")
	testing.expect_value(t, a.commits, 1)
	testing.expect_value(t, caret(&h), len("Quarterly "))
	wt_key(&h, sdl.K_Z, primary_modifier())
	testing.expect_value(t, a.single, single)
	testing.expect_value(t, a.undos, 1)
	// Word Delete removes forward to the next word end (the multibyte café).
	dagda.set_caret(&h.text_edit.session, a.single, idx(a.single, " — café"), false)
	wt_key(&h, sdl.K_DELETE, W)
	testing.expect_value(t, a.single, "Quarterly review notes")
	testing.expect_value(t, a.commits, 2)
	wt_key(&h, sdl.K_Z, primary_modifier())
	testing.expect_value(t, a.single, single)

	// While composing, the chord is the IME's.
	before := caret(&h)
	testing.expect_value(t, dagda.begin_composition(&h.text_edit.session, "か", 0, 1), dagda.Edit_Error.None)
	wt_key(&h, sdl.K_LEFT, W)
	testing.expect_value(t, caret(&h), before)
	_ = dagda.cancel_composition(&h.text_edit.session)

	// Multiline: Ctrl+End / Ctrl+Home (Shift extends), words cross lines.
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, WT_MULTI, a.editable[:], a.multiline[:]))
	dagda.set_caret(&h.text_edit.session, a.multi, 3, false)
	wt_key(&h, sdl.K_END, WHOLE)
	testing.expect_value(t, caret(&h), len(multi))
	wt_key(&h, sdl.K_HOME, WHOLE | sdl.KMOD_LSHIFT)
	testing.expect_value(t, caret(&h), 0)
	testing.expect_value(t, anchor(&h), len(multi))
	dagda.set_caret(&h.text_edit.session, a.multi, idx(multi, "naïve"), false)
	wt_key(&h, sdl.K_LEFT, W)
	testing.expect_value(t, caret(&h), idx(multi, "world"))
	wt_key(&h, sdl.K_RIGHT, W)
	testing.expect_value(t, caret(&h), idx(multi, "world") + len("world"))
	wt_key(&h, sdl.K_RIGHT, W)
	testing.expect_value(t, caret(&h), idx(multi, "naïve") + len("naïve"))
	// UAX #29 has no dictionary for Han: each ideograph is its own word.
	wt_key(&h, sdl.K_RIGHT, W)
	testing.expect_value(t, caret(&h), idx(multi, "日本") + len("日"))
	wt_key(&h, sdl.K_RIGHT, W)
	testing.expect_value(t, caret(&h), idx(multi, "日本") + len("日本"))

	// Mixed Arabic/Latin, visual (default): from the start of "world",
	// Left visits the Arabic words in the order they are painted (مرحبا,
	// painted rightmost, first), each at its visual left edge (its logical
	// end), then "Hello"; Right comes back the same way.
	arab1, arab2 := idx(multi, "مرحبا"), idx(multi, "بالعالم")
	dagda.set_caret(&h.text_edit.session, a.multi, idx(multi, "world"), false)
	lefts := [?]int{arab1 + len("مرحبا"), arab2 + len("بالعالم"), 0}
	for want in lefts {
		wt_key(&h, sdl.K_LEFT, W)
		testing.expect_value(t, caret(&h), want)
	}
	rights := [?]int{len("Hello"), arab2, arab1, idx(multi, "world") + len("world")}
	for want in rights {
		wt_key(&h, sdl.K_RIGHT, W)
		testing.expect_value(t, caret(&h), want)
	}
	// Logical arrows: the same keys walk logical word starts.
	h.app.text_caret_movement = .Logical
	dagda.set_caret(&h.text_edit.session, a.multi, idx(multi, "world"), false)
	for want in ([?]int{arab2, arab1, 0}) {
		wt_key(&h, sdl.K_LEFT, W)
		testing.expect_value(t, caret(&h), want)
	}
	h.app.text_caret_movement = {}

	testing.expect_value(t, a.key_calls, 0) // every chord above was the field's
}

// #218 in styled fields (rich spans, and soft wraps): word movement uses the
// painted runs, and a soft wrap is not a word boundary.
@(test)
test_word_keys_styled_and_wrapped :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	when ODIN_OS == .Darwin {
		W :: sdl.KMOD_LALT
	} else {
		W :: sdl.KMOD_LCTRL
	}
	a: WT_App
	single := "Quarterly review — café notes"
	multi := "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu"
	wt_set(&a, WT_SINGLE, single)
	wt_set(&a, WT_MULTI, multi)
	a.editable = {WT_SINGLE, WT_MULTI}
	a.multiline = {WT_MULTI}
	spans := [?]dagda.Text_Style_Span{{start = 0, end = len("Quarterly"), style = {bold = true}}, {start = strings.index(single, "café"), end = len(single), style = {italic = true}}}
	styled := [?]dagda.Styled_Text_Entry{{id = WT_SINGLE, spans = spans[:]}}
	wrap := [?]dagda.Object_Id{WT_MULTI}
	h: Host
	h.viewport = {640, 240}
	h.app = App{
		user_data              = &a,
		canvas                 = proc(data: rawptr) -> dagda.Canvas {
			a := (^WT_App)(data)
			a.elements = {
				{info = {id = WT_SINGLE, role = "word.single"}, kind = .Label, text = a.single, bounds = {20, 20, 600, 40}},
				// Narrow, so the paragraph soft-wraps over several lines.
				{info = {id = WT_MULTI, role = "word.multi"}, kind = .Label, text = a.multi, bounds = {20, 80, 160, 150}},
			}
			return {size = {640, 240}, elements = a.elements[:]}
		},
		text_edit              = {enabled = true, on_commit = wt_commit, on_undo = wt_undo},
		editable_text_targets  = a.editable[:],
		multiline_text_targets = a.multiline[:],
		styled_texts           = styled[:],
		wrap_text_targets      = wrap[:],
	}
	if !testing.expect(t, font_init(&h.font) && host_rebuild_frame(&h)) {
		return
	}
	defer {
		text_edit_destroy(&h.text_edit)
		delete(h.styled_texts)
		delete(h.styled_text_spans)
		delete(h.styled_text_aligns)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		font_destroy(&h.font)
	}
	idx :: strings.index
	_, rich := dagda.styled_text_of(h.frame, WT_SINGLE)
	testing.expect(t, rich, "single field is styled")
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, WT_SINGLE, a.editable[:], a.multiline[:]))
	dagda.set_caret(&h.text_edit.session, a.single, len(single), false)
	for want in ([?]int{idx(single, "notes"), idx(single, "café"), idx(single, "review"), 0}) {
		wt_key(&h, sdl.K_LEFT, W)
		testing.expect_value(t, h.text_edit.session.caret, want)
	}
	for want in ([?]int{len("Quarterly"), idx(single, "review") + len("review")}) {
		wt_key(&h, sdl.K_RIGHT, W)
		testing.expect_value(t, h.text_edit.session.caret, want)
	}

	testing.expect(t, dagda.text_wraps(h.frame, WT_MULTI), "multi field soft-wraps")
	_, wrapped_styled := dagda.styled_text_of(h.frame, WT_MULTI)
	testing.expect(t, wrapped_styled, "a soft-wrapped field takes the styled path")
	{
		entry, _ := dagda.styled_text_of(h.frame, WT_MULTI)
		layout := styled_text_layout_build(&h.font, h.frame, h.frame.elements[1].bounds, a.multi, entry, LABEL_TEXT_COLOR)
		defer styled_text_layout_destroy(&layout)
		testing.expectf(t, len(layout.lines) >= 3, "wraps over %d visual lines", len(layout.lines))
	}
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, WT_MULTI, a.editable[:], a.multiline[:]))
	dagda.set_caret(&h.text_edit.session, a.multi, 0, false)
	// Every word end in order, across the soft wraps, then back.
	ends := make([dynamic]int, 0, 16, context.temp_allocator)
	for w in strings.split(multi, " ", context.temp_allocator) {
		at := len(ends) == 0 ? 0 : ends[len(ends) - 1] + 1
		append(&ends, at + len(w))
	}
	for want in ends {
		wt_key(&h, sdl.K_RIGHT, W)
		testing.expect_value(t, h.text_edit.session.caret, want)
	}
	starts := make([dynamic]int, 0, 16, context.temp_allocator)
	for e, i in ends {
		w := strings.split(multi, " ", context.temp_allocator)[i]
		append(&starts, e - len(w))
	}
	#reverse for want in starts {
		wt_key(&h, sdl.K_LEFT, W)
		testing.expect_value(t, h.text_edit.session.caret, want)
	}
}

// Review of #218: segmentation is linear in the text. 64 KiB of short words
// with decomposed accents: snapping each break by scanning from the start
// was quadratic (tens of millions of grapheme steps here).
@(test)
test_word_segments_linear_and_snapped :: proc(t: ^testing.T) {
	b := strings.builder_make(context.temp_allocator)
	for strings.builder_len(b) < 64 * 1024 {
		strings.write_string(&b, "café, ok ")
	}
	text := strings.to_string(b)
	segs := make([dynamic]Word_Segment, 0, 1024, context.temp_allocator)
	// Count grapheme steps rather than time the call, so a loaded machine
	// cannot fail it (#333): one forward walk takes at most one step per
	// grapheme plus the first (a grapheme holds at least one code point),
	// never one per break per grapheme.
	text_word_grapheme_steps = 0
	testing.expect(t, text_word_segments(text, 7, &segs))
	runes := strings.rune_count(text)
	testing.expectf(t, text_word_grapheme_steps <= runes + 1, "segmenting 64 KiB took %d grapheme steps for %d code points", text_word_grapheme_steps, runes)
	// Contiguous cover of [base, base+len), every boundary one of the
	// sample's own word boundaries (offset modulo the sample length; never
	// between e and U+0301), and two words per sample. Checked in one pass.
	unit := "café, ok "
	at := 7
	words := 0
	bad := 0
	for s in segs {
		if s.start != at {
			bad += 1
		}
		switch (s.start - 7) % len(unit) {
		case 0, len("café"), len("café,"), len("café, "), len("café, ok"):
		case:
			bad += 1
		}
		at = s.end
		if s.word {
			words += 1
		}
	}
	testing.expect_value(t, bad, 0)
	testing.expect_value(t, at, 7 + len(text))
	testing.expect_value(t, words, 2 * strings.count(text, "ok"))
	testing.expect_value(t, text_next_word_end(text, 0), len("café"))
	testing.expect_value(t, text_prev_word_start(text, len(text)), len(text) - len("ok "))
	testing.expect_value(t, text_prev_word_start(text, len(unit) + len("cafe")), len(unit))
}

@(private = "file")
wt_host :: proc(t: ^testing.T, a: ^WT_App, h: ^Host, multi_bounds: dagda.Rect, wrap: []dagda.Object_Id) -> bool {
	@(static) bounds: dagda.Rect
	bounds = multi_bounds
	a.editable = {WT_SINGLE, WT_MULTI}
	a.multiline = {WT_MULTI}
	h.viewport = {640, 240}
	h.app = App{
		user_data = a,
		canvas = proc(data: rawptr) -> dagda.Canvas {
			a := (^WT_App)(data)
			a.elements = {
				{info = {id = WT_SINGLE, role = "word.single"}, kind = .Label, text = a.single, bounds = {20, 10, 600, 30}},
				{info = {id = WT_MULTI, role = "word.multi"}, kind = .Label, text = a.multi, bounds = bounds},
			}
			return {size = {640, 240}, elements = a.elements[:]}
		},
		text_edit              = {enabled = true, on_commit = wt_commit, on_undo = wt_undo},
		editable_text_targets  = a.editable[:],
		multiline_text_targets = a.multiline[:],
		wrap_text_targets      = wrap,
	}
	if !testing.expect(t, font_init(&h.font) && host_rebuild_frame(h)) {
		return false
	}
	return testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, WT_MULTI, a.editable[:], a.multiline[:]))
}

@(private = "file")
wt_host_destroy :: proc(h: ^Host) {
	text_edit_destroy(&h.text_edit)
	delete(h.styled_texts)
	delete(h.styled_text_spans)
	delete(h.styled_text_aligns)
	dagda.frame_destroy(&h.driver_frame)
	dagda.frame_destroy(&h.frame)
	font_destroy(&h.font)
}

// Review of #218: a word longer than the field is split by a soft wrap. Its
// segment spans the hard line; one word step crosses all of its visual
// fragments instead of stopping at the wrap.
@(test)
test_word_keys_across_wrapped_long_word :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	when ODIN_OS == .Darwin {
		W :: sdl.KMOD_LALT
	} else {
		W :: sdl.KMOD_LCTRL
	}
	LONG :: "Pneumonoultramicroscopicsilicovolcanoconiosis"
	multi := "a " + LONG + " b"
	a: WT_App
	wt_set(&a, WT_SINGLE, "x")
	wt_set(&a, WT_MULTI, multi)
	wrap := [?]dagda.Object_Id{WT_MULTI}
	h: Host
	if !wt_host(t, &a, &h, {20, 50, 140, 180}, wrap[:]) {
		wt_host_destroy(&h)
		return
	}
	defer wt_host_destroy(&h)
	long_start, long_end := len("a "), len("a ") + len(LONG)
	{
		// The layout really splits the long word over 3 or more visual lines.
		entry, _ := dagda.styled_text_of(h.frame, WT_MULTI)
		layout := styled_text_layout_build(&h.font, h.frame, h.frame.elements[1].bounds, a.multi, entry, LABEL_TEXT_COLOR)
		defer styled_text_layout_destroy(&layout)
		inside := 0
		for ln in layout.lines {
			if ln.byte_start > long_start && ln.byte_start < long_end {
				inside += 1
			}
		}
		testing.expectf(t, inside >= 2, "the long word wraps %d times", inside)
	}
	dagda.set_caret(&h.text_edit.session, a.multi, len("a"), false)
	wt_key(&h, sdl.K_RIGHT, W)
	testing.expect_value(t, h.text_edit.session.caret, long_end)
	wt_key(&h, sdl.K_RIGHT, W)
	testing.expect_value(t, h.text_edit.session.caret, len(multi))
	wt_key(&h, sdl.K_LEFT, W)
	testing.expect_value(t, h.text_edit.session.caret, len(multi) - 1)
	wt_key(&h, sdl.K_LEFT, W)
	testing.expect_value(t, h.text_edit.session.caret, long_start)
	// Shift selects the whole word in one step; from inside it, the step
	// goes to its end across the wraps.
	wt_key(&h, sdl.K_RIGHT, W | sdl.KMOD_LSHIFT)
	testing.expect_value(t, h.text_edit.session.anchor, long_start)
	testing.expect_value(t, h.text_edit.session.caret, long_end)
	dagda.set_caret(&h.text_edit.session, a.multi, long_start + 3, false)
	wt_key(&h, sdl.K_RIGHT, W)
	testing.expect_value(t, h.text_edit.session.caret, long_end)
	dagda.set_caret(&h.text_edit.session, a.multi, long_end - 3, false)
	wt_key(&h, sdl.K_LEFT, W)
	testing.expect_value(t, h.text_edit.session.caret, long_start)
}

// Review of #218: adjacent lines of opposite direction with no word on
// them (Arabic question marks are strong right-to-left, not letters) must not
// send the walk back and forth: once it leaves the starting line it keeps
// going the same way through the paragraph, in plain and styled fields.
@(test)
test_word_keys_monotonic_over_wordless_lines :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	when ODIN_OS == .Darwin {
		W :: sdl.KMOD_LALT
	} else {
		W :: sdl.KMOD_LCTRL
	}
	multi := "!!\n؟؟\n!!\n؟؟"
	last := strings.last_index(multi, "\n") + 1
	for styled in ([?]bool{false, true}) {
		a: WT_App
		wt_set(&a, WT_SINGLE, "x")
		wt_set(&a, WT_MULTI, multi)
		wrap := [?]dagda.Object_Id{WT_MULTI}
		h: Host
		if !wt_host(t, &a, &h, {20, 50, 600, 180}, styled ? wrap[:] : nil) {
			wt_host_destroy(&h)
			return
		}
		_, rich := dagda.styled_text_of(h.frame, WT_MULTI)
		testing.expect_value(t, rich, styled)
		// The second line is shaped right-to-left, or this case proves nothing.
		sl := shape_line(&h.font, "؟؟", 16, {})
		testing.expect(t, sl != nil && sl.rtl, "؟؟ shapes right to left")
		dagda.set_caret(&h.text_edit.session, a.multi, 0, false)
		wt_key(&h, sdl.K_RIGHT, W)
		testing.expectf(t, h.text_edit.session.caret >= last, "styled=%v: Right reached the last line, got %d", styled, h.text_edit.session.caret)
		dagda.set_caret(&h.text_edit.session, a.multi, len("!!"), false)
		wt_key(&h, sdl.K_LEFT, W)
		testing.expectf(t, h.text_edit.session.caret == 0, "styled=%v: Left from line 1 stays on it, got %d", styled, h.text_edit.session.caret)
		dagda.set_caret(&h.text_edit.session, a.multi, len("!!\n"), false)
		wt_key(&h, sdl.K_LEFT, W) // RTL line: visual Left is reading-forward
		testing.expectf(t, h.text_edit.session.caret >= last, "styled=%v: Left on an RTL line goes on to the last line, got %d", styled, h.text_edit.session.caret)
		wt_host_destroy(&h)
	}
}

// Review of #218: the host loop never frees the temp arena, so a word key
// must not leave anything in context.temp_allocator. Repeated word moves,
// selections, deletions and text start/end, on plain hard lines and on a
// soft-wrapped styled field, retain zero temp allocations per key.
@(test)
test_word_keys_retain_no_temp_allocations :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	when ODIN_OS == .Darwin {
		W :: sdl.KMOD_LALT
		WHOLE :: sdl.KMOD_LGUI
	} else {
		W :: sdl.KMOD_LCTRL
		WHOLE :: sdl.KMOD_LCTRL
	}
	for styled in ([?]bool{false, true}) {
		a: WT_App
		wt_set(&a, WT_SINGLE, "x")
		wt_set(&a, WT_MULTI, "Hello مرحبا بالعالم world one two three\nnaïve 日本 test, done. four five six seven")
		wrap := [?]dagda.Object_Id{WT_MULTI}
		h: Host
		if !wt_host(t, &a, &h, {20, 50, styled ? 160 : 600, 180}, styled ? wrap[:] : nil) {
			wt_host_destroy(&h)
			return
		}
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		saved := context.temp_allocator
		context.temp_allocator = mem.tracking_allocator(&track)
		keys := [?]struct {
			key: sdl.Keycode,
			mod: sdl.Keymod,
		}{
			{sdl.K_RIGHT, W}, {sdl.K_RIGHT, W | sdl.KMOD_LSHIFT}, {sdl.K_LEFT, W},
			{sdl.K_LEFT, W | sdl.KMOD_LSHIFT}, {sdl.K_END, WHOLE}, {sdl.K_HOME, WHOLE | sdl.KMOD_LSHIFT},
		}
		dagda.set_caret(&h.text_edit.session, a.multi, 0, false)
		for round in 0 ..< 8 {
			for k in keys {
				before := len(track.allocation_map)
				wt_key(&h, k.key, k.mod)
				testing.expectf(t, len(track.allocation_map) == before, "styled=%v round %d key %v: %d temp allocations retained", styled, round, k.key, len(track.allocation_map) - before)
			}
		}
		// Word deletions: no temp allocation from the word code (the commit
		// path is measured from the caret onward).
		dagda.set_caret(&h.text_edit.session, a.multi, len(a.multi), false)
		for _ in 0 ..< 4 {
			before := len(track.allocation_map)
			text_edit_move_word(&h.text_edit, &h.font, h.frame, wt_multi_el(&h), true, -1, false)
			_ = text_prev_word_start(a.multi, h.text_edit.session.caret)
			_ = text_next_word_end(a.multi, 0)
			testing.expect_value(t, len(track.allocation_map), before)
		}
		context.temp_allocator = saved
		mem.tracking_allocator_destroy(&track)
		wt_host_destroy(&h)
	}
}

@(private = "file")
wt_multi_el :: proc(h: ^Host) -> dagda.Resolved_Element {
	el, _ := dagda.find(h.frame, WT_MULTI)
	return el
}
