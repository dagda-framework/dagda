package sdlhost

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Run traces (issue #147, docs/scripts.md).
//
//	app --trace run.jsonl [--socket PATH] [--control-stdin] [--script steps.json]
//
// A trace is JSON Lines, one record per thing that happened, in the order it
// happened: the input the host handled (with where it came from), the driver
// requests it answered, and the app callbacks each caused. It works on any
// run, scripted or not.
//
// Input provenance. Every SDL input event is tagged when it enters SDL's
// queue (an event watch): "script" or "control_stdin" when the host pushed it
// for a --script step or a --control-stdin line, otherwise "device" (the
// platform: keyboard, mouse, IME). All three are local input: callbacks they
// cause run with current_action_origin() == .Local. Driver requests (socket
// or a script's invoke/driver step) are "driver" and their callbacks .Driver.
//
// Revisions. frame_serial counts the host's frame builds and paints; it is
// not a document revision. When the app supplies edits.revision_of, records
// that name an object carry "revision", that object's current revision (null
// when the app has none or does not know the id).
//
// Privacy. Driver requests and replies are recorded with every value whose
// key names a credential (auth, token, secret, password, credential, cookie,
// session, signature, api_key) replaced by "[redacted]"; a line that is not
// JSON is recorded only by its length. The trace keeps no app pointers:
// callback arguments are copied into the record while the callback runs.

Trace_Source :: enum u8 {
	Device,
	Control_Stdin,
	Script,
	Driver_Input, // a driver input op (#148)
}

@(private = "file")
TRACE_SOURCE_NAMES := [Trace_Source]string {
	.Device        = "device",
	.Control_Stdin = "control_stdin",
	.Script        = "script",
	.Driver_Input  = "driver_input",
}

// TRACE_PENDING_INPUT bounds input events tagged but not yet handled; older
// tags are dropped (their events are then reported as "device").
TRACE_PENDING_INPUT :: 512

@(private = "file")
Trace_Tag :: struct {
	timestamp: u64,
	type:      sdl.EventType,
	source:    Trace_Source,
}

Tracer :: struct {
	path:        string,
	file:        ^os.File,
	line:        int, // records written
	cause:       int, // record of the input or request being handled; 0 none
	cause_driver: bool, // that record is a driver request
	assistive_depth: int, // nested assistive helpers belong to the outer request
	h:           ^Host,
	// run_multi (#296): one tracer serves every window. The window a record
	// belongs to is the callback host of the moment (trace_host), and each
	// window keeps its own unwrapped app (Host.trace_app).
	multi:       bool,
	// The app as given to run. The host calls the traced callbacks below,
	// which forward to these and record the call.
	app:         App,
	mu:          sync.Mutex,
	tags:        [TRACE_PENDING_INPUT]Trace_Tag,
	tag_count:   int,
	watching:    bool,
	// Composition as last recorded, for apps without on_composition.
	composition: Active_Composition,
	// Callback records since the last script calls step (owned copies),
	// kept only when collect_calls is set (a --script run): a plain trace
	// retains nothing after a record is written.
	collect_calls: bool,
	pending:     [dynamic]string,
	// The first write that failed: the trace is incomplete from there on,
	// nothing more is written, and the run exits non-zero (trace_failed).
	write_failed: bool,
	write_error:  os.Error,
	scratch:     strings.Builder,
}

@(private = "package", thread_local)
tracer_active: ^Tracer

// trace_inject_source is where input pushed by this thread comes from. The
// host sets it on its own thread around script steps and --control-stdin;
// SDL runs event watches on the thread that queues the event, so an event a
// platform or other thread queues meanwhile still reads .Device.
@(private = "package", thread_local)
trace_inject_source: Trace_Source

// trace_host is the window whose state a record reports: the run's one host,
// or under run_multi the window being dispatched.
@(private = "package")
trace_host :: proc(t: ^Tracer) -> ^Host {
	if t.multi {
		return callback_host
	}
	return t.h
}

// trace_owns reports whether h's callbacks and assistive requests belong in t.
@(private = "package")
trace_owns :: proc(t: ^Tracer, h: ^Host) -> bool {
	if h == nil {
		return false
	}
	return t.h == h || (t.multi && h.traced)
}

// trace_app is the app the traced callbacks forward to: the dispatching
// window's own under run_multi, the run's app otherwise.
@(private = "package")
trace_app :: proc(t: ^Tracer) -> ^App {
	if t.multi {
		if h := callback_host; h != nil && h.traced {
			return &h.trace_app
		}
	}
	return &t.app
}

tracer_open :: proc(t: ^Tracer, path: string) -> bool {
	f, err := os.create(path)
	if err != nil {
		fmt.eprintf("cannot write trace %s: %v\n", path, err)
		return false
	}
	t.path, t.file = path, f
	strings.builder_init(&t.scratch)
	return true
}

// tracer_finish closes the trace file; later records are dropped.
tracer_finish :: proc(t: ^Tracer) {
	if t.file == nil {
		return
	}
	err := os.close(t.file)
	t.file = nil
	if err != nil && !t.write_failed {
		t.write_failed, t.write_error = true, err
		fmt.eprintf("trace %s: close failed: %v; the trace is incomplete\n", t.path, err)
	}
}

tracer_close :: proc(t: ^Tracer) {
	tracer_unwatch(t)
	tracer_finish(t)
	for c in t.pending {
		delete(c)
	}
	delete(t.pending)
	strings.builder_destroy(&t.scratch)
	t^ = {}
}

// tracer_watch tags input as it enters SDL's queue. Call after SDL_Init.
tracer_watch :: proc(t: ^Tracer) {
	if !t.watching {
		t.watching = sdl.AddEventWatch(trace_event_watch, t)
	}
}

tracer_unwatch :: proc(t: ^Tracer) {
	if t.watching {
		sdl.RemoveEventWatch(trace_event_watch, t)
		t.watching = false
	}
}

@(private = "file")
trace_is_input :: proc(type: sdl.EventType) -> bool {
	#partial switch type {
	case .KEY_DOWN, .KEY_UP, .TEXT_INPUT, .TEXT_EDITING, .MOUSE_BUTTON_DOWN, .MOUSE_BUTTON_UP,
	     .MOUSE_MOTION, .MOUSE_WHEEL, .PINCH_UPDATE, .DROP_FILE, .DROP_TEXT, .DROP_BEGIN, .DROP_COMPLETE,
	     .WINDOW_CLOSE_REQUESTED, .QUIT, .WINDOW_FOCUS_LOST:
		return true
	}
	return false
}

