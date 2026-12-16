package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

// Filter-search example (#160): a live filter field over 100,000 rows backed
// by sdlhost's shared Task_Pool and Latest_Request helper.
//
// Typing updates the filter field immediately on the host thread while the
// 100,000-row scan runs off the host thread. Latest_Request debounces rapid
// keystrokes, cooperatively cancels superseded scans, and drops any stale
// completion so only the latest answer is delivered on the host thread.

ROW_COUNT        :: 100_000
ROW_HEIGHT       :: f32(28)
MAX_VISIBLE_ROWS :: 32
QUERY_MAX        :: 128

LIST_VP :: dagda.Rect{x = 20, y = 96, width = 560, height = 336}

ID_FILTER :: dagda.Object_Id(1)
ID_CLEAR  :: dagda.Object_Id(2)
ID_STATUS :: dagda.Object_Id(3)
ID_EMPTY  :: dagda.Object_Id(4)
ID_LIST   :: dagda.Object_Id(100)
ROW_BASE  :: dagda.Object_Id(1000)

Row_Text :: struct {
	buf: [48]u8,
	len: u8,
}

row_str :: proc(r: ^Row_Text) -> string {
	return string(r.buf[:r.len])
}

Filter_Job :: struct {
	rows:          []Row_Text, // read-only dataset owned by App_State until sdlhost.run returns
	query_buf:     [QUERY_MAX]u8,
	query_len:     int,
	matches:       [dynamic]int, // allocated with sdlhost.task_allocator()
	work_delay_ms: int,
	ignore_cancel: bool,
	work_tid:      u64,
	canceled:      bool,
}

App_State :: struct {
	rows:             []Row_Text,
	query_buf:        [QUERY_MAX]u8,
	query:            string,
	result_query_buf: [QUERY_MAX]u8,
	result_query:     string,
	result_gen:       u64,
	has_filter:       bool,
	matches:          [dynamic]int, // owned by host thread, allocated with sdlhost.task_allocator()
	search:           sdlhost.Latest_Request,

	host_tid:         u64,
	start_tick:       time.Tick,
	debounce_ms:      u64,
	work_delay_ms:    int,
	reverse_delay:    bool,
	ignore_cancel:    bool,
	deliver_log_path: string,
	present_log_path: string,
	present_count:    int,

	status_buf:       [256]u8,
	elements:         [MAX_VISIBLE_ROWS + 4]dagda.Canvas_Element,
	child_ids:        [MAX_VISIBLE_ROWS]dagda.Object_Id,
	containers:       [1]dagda.Scroll_Container,
	placeholders:     [1]sdlhost.Text_Placeholder,
	field_styles:     [1]dagda.Field_Style,
	label_styles:     [MAX_VISIBLE_ROWS + 2]dagda.Label_Style_Entry,
}

CATEGORIES := [8]string{"alpha", "beta", "gamma", "delta", "epsilon", "zeta", "theta", "omega"}
KINDS      := [5]string{"ledger", "invoice", "report", "ticket", "record"}

init_rows :: proc(rows: []Row_Text) {
	for i in 0 ..< len(rows) {
		cat := CATEGORIES[i % len(CATEGORIES)]
		kind := KINDS[(i / len(CATEGORIES)) % len(KINDS)]
		s := fmt.bprintf(rows[i].buf[:], "%06d %s %s #%d", i, cat, kind, i)
		rows[i].len = u8(len(s))
	}
}

env_int :: proc(name: string, fallback: int) -> int {
	val, ok := os.lookup_env(name, context.temp_allocator)
	if !ok || len(val) == 0 {
		return fallback
	}
	parsed, pok := strconv.parse_int(val)
	if !pok {
		return fallback
	}
	return parsed
}

env_str :: proc(name: string) -> string {
	val, ok := os.lookup_env(name, context.temp_allocator)
	if !ok {
		return ""
	}
	return strings.clone(val)
}

