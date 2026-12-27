#+test
package sdlhost

import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(private = "file")
Structured_Test_App :: struct {
	body:              string,
	other_ml:          string,
	title:             string,
	body_undo:         [dynamic]string,
	commit_count:      int,
	undo_count:        int,
	last_commit_id:    dagda.Object_Id,
	last_proposal:     Text_Edit_Proposal,
	proposal_count:    int,
	next_decision:     Text_Edit_Decision,
	use_scratch:       bool,
	poison_in_commit:  bool,
	scratch_buf:       [128]u8,
	scratch_len:       int,
	comp_events:       [dynamic]bool,
	editable_ids:      [3]dagda.Object_Id,
	multiline_ids:     [2]dagda.Object_Id,
	tab_ids:           [2]dagda.Object_Id, // includes body (0) and single-line title (2) to prove single-line ignores tab opt-in
	elements:          [4]dagda.Canvas_Element,
}

@(private = "file")
st_init :: proc(s: ^Structured_Test_App, body := "- a", other_ml := "plain", title := "Title") {
	s^ = {
		body          = strings.clone(body),
		other_ml      = strings.clone(other_ml),
		title         = strings.clone(title),
		editable_ids  = {0, 1, 2},
		multiline_ids = {0, 1},
		tab_ids       = {0, 2}, // 0 is multiline (opted in), 2 is single-line (must still traverse focus)
	}
}

@(private = "file")
st_destroy :: proc(s: ^Structured_Test_App) {
	delete(s.body)
	delete(s.other_ml)
	delete(s.title)
	for prev in s.body_undo {
		delete(prev)
	}
	delete(s.body_undo)
	delete(s.comp_events)
	s^ = {}
}

@(private = "file")
st_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^Structured_Test_App)(user_data)
	s.elements = {
		{info = {id = 0, role = "body"}, kind = .Label, text = s.body, bounds = {x = 20, y = 20, width = 400, height = 160}},
		{info = {id = 1, role = "other"}, kind = .Label, text = s.other_ml, bounds = {x = 20, y = 200, width = 400, height = 100}},
		{info = {id = 2, role = "title"}, kind = .Label, text = s.title, bounds = {x = 20, y = 320, width = 400, height = 48}},
		{info = {id = 3, role = "btn"}, kind = .Button, text = "OK", bounds = {x = 20, y = 390, width = 100, height = 40}},
	}
	return {size = {width = 640, height = 480}, elements = s.elements[:]}
}

@(private = "file")
st_before_commit :: proc(user_data: rawptr, proposal: Text_Edit_Proposal) -> Text_Edit_Decision {
	s := (^Structured_Test_App)(user_data)
	s.proposal_count += 1
	s.last_proposal = proposal
	if s.use_scratch {
		d := s.next_decision
		d.text = string(s.scratch_buf[:s.scratch_len])
		return d
	}
	return s.next_decision
}

@(private = "file")
st_commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	s := (^Structured_Test_App)(user_data)
	if s.poison_in_commit {
		// Overwrite app's scratch buffer before cloning new_text to prove
		// the host already cloned decision.text into host-owned storage.
		for i in 0 ..< len(s.scratch_buf) {
			s.scratch_buf[i] = '!'
		}
	}
	s.commit_count += 1
	s.last_commit_id = id
	switch id {
	case 0:
		append(&s.body_undo, s.body)
		s.body = strings.clone(new_text)
		return true
	case 1:
		delete(s.other_ml)
		s.other_ml = strings.clone(new_text)
		return true
	case 2:
		delete(s.title)
		s.title = strings.clone(new_text)
		return true
	}
	return false
}

@(private = "file")
st_undo :: proc(user_data: rawptr, id: dagda.Object_Id) -> bool {
	s := (^Structured_Test_App)(user_data)
	if id != 0 || len(s.body_undo) == 0 {
		return false
	}
	s.undo_count += 1
	delete(s.body)
	s.body = pop(&s.body_undo)
	return true
}

@(private = "file")
st_composition :: proc(user_data: rawptr, id: dagda.Object_Id, composing: bool) {
	s := (^Structured_Test_App)(user_data)
	_ = id
	append(&s.comp_events, composing)
}