@(private = "package")
trace_event_watch :: proc "c" (userdata: rawptr, event: ^sdl.Event) -> bool {
	context = runtime.default_context()
	t := (^Tracer)(userdata)
	if event == nil || !trace_is_input(event.type) {
		return true
	}
	sync.mutex_guard(&t.mu)
	if t.tag_count == len(t.tags) {
		copy(t.tags[:], t.tags[1:])
		t.tag_count -= 1
	}
	t.tags[t.tag_count] = {timestamp = event.common.timestamp, type = event.type, source = trace_inject_source}
	t.tag_count += 1
	return true
}

@(private = "package")
trace_take_source :: proc(t: ^Tracer, ev: ^sdl.Event) -> Trace_Source {
	sync.mutex_guard(&t.mu)
	for i in 0 ..< t.tag_count {
		tag := t.tags[i]
		if tag.timestamp == ev.common.timestamp && tag.type == ev.type {
			copy(t.tags[i:t.tag_count - 1], t.tags[i + 1:t.tag_count])
			t.tag_count -= 1
			return tag.source
		}
	}
	return .Device
}

// --- Writing records ----------------------------------------------------------

// trace_begin starts a record in t.scratch; trace_end writes it.
@(private = "package")
trace_begin :: proc(t: ^Tracer, event: string) -> ^strings.Builder {
	strings.builder_reset(&t.scratch)
	t.line += 1
	th := trace_host(t)
	frame_serial: u64 = th != nil ? th.frame_serial : 0
	fmt.sbprintf(&t.scratch, `{{"line":%d,"event":"%s","t_ms":%d,"frame_serial":%d`, t.line, event, sdl.GetTicks(), frame_serial)
	// run_multi (#296): which window the record belongs to, when one is.
	if t.multi && th != nil && active_dispatch_window_id != 0 {
		fmt.sbprintf(&t.scratch, `,"window":%d`, u64(active_dispatch_window_id))
	}
	return &t.scratch
}

