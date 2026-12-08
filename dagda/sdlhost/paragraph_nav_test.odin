#+test
package sdlhost

import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Paragraph motion (#270) through the host's key dispatch: Ctrl+Up/Down
// (Option+Up/Down on macOS) and their Shift forms in plain, styled,
// single-line and bidi fields, soft wraps ignored, IME precedence, and the
// chord consumed by the field.

@(private = "file")
PN_PLAIN :: dagda.Object_Id(1)
@(private = "file")
PN_STYLED :: dagda.Object_Id(2)
@(private = "file")
PN_SINGLE :: dagda.Object_Id(3)
@(private = "file")
PN_BIDI :: dagda.Object_Id(4)

@(private = "file")
PN_PLAIN_TEXT :: "Alpha one\nBravo paragraph that wraps across several visual lines in a narrow box\nCharlie three"
@(private = "file")
PN_STYLED_TEXT :: "Title in bold\nBody text, larger\nClosing line"
@(private = "file")
PN_SINGLE_TEXT :: "One line field"
@(private = "file")
PN_BIDI_TEXT :: "Hello مرحبا بالعالم world\nשלום עולם again\nend"

@(private = "file")
PN_App :: struct {
	elements:   [4]dagda.Canvas_Element,
	editable:   [4]dagda.Object_Id,
	multiline:  [3]dagda.Object_Id,
	wrap:       [1]dagda.Object_Id,
	spans:      [3]dagda.Text_Style_Span,
	styled:     [1]dagda.Styled_Text_Entry,
	key_calls:  int,
	selections: [dynamic]Text_Selection,
}

@(private = "file")
pn_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^PN_App)(data)
	a.elements = {
		{info = {id = PN_PLAIN, role = "para.plain"}, kind = .Label, text = PN_PLAIN_TEXT, bounds = {20, 20, 180, 220}},
		{info = {id = PN_STYLED, role = "para.styled"}, kind = .Label, text = PN_STYLED_TEXT, bounds = {220, 20, 400, 140}},
		{info = {id = PN_SINGLE, role = "para.single"}, kind = .Label, text = PN_SINGLE_TEXT, bounds = {220, 180, 400, 40}},
		{info = {id = PN_BIDI, role = "para.bidi"}, kind = .Label, text = PN_BIDI_TEXT, bounds = {220, 240, 400, 120}},
	}
	return {size = {640, 380}, elements = a.elements[:]}
}

@(private = "file")
pn_key :: proc(h: ^Host, key: sdl.Keycode, mod: sdl.Keymod) {
	ev: sdl.Event
	ev.type = .KEY_DOWN
	ev.key.key = key
	ev.key.mod = mod
	ev.key.down = true
	rebuild, has_pending, pending := host_dispatch_key_event(h, &ev)
	if rebuild {
		_ = host_rebuild_frame(h)
	}
	if has_pending {
		dagda.edit_destroy(&h.text_edit.session, &pending)
	}
	_ = host_sync_text_selection(h) // as the run loop does after each event
}

