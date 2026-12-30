package sdlhost

import "core:fmt"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/driver"

// Cross-platform per-frame performance telemetry (#169).
//
// Measures real per-phase wall timings (build, layout, resolve, draw, present)
// using SDL_GetTicksNS() on every desktop host (Linux, macOS, Windows), and
// attributes each rebuilt frame in O(N) linear time to the elements that
// changed since the previous frame (added, removed, text, bounds, kind), while
// distinguishing paint-only frames (caret blink, hover, tooltip, transitions).
// Inactive (0 bytes allocated) on default no-driver runs.

PERF_HISTORY_CAPACITY :: 64
PERF_MAX_CHANGED_PER_FRAME :: 16
PERF_ROLE_MAX_BYTES :: 64

@(private = "package")
Perf_Change_Reason :: enum u8 {
	Added,
	Removed,
	Text,
	Bounds,
	Kind,
}

@(private = "package")
Perf_Changed_Element :: struct {
	id:       dagda.Object_Id,
	role_buf: [PERF_ROLE_MAX_BYTES]u8,
	role_len: int,
	reason:   Perf_Change_Reason,
}

@(private = "package")
Perf_Frame :: struct {
	frame_serial:  u64,
	t_ms:          u64,
	build_us:      u64,
	layout_us:     u64,
	resolve_us:    u64,
	draw_us:       u64,
	present_us:    u64,
	total_us:      u64,
	element_count:    int,
	paint_only:       bool,
	scroll_moved:     bool,
	changed_total:    int,
	changed_count:    int,
	changed:          [PERF_MAX_CHANGED_PER_FRAME]Perf_Changed_Element,
	damage_full:      bool,
	dirty_tiles:      int,
	total_tiles:      int,
	repainted_pixels: i64,
	total_pixels:     i64,
}

@(private = "package")
Perf_Element_Snap :: struct {
	id:        dagda.Object_Id,
	kind:      dagda.Element_Kind,
	bounds:    dagda.Rect,
	text_len:  int,
	text_hash: u64,
	role_buf:  [PERF_ROLE_MAX_BYTES]u8,
	role_len:  int,
	seen_gen:  u64,
}

@(private = "package")
Perf_State :: struct {
	enabled:           bool,         // true when driver/script diagnostics are active
	frames:            []Perf_Frame, // lazily allocated fixed-capacity ring (PERF_HISTORY_CAPACITY)
	head:              int,
	count:             int,
	total_frames:      u64,

	// Current in-flight frame build/layout/resolve metrics (committed on present).
	has_pending:          bool,
	pending:              Perf_Frame,
	pending_scroll_moved: bool,
	current_layout_ns:    u64,

	// Linear-time O(N) element snapshot + ID lookup table, reused across frames.
	prev_elements:     [dynamic]Perf_Element_Snap,
	prev_index:        map[dagda.Object_Id]int,
	next_elements:     [dynamic]Perf_Element_Snap,
	diff_gen:          u64,
}

@(private = "package")
perf_destroy :: proc(p: ^Perf_State) {
	if p == nil {
		return
	}
	delete(p.frames)
	delete(p.prev_elements)
	delete(p.prev_index)
	delete(p.next_elements)
	p^ = {}
}

@(private = "file")
perf_fnv1a64 :: proc(s: string) -> u64 {
	h: u64 = 14695981039346656037
	for b in transmute([]u8)s {
		h ~= u64(b)
		h *= 1099511628211
	}
	return h
}

@(private = "file")
perf_copy_role :: proc(dst: ^[PERF_ROLE_MAX_BYTES]u8, role: string) -> int {
	n := utf8_truncate_len(role, PERF_ROLE_MAX_BYTES)
	copy(dst[:n], role[:n])
	return n
}

@(private = "file")
perf_record_change :: proc(pf: ^Perf_Frame, id: dagda.Object_Id, role: string, reason: Perf_Change_Reason) {
	pf.changed_total += 1
	if pf.changed_count < PERF_MAX_CHANGED_PER_FRAME {
		c := &pf.changed[pf.changed_count]
		c.id = id
		c.role_len = perf_copy_role(&c.role_buf, role)
		c.reason = reason
		pf.changed_count += 1
	}
}

@(private = "package")
perf_begin_build :: proc(h: ^Host) {
	if h == nil || !h.perf.enabled {
		return
	}
	h.perf.current_layout_ns = 0
}