@(private = "package")
trace_end :: proc(t: ^Tracer) {
	strings.write_string(&t.scratch, "}\n")
	if t.file == nil || t.write_failed {
		return
	}
	data := strings.to_string(t.scratch)
	n, err := os.write_string(t.file, data)
	if err == nil && n != len(data) {
		err = .Short_Write
	}
	if err != nil {
		t.write_failed, t.write_error = true, err
		fmt.eprintf("trace %s: write failed at line %d: %v; the trace is incomplete\n", t.path, t.line, err)
	}
}

// trace_failed reports a trace that could not be written whole (and says so
// on stderr). run exits non-zero for it, even when everything else passed.
trace_failed :: proc(t: ^Tracer) -> bool {
	return t.write_failed
}

@(private = "package")
trace_quote :: proc(b: ^strings.Builder, s: string) {
	driver.write_json_string(b, s)
}

// trace_revision writes ,"revision":N or ,"revision":null for id.
@(private = "file")
trace_revision :: proc(t: ^Tracer, b: ^strings.Builder, id: dagda.Object_Id) {
	if trace_app(t).edits.revision_of != nil {
		if rev, ok := trace_app(t).edits.revision_of(trace_app(t).edits.user_data, id); ok {
			fmt.sbprintf(b, `,"revision":%d`, u64(rev))
			return
		}
	}
	strings.write_string(b, `,"revision":null`)
}

// --- Input ----------------------------------------------------------------

// trace_input records one SDL event the host is about to handle and makes it
// the cause of the callbacks that follow. Pointer motion from the device is
// not recorded (it would dominate the trace); injected motion is.
trace_input :: proc(t: ^Tracer, ev: ^sdl.Event) {
	t.cause = 0
	if !trace_is_input(ev.type) {
		return
	}
	source := trace_take_source(t, ev)
	if ev.type == .MOUSE_MOTION && source == .Device {
		return
	}
	h := trace_host(t)
	masked_focused := h != nil && h.text_edit.focused && host_is_masked_field(h, h.text_edit.active_id)
	b := trace_begin(t, "input")
	fmt.sbprintf(b, `,"origin":"local","source":"%s"`, TRACE_SOURCE_NAMES[source])
	#partial switch ev.type {
	case .KEY_DOWN, .KEY_UP:
		fmt.sbprintf(b, `,"kind":"%s","key":`, ev.type == .KEY_DOWN ? "key_down" : "key_up")
		if masked_focused && !trace_key_is_safe_in_masked_field(ev.key.key, ev.key.mod) {
			trace_quote(b, "[redacted]")
		} else {
			trace_quote(b, string(sdl.GetKeyName(ev.key.key)))
		}
		strings.write_string(b, `,"mods":[`)
		n := 0
		for m in ([?]struct{bits: sdl.Keymod, name: string}{{sdl.KMOD_CTRL, "ctrl"}, {sdl.KMOD_SHIFT, "shift"}, {sdl.KMOD_ALT, "alt"}, {sdl.KMOD_GUI, "gui"}}) {
			if ev.key.mod & m.bits != {} {
				fmt.sbprintf(b, `%s"%s"`, n > 0 ? "," : "", m.name)
				n += 1
			}
		}
		fmt.sbprintf(b, `],"repeat":%v`, ev.key.repeat)
	case .TEXT_INPUT:
		raw_text := ev.text.text != nil ? string(ev.text.text) : ""
		strings.write_string(b, `,"kind":"text","text":`)
		if masked_focused {
			trace_quote(b, "[redacted]")
			fmt.sbprintf(b, `,"text_length":%d`, dagda.grapheme_count(raw_text))
		} else {
			trace_quote(b, raw_text)
		}
	case .TEXT_EDITING:
		raw_pre := ev.edit.text != nil ? string(ev.edit.text) : ""
		strings.write_string(b, `,"kind":"preedit","text":`)
		if masked_focused {
			trace_quote(b, "[redacted]")
			fmt.sbprintf(b, `,"text_length":%d,"start":%d,"length":%d`, dagda.grapheme_count(raw_pre), ev.edit.start, ev.edit.length)
		} else {
			trace_quote(b, raw_pre)
			fmt.sbprintf(b, `,"start":%d,"length":%d`, ev.edit.start, ev.edit.length)
		}
	case .MOUSE_BUTTON_DOWN, .MOUSE_BUTTON_UP:
		fmt.sbprintf(b, `,"kind":"%s","button":%d,"clicks":%d,"x":%.2f,"y":%.2f`,
			ev.type == .MOUSE_BUTTON_DOWN ? "pointer_down" : "pointer_up", ev.button.button, ev.button.clicks, ev.button.x, ev.button.y)
	case .MOUSE_MOTION:
		fmt.sbprintf(b, `,"kind":"pointer_move","x":%.2f,"y":%.2f`, ev.motion.x, ev.motion.y)
	case .MOUSE_WHEEL:
		fmt.sbprintf(b, `,"kind":"wheel","dx":%.2f,"dy":%.2f`, ev.wheel.x, ev.wheel.y)
	case .PINCH_UPDATE:
		strings.write_string(b, `,"kind":"pinch"`)
	case .DROP_FILE, .DROP_TEXT, .DROP_BEGIN, .DROP_COMPLETE:
		fmt.sbprintf(b, `,"kind":"drop","phase":"%v"`, ev.type)
	case .WINDOW_CLOSE_REQUESTED, .QUIT:
		strings.write_string(b, `,"kind":"close_request"`)
	case .WINDOW_FOCUS_LOST:
		strings.write_string(b, `,"kind":"focus_lost"`)
	}
	if h != nil && h.text_edit.focused {
		fmt.sbprintf(b, `,"focus":%d`, u64(h.text_edit.active_id))
		trace_revision(t, b, h.text_edit.active_id)
	} else {
		strings.write_string(b, `,"focus":null`)
	}
	trace_end(t)
	t.cause, t.cause_driver = t.line, false
}