append_log_line :: proc(path, line: string) {
	if len(path) == 0 {
		return
	}
	f, err := os.open(path, {.Write, .Create, .Append}, os.Permissions_Default_File)
	if err != nil {
		return
	}
	defer os.close(f)
	_, _ = os.write_string(f, line)
}

ascii_lower :: proc(b: u8) -> u8 {
	if b >= 'A' && b <= 'Z' {
		return b + ('a' - 'A')
	}
	return b
}

contains_fold_ascii :: proc(haystack, needle_lower: string) -> bool {
	n := len(needle_lower)
	if n == 0 {
		return true
	}
	if n > len(haystack) {
		return false
	}
	first := needle_lower[0]
	limit := len(haystack) - n
	for i := 0; i <= limit; i += 1 {
		if ascii_lower(haystack[i]) != first {
			continue
		}
		matched := true
		for j := 1; j < n; j += 1 {
			if ascii_lower(haystack[i + j]) != needle_lower[j] {
				matched = false
				break
			}
		}
		if matched {
			return true
		}
	}
	return false
}

filter_work :: proc(raw: rawptr, cancel: ^sdlhost.Task_Cancel) {
	j := (^Filter_Job)(raw)
	j.work_tid = u64(sync.current_thread_id())

	if j.work_delay_ms > 0 {
		remaining := j.work_delay_ms
		for remaining > 0 {
			if !j.ignore_cancel && sdlhost.task_is_canceled(cancel) {
				j.canceled = true
				return
			}
			step := min(remaining, 2)
			time.sleep(time.Duration(step) * time.Millisecond)
			remaining -= step
		}
	}

	if j.query_len == 0 {
		return
	}

	// Lowercase query once on the stack.
	q_lower_buf: [QUERY_MAX]u8
	for i in 0 ..< j.query_len {
		q_lower_buf[i] = ascii_lower(j.query_buf[i])
	}
	q_lower := string(q_lower_buf[:j.query_len])

	j.matches = make([dynamic]int, 0, 256, sdlhost.task_allocator())
	for i in 0 ..< len(j.rows) {
		if (i & 1023) == 0 && !j.ignore_cancel && sdlhost.task_is_canceled(cancel) {
			j.canceled = true
			return
		}
		if contains_fold_ascii(row_str(&j.rows[i]), q_lower) {
			_, _ = append(&j.matches, i)
		}
	}
}

filter_deliver :: proc(user_data: rawptr, raw: rawptr) -> bool {
	s := (^App_State)(user_data)
	j := (^Filter_Job)(raw)
	deliver_tid := u64(sync.current_thread_id())

	delete(s.matches)
	s.matches = j.matches
	j.matches = nil

	n := copy(s.result_query_buf[:], j.query_buf[:j.query_len])
	s.result_query = string(s.result_query_buf[:n])
	s.has_filter = j.query_len > 0
	s.result_gen = sdlhost.latest_request_generation(&s.search)

	_ = sdlhost.scroll_set_offset(ID_LIST, {0, 0})

	match_count := s.has_filter ? len(s.matches) : len(s.rows)
	if len(s.deliver_log_path) > 0 {
		line := fmt.tprintf(
			"DELIVER gen=%d query=%q matches=%d work_tid=%d deliver_tid=%d host_tid=%d\n",
			s.result_gen, s.result_query, match_count, j.work_tid, deliver_tid, s.host_tid,
		)
		append_log_line(s.deliver_log_path, line)
	}
	return true
}

filter_cleanup :: proc(_: rawptr, raw: rawptr) {
	j := (^Filter_Job)(raw)
	delete(j.matches)
	free(j)
}

