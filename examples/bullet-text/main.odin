// bullet-text demonstrates opt-in Tab/Shift+Tab editing and the pre-commit
// hook (App.tab_text_targets and App.on_text_before_commit) with bullet list
// policy kept entirely in the application.
//
// One window holds:
//   - id=1: multiline bullet body (opted into Tab/Shift+Tab + bullet policy)
//   - id=2: plain multiline field (unopted: Tab traverses focus, Enter is plain)
//   - id=3: single-line title (unopted: Tab traverses focus, Enter ignored)
//   - id=4: Clear button (Tab stop)
//   - id=5: status label
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

BULLET_ID :: dagda.Object_Id(1)
PLAIN_ID  :: dagda.Object_Id(2)
TITLE_ID  :: dagda.Object_Id(3)
BTN_ID    :: dagda.Object_Id(4)
STATUS_ID :: dagda.Object_Id(5)

Field :: struct {
	text: string,
	rev:  dagda.Revision,
	undo: [dynamic]string,
}

Bullet_App :: struct {
	bullet:        Field,
	plain:         Field,
	title:         Field,
	max_lines:     int,
	editable_ids:  [3]dagda.Object_Id,
	multiline_ids: [2]dagda.Object_Id,
	tab_ids:       [1]dagda.Object_Id,
	allocator:     mem.Allocator,
	scratch:       strings.Builder,
	status_buf:    [96]u8,
	elements:      [5]dagda.Canvas_Element,
}

bullet_app_init :: proc(a: ^Bullet_App, initial_body: string, max_lines := 0, allocator := context.allocator) {
	a^ = {
		max_lines     = max_lines,
		editable_ids  = {BULLET_ID, PLAIN_ID, TITLE_ID},
		multiline_ids = {BULLET_ID, PLAIN_ID},
		tab_ids       = {BULLET_ID},
		allocator     = allocator,
	}
	a.bullet.text = strings.clone(initial_body, allocator)
	a.plain.text = strings.clone("plain", allocator)
	a.title.text = strings.clone("Title", allocator)
	a.bullet.undo.allocator = allocator
	a.plain.undo.allocator = allocator
	a.title.undo.allocator = allocator
	a.scratch = strings.builder_make(allocator)
}

bullet_app_destroy :: proc(a: ^Bullet_App) {
	alloc := a.allocator.procedure != nil ? a.allocator : context.allocator
	delete(a.bullet.text, alloc)
	for prev in a.bullet.undo { delete(prev, alloc) }
	delete(a.bullet.undo)
	delete(a.plain.text, alloc)
	for prev in a.plain.undo { delete(prev, alloc) }
	delete(a.plain.undo)
	delete(a.title.text, alloc)
	for prev in a.title.undo { delete(prev, alloc) }
	delete(a.title.undo)
	strings.builder_destroy(&a.scratch)
	a^ = {}
}

field_of :: proc(a: ^Bullet_App, id: dagda.Object_Id) -> ^Field {
	switch id {
	case BULLET_ID: return &a.bullet
	case PLAIN_ID:  return &a.plain
	case TITLE_ID:  return &a.title
	}
	return nil
}

line_count :: proc(s: string) -> int {
	return strings.count(s, "\n") + 1
}

parse_bullet_prefix :: proc(line: string) -> (indent: int, marker: string, ok: bool) {
	for indent < len(line) && line[indent] == ' ' {
		indent += 1
	}
	rest := line[indent:]
	if strings.has_prefix(rest, "- ") {
		return indent, "- ", true
	}
	if strings.has_prefix(rest, "• ") {
		return indent, "• ", true
	}
	return 0, "", false
}