@(test)
test_paragraph_keys_through_host :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	when ODIN_OS == .Darwin {
		P :: sdl.KMOD_LALT
	} else {
		P :: sdl.KMOD_LCTRL
	}
	S :: sdl.KMOD_LSHIFT
	a: PN_App
	defer delete(a.selections)
	a.editable = {PN_PLAIN, PN_STYLED, PN_SINGLE, PN_BIDI}
	a.multiline = {PN_PLAIN, PN_STYLED, PN_BIDI}
	a.wrap = {PN_PLAIN}
	a.spans = {
		{start = 0, end = 5, style = {bold = true}},
		{start = 14, end = 31, style = {font_size = f32(22)}},
		{start = 32, end = 44, style = {italic = true}},
	}
	a.styled = {{id = PN_STYLED, spans = a.spans[:]}}
	h: Host
	h.viewport = {640, 380}
	h.app = App{
		user_data              = &a,
		canvas                 = pn_canvas,
		text_edit              = {enabled = true, on_commit = proc(data: rawptr, id: dagda.Object_Id, text: string) -> bool { return false }},
		editable_text_targets  = a.editable[:],
		multiline_text_targets = a.multiline[:],
		styled_texts           = a.styled[:],
		wrap_text_targets      = a.wrap[:],
		on_key = proc(data: rawptr, key: Key, mods: Key_Mods, repeat: bool) -> bool {
			(^PN_App)(data).key_calls += 1
			return false
		},
		on_text_selection = proc(data: rawptr, sel: Text_Selection) -> bool {
			append(&(^PN_App)(data).selections, sel)
			return false
		},
	}
	if !testing.expect(t, font_init(&h.font) && host_rebuild_frame(&h)) {
		return
	}
	defer {
		host_destroy_window_resources(&h)
		font_destroy(&h.font)
	}
	caret :: proc(h: ^Host) -> int { return h.text_edit.session.caret }
	anchor :: proc(h: ^Host) -> int { return h.text_edit.session.anchor }
	focus :: proc(t: ^testing.T, h: ^Host, a: ^PN_App, id: dagda.Object_Id, text: string, at: int) {
		_ = text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, id, a.editable[:], a.multiline[:])
		testing.expect_value(t, h.text_edit.active_id, id)
		dagda.set_caret(&h.text_edit.session, text, at)
	}
	idx :: strings.index

	// Plain multiline. The second paragraph soft-wraps in the narrow box;
	// wraps do not count.
	plain := PN_PLAIN_TEXT
	testing.expect(t, dagda.text_wraps(h.frame, PN_PLAIN))
	p2, p3 := idx(plain, "Bravo"), idx(plain, "Charlie")
	mid2 := idx(plain, "visual") // on a later visual line of paragraph 2
	focus(t, &h, &a, PN_PLAIN, plain, mid2)
	pn_key(&h, sdl.K_UP, P)
	testing.expect_value(t, caret(&h), p2)
	testing.expect_value(t, anchor(&h), p2)
	pn_key(&h, sdl.K_UP, P) // already at a start: the previous paragraph
	testing.expect_value(t, caret(&h), 0)
	pn_key(&h, sdl.K_UP, P) // text start stays
	testing.expect_value(t, caret(&h), 0)
	pn_key(&h, sdl.K_DOWN, P)
	testing.expect_value(t, caret(&h), p2)
	pn_key(&h, sdl.K_DOWN, P)
	testing.expect_value(t, caret(&h), p3)
	pn_key(&h, sdl.K_DOWN, P) // the last paragraph: end of text
	testing.expect_value(t, caret(&h), len(plain))

	// The issue's example: caret mid-paragraph 2, Shift selects back to its
	// start from the anchor; further Shift steps keep the anchor.
	focus(t, &h, &a, PN_PLAIN, plain, mid2)
	pn_key(&h, sdl.K_UP, P | S)
	testing.expect_value(t, anchor(&h), mid2)
	testing.expect_value(t, caret(&h), p2)
	pn_key(&h, sdl.K_UP, P | S)
	testing.expect_value(t, anchor(&h), mid2)
	testing.expect_value(t, caret(&h), 0)
	pn_key(&h, sdl.K_DOWN, P | S)
	pn_key(&h, sdl.K_DOWN, P | S)
	testing.expect_value(t, anchor(&h), mid2)
	testing.expect_value(t, caret(&h), p3)
	// The app saw the directional selection.
	if testing.expect(t, len(a.selections) > 0) {
		last := a.selections[len(a.selections) - 1]
		testing.expect_value(t, last.anchor, mid2)
		testing.expect_value(t, last.caret, p3)
	}
	// Without Shift the selection collapses at the new caret.
	pn_key(&h, sdl.K_DOWN, P)
	testing.expect_value(t, caret(&h), len(plain))
	testing.expect_value(t, anchor(&h), len(plain))

	// Styled multiline: the same paragraphs, whatever the spans.
	styled := PN_STYLED_TEXT
	s2 := idx(styled, "Body")
	focus(t, &h, &a, PN_STYLED, styled, idx(styled, "larger"))
	pn_key(&h, sdl.K_UP, P | S)
	testing.expect_value(t, caret(&h), s2)
	testing.expect_value(t, anchor(&h), idx(styled, "larger"))
	pn_key(&h, sdl.K_DOWN, P)
	testing.expect_value(t, caret(&h), idx(styled, "Closing"))

	// Single-line: the whole text is one paragraph.
	single := PN_SINGLE_TEXT
	focus(t, &h, &a, PN_SINGLE, single, 4)
	pn_key(&h, sdl.K_DOWN, P | S)
	testing.expect_value(t, caret(&h), len(single))
	testing.expect_value(t, anchor(&h), 4)
	pn_key(&h, sdl.K_UP, P)
	testing.expect_value(t, caret(&h), 0)

	// Bidi: logical order, from inside right-to-left text.
	bidi := PN_BIDI_TEXT
	b2, b3 := idx(bidi, "שלום"), idx(bidi, "end")
	in_arabic := idx(bidi, "بالعالم")
	focus(t, &h, &a, PN_BIDI, bidi, in_arabic)
	pn_key(&h, sdl.K_DOWN, P)
	testing.expect_value(t, caret(&h), b2)
	pn_key(&h, sdl.K_DOWN, P | S)
	testing.expect_value(t, caret(&h), b3)
	testing.expect_value(t, anchor(&h), b2)
	pn_key(&h, sdl.K_UP, P)
	testing.expect_value(t, caret(&h), b2)
	focus(t, &h, &a, PN_BIDI, bidi, idx(bidi, "עולם"))
	pn_key(&h, sdl.K_UP, P)
	testing.expect_value(t, caret(&h), b2)
	pn_key(&h, sdl.K_UP, P)
	testing.expect_value(t, caret(&h), 0)

	// An active composition takes precedence: the chord does nothing.
	focus(t, &h, &a, PN_PLAIN, plain, mid2)
	pre: sdl.Event
	pre.type = .TEXT_EDITING
	pre.edit.text = "ka"
	testing.expect(t, host_dispatch_text_event(&h, &pre))
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	pn_key(&h, sdl.K_UP, P)
	pn_key(&h, sdl.K_DOWN, P | S)
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	testing.expect_value(t, caret(&h), mid2)
	testing.expect_value(t, anchor(&h), mid2)
	_ = dagda.cancel_composition(&h.text_edit.session)

	// The focused field consumes the chords: App.on_key never saw one.
	testing.expect_value(t, a.key_calls, 0)

	// Other modifiers are not paragraph chords.
	focus(t, &h, &a, PN_PLAIN, plain, mid2)
	pn_key(&h, sdl.K_UP, sdl.KMOD_LCTRL | sdl.KMOD_LALT)
	testing.expect_value(t, caret(&h), mid2)
	when ODIN_OS == .Darwin {
		// Command+Up/Down stay text start/end.
		pn_key(&h, sdl.K_DOWN, sdl.KMOD_LGUI)
		testing.expect_value(t, caret(&h), len(plain))
	}
}
