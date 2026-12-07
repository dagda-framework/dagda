package sdlhost

import "core:fmt"
import "core:log"
import "core:strings"
import "core:sync"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Bounded driver log capture (#169).
//
// Captures recent app logs (via core:log wrapped by host_logger_wrap) and host
// diagnostic messages into a fixed-capacity ring buffer with monotonic
// 1-based cursors, per-level filtering, and per-window tagging in multi-window
// sessions. Storage is allocated lazily only when driver/script diagnostics are
// active and a log line is recorded, so default no-driver runs allocate 0 bytes.

LOG_BUFFER_CAPACITY :: 256
LOG_ENTRY_MAX_BYTES :: 1024

@(private = "package")
Log_Entry :: struct {
	seq:       u64,
	t_ms:      u64,
	level:     log.Level,
	source:    string, // "app" or "host" (static string literal)
	window_id: u64,    // 0 = app-wide, >0 = specific window
	msg_len:   int,
	msg_buf:   [LOG_ENTRY_MAX_BYTES]u8,
}

@(private = "package")
Log_Buffer :: struct {
	mu:       sync.Mutex,
	enabled:  bool,        // false on default no-driver runs -> 0 bytes allocated
	entries:  []Log_Entry, // lazily allocated fixed-capacity slice (LOG_BUFFER_CAPACITY)
	head:     int,         // index of oldest retained entry
	count:    int,         // number of retained entries (0..len(entries))
	next_seq: u64,         // next sequence number to assign (starts at 1)
	dropped:  u64,         // total evicted entries
}

@(private = "package")
Host_Logger_Data :: struct {
	buf:     ^Log_Buffer,
	forward: log.Logger,
}

@(private = "package")
log_buffer_init :: proc(buf: ^Log_Buffer, enabled := true) {
	if buf == nil {
		return
	}
	sync.mutex_guard(&buf.mu)
	buf.enabled = enabled
	buf.head = 0
	buf.count = 0
	buf.next_seq = 1
	buf.dropped = 0
}

@(private = "package")
log_buffer_destroy :: proc(buf: ^Log_Buffer) {
	if buf == nil {
		return
	}
	sync.mutex_guard(&buf.mu)
	delete(buf.entries)
	buf.entries = nil
	buf.enabled = false
	buf.head = 0
	buf.count = 0
	buf.next_seq = 0
	buf.dropped = 0
}

// utf8_truncate_len returns the largest byte length <= max_bytes that does not
// split a multi-byte UTF-8 codepoint.
@(private = "package")
utf8_truncate_len :: proc(s: string, max_bytes: int) -> int {
	if len(s) <= max_bytes {
		return len(s)
	}
	n := max_bytes
	// Walk back over UTF-8 continuation bytes (10xxxxxx) if s[n] is a continuation.
	for n > 0 && (s[n] & 0xC0) == 0x80 {
		n -= 1
	}
	return n
}

@(private = "package")
log_buffer_push :: proc(buf: ^Log_Buffer, level: log.Level, message: string, source: string, window_id: u64, t_ms: u64) {
	if buf == nil {
		return
	}
	sync.mutex_guard(&buf.mu)
	if !buf.enabled {
		return
	}
	if len(buf.entries) == 0 {
		entries, err := make([]Log_Entry, LOG_BUFFER_CAPACITY)
		if err != nil {
			return
		}
		buf.entries = entries
	}
	cap_n := len(buf.entries)
	if buf.next_seq == 0 {
		buf.next_seq = 1
	}
	seq := buf.next_seq
	buf.next_seq += 1

	idx: int
	if buf.count < cap_n {
		idx = (buf.head + buf.count) % cap_n
		buf.count += 1
	} else {
		idx = buf.head
		buf.head = (buf.head + 1) % cap_n
		buf.dropped += 1
	}

	e := &buf.entries[idx]
	e.seq = seq
	e.t_ms = t_ms
	e.level = level
	e.source = source
	e.window_id = window_id
	n := utf8_truncate_len(message, LOG_ENTRY_MAX_BYTES)
	copy(e.msg_buf[:n], message[:n])
	e.msg_len = n
}

@(private = "file")
log_current_t_ms :: proc() -> u64 {
	if callback_host != nil {
		return host_clock_now(callback_host)
	}
	if dispatch_host != nil {
		return host_clock_now(dispatch_host)
	}
	return sdl.GetTicks()
}

@(private = "file")
log_current_window_id :: proc() -> u64 {
	return u64(active_dispatch_window_id)
}

@(private = "file")
host_logger_proc :: proc(data: rawptr, level: log.Level, text: string, options: log.Options, location := #caller_location) {
	ld := (^Host_Logger_Data)(data)
	if ld == nil {
		return
	}
	if ld.buf != nil {
		log_buffer_push(ld.buf, level, text, "app", log_current_window_id(), log_current_t_ms())
	}
	// Preserve the wrapped logger's own lowest_level filter.
	if ld.forward.procedure != nil && level >= ld.forward.lowest_level {
		ld.forward.procedure(ld.forward.data, level, text, options, location)
	}
}

// host_logger_wrap returns a core:log.Logger backed by data that records app
// log lines into buf and forwards them to forward (honoring forward.lowest_level).
@(private = "package")
host_logger_wrap :: proc(data: ^Host_Logger_Data, buf: ^Log_Buffer, forward: log.Logger) -> log.Logger {
	data^ = {
		buf     = buf,
		forward = forward,
	}
	return log.Logger{
		procedure    = host_logger_proc,
		data         = data,
		lowest_level = .Debug,
		options      = forward.options,
	}
}

@(private = "package")
host_log :: proc(h: ^Host, level: log.Level, message: string) {
	if h == nil || h.logs == nil {
		return
	}
	wid := u64(active_dispatch_window_id)
	log_buffer_push(h.logs, level, message, "host", wid, host_clock_now(h))
}

@(private = "package")
log_level_name :: proc(level: log.Level) -> string {
	switch level {
	case .Debug:   return "debug"
	case .Info:    return "info"
	case .Warning: return "warning"
	case .Error:   return "error"
	case .Fatal:   return "fatal"
	}
	return "info"
}

@(private = "package")
log_parse_level :: proc(s: string) -> (level: log.Level, ok: bool) {
	switch strings.to_lower(s, context.temp_allocator) {
	case "debug":            return .Debug, true
	case "info":             return .Info, true
	case "warn", "warning":  return .Warning, true
	case "error":            return .Error, true
	case "fatal":            return .Fatal, true
	}
	return .Debug, false
}

// --- Driver op: {"op":"logs"} (.Read, Scope.Trace) ---

@(private = "package")
logs_register_ops :: proc(srv: ^driver.Server, h: ^Host) -> driver.Host_Op_Error {
	if srv == nil || h == nil {
		return .Invalid
	}
	return driver.server_register_op(srv, {
		name   = "logs",
		access = .Read,
		ctx    = h,
		handle = host_driver_logs_op,
	})
}

@(private = "package")
host_driver_logs_op :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (reply: string, applied: bool) {
	_ = frame
	h := (^Host)(ctx)
	if h == nil || h.logs == nil {
		return driver.reply_error("Host_Unavailable"), false
	}
	return logs_format_reply(h.logs, req, u64(active_dispatch_window_id)), false
}

@(private = "package")
logs_format_reply :: proc(buf: ^Log_Buffer, req: driver.Request, window_filter: u64) -> string {
	cursor: u64 = 0
	if _, has_c := req.obj["cursor"]; has_c {
		c_val, found_c, ok_c := driver.extract_top_level_u64(req.line, "cursor")
		if !found_c || !ok_c {
			return driver.reply_error("Invalid_Cursor")
		}
		cursor = c_val
	}

	limit := LOG_BUFFER_CAPACITY
	if _, has_l := req.obj["limit"]; has_l {
		l_val, found_l, ok_l := driver.extract_top_level_u64(req.line, "limit")
		if !found_l || !ok_l || l_val == 0 || l_val > LOG_BUFFER_CAPACITY {
			return driver.reply_error("Invalid_Limit")
		}
		limit = int(l_val)
	}

	min_level := log.Level.Debug
	if _, has_lvl := req.obj["level"]; has_lvl {
		lvl_str, is_str := driver.get_string(req.obj, "level")
		if !is_str {
			return driver.reply_error("Invalid_Level")
		}
		parsed, ok_lvl := log_parse_level(lvl_str)
		if !ok_lvl {
			return driver.reply_error("Invalid_Level")
		}
		min_level = parsed
	}

	sync.mutex_guard(&buf.mu)
	cap_n := len(buf.entries)
	oldest_seq: u64 = 0
	if buf.count > 0 && cap_n > 0 {
		oldest_seq = buf.entries[buf.head].seq
	}
	latest_seq: u64 = buf.next_seq > 0 ? buf.next_seq - 1 : 0
	truncated := cursor > 0 && oldest_seq > 0 && cursor + 1 < oldest_seq

	b: strings.Builder
	strings.builder_init(&b)
	matched: [LOG_BUFFER_CAPACITY]int
	mcount := 0
	out_cursor := cursor
	if cap_n > 0 {
		for i in 0 ..< buf.count {
			idx := (buf.head + i) % cap_n
			e := &buf.entries[idx]
			if e.seq <= cursor {
				continue
			}
			if e.level < min_level {
				continue
			}
			if window_filter != 0 && e.window_id != 0 && e.window_id != window_filter {
				continue
			}
			if mcount >= limit {
				break
			}
			matched[mcount] = idx
			mcount += 1
			out_cursor = e.seq
		}
	}
	if mcount == 0 && latest_seq > out_cursor {
		out_cursor = latest_seq
	}

	fmt.sbprintf(&b, `{{"ok":true,"cursor":%d,"dropped":%d,"truncated":%v,"entries":[`, out_cursor, buf.dropped, truncated)
	for i in 0 ..< mcount {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		e := &buf.entries[matched[i]]
		fmt.sbprintf(&b, `{{"seq":%d,"t_ms":%d,"level":`, e.seq, e.t_ms)
		driver.write_json_string(&b, log_level_name(e.level))
		strings.write_string(&b, `,"source":`)
		driver.write_json_string(&b, e.source)
		if e.window_id != 0 {
			fmt.sbprintf(&b, `,"window":%d`, e.window_id)
		}
		strings.write_string(&b, `,"message":`)
		driver.write_json_string(&b, string(e.msg_buf[:e.msg_len]))
		strings.write_byte(&b, '}')
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b)
}