// trace_assistive records a request from an assistive technology (AT-SPI on
// Linux; UIA and NSAccessibility adapters call it the same way) as local
// input with source "accessibility", and makes it the cause of what follows
// until trace_assistive_done. Call it on entry, before any guard that can
// refuse, with defer trace_assistive_done(h); a guard that refuses calls
// trace_assistive_refused. Kinds, the same on every OS: a11y_activate,
// a11y_menu_activate, a11y_text_replace, a11y_focus, a11y_select.
@(private = "package")
trace_assistive :: proc(h: ^Host, kind: string, id: dagda.Object_Id) {
	t := tracer_active
	if t == nil || !trace_owns(t, h) {
		return
	}
	t.assistive_depth += 1
	if t.assistive_depth > 1 {
		return // a helper inside the request being traced (focus inside replace)
	}
	b := trace_begin(t, "input")
	fmt.sbprintf(b, `,"origin":"local","source":"accessibility","kind":"%s","id":%d`, kind, u64(id))
	trace_revision(t, b, id)
	trace_end(t)
	t.cause, t.cause_driver = t.line, false
}

// trace_assistive_menu is trace_assistive for a request on a menu title,
// which is named by its index in App.menus and has no element id.
@(private = "package")
trace_assistive_menu :: proc(h: ^Host, kind: string, menu_index: int) {
	t := tracer_active
	if t == nil || !trace_owns(t, h) {
		return
	}
	t.assistive_depth += 1
	if t.assistive_depth > 1 {
		return
	}
	b := trace_begin(t, "input")
	fmt.sbprintf(b, `,"origin":"local","source":"accessibility","kind":"%s","menu_index":%d`, kind, menu_index)
	trace_end(t)
	t.cause, t.cause_driver = t.line, false
}

// trace_assistive_refused records that the host refused the current
// assistive request (reason: not_editable, composing, disabled,
// not_activatable, invalid_edit, ...). Nothing it would have caused follows.
@(private = "package")
trace_assistive_refused :: proc(h: ^Host, reason: string) {
	t := tracer_active
	if t == nil || !trace_owns(t, h) || t.cause == 0 || t.assistive_depth == 0 {
		return
	}
	b := trace_begin(t, "input_refused")
	fmt.sbprintf(b, `,"origin":"local","source":"accessibility","input_line":%d,"reason":`, t.cause)
	trace_quote(b, reason)
	trace_end(t)
}

