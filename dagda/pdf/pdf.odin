// Opt-in out-of-process PDF client for Dagda (#521).
//
// Communicates with the isolated `dagda-pdf-render` helper process over
// stdin/stdout pipes using `dagda/pdf/proto`. All blocking IPC runs on
// `sdlhost`'s shared background task pool (`sdlhost.submit_task` /
// `sdlhost.cancel_task`), keeping at most ONE PDF task in the pool at a time
// so slow pages never starve other app background work.
//
// Host-thread rule: call `open`, `page_count`, `page_size`, `render`,
// `cancel`, `close`, and `shutdown` from the host thread only. Callbacks
// (`Open_Callback`, `Render_Callback`) always execute on the host thread.
//
// Pixel ownership: when `Render_Callback` is called with `err == .None`, the
// caller owns `rgba` (allocated with `sdlhost.task_allocator()`) and must
// release it with `pdf.free_pixels(rgba)` when it is no longer referenced by
// `sdlhost.Image_Source`.
package pdf

import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"
import "dagda:dagda"
import "dagda:dagda/pdf/proto"
import "dagda:dagda/sdlhost"

Doc        :: distinct u64
Request_Id :: distinct u64
Error      :: proto.Error

// Open_Callback runs on the host thread when `open` finishes.
// On success `err == .None` and `doc != 0`; `page_count(doc)` and
// `page_size(doc, page)` are immediately available from cache with no IPC.
Open_Callback :: #type proc(doc: Doc, err: Error, user: rawptr)

// Render_Callback runs on the host thread when `render` finishes.
// On success `err == .None`, `width > 0`, `height > 0`, and `rgba` is a
// tightly packed RGBA8 slice of length `width * height * 4` owned by the
// caller; release it with `pdf.free_pixels(rgba)` when done.
// On failure `err != .None`, `width == 0`, `height == 0`, and `rgba == nil`.
Render_Callback :: #type proc(req: Request_Id, width, height: u32, rgba: []u8, err: Error, user: rawptr)

// free_pixels releases an RGBA8 buffer handed to `Render_Callback`.
free_pixels :: proc(rgba: []u8) {
	if rgba != nil {
		delete(rgba, sdlhost.task_allocator())
	}
}

// set_timeout_ms overrides the per-request helper timeout in milliseconds.
// Pass 0 to restore the default (`DAGDA_PDF_TIMEOUT_MS` env var if set, else
// `proto.DEFAULT_RENDER_TIMEOUT_MS` = 10,000 ms). Host thread only.
set_timeout_ms :: proc(ms: u64) {
	g_client.timeout_ms_override = ms
}

// set_max_pixels overrides the per-page rendered pixel budget.
// Pass 0 to restore `proto.DEFAULT_MAX_PIXELS` (64 MP). Host thread only.
set_max_pixels :: proc(max_pixels: u64) {
	g_client.max_pixels_override = max_pixels
}

@(private = "package")
set_task_pool_for_test :: proc(pool: ^sdlhost.Task_Pool) {
	g_client.test_pool = pool
}

@(private = "package")
set_helper_path_for_test :: proc(path: string, disable_discovery: bool) {
	alloc := sdlhost.task_allocator()
	if len(g_client.test_helper_path) > 0 {
		delete(g_client.test_helper_path, alloc)
		g_client.test_helper_path = ""
	}
	if len(path) > 0 {
		g_client.test_helper_path = strings.clone(path, alloc)
	}
	g_client.test_disable_discovery = disable_discovery
}

@(private = "file")
Op_Kind :: enum u8 {
	Open,
	Render,
	Close,
	Error_Only, // delivers a host-validated error asynchronously via task pool
}

@(private = "file")
Doc_Entry :: struct {
	id:         Doc,
	path:       string,       // heap-owned clone (sdlhost.task_allocator()) for reopen after helper crash/restart
	helper_doc: u64,
	helper_gen: u64,
	sizes_pt:   []dagda.Size, // allocated with sdlhost.task_allocator()
	closed:     bool,
	dead:       bool,         // true after the helper that opened this doc died
}

@(private = "file")
Queued_Op :: struct {
	kind:           Op_Kind,
	req_id:         Request_Id,
	client_gen:     u64,
	doc:            Doc,
	helper_doc:     u64,
	helper_gen:     u64,
	path:          string, // heap-owned clone
	page:          u32,
	scale:         f32,
	max_pixels:     u64,
	timeout_ms:     u64,
	immediate_err:  Error,
	is_open_err:    bool,
	open_cb:        Open_Callback,
	render_cb:      Render_Callback,
	user:           rawptr,

	// Worker-populated results (written on worker, read on host in deliver/cleanup).
	err:                 Error,
	helper_died:         bool,
	died_helper_gen:     u64,
	opened_helper_doc:   u64,
	opened_helper_gen:   u64,
	reopened_helper_doc: u64,
	reopened_helper_gen: u64,
	reopened_sizes_pt:   []dagda.Size,
	sizes_pt:            []dagda.Size,
	width:               u32,
	height:              u32,
	rgba:                []u8,
	delivered:           bool,
	soft_canceled:       bool, // host-thread soft cancel via pdf.cancel(): drop result without killing helper
}