submit_filter :: proc(s: ^App_State, query: string) {
	j := new(Filter_Job)
	j.rows = s.rows
	j.query_len = copy(j.query_buf[:], query)
	delay := s.work_delay_ms
	if s.reverse_delay {
		// Shorter queries take longer so earlier keystrokes complete after later
		// ones unless cooperatively canceled or dropped as stale.
		extra := max(0, (6 - j.query_len) * 25)
		delay += extra
	}
	j.work_delay_ms = delay
	j.ignore_cancel = s.ignore_cancel

	_, ok := sdlhost.latest_request_submit(&s.search, {
		work      = filter_work,
		deliver   = filter_deliver,
		cleanup   = filter_cleanup,
		user_data = s,
		job       = j,
	})
	if !ok {
		free(j)
	}
}

lookup_row_index :: proc(data: rawptr, id: dagda.Object_Id) -> (int, bool) {
	s := (^App_State)(data)
	base := u64(ROW_BASE)
	raw := u64(id)
	if raw < base || raw - base >= ROW_COUNT {
		return 0, false
	}
	rec := int(raw - base)
	if !s.has_filter {
		return rec, true
	}
	// s.matches is sorted ascending; binary search in O(log N).
	lo, hi := 0, len(s.matches)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		v := s.matches[mid]
		if v == rec {
			return mid, true
		}
		if v < rec {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return 0, false
}

build_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^App_State)(user_data)

	match_count := s.has_filter ? len(s.matches) : len(s.rows)
	pending := sdlhost.latest_request_pending(&s.search)

	status: string
	if pending {
		status = fmt.bprintf(
			s.status_buf[:],
			"Matches: %d / %d | Result: %q (gen %d) | Filtering...",
			match_count, len(s.rows), s.result_query, s.result_gen,
		)
	} else {
		status = fmt.bprintf(
			s.status_buf[:],
			"Matches: %d / %d | Result: %q (gen %d)",
			match_count, len(s.rows), s.result_query, s.result_gen,
		)
	}

	n := 0
	s.elements[n] = {
		info   = {id = ID_FILTER, role = "filter.input"},
		kind   = .Label,
		text   = s.query,
		bounds = {20, 16, 460, 34},
	}
	n += 1
	s.elements[n] = {
		info   = {id = ID_CLEAR, role = "filter.clear"},
		kind   = .Button,
		text   = "Clear",
		bounds = {492, 16, 88, 34},
	}
	n += 1
	s.elements[n] = {
		info   = {id = ID_STATUS, role = "filter.status"},
		kind   = .Label,
		text   = status,
		bounds = {20, 60, 560, 26},
	}
	n += 1

	s.label_styles[0] = {id = ID_STATUS, style = {box = .None, font_size = f32(14), align = .Left, inset = f32(2)}}
	s.label_styles[1] = {id = ID_EMPTY, style = {box = .None, font_size = f32(15), align = .Left, inset = f32(8)}}
	for i in 0 ..< MAX_VISIBLE_ROWS {
		s.label_styles[2 + i] = {}
	}

	vis := sdlhost.scroll_visible_rows(ID_LIST, LIST_VP.height, match_count, ROW_HEIGHT, overscan = 1)
	count := min(vis.count, MAX_VISIBLE_ROWS)

	if match_count == 0 {
		s.elements[n] = {
			info   = {id = ID_EMPTY, role = "filter.empty"},
			kind   = .Label,
			text   = "No matching rows",
			bounds = {8, 8, LIST_VP.width - 24, ROW_HEIGHT},
		}
		s.child_ids[0] = ID_EMPTY
		n += 1
		s.containers[0] = {
			id           = ID_LIST,
			role         = "filter.list",
			viewport     = LIST_VP,
			content_size = {LIST_VP.width, ROW_HEIGHT + 16},
			child_ids    = s.child_ids[:1],
		}
	} else {
		for i in 0 ..< count {
			vis_row := vis.first + i
			rec := s.has_filter ? s.matches[vis_row] : vis_row
			id := dagda.Object_Id(u64(ROW_BASE) + u64(rec))
			s.elements[n] = {
				info   = {id = id, role = "filter.row"},
				kind   = .Label,
				text   = row_str(&s.rows[rec]),
				bounds = {0, f32(vis_row) * ROW_HEIGHT, LIST_VP.width - 16, ROW_HEIGHT - 2},
			}
			s.label_styles[2 + i] = {id = id, style = {font_size = f32(15), align = .Left, inset = f32(10)}}
			s.child_ids[i] = id
			n += 1
		}
		s.containers[0] = {
			id           = ID_LIST,
			role         = "filter.list",
			viewport     = LIST_VP,
			content_size = {LIST_VP.width, vis.total_height},
			child_ids    = s.child_ids[:count],
			virtual_list = {
				row_count       = match_count,
				row_height      = ROW_HEIGHT,
				row_index_of    = lookup_row_index,
				row_lookup_data = s,
			},
		}
	}

	return dagda.Canvas{
		size     = {width = 600, height = 460},
		elements = s.elements[:n],
	}
}