// bullet_transform implements the app's bullet list policy using only the
// pre-commit proposal. Output text is written into out_buf (caller-owned scratch).
bullet_transform :: proc(proposal: sdlhost.Text_Edit_Proposal, max_lines: int, out_buf: ^strings.Builder) -> sdlhost.Text_Edit_Decision {
	if proposal.field_id != BULLET_ID {
		return {kind = .Accept}
	}
	if max_lines > 0 && proposal.source != .Tab && proposal.source != .Shift_Tab && line_count(proposal.proposed_text) > max_lines {
		return {kind = .Refuse}
	}

	strings.builder_reset(out_buf)
	cur := proposal.current_text

	switch proposal.source {
	case .Return:
		ls := dagda.line_start_offset(cur, proposal.range_start)
		le := dagda.line_end_offset(cur, proposal.range_start)
		indent, marker, is_bullet := parse_bullet_prefix(cur[ls:le])
		if !is_bullet {
			return {kind = .Accept}
		}
		prefix_len := indent + len(marker)
		// Pressing Return on an empty bullet line removes the marker and leaves an empty line.
		if proposal.range_start == proposal.range_end && proposal.range_end == le && le - ls == prefix_len {
			strings.write_string(out_buf, cur[:ls])
			strings.write_string(out_buf, cur[le:])
			return {
				kind  = .Replace,
				text  = strings.to_string(out_buf^),
				caret = ls,
			}
		}
		// If Return was pressed inside the leading indent/marker, fall back to plain newline.
		if proposal.range_start < ls + prefix_len {
			return {kind = .Accept}
		}
		// Otherwise continue the bullet at the same indentation level.
		strings.write_string(out_buf, cur[:proposal.range_start])
		strings.write_byte(out_buf, '\n')
		for _ in 0 ..< indent {
			strings.write_byte(out_buf, ' ')
		}
		strings.write_string(out_buf, marker)
		new_caret := strings.builder_len(out_buf^)
		strings.write_string(out_buf, cur[proposal.range_end:])
		return {
			kind  = .Replace,
			text  = strings.to_string(out_buf^),
			caret = new_caret,
		}

	case .Tab:
		first_ls := dagda.line_start_offset(cur, proposal.range_start)
		last_ls := dagda.line_start_offset(cur, proposal.range_end)
		new_anchor := proposal.anchor
		new_caret := proposal.caret

		pos := 0
		for {
			rel_nl := strings.index_byte(cur[pos:], '\n')
			line_end := rel_nl >= 0 ? pos + rel_nl : len(cur)
			if pos >= first_ls && pos <= last_ls {
				strings.write_string(out_buf, "  ")
				if proposal.anchor >= pos { new_anchor += 2 }
				if proposal.caret >= pos { new_caret += 2 }
			}
			strings.write_string(out_buf, cur[pos:line_end])
			if rel_nl < 0 {
				break
			}
			strings.write_byte(out_buf, '\n')
			pos = line_end + 1
		}
		return {
			kind          = .Replace,
			text          = strings.to_string(out_buf^),
			anchor        = new_anchor,
			caret         = new_caret,
			has_selection = proposal.anchor != proposal.caret,
		}

	case .Shift_Tab:
		first_ls := dagda.line_start_offset(cur, proposal.range_start)
		last_ls := dagda.line_start_offset(cur, proposal.range_end)
		new_anchor := proposal.anchor
		new_caret := proposal.caret
		total_removed := 0

		pos := 0
		for {
			rel_nl := strings.index_byte(cur[pos:], '\n')
			line_end := rel_nl >= 0 ? pos + rel_nl : len(cur)
			removed := 0
			if pos >= first_ls && pos <= last_ls {
				for removed < 2 && pos + removed < line_end && cur[pos + removed] == ' ' {
					removed += 1
				}
				if removed > 0 {
					total_removed += removed
					if proposal.anchor > pos {
						new_anchor -= min(removed, proposal.anchor - pos)
					}
					if proposal.caret > pos {
						new_caret -= min(removed, proposal.caret - pos)
					}
				}
			}
			strings.write_string(out_buf, cur[pos + removed:line_end])
			if rel_nl < 0 {
				break
			}
			strings.write_byte(out_buf, '\n')
			pos = line_end + 1
		}
		if total_removed == 0 {
			return {kind = .Refuse}
		}
		return {
			kind          = .Replace,
			text          = strings.to_string(out_buf^),
			anchor        = new_anchor,
			caret         = new_caret,
			has_selection = proposal.anchor != proposal.caret,
		}

	case .Typing, .IME_Commit, .Paste, .Cut, .Backspace, .Delete, .Spelling:
		return {kind = .Accept}
	}
	return {kind = .Accept}
}

report_text :: proc(kind: string, id: dagda.Object_Id, rev: dagda.Revision, text: string, with_rev: bool) {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "%s id=%d", kind, u64(id))
	if with_rev {
		fmt.sbprintf(&b, " rev=%d", rev)
	}
	strings.write_string(&b, " text=")
	for i in 0 ..< len(text) {
		switch text[i] {
		case '\n': strings.write_string(&b, "\\n")
		case '\r': strings.write_string(&b, "\\r")
		case '\t': strings.write_string(&b, "\\t")
		case '\\': strings.write_string(&b, "\\\\")
		case:      strings.write_byte(&b, text[i])
		}
	}
	fmt.println(strings.to_string(b))
	_ = os.flush(os.stdout)
}

bullet_before_commit :: proc(user_data: rawptr, proposal: sdlhost.Text_Edit_Proposal) -> sdlhost.Text_Edit_Decision {
	a := (^Bullet_App)(user_data)
	d := bullet_transform(proposal, a.max_lines, &a.scratch)
	fmt.printf("BEFORE id=%d source=%v range=%d..%d decision=%v\n",
		u64(proposal.field_id), proposal.source, proposal.range_start, proposal.range_end, d.kind)
	_ = os.flush(os.stdout)
	return d
}

replace_field :: proc(a: ^Bullet_App, f: ^Field, new_text: string) -> bool {
	alloc := a.allocator.procedure != nil ? a.allocator : context.allocator
	cloned, clone_err := strings.clone(new_text, alloc)
	if clone_err != nil || (len(new_text) > 0 && len(cloned) != len(new_text)) {
		delete(cloned, alloc)
		return false
	}
	prev_len := len(f.undo)
	_, push_err := append(&f.undo, f.text)
	if push_err != nil || len(f.undo) != prev_len + 1 {
		delete(cloned, alloc)
		return false
	}
	f.text = cloned
	f.rev += 1
	return true
}