@(private = "file")
Client_State :: struct {
	// Host-thread state:
	client_gen:      u64,
	next_req_id:     u64,
	next_doc_id:     u64,
	next_wire_id:    u64,
	in_flight:       bool,
	in_flight_req:   Request_Id,
	in_flight_task:  sdlhost.Task_Id,
	in_flight_op:    ^Queued_Op,
	shutting_down:   bool,
	queue:           [dynamic]^Queued_Op,
	docs:            [dynamic]Doc_Entry,

	timeout_ms_override:    u64,
	max_pixels_override:    u64,
	test_pool:              ^sdlhost.Task_Pool,
	test_helper_path:       string,
	test_disable_discovery: bool,
	test_fail_next_submit:  bool,

	// Worker / shutdown synchronized helper state:
	helper_mu:  sync.Mutex,
	helper:     Helper_Proc,
	abort_flag: bool,
}

@(private = "package")
g_client: Client_State

@(private = "file")
effective_timeout_ms :: proc() -> u64 {
	if g_client.timeout_ms_override > 0 {
		return g_client.timeout_ms_override
	}
	if raw, ok := os.lookup_env("DAGDA_PDF_TIMEOUT_MS", context.temp_allocator); ok && len(raw) > 0 {
		if parsed, pok := strconv.parse_u64(raw); pok && parsed > 0 {
			return parsed
		}
	}
	return proto.DEFAULT_RENDER_TIMEOUT_MS
}

@(private = "file")
effective_max_pixels :: proc() -> u64 {
	if g_client.max_pixels_override > 0 {
		return g_client.max_pixels_override
	}
	return proto.DEFAULT_MAX_PIXELS
}

@(private = "file")
next_req_id :: proc() -> Request_Id {
	g_client.next_req_id += 1
	return Request_Id(g_client.next_req_id)
}

@(private = "file")
next_wire_id :: proc() -> u64 {
	return sync.atomic_add(&g_client.next_wire_id, 1) + 1
}

@(private = "file")
find_doc :: proc(d: Doc) -> ^Doc_Entry {
	if d == 0 {
		return nil
	}
	for &e in g_client.docs {
		if e.id == d {
			return &e
		}
	}
	return nil
}

@(private = "file")
mark_docs_dead_for_gen :: proc(gen: u64) {
	if gen == 0 {
		return
	}
	for &e in g_client.docs {
		if e.helper_gen == gen {
			e.dead = true
		}
	}
}

@(private = "file")
free_op :: proc(op: ^Queued_Op) {
	if op == nil {
		return
	}
	alloc := sdlhost.task_allocator()
	if len(op.path) > 0 {
		delete(op.path, alloc)
	}
	if op.sizes_pt != nil {
		delete(op.sizes_pt, alloc)
	}
	if op.reopened_sizes_pt != nil {
		delete(op.reopened_sizes_pt, alloc)
	}
	if op.rgba != nil {
		delete(op.rgba, alloc)
	}
	free(op, alloc)
}

@(private = "file")
submit_pool_task :: proc(spec: sdlhost.Task_Spec) -> sdlhost.Task_Id {
	if g_client.test_fail_next_submit {
		g_client.test_fail_next_submit = false
		return 0
	}
	if g_client.test_pool != nil {
		return sdlhost.task_pool_submit(g_client.test_pool, spec)
	}
	return sdlhost.submit_task(spec)
}

@(private = "file")
cancel_pool_task :: proc(id: sdlhost.Task_Id) {
	if id == 0 {
		return
	}
	if g_client.test_pool != nil {
		_ = sdlhost.task_pool_cancel(g_client.test_pool, id)
		return
	}
	_ = sdlhost.cancel_task(id)
}