@(private = "file")
st_dispatch_key :: proc(t: ^testing.T, h: ^Host, key: sdl.Keycode, mod: sdl.Keymod = {}) {
	ev: sdl.Event
	ev.type = .KEY_DOWN
	ev.key.key = key
	ev.key.mod = mod
	needs_rebuild, has_pending, pending := host_dispatch_key_event(h, &ev)
	if needs_rebuild {
		ok := host_rebuild_frame(h)
		testing.expect(t, ok)
		if has_pending {
			text_edit_apply_committed(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, &pending, h.app.editable_text_targets, h.app.multiline_text_targets)
		}
	}
}

@(private = "file")
st_dispatch_text :: proc(t: ^testing.T, h: ^Host, text: cstring) {
	ev: sdl.Event
	ev.type = .TEXT_INPUT
	ev.text.text = text
	ok := host_dispatch_text_event(h, &ev)
	testing.expect(t, ok)
}

@(private = "file")
st_dispatch_preedit :: proc(t: ^testing.T, h: ^Host, text: cstring, start: i32 = 0, length: i32 = 0) {
	ev: sdl.Event
	ev.type = .TEXT_EDITING
	ev.edit.text = text
	ev.edit.start = start
	ev.edit.length = length
	ok := host_dispatch_text_event(h, &ev)
	testing.expect(t, ok)
}

@(private = "file")
st_make_host :: proc(t: ^testing.T, h: ^Host, s: ^Structured_Test_App, mc: ^Memory_Clipboard) {
	h^ = Host{
		app = App{
			title                  = "Structured Edit Test",
			width                  = 640,
			height                 = 480,
			user_data              = s,
			canvas                 = st_canvas,
			text_edit              = {enabled = true, on_commit = st_commit, on_undo = st_undo},
			editable_text_targets  = s.editable_ids[:],
			multiline_text_targets = s.multiline_ids[:],
			tab_text_targets       = s.tab_ids[:],
			on_text_before_commit  = st_before_commit,
			on_composition         = st_composition,
		},
		viewport  = {width = 640, height = 480},
		clipboard = memory_clipboard_interface(mc),
	}
	ok := host_rebuild_frame(h)
	testing.expect(t, ok)
}