@(private = "package")
perf_add_layout_ns :: proc(h: ^Host, elapsed_ns: u64) {
	if h == nil || !h.perf.enabled {
		return
	}
	h.perf.current_layout_ns += elapsed_ns
}

@(private = "package")
perf_note_scroll_move :: proc(h: ^Host) {
	if h == nil || !h.perf.enabled {
		return
	}
	h.perf.pending_scroll_moved = true
}

// perf_finish_build records build, layout, and resolve timings and diffs the
// new frame against the previous snapshot in O(N) linear time via prev_index.
@(private = "package")
perf_finish_build :: proc(h: ^Host, build_total_ns: u64, resolve_ns: u64) {
	if h == nil || !h.perf.enabled {
		return
	}
	p := &h.perf
	p.pending_scroll_moved = false
	layout_ns := p.current_layout_ns
	p.current_layout_ns = 0
	pure_build_ns := build_total_ns >= layout_ns ? build_total_ns - layout_ns : 0

	pf := &p.pending
	pf^ = {
		frame_serial  = h.frame_serial,
		t_ms          = host_clock_now(h),
		build_us      = pure_build_ns / 1000,
		layout_us     = layout_ns / 1000,
		resolve_us    = resolve_ns / 1000,
		element_count = len(h.frame.elements),
		paint_only    = false,
	}

	p.diff_gen += 1
	gen := p.diff_gen
	clear(&p.next_elements)

	// Linear O(N) pass over new elements using prev_index map.
	for el in h.frame.elements {
		el_hash := perf_fnv1a64(el.text)
		if idx, found := p.prev_index[el.info.id]; found && idx < len(p.prev_elements) {
			prev := &p.prev_elements[idx]
			prev.seen_gen = gen
			if prev.kind != el.kind {
				perf_record_change(pf, el.info.id, el.info.role, .Kind)
			} else if prev.text_len != len(el.text) || prev.text_hash != el_hash {
				perf_record_change(pf, el.info.id, el.info.role, .Text)
			} else if prev.bounds != el.bounds {
				perf_record_change(pf, el.info.id, el.info.role, .Bounds)
			}
		} else {
			perf_record_change(pf, el.info.id, el.info.role, .Added)
		}
		snap := Perf_Element_Snap{
			id        = el.info.id,
			kind      = el.kind,
			bounds    = el.bounds,
			text_len  = len(el.text),
			text_hash = el_hash,
		}
		snap.role_len = perf_copy_role(&snap.role_buf, el.info.role)
		append(&p.next_elements, snap)
	}

	// Linear O(N) pass over previous elements to find removed IDs.
	for &prev in p.prev_elements {
		if prev.seen_gen != gen {
			perf_record_change(pf, prev.id, string(prev.role_buf[:prev.role_len]), .Removed)
		}
	}

	// Swap prev_elements <-> next_elements (reusing backing arrays) and rebuild prev_index.
	p.prev_elements, p.next_elements = p.next_elements, p.prev_elements
	clear(&p.prev_index)
	for snap, i in p.prev_elements {
		p.prev_index[snap.id] = i
	}

	pf.total_us = pf.build_us + pf.layout_us + pf.resolve_us
	p.has_pending = true
}

// perf_finish_present completes the frame record with draw and present timings
// and commits it to the lazily allocated bounded history ring buffer.
@(private = "package")
perf_finish_present :: proc(h: ^Host, draw_ns: u64, present_ns: u64) {
	if h == nil || !h.perf.enabled {
		return
	}
	p := &h.perf
	if len(p.frames) == 0 {
		frames, err := make([]Perf_Frame, PERF_HISTORY_CAPACITY)
		if err != nil {
			p.has_pending = false
			return
		}
		p.frames = frames
	}
	cap_n := len(p.frames)
	idx: int
	if p.count < cap_n {
		idx = (p.head + p.count) % cap_n
		p.count += 1
	} else {
		idx = p.head
		p.head = (p.head + 1) % cap_n
	}
	dst := &p.frames[idx]
	if p.has_pending {
		dst^ = p.pending
		p.has_pending = false
		p.pending_scroll_moved = false
	} else {
		dst^ = {
			frame_serial  = h.frame_serial,
			t_ms          = host_clock_now(h),
			element_count = len(h.frame.elements),
			paint_only    = true,
			scroll_moved  = p.pending_scroll_moved,
		}
		p.pending_scroll_moved = false
	}
	dst.draw_us = draw_ns / 1000
	dst.present_us = present_ns / 1000
	dst.total_us = dst.build_us + dst.layout_us + dst.resolve_us + dst.draw_us + dst.present_us
	dst.damage_full = h.damage.last.full_repaint
	dst.dirty_tiles = h.damage.last.dirty_tiles
	dst.total_tiles = h.damage.last.total_tiles
	dst.repainted_pixels = h.damage.last.repainted_pixels
	dst.total_pixels = h.damage.last.total_pixels
	p.total_frames += 1
}