// discover_helper_path looks for `dagda-pdf-render(.exe)` next to the app's
// executable first, then the `DAGDA_PDF_RENDER` environment variable.
@(private = "file")
discover_helper_path :: proc(allocator := context.temp_allocator) -> (path: string, ok: bool) {
	if g_client.test_disable_discovery {
		if len(g_client.test_helper_path) > 0 && os.is_file(g_client.test_helper_path) {
			return strings.clone(g_client.test_helper_path, allocator), true
		}
		return "", false
	}
	if len(g_client.test_helper_path) > 0 && os.is_file(g_client.test_helper_path) {
		return strings.clone(g_client.test_helper_path, allocator), true
	}

	if self_exe, err := os.get_executable_path(context.temp_allocator); err == nil && len(self_exe) > 0 {
		dir := filepath.dir(self_exe)
		cand, jerr := filepath.join({dir, helper_default_exe_name()}, context.temp_allocator)
		if jerr == nil && len(cand) > 0 && os.is_file(cand) {
			return strings.clone(cand, allocator), true
		}
	}

	if env_path, has := os.lookup_env("DAGDA_PDF_RENDER", context.temp_allocator); has && len(env_path) > 0 {
		if os.is_file(env_path) {
			return strings.clone(env_path, allocator), true
		}
	}
	return "", false
}

// ensure_helper verifies any existing helper is still alive and spawns a fresh
// one on demand if none is running or the previous one exited while idle.
// Caller holds helper_mu.
@(private = "file")
ensure_helper :: proc(op: ^Queued_Op) -> Error {
	if helper_is_running(&g_client.helper) {
		if helper_is_alive(&g_client.helper) {
			return .None
		}
		// Helper died while idle: mark docs from its generation dead so they
		// transparently reopen on the new helper.
		op.helper_died = true
		op.died_helper_gen = g_client.helper.gen
	}
	exe_path, found := discover_helper_path(context.temp_allocator)
	if !found {
		return .Helper_Missing
	}
	prev_gen := g_client.helper.gen
	proc_h, spawned := helper_spawn(exe_path)
	if !spawned {
		return .Helper_Crashed
	}
	proc_h.gen = prev_gen + 1
	g_client.helper = proc_h
	return .None
}

@(private = "file")
kill_helper_locked :: proc(op: ^Queued_Op) {
	if helper_is_running(&g_client.helper) {
		op.helper_died = true
		op.died_helper_gen = g_client.helper.gen
		helper_kill_and_reap(&g_client.helper)
	}
}