@(test)
test_structured_edit_tab_opt_in_and_traversal :: proc(t: ^testing.T) {
	s: Structured_Test_App
	st_init(&s, "- a", "plain", "Title")
	defer st_destroy(&s)
	mc: Memory_Clipboard
	defer memory_clipboard_destroy(&mc)
	h: Host
	st_make_host(t, &h, &s, &mc)
	defer {
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.frame)
	}

	// Focus opted-in multiline field (Object_Id 0).
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, nil, h.frame, h.app.text_edit, 0, h.app.editable_text_targets, h.app.multiline_text_targets))
	testing.expect(t, h.text_edit.focused)
	testing.expect_value(t, h.text_edit.active_id, dagda.Object_Id(0))

	// 1. Tab in opted-in multiline field reaches pre-commit hook with .Tab and keeps focus.
	s.next_decision = {kind = .Replace, text = "  - a", caret = 5}
	st_dispatch_key(t, &h, sdl.K_TAB)
	testing.expect_value(t, s.proposal_count, 1)
	testing.expect_value(t, s.last_proposal.field_id, dagda.Object_Id(0))
	testing.expect_value(t, s.last_proposal.source, Text_Edit_Source.Tab)
	testing.expect_value(t, s.last_proposal.inserted_text, "\t")
	testing.expect_value(t, s.commit_count, 1)
	testing.expect_value(t, s.body, "  - a")
	testing.expect(t, h.text_edit.focused)
	testing.expect_value(t, h.text_edit.active_id, dagda.Object_Id(0))
	testing.expect_value(t, h.text_edit.session.caret, 5)
	testing.expect_value(t, h.text_edit.session.anchor, 5)

	// 2. Shift+Tab in opted-in multiline field reaches pre-commit hook with .Shift_Tab and keeps focus.
	s.next_decision = {kind = .Replace, text = "- a", caret = 3}
	st_dispatch_key(t, &h, sdl.K_TAB, sdl.KMOD_LSHIFT)
	testing.expect_value(t, s.proposal_count, 2)
	testing.expect_value(t, s.last_proposal.source, Text_Edit_Source.Shift_Tab)
	testing.expect_value(t, s.last_proposal.inserted_text, "")
	testing.expect_value(t, s.commit_count, 2)
	testing.expect_value(t, s.body, "- a")
	testing.expect(t, h.text_edit.focused)
	testing.expect_value(t, h.text_edit.active_id, dagda.Object_Id(0))

	// 3. Refused Tab and Shift+Tab do NOT commit and do NOT move focus.
	s.next_decision = {kind = .Refuse}
	st_dispatch_key(t, &h, sdl.K_TAB)
	st_dispatch_key(t, &h, sdl.K_TAB, sdl.KMOD_LSHIFT)
	testing.expect_value(t, s.proposal_count, 4)
	testing.expect_value(t, s.commit_count, 2)
	testing.expect(t, h.text_edit.focused)
	testing.expect_value(t, h.text_edit.active_id, dagda.Object_Id(0))

	// 4. Without a pre-commit hook: Tab inserts "\t", Shift+Tab with selection is a no-op (does not delete selection), neither moves focus.
	h.app.on_text_before_commit = nil
	dagda.select_all(&h.text_edit.session, s.body)
	st_dispatch_key(t, &h, sdl.K_TAB, sdl.KMOD_LSHIFT)
	testing.expect_value(t, s.commit_count, 2)
	testing.expect_value(t, s.body, "- a")
	testing.expect(t, h.text_edit.focused)
	testing.expect_value(t, h.text_edit.active_id, dagda.Object_Id(0))

	dagda.set_caret(&h.text_edit.session, s.body, len(s.body), false)
	st_dispatch_key(t, &h, sdl.K_TAB)
	testing.expect_value(t, s.commit_count, 3)
	testing.expect_value(t, s.body, "- a\t")
	testing.expect(t, h.text_edit.focused)
	testing.expect_value(t, h.text_edit.active_id, dagda.Object_Id(0))

	// 5. Unopted multiline field (id=1): Tab traverses focus to id=2 (title), no edit hook or commit.
	h.app.on_text_before_commit = st_before_commit
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, nil, h.frame, h.app.text_edit, 1, h.app.editable_text_targets, h.app.multiline_text_targets))
	prev_proposals := s.proposal_count
	prev_commits := s.commit_count
	st_dispatch_key(t, &h, sdl.K_TAB)
	testing.expect_value(t, s.proposal_count, prev_proposals)
	testing.expect_value(t, s.commit_count, prev_commits)
	testing.expect(t, h.text_edit.focused)
	testing.expect_value(t, h.text_edit.active_id, dagda.Object_Id(2))

	// 6. Single-line field (id=2), even though listed in tab_text_targets, keeps Tab focus traversal (moves to button id=3).
	st_dispatch_key(t, &h, sdl.K_TAB)
	testing.expect_value(t, s.proposal_count, prev_proposals)
	testing.expect_value(t, s.commit_count, prev_commits)
	testing.expect(t, !h.text_edit.focused)
	testing.expect(t, h.focus.has_focus)
	testing.expect_value(t, h.focus.focused_id, dagda.Object_Id(3))

	// Shift+Tab from button returns to single-line field id=2.
	st_dispatch_key(t, &h, sdl.K_TAB, sdl.KMOD_LSHIFT)
	testing.expect(t, h.text_edit.focused)
	testing.expect_value(t, h.text_edit.active_id, dagda.Object_Id(2))

	// Enter in single-line field id=2 still does nothing (no hook, no commit).
	st_dispatch_key(t, &h, sdl.K_RETURN)
	testing.expect_value(t, s.proposal_count, prev_proposals)
	testing.expect_value(t, s.commit_count, prev_commits)
}

