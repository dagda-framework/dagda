package sdlhost

// Setting a field's selection from app code, and restoring a field, its
// selection and its scroll position after a non-modal panel such as a find
// bar (#290). docs/text-selection.md is the guide.
//
// - request_text_selection(id, anchor, caret) focuses a field and selects
//   [anchor, caret) in either direction, scrolling the caret into view.
// - save_text_focus() returns a Text_Focus_Snapshot of the focused field:
//   anchor, caret, scroll, and the text revision they belong to.
// - restore_text_snapshot(snapshot) puts it back, even after another field
//   (the find field) has had text focus in between.
// - Driver ops {"op":"text-selection"} (read) and {"op":"text-select"}.

import "core:fmt"
import "core:hash"
import "core:strings"
import "core:unicode/utf8"
import "dagda:dagda"
import "dagda:dagda/driver"

// Text_Focus_Snapshot is a field's text focus as save_text_focus saw it:
// the field, its selection (anchor and caret, UTF-8 byte offsets; caret <
// anchor is a backward selection), its scroll position, and the revision of
// its text (App.text_version_of when the field is versioned, else a hash of
// the text) so a restore can tell whether the text changed since. Plain
// data: keep it in your app state as long as you like.
Text_Focus_Snapshot :: struct {
	id:          dagda.Object_Id,
	anchor:      int,
	caret:       int,
	scroll:      [2]f32,
	has_scroll:  bool,
	text_len:    int,
	text_hash:   u64,
	version:     u64,
	has_version: bool,
}

// Why a selection request was refused, for the driver's reply.
@(private = "package")
Text_Select_Result :: enum {
	Ok,
	Not_Editable, // not an editable text target
	Not_Found,    // not in the frame
	Modal,        // outside the open modal
	Composing,    // an IME composition is active
}

@(private = "file")
text_select_result_name := [Text_Select_Result]string {
	.Ok           = "ok",
	.Not_Editable = "not_editable",
	.Not_Found    = "not_found",
	.Modal        = "modal",
	.Composing    = "composing",
}

// text_grapheme_ceil is the smallest grapheme boundary of s at or after
// offset, clamped to [0, len(s)].
@(private = "package")
text_grapheme_ceil :: proc(s: string, offset: int) -> int {
	floor := dagda.clamp_grapheme_boundary(s, offset)
	if floor >= offset || floor >= len(s) {
		return floor
	}
	it := utf8.decode_grapheme_iterator_make(s)
	for {
		_, g, ok := utf8.decode_grapheme_iterate(&it)
		if !ok {
			return len(s)
		}
		if g.byte_index >= offset {
			return g.byte_index
		}
	}
}

// text_selection_clamp clamps anchor and caret into text on grapheme
// boundaries without changing the selection's direction: the lower end
// rounds down and the upper end rounds up, so a partly covered grapheme is
// selected whole. A collapsed selection rounds down.
@(private = "package")
text_selection_clamp :: proc(text: string, anchor, caret: int) -> (a: int, c: int) {
	a = clamp(anchor, 0, len(text))
	c = clamp(caret, 0, len(text))
	switch {
	case a == c:
		a = dagda.clamp_grapheme_boundary(text, a)
		c = a
	case a < c:
		a = dagda.clamp_grapheme_boundary(text, a)
		c = text_grapheme_ceil(text, c)
	case:
		c = dagda.clamp_grapheme_boundary(text, c)
		a = text_grapheme_ceil(text, a)
	}
	return
}

@(private = "package")
host_text_revision :: proc(h: ^Host, id: dagda.Object_Id, text: string) -> (text_hash: u64, version: u64, has_version: bool) {
	text_hash = hash.fnv64a(transmute([]u8)text)
	if h.app.text_version_of != nil {
		version, has_version = h.app.text_version_of(h.app.user_data, id)
	}
	return
}