// worker_run executes a single serialized PDF helper request on a background
// worker thread. NEVER touches SDL or host-owned borrowed slices.
@(private = "file")
worker_run :: proc(raw: rawptr, cancel: ^sdlhost.Task_Cancel) {
	op := (^Queued_Op)(raw)
	if op.kind == .Error_Only {
		op.err = op.immediate_err
		return
	}
	if sdlhost.task_is_canceled(cancel) {
		return
	}

	sync.mutex_lock(&g_client.helper_mu)
	defer sync.mutex_unlock(&g_client.helper_mu)

	if sync.atomic_load_explicit(&g_client.abort_flag, .Acquire) || sdlhost.task_is_canceled(cancel) {
		return
	}

	// For Close, do not spawn a helper if none is running/alive or if the helper
	// has already been replaced since the doc was opened.
	if op.kind == .Close {
		if !helper_is_running(&g_client.helper) {
			return
		}
		if !helper_is_alive(&g_client.helper) {
			op.helper_died = true
			op.died_helper_gen = g_client.helper.gen
			return
		}
		if g_client.helper.gen != op.helper_gen {
			return
		}
		deadline := time.tick_add(time.tick_now(), time.Duration(min(op.timeout_ms, u64(2000))) * time.Millisecond)
		io_ctx := helper_io_begin(&g_client.helper, deadline, &g_client.abort_flag, cancel)
		if proto.write_request(helper_io_writer(&io_ctx), proto.Req_Close{doc = op.helper_doc}) != .Ok {
			kill_helper_locked(op)
		}
		return
	}

	if spawn_err := ensure_helper(op); spawn_err != .None {
		op.err = spawn_err
		return
	}

	deadline := time.tick_add(time.tick_now(), time.Duration(op.timeout_ms) * time.Millisecond)
	io_ctx := helper_io_begin(&g_client.helper, deadline, &g_client.abort_flag, cancel)
	w := helper_io_writer(&io_ctx)
	r := helper_io_reader(&io_ctx)
	alloc := sdlhost.task_allocator()

	limits := proto.DEFAULT_LIMITS
	if op.max_pixels > 0 {
		limits.max_pixels = op.max_pixels
	}

	#partial switch op.kind {
	case .Open:
		open_wire_id := next_wire_id()
		if wst := proto.write_request(w, proto.Req_Open{req_id = open_wire_id, path = op.path}, limits); wst != .Ok {
			kill_helper_locked(op)
			op.err = io_ctx.timed_out ? .Timed_Out : .Helper_Crashed
			return
		}

		rep, rst := proto.read_reply(r, limits, alloc)
		if rst != .Ok {
			// Stream is out of sync (Truncated, Oversized, Invalid_Kind,
			// Invalid_Payload, Limit_Exceeded, Eof, Io_Error, Alloc_Failed),
			// canceled, or timed out: immediately kill & reap and never read
			// this pipe again.
			kill_helper_locked(op)
			op.err = io_ctx.timed_out ? .Timed_Out : .Helper_Crashed
			return
		}

		opened: proto.Rep_Opened
		switch v in rep {
		case proto.Rep_Error:
			if v.req_id != open_wire_id {
				kill_helper_locked(op)
				op.err = .Helper_Crashed
				return
			}
			op.err = v.code
			return
		case proto.Rep_Opened:
			if v.req_id != open_wire_id {
				kill_helper_locked(op)
				op.err = .Helper_Crashed
				return
			}
			opened = v
		case proto.Rep_Pages, proto.Rep_Rendered:
			proto.reply_destroy(&rep, alloc)
			kill_helper_locked(op)
			op.err = .Helper_Crashed
			return
		}

		// Immediately fetch Page_Info in the same serialized round-trip.
		info_wire_id := next_wire_id()
		if wst := proto.write_request(w, proto.Req_Page_Info{req_id = info_wire_id, doc = opened.doc}, limits); wst != .Ok {
			kill_helper_locked(op)
			op.err = io_ctx.timed_out ? .Timed_Out : .Helper_Crashed
			return
		}

		rep2, rst2 := proto.read_reply(r, limits, alloc)
		if rst2 != .Ok {
			kill_helper_locked(op)
			op.err = io_ctx.timed_out ? .Timed_Out : .Helper_Crashed
			return
		}

		switch v in rep2 {
		case proto.Rep_Error:
			if v.req_id != info_wire_id {
				kill_helper_locked(op)
				op.err = .Helper_Crashed
				return
			}
			// Best-effort close of the opened doc on helper.
			if proto.write_request(w, proto.Req_Close{doc = opened.doc}, limits) != .Ok {
				kill_helper_locked(op)
			}
			op.err = v.code
			return
		case proto.Rep_Pages:
			if v.req_id != info_wire_id || u32(len(v.sizes_pt)) != opened.page_count {
				proto.reply_destroy(&rep2, alloc)
				kill_helper_locked(op)
				op.err = .Helper_Crashed
				return
			}
			op.opened_helper_doc = opened.doc
			op.opened_helper_gen = g_client.helper.gen
			op.sizes_pt = v.sizes_pt
			op.err = .None
			return
		case proto.Rep_Opened, proto.Rep_Rendered:
			proto.reply_destroy(&rep2, alloc)
			kill_helper_locked(op)
			op.err = .Helper_Crashed
			return
		}

	case .Render:
		render_doc := op.helper_doc
		// If the helper that originally opened this document died or was
		// restarted, transparently reopen the document on the fresh helper
		// before rendering.
		if render_doc == 0 || g_client.helper.gen != op.helper_gen {
			if len(op.path) == 0 {
				op.err = .Helper_Crashed
				return
			}
			reopen_wire_id := next_wire_id()
			if wst := proto.write_request(w, proto.Req_Open{req_id = reopen_wire_id, path = op.path}, limits); wst != .Ok {
				kill_helper_locked(op)
				op.err = io_ctx.timed_out ? .Timed_Out : .Helper_Crashed
				return
			}
			orep, orst := proto.read_reply(r, limits, alloc)
			if orst != .Ok {
				kill_helper_locked(op)
				op.err = io_ctx.timed_out ? .Timed_Out : .Helper_Crashed
				return
			}
			switch v in orep {
			case proto.Rep_Error:
				if v.req_id != reopen_wire_id {
					kill_helper_locked(op)
					op.err = .Helper_Crashed
					return
				}
				op.err = v.code
				return
			case proto.Rep_Opened:
				if v.req_id != reopen_wire_id {
					kill_helper_locked(op)
					op.err = .Helper_Crashed
					return
				}
				// Refresh page sizes on reopen (especially when page_count !=
				// expected_pages or the file on disk was replaced).
				reopen_info_id := next_wire_id()
				if wst := proto.write_request(w, proto.Req_Page_Info{req_id = reopen_info_id, doc = v.doc}, limits); wst != .Ok {
					kill_helper_locked(op)
					op.err = io_ctx.timed_out ? .Timed_Out : .Helper_Crashed
					return
				}
				irep, irst := proto.read_reply(r, limits, alloc)
				if irst != .Ok {
					kill_helper_locked(op)
					op.err = io_ctx.timed_out ? .Timed_Out : .Helper_Crashed
					return
				}
				refreshed_sizes: []dagda.Size
				switch iv in irep {
				case proto.Rep_Error:
					if iv.req_id != reopen_info_id {
						kill_helper_locked(op)
						op.err = .Helper_Crashed
						return
					}
					if proto.write_request(w, proto.Req_Close{doc = v.doc}, limits) != .Ok {
						kill_helper_locked(op)
					}
					op.err = iv.code
					return
				case proto.Rep_Pages:
					if iv.req_id != reopen_info_id || u32(len(iv.sizes_pt)) != v.page_count {
						proto.reply_destroy(&irep, alloc)
						kill_helper_locked(op)
						op.err = .Helper_Crashed
						return
					}
					refreshed_sizes = iv.sizes_pt
				case proto.Rep_Opened, proto.Rep_Rendered:
					proto.reply_destroy(&irep, alloc)
					kill_helper_locked(op)
					op.err = .Helper_Crashed
					return
				}

				render_doc = v.doc
				op.reopened_helper_doc = v.doc
				op.reopened_helper_gen = g_client.helper.gen
				op.reopened_sizes_pt = refreshed_sizes

				if op.page >= v.page_count {
					op.err = .Not_Found
					return
				}
				if _, _, dim_ok := proto.compute_render_dimensions(refreshed_sizes[op.page], op.scale, limits.max_pixels, limits.max_axis_px); !dim_ok {
					op.err = .Too_Large
					return
				}
			case proto.Rep_Pages, proto.Rep_Rendered:
				proto.reply_destroy(&orep, alloc)
				kill_helper_locked(op)
				op.err = .Helper_Crashed
				return
			}
		}

		render_wire_id := next_wire_id()
		req := proto.Req_Render{
			req_id     = render_wire_id,
			doc        = render_doc,
			page       = op.page,
			scale      = op.scale,
			max_pixels = limits.max_pixels,
		}
		if wst := proto.write_request(w, req, limits); wst != .Ok {
			kill_helper_locked(op)
			op.err = io_ctx.timed_out ? .Timed_Out : .Helper_Crashed
			return
		}

		rep, rst := proto.read_reply(r, limits, alloc)
		if rst != .Ok {
			kill_helper_locked(op)
			op.err = io_ctx.timed_out ? .Timed_Out : .Helper_Crashed
			return
		}

		switch v in rep {
		case proto.Rep_Error:
			if v.req_id != render_wire_id {
				kill_helper_locked(op)
				op.err = .Helper_Crashed
				return
			}
			op.err = v.code
			return
		case proto.Rep_Rendered:
			if v.req_id != render_wire_id || u64(len(v.rgba)) != u64(v.width) * u64(v.height) * 4 {
				proto.reply_destroy(&rep, alloc)
				kill_helper_locked(op)
				op.err = .Helper_Crashed
				return
			}
			op.width = v.width
			op.height = v.height
			op.rgba = v.rgba
			op.err = .None
			return
		case proto.Rep_Opened, proto.Rep_Pages:
			proto.reply_destroy(&rep, alloc)
			kill_helper_locked(op)
			op.err = .Helper_Crashed
			return
		}
	}
}