@(private = "file")
perf_reason_name :: proc(r: Perf_Change_Reason) -> string {
	switch r {
	case .Added:   return "added"
	case .Removed: return "removed"
	case .Text:    return "text"
	case .Bounds:  return "bounds"
	case .Kind:    return "kind"
	}
	return "changed"
}

@(private = "file")
perf_write_frame_json :: proc(b: ^strings.Builder, pf: ^Perf_Frame) {
	fmt.sbprintf(
		b,
		`{{"frame_serial":%d,"t_ms":%d,"paint_only":%v,"scroll_moved":%v,"build_us":%d,"layout_us":%d,"resolve_us":%d,"draw_us":%d,"present_us":%d,"total_us":%d,"element_count":%d,"changed_total":%d,"changed":[`,
		pf.frame_serial,
		pf.t_ms,
		pf.paint_only,
		pf.scroll_moved,
		pf.build_us,
		pf.layout_us,
		pf.resolve_us,
		pf.draw_us,
		pf.present_us,
		pf.total_us,
		pf.element_count,
		pf.changed_total,
	)
	for i in 0 ..< pf.changed_count {
		if i > 0 {
			strings.write_byte(b, ',')
		}
		c := &pf.changed[i]
		fmt.sbprintf(b, `{{"id":%d,"role":`, u64(c.id))
		driver.write_json_string(b, string(c.role_buf[:c.role_len]))
		strings.write_string(b, `,"reason":`)
		driver.write_json_string(b, perf_reason_name(c.reason))
		strings.write_byte(b, '}')
	}
	fmt.sbprintf(
		b,
		`],"damage_full":%v,"dirty_tiles":%d,"total_tiles":%d,"repainted_pixels":%d,"total_pixels":%d}}`,
		pf.damage_full,
		pf.dirty_tiles,
		pf.total_tiles,
		pf.repainted_pixels,
		pf.total_pixels,
	)
}

// --- Driver op: {"op":"perf"} (.Read, Scope.Trace) ---

@(private = "package")
perf_register_ops :: proc(srv: ^driver.Server, h: ^Host) -> driver.Host_Op_Error {
	if srv == nil || h == nil {
		return .Invalid
	}
	return driver.server_register_op(srv, {
		name   = "perf",
		access = .Read,
		ctx    = h,
		handle = host_driver_perf_op,
	})
}

@(private = "package")
host_driver_perf_op :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (reply: string, applied: bool) {
	_ = frame
	h := (^Host)(ctx)
	if h == nil {
		return driver.reply_error("Host_Unavailable"), false
	}

	limit := 1
	if _, has_l := req.obj["limit"]; has_l {
		l_val, found_l, ok_l := driver.extract_top_level_u64(req.line, "limit")
		if !found_l || !ok_l || l_val == 0 || l_val > PERF_HISTORY_CAPACITY {
			return driver.reply_error("Invalid_Limit"), false
		}
		limit = int(l_val)
	}

	p := &h.perf
	cap_n := len(p.frames)
	b: strings.Builder
	strings.builder_init(&b)
	fmt.sbprintf(&b, `{{"ok":true,"frame_count":%d,"last":`, p.total_frames)
	if p.count > 0 && cap_n > 0 {
		last_idx := (p.head + p.count - 1) % cap_n
		perf_write_frame_json(&b, &p.frames[last_idx])
	} else if p.has_pending {
		perf_write_frame_json(&b, &p.pending)
	} else {
		strings.write_string(&b, "null")
	}
	strings.write_string(&b, `,"frames":[`)
	n := cap_n > 0 ? min(limit, p.count) : 0
	start := p.count - n
	for i in 0 ..< n {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		idx := (p.head + start + i) % cap_n
		perf_write_frame_json(&b, &p.frames[idx])
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b), false
}