bullet_commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	a := (^Bullet_App)(user_data)
	f := field_of(a, id)
	if f == nil {
		return false
	}
	acceptable := id == TITLE_ID ? dagda.valid_single_line(new_text) : (utf8.valid_string(new_text) && !strings.contains_rune(new_text, '\r'))
	if !acceptable || new_text == f.text {
		report_text("REJECT", id, 0, new_text, false)
		return false
	}
	if !replace_field(a, f, new_text) {
		report_text("REJECT", id, 0, new_text, false)
		return false
	}
	report_text("COMMIT", id, f.rev, f.text, true)
	return true
}

bullet_undo :: proc(user_data: rawptr, id: dagda.Object_Id) -> bool {
	a := (^Bullet_App)(user_data)
	f := field_of(a, id)
	if f == nil || len(f.undo) == 0 {
		return false
	}
	delete(f.text, a.allocator)
	f.text = pop(&f.undo)
	f.rev += 1
	report_text("UNDO", id, f.rev, f.text, true)
	return true
}

bullet_composition :: proc(user_data: rawptr, id: dagda.Object_Id, composing: bool) {
	fmt.printf("COMPOSITION id=%d composing=%v\n", u64(id), composing)
	_ = os.flush(os.stdout)
}

bullet_action :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	a := (^Bullet_App)(user_data)
	if id == BTN_ID && action == .Activate {
		fmt.printf("ACTIVATE id=%d\n", u64(id))
		_ = os.flush(os.stdout)
		if a.bullet.text != "" {
			return replace_field(a, &a.bullet, "")
		}
		return true
	}
	return false
}

bullet_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^Bullet_App)(user_data)
	status := fmt.bprintf(a.status_buf[:], "rev=%d, lines=%d", u64(a.bullet.rev), line_count(a.bullet.text))
	a.elements = {
		{info = {id = BULLET_ID, role = "bullet.body"}, kind = .Label, text = a.bullet.text, bounds = {x = 80, y = 40, width = 800, height = 220}},
		{info = {id = PLAIN_ID, role = "bullet.plain"}, kind = .Label, text = a.plain.text, bounds = {x = 80, y = 280, width = 800, height = 90}},
		{info = {id = TITLE_ID, role = "bullet.title"}, kind = .Label, text = a.title.text, bounds = {x = 80, y = 390, width = 620, height = 56}},
		{info = {id = BTN_ID, role = "bullet.button"}, kind = .Button, text = "Clear", bounds = {x = 720, y = 390, width = 160, height = 56}},
		{info = {id = STATUS_ID, role = "bullet.status"}, kind = .Label, text = status, bounds = {x = 80, y = 468, width = 800, height = 44}},
	}
	return {size = {width = 960, height = 540}, elements = a.elements[:]}
}

unescape :: proc(s: string) -> string {
	b := strings.builder_make()
	for i := 0; i < len(s); i += 1 {
		if s[i] == '\\' && i + 1 < len(s) {
			i += 1
			switch s[i] {
			case 'n': strings.write_byte(&b, '\n')
			case 'r': strings.write_byte(&b, '\r')
			case 't': strings.write_byte(&b, '\t')
			case:     strings.write_byte(&b, s[i])
			}
			continue
		}
		strings.write_byte(&b, s[i])
	}
	return strings.to_string(b)
}

main :: proc() {
	body := "- a"
	max_lines := 0
	host_args: [dynamic]string
	for i := 1; i < len(os.args); i += 1 {
		switch {
		case os.args[i] == "--text" && i + 1 < len(os.args):
			i += 1
			body = unescape(os.args[i])
		case os.args[i] == "--max-lines" && i + 1 < len(os.args):
			i += 1
			max_lines, _ = strconv.parse_int(os.args[i])
		case:
			append(&host_args, os.args[i])
		}
	}
	opts, ok := sdlhost.parse_cli_args(host_args[:])
	if !ok {
		fmt.eprintln("usage: bullet-text [--text <escaped>] [--max-lines N] [--size WxH] [--socket <path>] [--control-stdin]")
		os.exit(2)
	}

	state: Bullet_App
	bullet_app_init(&state, body, max_lines)
	defer bullet_app_destroy(&state)

	app := sdlhost.App{
		title                  = "Dagda — Bullet Text",
		width                  = 960,
		height                 = 540,
		user_data              = &state,
		canvas                 = bullet_canvas,
		handle                 = bullet_action,
		text_edit              = {enabled = true, on_commit = bullet_commit, on_undo = bullet_undo},
		editable_text_targets  = state.editable_ids[:],
		multiline_text_targets = state.multiline_ids[:],
		tab_text_targets       = state.tab_ids[:],
		on_text_before_commit  = bullet_before_commit,
		on_composition         = bullet_composition,
	}
	fmt.println("READY")
	_ = os.flush(os.stdout)
	if code := sdlhost.run(app, opts); code != 0 {
		os.exit(code)
	}
}