@(private = "file")
apply_reopened_doc_handle :: proc(op: ^Queued_Op) {
	if op.reopened_helper_doc == 0 {
		return
	}
	// If the helper died again after reopening during the same Render, the
	// reopened handle is already gone.
	if op.helper_died && op.died_helper_gen == op.reopened_helper_gen {
		op.reopened_helper_doc = 0
		return
	}
	doc_handle := op.reopened_helper_doc
	doc_gen := op.reopened_helper_gen
	op.reopened_helper_doc = 0
	if entry := find_doc(op.doc); entry != nil && !entry.closed {
		entry.helper_doc = doc_handle
		entry.helper_gen = doc_gen
		entry.dead = false
		if op.reopened_sizes_pt != nil {
			if entry.sizes_pt != nil {
				delete(entry.sizes_pt, sdlhost.task_allocator())
			}
			entry.sizes_pt = op.reopened_sizes_pt
			op.reopened_sizes_pt = nil
		}
	} else {
		enqueue_close(doc_handle, doc_gen)
	}
}

@(private = "file")
worker_deliver :: proc(_: rawptr, raw: rawptr) -> bool {
	op := (^Queued_Op)(raw)
	if op.client_gen != g_client.client_gen || g_client.shutting_down {
		return false
	}
	if op.helper_died {
		mark_docs_dead_for_gen(op.died_helper_gen)
	}
	apply_reopened_doc_handle(op)
	if op.soft_canceled {
		// Result dropped on host thread without killing the helper. If an Open
		// succeeded, worker_cleanup will enqueue Req_Close because !delivered.
		return false
	}
	op.delivered = true

	switch op.kind {
	case .Open:
		if op.err == .None {
			g_client.next_doc_id += 1
			doc_id := Doc(g_client.next_doc_id)
			if g_client.docs.allocator.procedure == nil {
				g_client.docs = make([dynamic]Doc_Entry, sdlhost.task_allocator())
			}
			_, _ = append(&g_client.docs, Doc_Entry{
				id         = doc_id,
				path       = op.path,
				helper_doc = op.opened_helper_doc,
				helper_gen = op.opened_helper_gen,
				sizes_pt   = op.sizes_pt,
			})
			op.path = ""       // ownership transferred to Doc_Entry
			op.sizes_pt = nil  // ownership transferred to Doc_Entry
			if op.open_cb != nil {
				op.open_cb(doc_id, .None, op.user)
			}
		} else {
			if op.open_cb != nil {
				op.open_cb(0, op.err, op.user)
			}
		}
		return true

	case .Render:
		if op.err == .None {
			rgba := op.rgba
			op.rgba = nil // ownership transferred to Render_Callback
			if op.render_cb != nil {
				op.render_cb(op.req_id, op.width, op.height, rgba, .None, op.user)
			} else {
				free_pixels(rgba)
			}
		} else {
			if op.render_cb != nil {
				op.render_cb(op.req_id, 0, 0, nil, op.err, op.user)
			}
		}
		return true

	case .Close:
		return false

	case .Error_Only:
		if op.is_open_err {
			if op.open_cb != nil {
				op.open_cb(0, op.err, op.user)
			}
		} else {
			if op.render_cb != nil {
				op.render_cb(op.req_id, 0, 0, nil, op.err, op.user)
			}
		}
		return true
	}
	return false
}

