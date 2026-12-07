#+test
package sdlhost

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Issue #102: Dagda's half of the styled editing contract. The app owns
// spans; the host keeps the editing session.

@(private = "file")
SE_FIELD :: dagda.Object_Id(0)

@(private = "file")
SE_App :: struct {
	text:     string,
	spans:    [2]dagda.Text_Style_Span,
	n_spans:  int,
	styled:   [1]dagda.Styled_Text_Entry,
	ids:      [1]dagda.Object_Id,
	elements: [1]dagda.Canvas_Element,
	events:   [dynamic]string,
}

@(private = "file")
se_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^SE_App)(user_data)
	a.styled = {{id = SE_FIELD, spans = a.spans[:a.n_spans]}}
	a.elements = {{info = {id = SE_FIELD, role = "doc"}, kind = .Label, text = a.text, bounds = {x = 40, y = 40, width = 560, height = 80}}}
	return {size = {width = 640, height = 480}, elements = a.elements[:]}
}

@(private = "file")
se_commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	a := (^SE_App)(user_data)
	append(&a.events, fmt.aprintf("commit %s", new_text))
	delete(a.text)
	a.text = strings.clone(new_text)
	return true
}

@(private = "file")
se_composition :: proc(user_data: rawptr, id: dagda.Object_Id, composing: bool) {
	a := (^SE_App)(user_data)
	append(&a.events, strings.clone(composing ? "start" : "end"))
}

@(private = "file")
se_text :: proc(t: ^testing.T, h: ^Host, kind: sdl.EventType, text: cstring) {
	ev: sdl.Event
	ev.type = kind
	if kind == .TEXT_EDITING {
		ev.edit.text, ev.edit.start, ev.edit.length = text, 0, 2
	} else {
		ev.text.text = text
	}
	testing.expect(t, host_dispatch_text_event(h, &ev))
}

@(test)
test_styled_edit_style_only_rebuild_keeps_composition :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a := SE_App{text = strings.clone("Sales grew 20%"), ids = {SE_FIELD}}
	a.spans = {{start = 11, end = 14, style = {bold = true}}, {start = 0, end = 5, style = {italic = true}}}
	a.n_spans = 1
	defer {
		delete(a.text)
		for e in a.events { delete(e) }
		delete(a.events)
	}
	h := Host{
		app = App{
			title                 = "Styled Edit Test",
			width                 = 640,
			height                = 480,
			user_data             = &a,
			canvas                = se_canvas,
			text_edit             = {enabled = true, on_commit = se_commit},
			editable_text_targets = a.ids[:],
			on_composition        = se_composition,
			styled_texts          = a.styled[:],
		},
		viewport = {width = 640, height = 480},
	}
	h.menu.highlighted = -1
	defer {
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		font_destroy(&h.font)
		delete(h.styled_texts)
		delete(h.styled_text_spans)
		delete(h.styled_text_aligns)
	}
	if !testing.expect(t, font_init(&h.font)) { return }
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, SE_FIELD, h.app.editable_text_targets))
	dagda.set_caret(&h.text_edit.session, a.text, 11, false) // the plain/bold boundary

	se_text(t, &h, .TEXT_EDITING, "日本")
	testing.expect(t, dagda.is_composing(&h.text_edit.session))

	// Style-only rebuilds: add a span, then change the bold one. The
	// committed text and caret are unchanged, so the composition survives.
	a.n_spans = 2
	testing.expect(t, host_rebuild_frame(&h))
	a.spans[0].style = {bold = true, underline = true}
	testing.expect(t, host_rebuild_frame(&h))
	entry, styled := dagda.styled_text_of(h.frame, SE_FIELD)
	testing.expect(t, styled)
	testing.expect_value(t, len(entry.spans), 2)
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	testing.expect_value(t, h.text_edit.session.preedit, "日本")
	testing.expect_value(t, h.text_edit.session.caret, 11)
	testing.expect_value(t, len(a.events), 1)

	// Accept once: one commit, then the composition ends.
	se_text(t, &h, .TEXT_INPUT, "日本")
	testing.expect(t, !dagda.is_composing(&h.text_edit.session))
	testing.expect_value(t, a.text, "Sales grew 日本20%")
	testing.expect_value(t, h.text_edit.session.caret, 17)
	want := [?]string{"start", "commit Sales grew 日本20%", "end"}
	testing.expect_value(t, len(a.events), len(want))
	for w, i in want {
		if i < len(a.events) { testing.expect_value(t, a.events[i], w) }
	}

	// A separate composition cancelled by Escape commits nothing.
	se_text(t, &h, .TEXT_EDITING, "日本")
	esc: sdl.Event
	esc.type = .KEY_DOWN
	esc.key.key = sdl.K_ESCAPE
	_, _, _ = host_dispatch_key_event(&h, &esc)
	testing.expect(t, !dagda.is_composing(&h.text_edit.session))
	testing.expect_value(t, a.text, "Sales grew 日本20%")
	testing.expect_value(t, h.text_edit.session.caret, 17)
	testing.expect_value(t, len(a.events), 5)
	if len(a.events) == 5 {
		testing.expect_value(t, a.events[3], "start")
		testing.expect_value(t, a.events[4], "end")
	}
}