// host_text_select_check reports whether field id may take a selection now.
@(private = "package")
host_text_select_check :: proc(h: ^Host, id: dagda.Object_Id) -> Text_Select_Result {
	if dagda.is_composing(&h.text_edit.session) {
		return .Composing
	}
	if !h.app.text_edit.enabled || !text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, id) {
		return .Not_Editable
	}
	if _, found := dagda.find(h.frame, id); !found {
		return .Not_Found
	}
	if !host_in_modal(h, id) {
		return .Modal
	}
	return .Ok
}

// host_apply_text_snapshot focuses snap.id with snap's selection, against
// the current frame: the rebuilt frame for a queued request, the live one
// for the driver's text-select. With has_scroll and an unchanged revision
// the field's scroll position is put back exactly; otherwise the offsets are clamped to
// the current text and the field keeps its own scroll position, moved only
// as far as needed to show the caret.
@(private = "package")
host_apply_text_snapshot :: proc(h: ^Host, snap: Text_Focus_Snapshot) -> Text_Select_Result {
	if res := host_text_select_check(h, snap.id); res != .Ok {
		return res
	}
	el, _ := dagda.find(h.frame, snap.id)
	te := &h.text_edit
	cfg := h.app.text_edit
	prior := te.scroll_offsets[snap.id]
	_, had_prior := te.scroll_offsets[snap.id]
	if !(te.focused && te.active_id == snap.id) {
		_ = label_sel_clear(&h.label_sel)
		_ = focus_clear(&h.focus)
		if !text_edit_focus_id(te, h.ime_window, &h.font, h.frame, cfg, snap.id, h.app.editable_text_targets, h.app.multiline_text_targets) {
			return .Not_Editable
		}
	}
	text_hash, version, has_version := host_text_revision(h, snap.id, el.text)
	same := snap.has_scroll && len(el.text) == snap.text_len && text_hash == snap.text_hash &&
		has_version == snap.has_version && (!has_version || version == snap.version)
	a, c := text_selection_clamp(el.text, snap.anchor, snap.caret)
	te.session.anchor = a
	te.session.caret = c
	te.has_preferred_x = false
	te.affinity = .Auto
	switch {
	case same:
		te.scroll_offsets[snap.id] = snap.scroll
	case had_prior:
		te.scroll_offsets[snap.id] = prior
	case snap.has_scroll:
		te.scroll_offsets[snap.id] = snap.scroll
	}
	text_edit_update_ime_area(te, h.ime_window, &h.font, h.frame, cfg, h.app.editable_text_targets, h.app.multiline_text_targets)
	h.needs_redraw = true
	return .Ok
}

// request_text_selection asks the host to give editable field id text focus
// with [anchor, caret) selected (#290): for example a find bar showing a
// match. anchor and caret are UTF-8 byte offsets into the field's committed
// text; caret < anchor selects backward, anchor == caret places the caret.
// Offsets are clamped to the text and to grapheme boundaries, keeping the
// direction and rounding outward, and the field scrolls only as far as
// needed to show the caret.
//
// Call it from the same host-thread callbacks as request_text_focus,
// including a builder. It returns false, changing nothing, when id is not an
// editable field, while an IME composition is active in any field, or
// outside such a callback. Otherwise it is queued and applies on the rebuild
// that follows the callback (a builder's request, on the rebuild running
// it); a callback that asks for no rebuild drops it. Like request_text_focus
// it is checked against that rebuilt frame, not the current one (#306), so
// it reaches a field the same callback shows, such as a match on a slide it
// selects or in a pane it opens. There it does nothing, leaving focus and
// selection as they were, if id is not in the new frame, is outside a modal
// open in it, or a composition has started; otherwise the offsets are
// clamped against the field's text in that frame. App.on_text_selection
// and App.on_focus_change hear the result as they would a person's
// selection, and hear nothing when it did not apply. The last
// request_text_selection, restore_text_snapshot, request_text_focus or
// request_focus of a callback wins.
request_text_selection :: proc(id: dagda.Object_Id, anchor, caret: int) -> bool {
	return host_queue_text_snapshot(callback_host, {id = id, anchor = anchor, caret = caret})
}