@(private = "file")
worker_cleanup :: proc(_: rawptr, raw: rawptr) {
	op := (^Queued_Op)(raw)
	same_gen := op.client_gen == g_client.client_gen && !g_client.shutting_down

	if same_gen {
		if op.helper_died {
			mark_docs_dead_for_gen(op.died_helper_gen)
		}
		// Keep a reopened handle even if this Render was canceled mid-flight.
		apply_reopened_doc_handle(op)
		// If an Open succeeded on the helper but was canceled before deliver,
		// enqueue a Close so the helper doesn't leak the document.
		if op.kind == .Open && !op.delivered && op.err == .None && op.opened_helper_doc != 0 {
			enqueue_close(op.opened_helper_doc, op.opened_helper_gen)
		}
		if g_client.in_flight && g_client.in_flight_req == op.req_id {
			g_client.in_flight = false
			g_client.in_flight_req = 0
			g_client.in_flight_task = 0
			g_client.in_flight_op = nil
		}
	}

	free_op(op)

	if same_gen {
		_ = pump_queue(from_enqueue = false)
	}
}

// deliver_submit_failure invokes `op`'s error callback on the host thread when
// a previously queued op (whose Request_Id was already returned to the caller)
// cannot be submitted to the task pool. Never frees a queued op silently.
@(private = "file")
deliver_submit_failure :: proc(op: ^Queued_Op) {
	if op == nil {
		return
	}
	kind := op.kind
	is_open_err := op.is_open_err
	soft_canceled := op.soft_canceled
	req_id := op.req_id
	open_cb := op.open_cb
	render_cb := op.render_cb
	user := op.user
	free_op(op)

	if soft_canceled || kind == .Close {
		return
	}
	if kind == .Open || (kind == .Error_Only && is_open_err) {
		if open_cb != nil {
			open_cb(0, .Helper_Crashed, user)
		}
	} else {
		if render_cb != nil {
			render_cb(req_id, 0, 0, nil, .Helper_Crashed, user)
		}
	}
}

// enqueue_op queues `op` and starts it if no PDF task is currently in flight.
// Returns false (and frees `op`) if no task pool is active to accept the task.
@(private = "file")
enqueue_op :: proc(op: ^Queued_Op) -> bool {
	if g_client.queue.allocator.procedure == nil {
		g_client.queue = make([dynamic]^Queued_Op, sdlhost.task_allocator())
	}
	was_idle := !g_client.in_flight
	_, _ = append(&g_client.queue, op)
	if was_idle {
		return pump_queue(from_enqueue = true)
	}
	return true
}

@(private = "file")
enqueue_close :: proc(helper_doc, helper_gen: u64) {
	if helper_doc == 0 {
		return
	}
	op, err := new(Queued_Op, sdlhost.task_allocator())
	if err != nil {
		return
	}
	op^ = {
		kind       = .Close,
		req_id     = next_req_id(),
		client_gen = g_client.client_gen,
		helper_doc = helper_doc,
		helper_gen = helper_gen,
		timeout_ms = effective_timeout_ms(),
	}
	_ = enqueue_op(op)
}