@(private = "package")
trace_assistive_done :: proc(h: ^Host) {
	if t := tracer_active; t != nil && trace_owns(t, h) && t.assistive_depth > 0 {
		t.assistive_depth -= 1
		if t.assistive_depth == 0 {
			t.cause = 0
		}
	}
}

trace_input_done :: proc(t: ^Tracer) {
	t.cause = 0
}

// --- Driver requests ------------------------------------------------------

@(private = "file")
trace_sensitive_key :: proc(key: string) -> bool {
	lower := strings.to_lower(key, context.temp_allocator)
	for word in ([?]string{"auth", "token", "secret", "password", "passwd", "credential", "cookie", "session", "signature", "api_key", "apikey", "bearer", "private_key"}) {
		if strings.contains(lower, word) {
			return true
		}
	}
	return false
}

@(private = "file")
trace_redact :: proc(v: ^json.Value) -> int {
	n := 0
	#partial switch &x in v {
	case json.Object:
		for k, &val in x {
			if trace_sensitive_key(k) {
				json.destroy_value(val)
				val = json.String(strings.clone("[redacted]"))
				n += 1
			} else {
				n += trace_redact(&val)
			}
		}
	case json.Array:
		for &val in x {
			n += trace_redact(&val)
		}
	}
	return n
}

// trace_write_redacted writes line as JSON with credentials redacted.
@(private = "package")
trace_write_redacted :: proc(b: ^strings.Builder, line: string, h: ^Host = nil) {
	// Exact IDs over the whole u64 range, and strings as written: json_u64.odin.
	v, ok := json_parse(line)
	if !ok {
		fmt.sbprintf(b, `{{"unparsed_bytes":%d}}`, len(line))
		return
	}
	defer json.destroy_value(v)
	trace_redact(&v)
	if h != nil {
		trace_redact_masked_request(h, &v)
	}
	json_write_value(b, v)
}

@(private = "file")
trace_request :: proc(ctx: rawptr, line: string) {
	t := (^Tracer)(ctx)
	b := trace_begin(t, "driver_request")
	fmt.sbprintf(b, `,"origin":"driver","source":"%s","request":`, trace_inject_source == .Script ? "script" : "socket")
	trace_write_redacted(b, line, trace_host(t))
	trace_end(t)
	t.cause, t.cause_driver = t.line, true
}

@(private = "file")
trace_reply :: proc(ctx: rawptr, line: string, reply: string, applied: bool) {
	t := (^Tracer)(ctx)
	b := trace_begin(t, "driver_reply")
	fmt.sbprintf(b, `,"origin":"driver","request_line":%d,"applied":%v,"reply":`, t.cause, applied)
	trace_write_redacted(b, reply)
	trace_end(t)
	t.cause = 0
}

tracer_observer :: proc(t: ^Tracer) -> driver.Request_Observer {
	return {ctx = t, request = trace_request, reply = trace_reply}
}

// --- Callbacks -----------------------------------------------------------------

@(private = "file")
trace_callback_begin :: proc(t: ^Tracer, name: string) -> ^strings.Builder {
	// origin follows the cause: local input or a driver request. A callback
	// with no traced cause (a timer, a rebuild wake, shutdown) has none.
	// action_origin is what current_action_origin() returned to the app,
	// which is .None outside an Action_Handler.
	b := trace_begin(t, "callback")
	fmt.sbprintf(b, `,"callback":"%s"`, name)
	if t.cause > 0 {
		fmt.sbprintf(b, `,"origin":"%s","cause":%d`, t.cause_driver ? "driver" : "local", t.cause)
	} else {
		strings.write_string(b, `,"origin":null,"cause":null`)
	}
	ACTION_ORIGIN_NAMES := [Action_Origin]string{.None = "none", .Local = "local", .Driver = "driver"}
	fmt.sbprintf(b, `,"action_origin":"%s"`, ACTION_ORIGIN_NAMES[current_action_origin()])
	return b
}

@(private = "file")
trace_callback_end :: proc(t: ^Tracer) {
	trace_end(t)
	if t.collect_calls {
		s := strings.to_string(t.scratch)
		append(&t.pending, strings.clone(strings.trim_right(s, "\n")))
	}
}

