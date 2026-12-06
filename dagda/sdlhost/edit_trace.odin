package sdlhost

import "core:fmt"
import "core:os"
import "core:strings"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Edit trace for native IME acceptance (#183). When DAGDA_EDIT_TRACE names a
// file ("-" for stdout), every presented frame whose editing state differs
// from the previous one appends one line:
//
//   EDIT seq=<n> field=<id> focused=<bool> composing=<bool>
//        text_hex=<committed UTF-8> caret=<byte> anchor=<byte>
//        preedit_hex=<UTF-8> preedit_cursor=<rune> preedit_len=<runes>
//        caret_x=<window points> ime=<x>,<y>,<w>,<h> ime_cursor=<x offset>
//
// The ime values are what SDL_GetTextInputArea reports: the rectangle and
// caret offset the host gave the OS input method, so a candidate window is
// expected at ime.x + ime_cursor. The trace reads state only; it works with
// --socket alone, so the native IME subscription stays active.

@(private = "package")
Edit_Trace :: struct {
	path: string,
	buf:  [dynamic]u8,
	last: [dynamic]u8,
	seq:  int,
}

@(private = "package")
edit_trace_init :: proc(t: ^Edit_Trace) {
	if p, ok := os.lookup_env("DAGDA_EDIT_TRACE", context.allocator); ok && len(p) > 0 {
		t.path = p
	}
}

@(private = "package")
edit_trace_destroy :: proc(t: ^Edit_Trace) {
	delete(t.path)
	delete(t.buf)
	delete(t.last)
	t^ = {}
}

@(private = "file")
hex_into :: proc(b: ^strings.Builder, s: string) {
	for c in transmute([]u8)s {
		fmt.sbprintf(b, "%02x", c)
	}
	if len(s) == 0 {
		strings.write_string(b, "-")
	}
}

@(private = "package")
edit_trace_frame :: proc(h: ^Host) {
	t := &h.edit_trace
	if len(t.path) == 0 {
		return
	}
	te := &h.text_edit
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	text := ""
	caret_x: f32 = -1
	if el, found := dagda.find(h.frame, te.active_id); found && te.focused {
		text = el.text
		caret_x = text_edit_caret_x(te, &h.font, h.frame, el.bounds, el.text)
	}
	area: sdl.Rect
	cursor: i32
	if h.window != nil {
		_ = sdl.GetTextInputArea(h.window, &area, (^type_of(cursor))(&cursor))
	}
	fmt.sbprintf(&b, "field=%d focused=%v composing=%v text_hex=", u64(te.active_id), te.focused, dagda.is_composing(&te.session))
	hex_into(&b, text)
	fmt.sbprintf(&b, " caret=%d anchor=%d preedit_hex=", te.session.caret, te.session.anchor)
	hex_into(&b, te.session.preedit)
	fmt.sbprintf(&b, " preedit_cursor=%d preedit_len=%d caret_x=%.2f ime=%d,%d,%d,%d ime_cursor=%d",
		te.session.preedit_start, te.session.preedit_length, caret_x, area.x, area.y, area.w, area.h, cursor)
	state := strings.to_string(b)
	if state == string(t.last[:]) {
		return
	}
	clear(&t.last)
	append(&t.last, state)
	t.seq += 1
	line := fmt.tprintf("EDIT seq=%d %s\n", t.seq, state)
	if t.path == "-" {
		fmt.print(line)
		_ = os.flush(os.stdout)
		return
	}
	append(&t.buf, line)
	_ = os.write_entire_file(t.path, t.buf[:])
}