// pump_queue submits at most ONE PDF task to the sdlhost task pool at a time.
// Returns true if a task was submitted (or one is already in flight).
@(private = "file")
pump_queue :: proc(from_enqueue: bool) -> bool {
	if g_client.in_flight {
		return true
	}
	if g_client.shutting_down {
		return false
	}
	for len(g_client.queue) > 0 {
		op := g_client.queue[0]
		ordered_remove(&g_client.queue, 0)

		// Refresh doc state for queued Renders in case the doc was closed or
		// its helper handle was updated/reopened while waiting in the FIFO queue.
		if op.kind == .Render {
			entry := find_doc(op.doc)
			if entry == nil || entry.closed {
				op.kind = .Error_Only
				op.immediate_err = .Not_Found
				op.is_open_err = false
			} else if entry.dead {
				// Mark handle 0 so worker_run spawns a fresh helper and
				// transparently reopens `op.path`.
				op.helper_doc = 0
				op.helper_gen = 0
			} else {
				op.helper_doc = entry.helper_doc
				op.helper_gen = entry.helper_gen
			}
		}

		tid := submit_pool_task({
			work    = worker_run,
			deliver = worker_deliver,
			cleanup = worker_cleanup,
			job     = op,
		})
		if tid == 0 {
			if from_enqueue {
				// Synchronous open/render when idle: return 0 to the caller.
				free_op(op)
				return false
			}
			// Previously queued ops already returned non-zero Request_Ids:
			// detach g_client.queue into a local list BEFORE invoking any
			// callbacks so a re-entrant open()/render() cannot pick up or drop
			// older queued ops.
			gen := g_client.client_gen
			remaining := g_client.queue
			g_client.queue = nil
			defer delete(remaining)

			deliver_submit_failure(op)
			for next_op in remaining {
				if g_client.shutting_down || g_client.client_gen != gen {
					free_op(next_op)
				} else {
					deliver_submit_failure(next_op)
				}
			}
			return false
		}
		g_client.in_flight = true
		g_client.in_flight_req = op.req_id
		g_client.in_flight_task = tid
		g_client.in_flight_op = op
		return true
	}
	return false
}

// open opens the PDF at `path` asynchronously through the helper process,
// fetching its page count and page sizes together before calling `done` on the
// host thread. Call from `on_ready` or later while a Dagda window is active.
// Returns a Request_Id that can be passed to `cancel`, or 0 if no window/task
// pool is active, during shutdown, or on allocation failure (when 0 is
// returned, `done` will not be called). Host thread only.
open :: proc(path: string, done: Open_Callback, user: rawptr) -> Request_Id {
	if g_client.shutting_down {
		return 0
	}
	alloc := sdlhost.task_allocator()
	op, err := new(Queued_Op, alloc)
	if err != nil {
		return 0
	}
	req_id := next_req_id()
	op^ = {
		kind       = .Open,
		req_id     = req_id,
		client_gen = g_client.client_gen,
		max_pixels = effective_max_pixels(),
		timeout_ms = effective_timeout_ms(),
		open_cb    = done,
		user       = user,
	}

	if len(path) == 0 || u64(len(path)) > u64(proto.MAX_PATH_BYTES) {
		op.kind = .Error_Only
		op.immediate_err = .Not_Found
		op.is_open_err = true
		return enqueue_op(op) ? req_id : 0
	}
	for b in transmute([]u8)path {
		if b == 0 {
			op.kind = .Error_Only
			op.immediate_err = .Not_Found
			op.is_open_err = true
			return enqueue_op(op) ? req_id : 0
		}
	}
	op.path = strings.clone(path, alloc)
	return enqueue_op(op) ? req_id : 0
}

// page_count returns the number of pages cached when `d` was opened, or 0 if
// `d` is invalid or closed. Performs no IPC. Host thread only.
page_count :: proc(d: Doc) -> int {
	entry := find_doc(d)
	if entry == nil || entry.closed {
		return 0
	}
	return len(entry.sizes_pt)
}

// page_size returns the cached size in PDF points (1/72 inch) of 0-based
// `page` in `d`, or `{0, 0}` if out of range. Performs no IPC. Host thread only.
page_size :: proc(d: Doc, page: int) -> dagda.Size {
	entry := find_doc(d)
	if entry == nil || entry.closed || page < 0 || page >= len(entry.sizes_pt) {
		return {}
	}
	return entry.sizes_pt[page]
}