@(test)
test_structured_edit_sources_distinguishable :: proc(t: ^testing.T) {
	s: Structured_Test_App
	st_init(&s, "ab", "plain", "Title")
	defer st_destroy(&s)
	mc: Memory_Clipboard
	defer memory_clipboard_destroy(&mc)
	h: Host
	st_make_host(t, &h, &s, &mc)
	defer {
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.frame)
	}

	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, nil, h.frame, h.app.text_edit, 0, h.app.editable_text_targets, h.app.multiline_text_targets))
	s.next_decision = {kind = .Refuse} // observe proposals without mutating text

	// 1. Typed Return -> .Return
	st_dispatch_key(t, &h, sdl.K_RETURN)
	testing.expect_value(t, s.last_proposal.source, Text_Edit_Source.Return)
	testing.expect_value(t, s.last_proposal.inserted_text, "\n")
	testing.expect_value(t, s.last_proposal.proposed_text, "ab\n")
	testing.expect_value(t, s.last_proposal.range_start, 2)
	testing.expect_value(t, s.last_proposal.range_end, 2)
	testing.expect_value(t, s.commit_count, 0)

	// 2. Pasted single newline -> .Paste (distinguishable from .Return even though inserted_text and proposed_text match!)
	testing.expect(t, clipboard_set(h.clipboard, "\n"))
	st_dispatch_key(t, &h, sdl.K_V, primary_modifier())
	testing.expect_value(t, s.last_proposal.source, Text_Edit_Source.Paste)
	testing.expect_value(t, s.last_proposal.inserted_text, "\n")
	testing.expect_value(t, s.last_proposal.proposed_text, "ab\n")
	testing.expect_value(t, s.commit_count, 0)

	// 3. Ordinary typing -> .Typing
	st_dispatch_text(t, &h, "x")
	testing.expect_value(t, s.last_proposal.source, Text_Edit_Source.Typing)
	testing.expect_value(t, s.last_proposal.inserted_text, "x")
	testing.expect_value(t, s.commit_count, 0)

	// 4. IME composition: keys are swallowed while composing; final TEXT_INPUT -> .IME_Commit (even if it contains "\n").
	st_dispatch_preedit(t, &h, "kanji", 0, 5)
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	prev_proposals := s.proposal_count

	// Active IME precedence: Tab, Shift+Tab, Enter do NOT invoke hook or move focus!
	st_dispatch_key(t, &h, sdl.K_TAB)
	st_dispatch_key(t, &h, sdl.K_TAB, sdl.KMOD_LSHIFT)
	st_dispatch_key(t, &h, sdl.K_RETURN)
	testing.expect_value(t, s.proposal_count, prev_proposals)
	testing.expect(t, h.text_edit.focused)
	testing.expect_value(t, h.text_edit.active_id, dagda.Object_Id(0))
	testing.expect(t, dagda.is_composing(&h.text_edit.session))

	// Refused IME final preserves active composition for retry.
	st_dispatch_text(t, &h, "\n")
	testing.expect_value(t, s.last_proposal.source, Text_Edit_Source.IME_Commit)
	testing.expect_value(t, s.last_proposal.inserted_text, "\n")
	testing.expect_value(t, s.commit_count, 0)
	testing.expect(t, dagda.is_composing(&h.text_edit.session))

	// Accepted/replaced IME final commits once and ends composition.
	s.next_decision = {kind = .Replace, text = "ab漢", caret = len("ab漢")}
	st_dispatch_text(t, &h, "漢")
	testing.expect_value(t, s.last_proposal.source, Text_Edit_Source.IME_Commit)
	testing.expect_value(t, s.commit_count, 1)
	testing.expect_value(t, s.body, "ab漢")
	testing.expect(t, !dagda.is_composing(&h.text_edit.session))
	testing.expect_value(t, h.text_edit.session.caret, len("ab漢"))

	// 5. Backspace, Delete, and Cut sources.
	s.next_decision = {kind = .Refuse}
	st_dispatch_key(t, &h, sdl.K_BACKSPACE)
	testing.expect_value(t, s.last_proposal.source, Text_Edit_Source.Backspace)
	testing.expect_value(t, s.last_proposal.range_start, 2)
	testing.expect_value(t, s.last_proposal.range_end, len("ab漢"))

	dagda.set_caret(&h.text_edit.session, s.body, 0, false)
	st_dispatch_key(t, &h, sdl.K_DELETE)
	testing.expect_value(t, s.last_proposal.source, Text_Edit_Source.Delete)
	testing.expect_value(t, s.last_proposal.range_start, 0)
	testing.expect_value(t, s.last_proposal.range_end, 1)

	// Refused Cut must not overwrite clipboard or commit.
	testing.expect(t, clipboard_set(h.clipboard, "keep-me"))
	dagda.select_all(&h.text_edit.session, s.body)
	st_dispatch_key(t, &h, sdl.K_X, primary_modifier())
	testing.expect_value(t, s.last_proposal.source, Text_Edit_Source.Cut)
	testing.expect_value(t, s.commit_count, 1)
	clip_after, clip_ok := clipboard_get(h.clipboard)
	defer delete(clip_after)
	testing.expect(t, clip_ok)
	testing.expect_value(t, clip_after, "keep-me")
}

