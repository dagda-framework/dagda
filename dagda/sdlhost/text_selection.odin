package sdlhost

import "core:unicode/utf8"
import "dagda:dagda"

// Text_Selection is the focused editable field's selection as reported to
// App.on_text_selection.
//
// active is false when no editable field has text focus; the other fields are
// then zero. id may be zero, which is a valid element ID, so test active.
//
// anchor and caret are UTF-8 byte offsets into the field's committed text, on
// grapheme boundaries. anchor is where the selection started and caret is the
// moving end, so caret < anchor is a backward selection. anchor == caret is a
// collapsed selection: the insertion point for the next typed text.
//
// An IME preedit is never part of anchor and caret. While composing is true,
// preedit_start and preedit_end are UTF-8 byte offsets into the preedit text
// itself (the IME's cursor or target clause); they are zero otherwise.
Text_Selection :: struct {
	active:        bool,
	id:            dagda.Object_Id,
	anchor:        int,
	caret:         int,
	composing:     bool,
	preedit_start: int,
	preedit_end:   int,
}

@(private = "file")
rune_to_byte_offset :: proc(s: string, runes: int) -> int {
	if runes <= 0 {
		return 0
	}
	n := 0
	for _, i in s {
		if n == runes {
			return i
		}
		n += 1
	}
	return len(s)
}

@(private = "package")
host_text_selection :: proc(h: ^Host) -> Text_Selection {
	te := &h.text_edit
	if !te.focused {
		return {}
	}
	sel := Text_Selection{active = true, id = te.active_id, anchor = te.session.anchor, caret = te.session.caret}
	if dagda.is_composing(&te.session) {
		p := te.session.preedit
		start := clamp(te.session.preedit_start, 0, utf8.rune_count_in_string(p))
		sel.composing = true
		sel.preedit_start = rune_to_byte_offset(p, start)
		sel.preedit_end = rune_to_byte_offset(p, start + max(te.session.preedit_length, 0))
	}
	return sel
}

// Bounds the notify-and-rebuild cycle when an app's rebuild keeps moving the
// selection. A value left unreported here is reported at the next sync.
@(private = "file")
SELECTION_SYNC_LIMIT :: 4

// host_sync_text_selection reports focus changes (host_sync_focus), then a
// changed selection to
// App.on_text_selection and rebuilds when the observer asks for it. The run
// loop calls it after every dispatched event, rebuild wake, driver poll, and
// control-stdin batch, and host_rebuild_cb calls it after each applied driver
// command, before the next pipelined command is dispatched. It returns false
// only if a requested rebuild failed.
@(private = "package")
host_sync_text_selection :: proc(h: ^Host) -> bool {
	// Focus notifications (#179) run at the same points, first.
	if !host_sync_focus(h) {
		return false
	}
	if h.app.on_text_selection == nil {
		return true
	}
	prev_host := dispatch_host
	dispatch_host = h
	defer dispatch_host = prev_host
	for _ in 0 ..< SELECTION_SYNC_LIMIT {
		current := host_text_selection(h)
		if current == h.reported_selection {
			return true
		}
		h.reported_selection = current
		if !h.app.on_text_selection(h.app.user_data, current) {
			return true
		}
		if !host_rebuild_frame(h) {
			return false
		}
	}
	return true
}