// render schedules an asynchronous render of 0-based `page` of `d` at `scale`
// pixels per PDF point (typically `zoom * window_scale`). `done` is called on
// the host thread with tightly packed RGBA8 pixels. If the helper died since
// `d` was opened, `render` transparently restarts the helper and reopens `d`.
// Call from `on_ready` or later while a Dagda window is active; returns 0 if
// no task pool is active, during shutdown, or on allocation failure (when 0 is
// returned, `done` will not be called). Host thread only.
render :: proc(d: Doc, page: int, scale: f32, done: Render_Callback, user: rawptr) -> Request_Id {
	if g_client.shutting_down {
		return 0
	}
	alloc := sdlhost.task_allocator()
	op, err := new(Queued_Op, alloc)
	if err != nil {
		return 0
	}
	req_id := next_req_id()
	max_px := effective_max_pixels()
	op^ = {
		kind       = .Render,
		req_id     = req_id,
		client_gen = g_client.client_gen,
		doc        = d,
		scale      = scale,
		max_pixels = max_px,
		timeout_ms = effective_timeout_ms(),
		render_cb  = done,
		user       = user,
	}

	entry := find_doc(d)
	if entry == nil || entry.closed {
		op.kind = .Error_Only
		op.immediate_err = .Not_Found
		return enqueue_op(op) ? req_id : 0
	}
	if page < 0 || page >= len(entry.sizes_pt) {
		op.kind = .Error_Only
		op.immediate_err = .Not_Found
		return enqueue_op(op) ? req_id : 0
	}
	if _, _, dim_ok := proto.compute_render_dimensions(entry.sizes_pt[page], scale, max_px, proto.DEFAULT_MAX_AXIS_PX); !dim_ok {
		op.kind = .Error_Only
		op.immediate_err = .Too_Large
		return enqueue_op(op) ? req_id : 0
	}

	op.path = strings.clone(entry.path, alloc)
	if !entry.dead {
		op.helper_doc = entry.helper_doc
		op.helper_gen = entry.helper_gen
	}
	op.page = u32(page)
	return enqueue_op(op) ? req_id : 0
}

// cancel cancels a pending or in-flight `open` or `render` request.
// Queued requests are dropped immediately before reaching the helper. An
// in-flight request is soft-canceled: the helper finishes cleanly within its
// deadline (staying alive and in sync) and its result is dropped on delivery.
// Host thread only.
cancel :: proc(r: Request_Id) {
	if r == 0 {
		return
	}
	for op, i in g_client.queue {
		if op.req_id == r {
			ordered_remove(&g_client.queue, i)
			free_op(op)
			return
		}
	}
	if g_client.in_flight && g_client.in_flight_req == r && g_client.in_flight_op != nil {
		g_client.in_flight_op.soft_canceled = true
	}
}

// close releases the cached metadata for `d` and asks the helper to close its
// handle. Host thread only.
close :: proc(d: Doc) {
	if d == 0 {
		return
	}
	alloc := sdlhost.task_allocator()
	for &e, i in g_client.docs {
		if e.id == d {
			helper_doc := e.helper_doc
			helper_gen := e.helper_gen
			dead := e.dead
			if len(e.path) > 0 {
				delete(e.path, alloc)
			}
			if e.sizes_pt != nil {
				delete(e.sizes_pt, alloc)
			}
			unordered_remove(&g_client.docs, i)
			if !dead && helper_doc != 0 && !g_client.shutting_down {
				enqueue_close(helper_doc, helper_gen)
			}
			return
		}
	}
}

// shutdown stops the helper process, cancels and drops queued work, and frees
// all cached document metadata. Call before `sdlhost.run` returns (for example,
// from `on_close_request`); safe to call multiple times. Host thread only.
shutdown :: proc() {
	g_client.shutting_down = true
	g_client.client_gen += 1
	sync.atomic_store_explicit(&g_client.abort_flag, true, .Release)

	if g_client.in_flight && g_client.in_flight_task != 0 {
		cancel_pool_task(g_client.in_flight_task)
	}
	g_client.in_flight = false
	g_client.in_flight_req = 0
	g_client.in_flight_task = 0
	g_client.in_flight_op = nil
	g_client.test_fail_next_submit = false

	for op in g_client.queue {
		free_op(op)
	}
	delete(g_client.queue)
	g_client.queue = nil

	// Wait for any active worker round-trip to observe abort_flag and release
	// helper_mu, then cleanly stop (or kill) and reap the helper process.
	sync.mutex_lock(&g_client.helper_mu)
	if helper_is_running(&g_client.helper) {
		helper_graceful_stop(&g_client.helper, 500)
	}
	sync.mutex_unlock(&g_client.helper_mu)

	alloc := sdlhost.task_allocator()
	for &e in g_client.docs {
		if len(e.path) > 0 {
			delete(e.path, alloc)
		}
		if e.sizes_pt != nil {
			delete(e.sizes_pt, alloc)
		}
	}
	delete(g_client.docs)
	g_client.docs = nil

	if len(g_client.test_helper_path) > 0 {
		delete(g_client.test_helper_path, alloc)
		g_client.test_helper_path = ""
	}
	g_client.test_disable_discovery = false
	g_client.test_pool = nil
	g_client.timeout_ms_override = 0
	g_client.max_pixels_override = 0

	sync.atomic_store_explicit(&g_client.abort_flag, false, .Release)
	g_client.shutting_down = false
}