@(test)
test_structured_edit_directional_selection_and_undo :: proc(t: ^testing.T) {
	s: Structured_Test_App
	st_init(&s, "- a", "plain", "Title")
	defer st_destroy(&s)
	mc: Memory_Clipboard
	defer memory_clipboard_destroy(&mc)
	h: Host
	st_make_host(t, &h, &s, &mc)
	defer {
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.frame)
	}

	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, nil, h.frame, h.app.text_edit, 0, h.app.editable_text_targets, h.app.multiline_text_targets))

	// Forward selection after rebuild (anchor=2, caret=5).
	s.next_decision = {kind = .Replace, text = "  - a", anchor = 2, caret = 5, has_selection = true}
	st_dispatch_key(t, &h, sdl.K_TAB)
	testing.expect_value(t, s.commit_count, 1)
	testing.expect_value(t, len(s.body_undo), 1)
	testing.expect_value(t, s.body, "  - a")
	testing.expect_value(t, h.text_edit.session.anchor, 2)
	testing.expect_value(t, h.text_edit.session.caret, 5)

	// Shift+Left shrinks forward selection from caret end (5 -> 4), keeping anchor=2.
	st_dispatch_key(t, &h, sdl.K_LEFT, sdl.KMOD_LSHIFT)
	testing.expect_value(t, h.text_edit.session.anchor, 2)
	testing.expect_value(t, h.text_edit.session.caret, 4)

	// Backward selection after rebuild (anchor=5, caret=2).
	s.next_decision = {kind = .Replace, text = "  - b", anchor = 5, caret = 2, has_selection = true}
	st_dispatch_key(t, &h, sdl.K_RETURN)
	testing.expect_value(t, s.commit_count, 2)
	testing.expect_value(t, len(s.body_undo), 2)
	testing.expect_value(t, s.body, "  - b")
	testing.expect_value(t, h.text_edit.session.anchor, 5)
	testing.expect_value(t, h.text_edit.session.caret, 2)

	// Shift+Left extends backward selection from caret end (2 -> 1), keeping anchor=5.
	st_dispatch_key(t, &h, sdl.K_LEFT, sdl.KMOD_LSHIFT)
	testing.expect_value(t, h.text_edit.session.anchor, 5)
	testing.expect_value(t, h.text_edit.session.caret, 1)

	// Single undo step reverts the transformed edit completely.
	st_dispatch_key(t, &h, sdl.K_Z, primary_modifier())
	testing.expect_value(t, s.undo_count, 1)
	testing.expect_value(t, s.body, "  - a")
	st_dispatch_key(t, &h, sdl.K_Z, primary_modifier())
	testing.expect_value(t, s.undo_count, 2)
	testing.expect_value(t, s.body, "- a")
}

@(test)
test_structured_edit_validation_and_storage_lifetime :: proc(t: ^testing.T) {
	s: Structured_Test_App
	st_init(&s, "ab", "plain", "Title")
	defer st_destroy(&s)
	mc: Memory_Clipboard
	defer memory_clipboard_destroy(&mc)
	h: Host
	st_make_host(t, &h, &s, &mc)
	defer {
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.frame)
	}

	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, nil, h.frame, h.app.text_edit, 0, h.app.editable_text_targets, h.app.multiline_text_targets))

	// 1. Invalid UTF-8 -> refused, no commit.
	invalid_utf8_bytes := [3]u8{0xFF, 0xFE, 0xFD}
	s.next_decision = {kind = .Replace, text = string(invalid_utf8_bytes[:]), caret = 0}
	st_dispatch_key(t, &h, sdl.K_RETURN)
	testing.expect_value(t, s.commit_count, 0)
	testing.expect_value(t, s.body, "ab")

	// 2. CR in multiline replacement -> refused, no commit.
	s.next_decision = {kind = .Replace, text = "a\rb", caret = 1}
	st_dispatch_key(t, &h, sdl.K_RETURN)
	testing.expect_value(t, s.commit_count, 0)

	// 3. Out-of-range caret or anchor -> refused, no commit.
	s.next_decision = {kind = .Replace, text = "abc", caret = 4}
	st_dispatch_key(t, &h, sdl.K_RETURN)
	s.next_decision = {kind = .Replace, text = "abc", caret = -1}
	st_dispatch_key(t, &h, sdl.K_RETURN)
	s.next_decision = {kind = .Replace, text = "abc", anchor = 4, caret = 2, has_selection = true}
	st_dispatch_key(t, &h, sdl.K_RETURN)
	testing.expect_value(t, s.commit_count, 0)

	// 4. Mid-grapheme cluster boundary ("e\u0301" is 3 bytes: 'e' at 0, combining acute at 1..3).
	// Offset 1 splits the grapheme cluster; offset 2 splits the UTF-8 sequence. Both must be refused.
	combining := "e\u0301x"
	s.next_decision = {kind = .Replace, text = combining, caret = 1}
	st_dispatch_key(t, &h, sdl.K_RETURN)
	s.next_decision = {kind = .Replace, text = combining, caret = 2}
	st_dispatch_key(t, &h, sdl.K_RETURN)
	s.next_decision = {kind = .Replace, text = combining, anchor = 1, caret = 3, has_selection = true}
	st_dispatch_key(t, &h, sdl.K_RETURN)
	testing.expect_value(t, s.commit_count, 0)

	// Valid grapheme boundary (3) succeeds.
	s.next_decision = {kind = .Replace, text = combining, caret = 3}
	st_dispatch_key(t, &h, sdl.K_RETURN)
	testing.expect_value(t, s.commit_count, 1)
	testing.expect_value(t, s.body, combining)
	testing.expect_value(t, h.text_edit.session.caret, 3)

	// 5. Single-line field refuses LF in .Replace.
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, nil, h.frame, h.app.text_edit, 2, h.app.editable_text_targets, h.app.multiline_text_targets))
	s.next_decision = {kind = .Replace, text = "line1\nline2", caret = 5}
	st_dispatch_text(t, &h, "x")
	testing.expect_value(t, s.commit_count, 1)
	testing.expect_value(t, s.title, "Title")

	// 6. App-returned scratch storage poisoned inside on_commit: host must have cloned decision.text first.
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, nil, h.frame, h.app.text_edit, 0, h.app.editable_text_targets, h.app.multiline_text_targets))
	want := "- a\n- "
	copy(s.scratch_buf[:], want)
	s.scratch_len = len(want)
	s.use_scratch = true
	s.poison_in_commit = true
	s.next_decision = {kind = .Replace, caret = len(want)}
	st_dispatch_key(t, &h, sdl.K_RETURN)
	testing.expect_value(t, s.commit_count, 2)
	testing.expect_value(t, s.body, want)
	testing.expect_value(t, h.text_edit.session.caret, len(want))
	testing.expect_value(t, h.text_edit.session.anchor, len(want))
}

