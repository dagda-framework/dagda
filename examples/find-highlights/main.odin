// find-highlights shows per-run background colours (#291): a find bar keeps
// text focus in its search field while every match is highlighted, in a
// read-only notes label and in an unfocused editable slide field, with the
// current match in a stronger colour. Next moves the current match without
// taking focus from the search field.
//
// Highlights are ordinary Text_Style_Span values with style.background, so
// the app rebuilds them on every change (here, each keystroke in the search
// field) without any layout cost: backgrounds never move a glyph.
//
// Build with -define:VERIFY_LOW_CONTRAST=true to leave the match text in the
// field's default light colour on the yellow highlight, which `dagda verify`
// reports as text_contrast.
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:unicode/utf8"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

VERIFY_LOW_CONTRAST :: #config(VERIFY_LOW_CONTRAST, false)

QUERY_ID :: dagda.Object_Id(10)
NEXT_ID :: dagda.Object_Id(11)
STATUS_ID :: dagda.Object_Id(12)
NOTES_ID :: dagda.Object_Id(20)
SLIDE_ID :: dagda.Object_Id(21)

MATCH_BG :: dagda.Color{255, 226, 92, 255}   // every match
CURRENT_BG :: dagda.Color{255, 150, 50, 255} // the current match
MATCH_INK :: dagda.Color{20, 20, 20, 255}    // readable on both

NOTES_TEXT :: "Quarterly notes: the harbour project needs a second crane. Ask the harbour master before the board meets."
SLIDE_TEXT :: "Slide 3: Harbour expansion\nNew crane in spring; harbour traffic up 12%."
INITIAL_QUERY :: "harbour"

Find_App :: struct {
	query:      string,
	slide:      string,
	current:    int, // index of the current match across notes then slide
	total:      int,
	notes_hits: int,
	notes_spans: [dynamic]dagda.Text_Style_Span,
	slide_spans: [dynamic]dagda.Text_Style_Span,
	styled:     [2]dagda.Styled_Text_Entry,
	editable:   [2]dagda.Object_Id,
	multiline:  [1]dagda.Object_Id,
	wrap:       [2]dagda.Object_Id,
	elements:   [5]dagda.Canvas_Element,
	status:     [64]u8,
	a11y:       [2]sdlhost.Accessibility_Node,
}

// find_matches appends one span per case-insensitive (ASCII) match of query
// in text, starting the match count at first.
find_matches :: proc(a: ^Find_App, text: string, out: ^[dynamic]dagda.Text_Style_Span, first: int) -> int {
	clear(out)
	if len(a.query) == 0 {
		return 0
	}
	lower_text := strings.to_lower(text, context.temp_allocator)
	lower_query := strings.to_lower(a.query, context.temp_allocator)
	n := 0
	for at := 0; at + len(lower_query) <= len(lower_text); {
		i := strings.index(lower_text[at:], lower_query)
		if i < 0 {
			break
		}
		start := at + i
		bg := first + n == a.current ? CURRENT_BG : MATCH_BG
		style := dagda.Text_Style{background = bg}
		when !VERIFY_LOW_CONTRAST {
			style.color = MATCH_INK
		}
		append(out, dagda.Text_Style_Span{start = start, end = start + len(lower_query), style = style})
		n += 1
		at = start + len(lower_query)
	}
	return n
}

refresh :: proc(a: ^Find_App) {
	// Count first, so the current match wraps around before it is marked.
	a.notes_hits = find_matches(a, NOTES_TEXT, &a.notes_spans, 0)
	slide_hits := find_matches(a, a.slide, &a.slide_spans, a.notes_hits)
	a.total = a.notes_hits + slide_hits
	if a.total > 0 && a.current >= a.total {
		a.current = 0
		a.notes_hits = find_matches(a, NOTES_TEXT, &a.notes_spans, 0)
		_ = find_matches(a, a.slide, &a.slide_spans, a.notes_hits)
	}
	fmt.printf("MATCHES query=%s notes=%d slide=%d current=%d\n", a.query, a.notes_hits, slide_hits, a.total > 0 ? a.current : -1)
	_ = os.flush(os.stdout)
}