@(private = "file")
traced_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	t := tracer_active
	r := trace_app(t).handle(user_data, id, action)
	b := trace_callback_begin(t, "handle")
	fmt.sbprintf(b, `,"id":%d,"action":`, u64(id))
	trace_quote(b, driver.action_name(action))
	fmt.sbprintf(b, `,"result":%v`, r)
	trace_revision(t, b, id)
	trace_callback_end(t)
	return r
}

@(private = "file")
traced_undo :: proc(user_data: rawptr) -> bool {
	t := tracer_active
	r := trace_app(t).on_undo(user_data)
	b := trace_callback_begin(t, "undo")
	fmt.sbprintf(b, `,"result":%v`, r)
	trace_callback_end(t)
	return r
}

@(private = "file")
traced_redo :: proc(user_data: rawptr) -> bool {
	t := tracer_active
	r := trace_app(t).on_redo(user_data)
	b := trace_callback_begin(t, "redo")
	fmt.sbprintf(b, `,"result":%v`, r)
	trace_callback_end(t)
	return r
}

@(private = "file")
traced_commit :: proc(user_data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	t := tracer_active
	r := trace_app(t).text_edit.on_commit(user_data, id, text)
	b := trace_callback_begin(t, "commit")
	fmt.sbprintf(b, `,"id":%d,"text":`, u64(id))
	if h := trace_host(t); h != nil && host_is_masked_field(h, id) {
		trace_quote(b, "[redacted]")
		fmt.sbprintf(b, `,"text_length":%d`, dagda.grapheme_count(text))
	} else {
		trace_quote(b, text)
	}
	fmt.sbprintf(b, `,"result":%v`, r)
	trace_revision(t, b, id)
	trace_callback_end(t)
	return r
}

@(private = "file")
traced_text_undo :: proc(user_data: rawptr, id: dagda.Object_Id) -> bool {
	t := tracer_active
	r := trace_app(t).text_edit.on_undo(user_data, id)
	b := trace_callback_begin(t, "text_undo")
	fmt.sbprintf(b, `,"id":%d,"result":%v`, u64(id), r)
	trace_revision(t, b, id)
	trace_callback_end(t)
	return r
}

@(private = "file")
traced_text_redo :: proc(user_data: rawptr, id: dagda.Object_Id) -> bool {
	t := tracer_active
	r := trace_app(t).on_text_redo(user_data, id)
	b := trace_callback_begin(t, "text_redo")
	fmt.sbprintf(b, `,"id":%d,"result":%v`, u64(id), r)
	trace_revision(t, b, id)
	trace_callback_end(t)
	return r
}

@(private = "file")
traced_key :: proc(user_data: rawptr, key: Key, mods: Key_Mods, repeat: bool) -> bool {
	t := tracer_active
	r := trace_app(t).on_key(user_data, key, mods, repeat)
	b := trace_callback_begin(t, "key")
	fmt.sbprintf(b, `,"key":"%v","mods":"%v","repeat":%v,"result":%v`, key, mods, repeat, r)
	trace_callback_end(t)
	return r
}

@(private = "file")
traced_dropdown :: proc(user_data: rawptr, choice: Dropdown_Choice) -> Dropdown_Result {
	t := tracer_active
	r := trace_app(t).on_dropdown(user_data, choice)
	b := trace_callback_begin(t, "dropdown")
	fmt.sbprintf(b, `,"id":%d,"kind":"%v","option":%d,"text":`, u64(choice.dropdown_id), choice.kind, u64(choice.option_id))
	trace_quote(b, choice.text)
	fmt.sbprintf(b, `,"result":"%v"`, r)
	trace_revision(t, b, choice.dropdown_id)
	trace_callback_end(t)
	return r
}

@(private = "file")
traced_color :: proc(user_data: rawptr, ev: Color_Event) -> Color_Result {
	t := tracer_active
	r := trace_app(t).on_color(user_data, ev)
	b := trace_callback_begin(t, "color")
	fmt.sbprintf(b, `,"id":%d,"kind":"%v","result":"%v"`, u64(ev.picker_id), ev.kind, r)
	trace_revision(t, b, ev.picker_id)
	trace_callback_end(t)
	return r
}