@(test)
test_structured_edit_with_sdl_window_events :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !sdl.Init({.VIDEO}) {
		testing.fail_now(t, "SDL_Init failed")
	}
	defer sdl.Quit()

	window := sdl.CreateWindow("Dagda Structured Edit Window Test", 640, 480, {})
	if window == nil {
		testing.fail_now(t, "SDL_CreateWindow failed")
	}
	defer sdl.DestroyWindow(window)

	s: Structured_Test_App
	st_init(&s, "- a", "plain", "Title")
	defer st_destroy(&s)
	mc: Memory_Clipboard
	defer memory_clipboard_destroy(&mc)

	h: Host
	st_make_host(t, &h, &s, &mc)
	h.window = window
	h.ime_window = window
	defer {
		host_clear_control_cstrs(&h)
		delete(h.queued_control_cstrs)
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.frame)
	}

	testing.expect(t, text_edit_focus_id(&h.text_edit, h.ime_window, nil, h.frame, h.app.text_edit, 0, h.app.editable_text_targets, h.app.multiline_text_targets))

	// Push real SDL events into SDL's event queue and drain them through the host dispatchers.
	s.next_decision = {kind = .Replace, text = "- a\n- ", caret = 6}
	testing.expect(t, push_sdl_key(window, "enter"))
	testing.expect(t, push_sdl_text_input(&h, "b"))

	// Drain Enter first, then switch decision to .Accept for "b".
	ev: sdl.Event
	enter_done := false
	for sdl.PollEvent(&ev) {
		#partial switch ev.type {
		case .KEY_DOWN, .KEY_UP:
			needs_rebuild, has_pending, pending := host_dispatch_key_event(&h, &ev)
			if needs_rebuild {
				testing.expect(t, host_rebuild_frame(&h))
				if has_pending {
					text_edit_apply_committed(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, &pending, h.app.editable_text_targets, h.app.multiline_text_targets)
				}
				enter_done = true
				s.next_decision = {kind = .Accept}
			}
		case .TEXT_INPUT, .TEXT_EDITING:
			testing.expect(t, host_dispatch_text_event(&h, &ev))
		}
	}
	host_clear_control_cstrs(&h)

	testing.expect(t, enter_done)
	testing.expect_value(t, s.body, "- a\n- b")
	testing.expect_value(t, h.text_edit.session.caret, len("- a\n- b"))
	testing.expect_value(t, s.commit_count, 2)
}