find_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^Find_App)(user_data)
	status := a.total == 0 ? "No matches" : fmt.bprintf(a.status[:], "Match %d of %d", a.current + 1, a.total)
	a.elements = {
		{info = {id = QUERY_ID, role = "find.query"}, kind = .Label, text = a.query, bounds = {20, 20, 380, 44}},
		{info = {id = NEXT_ID, role = "find.next"}, kind = .Button, text = "Next", bounds = {410, 20, 90, 44}},
		{info = {id = STATUS_ID, role = "find.status"}, kind = .Label, text = status, bounds = {20, 72, 480, 32}},
		{info = {id = NOTES_ID, role = "doc.notes"}, kind = .Label, text = NOTES_TEXT, bounds = {20, 112, 280, 228}},
		{info = {id = SLIDE_ID, role = "doc.slide"}, kind = .Label, text = a.slide, bounds = {320, 112, 260, 228}},
	}
	// The spans are rebuilt on every change; the host copies them on each
	// rebuild, so refreshing the entries here is enough.
	a.styled = {
		{id = NOTES_ID, spans = a.notes_spans[:]},
		{id = SLIDE_ID, spans = a.slide_spans[:]},
	}
	return {size = {600, 360}, elements = a.elements[:]}
}

find_commit :: proc(user_data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	a := (^Find_App)(user_data)
	if !utf8.valid_string(text) {
		return false
	}
	switch id {
	case QUERY_ID:
		if strings.contains_rune(text, '\n') {
			return false
		}
		delete(a.query)
		a.query = strings.clone(text)
		a.current = 0
	case SLIDE_ID:
		delete(a.slide)
		a.slide = strings.clone(text)
	case:
		return false
	}
	refresh(a)
	return true
}

find_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	a := (^Find_App)(user_data)
	if id != NEXT_ID || action != .Activate {
		return false
	}
	if a.total > 0 {
		a.current = (a.current + 1) % a.total
	}
	refresh(a)
	return true
}

// Pressing Next keeps the caret in the search field, as a find bar does.
find_keep_focus :: proc(user_data: rawptr, hit: sdlhost.Hover_Event) -> bool {
	return hit.has_target && hit.target_id == NEXT_ID
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: find-highlights [--size WxH] [--socket <path>] [--control-stdin]")
		os.exit(2)
	}
	state := Find_App{
		query     = strings.clone(INITIAL_QUERY),
		slide     = strings.clone(SLIDE_TEXT),
		editable  = {QUERY_ID, SLIDE_ID},
		multiline = {SLIDE_ID},
		wrap      = {NOTES_ID, SLIDE_ID},
		a11y      = {{id = QUERY_ID, name = "Find"}, {id = SLIDE_ID, name = "Slide text"}},
	}
	defer {
		delete(state.query)
		delete(state.slide)
		delete(state.notes_spans)
		delete(state.slide_spans)
	}
	refresh(&state)

	app := sdlhost.App{
		title                    = "Dagda — Find Highlights",
		width                    = 600,
		height                   = 360,
		user_data                = &state,
		canvas                   = find_canvas,
		handle                   = find_handle,
		text_edit                = {enabled = true, on_commit = find_commit},
		editable_text_targets    = state.editable[:],
		multiline_text_targets   = state.multiline[:],
		wrap_text_targets        = state.wrap[:],
		styled_texts             = state.styled[:],
		keep_text_focus_on_press = find_keep_focus,
		accessibility_nodes      = state.a11y[:],
	}
	fmt.println("READY")
	_ = os.flush(os.stdout)
	if code := sdlhost.run(app, opts); code != 0 {
		os.exit(code)
	}
}