// save_text_focus returns a snapshot of the focused field's text focus:
// its ID, selection, scroll position and text revision. ok is false when no
// field has text focus, during an IME composition (the preedit is not part
// of a selection), or off the host thread. It reads the frame on screen, so
// it also returns false inside a builder, where that frame is already
// released: call it from a callback. Take it before a non-modal panel
// such as a find bar takes text focus, and give it to restore_text_snapshot
// when the panel closes.
save_text_focus :: proc() -> (snapshot: Text_Focus_Snapshot, ok: bool) {
	h := callback_host
	if h == nil {
		h = dispatch_host
	}
	if h == nil {
		return {}, false
	}
	te := &h.text_edit
	if !te.focused || dagda.is_composing(&te.session) {
		return {}, false
	}
	el, found := dagda.find(h.frame, te.active_id)
	if !found {
		return {}, false
	}
	return host_text_snapshot_of(h, te.active_id, el.text), true
}

@(private = "package")
host_text_snapshot_of :: proc(h: ^Host, id: dagda.Object_Id, text: string) -> Text_Focus_Snapshot {
	te := &h.text_edit
	s := Text_Focus_Snapshot{id = id, anchor = te.session.anchor, caret = te.session.caret, text_len = len(text)}
	s.scroll, s.has_scroll = te.scroll_offsets[id]
	s.text_hash, s.version, s.has_version = host_text_revision(h, id, text)
	return s
}

// restore_text_snapshot puts back a snapshot from save_text_focus: the field
// takes text focus with its selection, in the same direction. If the field's
// text revision is unchanged its scroll position is restored exactly;
// otherwise (the text was edited, for example by Replace) anchor and caret
// are clamped to the new text on grapheme boundaries and the caret is
// scrolled into view. The rules, timing and return value are those of
// request_text_selection: the field need only be in the frame rebuilt after
// the callback, so a callback that goes back to the slide the snapshot was
// taken on can restore it. Unlike restore_text_focus it works after another
// field (the find field) has had text focus.
restore_text_snapshot :: proc(snapshot: Text_Focus_Snapshot) -> bool {
	return host_queue_text_snapshot(callback_host, snapshot)
}

// host_queue_text_snapshot queues a selection request for the rebuild that
// follows the callback. Only what does not depend on the frame is checked
// here: the frame the field will be in is the rebuilt one, which does not
// exist yet (and inside a builder the old one is already gone). Presence,
// the modal trap, composition and clamping are checked again when
// host_apply_focus_request applies it, as for request_text_focus (#306).
@(private = "file")
host_queue_text_snapshot :: proc(h: ^Host, snap: Text_Focus_Snapshot) -> bool {
	if h == nil || !h.focus_restore_scope {
		return false
	}
	if dagda.is_composing(&h.text_edit.session) {
		return false
	}
	if !text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, snap.id) {
		return false
	}
	host_clear_pending_focus_requests(h)
	h.has_focus_request = true
	h.focus_request_id = snap.id
	h.focus_request_selection = true
	h.focus_request_snapshot = snap
	return true
}