@(private = "file")
traced_close_request :: proc(user_data: rawptr) -> bool {
	t := tracer_active
	r := trace_app(t).on_close_request(user_data)
	b := trace_callback_begin(t, "close_request")
	fmt.sbprintf(b, `,"result":%v`, r)
	trace_callback_end(t)
	return r
}

@(private = "file")
traced_edit :: proc(user_data: rawptr, target: dagda.Action_Target, name: string, arg: dagda.Edit_Argument) -> dagda.Edit_Result {
	t := tracer_active
	before := target.base_revision
	r := trace_app(t).edits.handler(user_data, target, name, arg)
	b := trace_callback_begin(t, "edit")
	fmt.sbprintf(b, `,"id":%d,"edit":`, u64(target.id))
	trace_quote(b, name)
	fmt.sbprintf(b, `,"argument":"%v","base_revision":%d,"result":"%v"`, arg.kind, u64(before), r)
	trace_revision(t, b, target.id)
	trace_callback_end(t)
	return r
}

// trace_file_dialog records a dialog result delivered to the app's
// File_Dialog_Callback (#191). A driver dialog-answer has its request as
// cause; a native panel's result has none. Paths are counted, not recorded.
@(private = "package")
trace_file_dialog :: proc(h: ^Host, res: File_Dialog_Result, result: bool) {
	t := tracer_active
	if t == nil || !trace_owns(t, h) {
		return
	}
	b := trace_callback_begin(t, "file_dialog")
	fmt.sbprintf(b, `,"kind":"%v","status":"%v","path_count":%d,"filter_index":%d,"result":%v`, res.kind, res.status, len(res.paths), res.filter_index, result)
	trace_callback_end(t)
}

@(private = "file")
trace_composition_record :: proc(t: ^Tracer, id: dagda.Object_Id, composing: bool, notified: bool) {
	b := trace_callback_begin(t, "composition")
	fmt.sbprintf(b, `,"id":%d,"phase":"%s","app_callback":%v`, u64(id), composing ? "start" : "end", notified)
	trace_revision(t, b, id)
	trace_callback_end(t)
}

@(private = "file")
traced_composition :: proc(user_data: rawptr, field_id: dagda.Object_Id, composing: bool) {
	t := tracer_active
	trace_app(t).on_composition(user_data, field_id, composing)
	trace_composition_record(t, field_id, composing, true)
}

// trace_composition records composition start and end for apps that do not
// set on_composition (for those that do, traced_composition records the
// actual notification). Called by host_report_composition.
@(private = "package")
trace_composition :: proc(t: ^Tracer, current: Active_Composition) {
	if trace_app(t).on_composition != nil {
		return
	}
	previous := t.composition
	if previous == current {
		return
	}
	t.composition = current
	if previous.active {
		trace_composition_record(t, previous.field_id, false, false)
	}
	if current.active {
		trace_composition_record(t, current.field_id, true, false)
	}
}

// tracer_wrap_app returns app with traced callbacks in front of the app's
// own, which t keeps. Only callbacks the app set are replaced, so the host's
// behaviour is unchanged. Selection, hover, pointer and present
// notifications are not traced: they fire on most frames.
tracer_wrap_app :: proc(t: ^Tracer, app: App) -> App {
	t.app = app
	a := app
	if a.handle != nil { a.handle = traced_handle }
	if a.on_undo != nil { a.on_undo = traced_undo }
	if a.on_redo != nil { a.on_redo = traced_redo }
	if a.text_edit.on_commit != nil { a.text_edit.on_commit = traced_commit }
	if a.text_edit.on_undo != nil { a.text_edit.on_undo = traced_text_undo }
	if a.on_text_redo != nil { a.on_text_redo = traced_text_redo }
	if a.on_key != nil { a.on_key = traced_key }
	if a.on_dropdown != nil { a.on_dropdown = traced_dropdown }
	if a.on_color != nil { a.on_color = traced_color }
	if a.on_close_request != nil { a.on_close_request = traced_close_request }
	if a.on_composition != nil { a.on_composition = traced_composition }
	if a.edits.handler != nil { a.edits.handler = traced_edit }
	return a
}