on_commit :: proc(user_data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	s := (^App_State)(user_data)
	if id != ID_FILTER || len(text) > QUERY_MAX {
		return false
	}
	n := copy(s.query_buf[:], text)
	s.query = string(s.query_buf[:n])
	submit_filter(s, s.query)
	return true
}

on_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate {
		return false
	}
	s := (^App_State)(user_data)
	if id == ID_CLEAR {
		s.query = ""
		submit_filter(s, "")
		return true
	}
	return false
}

on_ready :: proc(user_data: rawptr, _: sdlhost.Rebuild_Handle) {
	s := (^App_State)(user_data)
	s.host_tid = u64(sync.current_thread_id())
	s.start_tick = time.tick_now()
}

on_present :: proc(user_data: rawptr) {
	s := (^App_State)(user_data)
	s.present_count += 1
	if len(s.present_log_path) > 0 {
		ms := i64(time.duration_milliseconds(time.tick_since(s.start_tick)))
		line := fmt.tprintf(
			"PRESENT count=%d ms=%d query=%q result_query=%q gen=%d pending=%v\n",
			s.present_count, ms, s.query, s.result_query, s.result_gen, sdlhost.latest_request_pending(&s.search),
		)
		append_log_line(s.present_log_path, line)
	}
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: filter-search [--socket PATH] [--control-stdin] [--snap PNG] [--tree JSON]")
		os.exit(2)
	}

	s := new(App_State)
	defer free(s)

	s.rows = make([]Row_Text, ROW_COUNT)
	defer delete(s.rows)
	init_rows(s.rows)

	s.debounce_ms = u64(max(env_int("FILTER_DEBOUNCE_MS", 30), 0))
	s.work_delay_ms = max(env_int("FILTER_WORK_DELAY_MS", 0), 0)
	s.reverse_delay = env_int("FILTER_REVERSE_DELAY", 0) != 0
	s.ignore_cancel = env_int("FILTER_IGNORE_CANCEL", 0) != 0
	s.deliver_log_path = env_str("FILTER_LOG_FILE")
	s.present_log_path = env_str("PRESENT_LOG_FILE")
	defer {
		delete(s.deliver_log_path)
		delete(s.present_log_path)
		delete(s.matches)
	}

	sdlhost.latest_request_init(&s.search, {debounce_ms = s.debounce_ms})
	defer sdlhost.latest_request_destroy(&s.search)

	s.placeholders[0] = {id = ID_FILTER, text = "Filter 100,000 rows..."}
	s.field_styles[0] = {id = ID_FILTER, font_size = f32(16), corner_radius = f32(6)}

	code := sdlhost.run({
		title             = "Dagda — Filter Search (100,000 rows)",
		width             = 600,
		height            = 460,
		user_data         = s,
		canvas            = build_canvas,
		handle            = on_handle,
		on_ready          = on_ready,
		on_present        = on_present,
		text_edit         = {enabled = true, target_id = ID_FILTER, on_commit = on_commit},
		text_placeholders = s.placeholders[:],
		field_styles      = s.field_styles[:],
		label_styles      = s.label_styles[:],
		scroll_containers = s.containers[:],
	}, opts)
	if code != 0 {
		os.exit(code)
	}
}