@(private = "file")
write_selection_json :: proc(b: ^strings.Builder, h: ^Host) {
	sel := host_text_selection(h)
	if sel.active {
		scroll := h.text_edit.scroll_offsets[sel.id]
		fmt.sbprintf(b, `{{"ok":true,"active":true,"id":%d,"anchor":%d,"caret":%d,"composing":%v,"scroll":[%.2f,%.2f]}}`,
			u64(sel.id), sel.anchor, sel.caret, sel.composing, scroll[0], scroll[1])
		return
	}
	if h.label_sel.active {
		fmt.sbprintf(b, `{{"ok":true,"active":true,"id":%d,"anchor":%d,"caret":%d,"composing":false,"scroll":[0.00,0.00],"readonly":true,"anchor_id":%d,"focus_id":%d,"text":`,
			u64(h.label_sel.focus.id), h.label_sel.anchor.offset, h.label_sel.focus.offset,
			u64(h.label_sel.anchor.id), u64(h.label_sel.focus.id))
		text, has_text := label_sel_selected_text(h)
		defer if has_text { delete(text) }
		driver.write_json_string(b, has_text ? text : "")
		ranges := make([dynamic]Label_Sel_Range, 0, 4)
		defer delete(ranges)
		label_sel_ranges(h, &ranges)
		strings.write_string(b, `,"ranges":[`)
		for r, i in ranges {
			if i > 0 {
				strings.write_byte(b, ',')
			}
			fmt.sbprintf(b, `{{"id":%d,"start":%d,"end":%d}}`, u64(r.id), r.start, r.end)
		}
		strings.write_string(b, `]}`)
		return
	}
	strings.write_string(b, `{"ok":true,"active":false}`)
}

// host_text_selection_op answers the driver ops
//
//   {"op":"text-selection"}  Read. The focused field's selection and scroll,
//     or the active read-only label selection (#341):
//     {"ok":true,"active":true,"id":10,"anchor":0,"caret":2,"composing":false,"scroll":[0.00,40.00]}
//     {"ok":true,"active":false}
//   {"op":"text-select","id":N,"anchor":A,"caret":C[,"focus_id":M]}  Mutate.
//     Sets selection on editable field N (rules of request_text_selection) or
//     on selectable read-only label N (or across labels N..M when "focus_id"
//     is supplied, #341); the reply is the resulting selection, or
//     {"ok":false,"error":"Selection_Refused","reason":R} with R one of
//     not_editable, not_found, modal, composing. Offsets are non-negative
//     integers (anything else is Malformed_Request).
@(private = "package")
host_text_selection_op :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (reply: string, applied: bool) {
	h := (^Host)(ctx)
	b: strings.Builder
	strings.builder_init(&b)
	if req.op == "text-selection" {
		write_selection_json(&b, h)
		return strings.to_string(b), false
	}
	raw_id, found_id, ok_id := driver.extract_top_level_u64(req.line, "id")
	raw_a, found_a, ok_a := driver.extract_top_level_u64(req.line, "anchor")
	raw_c, found_c, ok_c := driver.extract_top_level_u64(req.line, "caret")
	raw_fid, found_fid, ok_fid := driver.extract_top_level_u64(req.line, "focus_id")
	if !found_id || !ok_id || !found_a || !ok_a || !found_c || !ok_c || raw_a > u64(max(int)) || raw_c > u64(max(int)) || (found_fid && !ok_fid) {
		strings.builder_destroy(&b)
		return driver.reply_error("Malformed_Request"), false
	}
	anchor_id := dagda.Object_Id(raw_id)
	focus_id := found_fid ? dagda.Object_Id(raw_fid) : anchor_id
	res: Text_Select_Result
	if !found_fid && h.app.text_edit.enabled && text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, anchor_id) {
		res = host_apply_text_snapshot(h, {id = anchor_id, anchor = int(raw_a), caret = int(raw_c)})
	} else if dagda.text_selectable(h.frame, anchor_id) || (found_fid && dagda.text_selectable(h.frame, focus_id)) || label_sel_is_virtual_id(h, anchor_id) {
		res = host_apply_label_selection(h, anchor_id, int(raw_a), focus_id, int(raw_c))
	} else {
		res = host_apply_text_snapshot(h, {id = anchor_id, anchor = int(raw_a), caret = int(raw_c)})
	}
	if res != .Ok {
		strings.write_string(&b, `{"ok":false,"error":"Selection_Refused","reason":`)
		driver.write_json_string(&b, text_select_result_name[res])
		strings.write_byte(&b, '}')
		return strings.to_string(b), false
	}
	write_selection_json(&b, h)
	return strings.to_string(b), true
}
