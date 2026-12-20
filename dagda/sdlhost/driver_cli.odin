package sdlhost

import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:time"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Driver ops for the dagda CLI (#148, docs/cli.md).
//
//   {"op":"about"}  Read. Who this app is: pid, app name, window, and how
//                   far it has handled injected input.
//   {"op":"focus"}  Read. The focused path, innermost first (#179,
//                   focus_scope.odin host_focus_op).
//   {"op":"focus-set","id":N}
//                   Mutate. Keyboard focus to element or scope N, by the
//                   rules of request_focus (#284, focus_request.odin).
//   {"op":"text-selection"}  Read. The focused field's selection and scroll.
//   {"op":"text-select","id":N,"anchor":A,"caret":C}
//                   Mutate. Focus field N with [A, C) selected, by the rules
//                   of request_text_selection (#290,
//                   text_selection_request.odin).
//   {"op":"input","kind":"click"|"double-click"|"right-click"|"move","x":X,"y":Y}
//   {"op":"input","kind":"click"|"double-click","x":X,"y":Y,"modifiers":"ctrl+shift"}
//   {"op":"input","kind":"wheel","x":X,"y":Y,"dx":DX,"dy":DY[,"modifiers":"shift"][,"flipped":true]}
//                   A click or wheel whose own mouse events carry the
//                   modifiers for that gesture only (#259, #283,
//                   SCOPED_MODS_MOUSE_ID): no key events, so keys a person
//                   holds are never pressed or released. Names are shift,
//                   ctrl, alt, cmd (gui) or primary (cmd on macOS, ctrl
//                   elsewhere), joined by "+". "modifiers" on any other kind,
//                   or a value that is not such a string, is Malformed_Request
//                   and queues nothing.
//   {"op":"input","kind":"key","key":NAME}
//   {"op":"input","kind":"text","text":STRING}
//                   Synthetic local input (scope .Input). The events enter
//                   SDL's queue as a person's would (callbacks see
//                   current_action_origin() == .Local; traces tag them
//                   "driver_input"), followed by a marker event. The reply
//                   carries "seq" and "tracked"; once about's "input_done"
//                   reaches seq, the host has handled that input and
//                   rebuilt. "tracked":false means the marker could not be
//                   queued: the input may still be handled, but nothing will
//                   report it.

// Code of the marker event, sent on the host's rebuild event type.
@(private = "package")
DRIVER_INPUT_MARKER :: i32(0x44494e50) // "DINP"

// host_consume_input_marker handles a driver-input marker event: every input
// queued before it has been handled (SDL's queue is FIFO). It returns false
// for any other event.
@(private = "package")
host_consume_input_marker :: proc(h: ^Host, ev: ^sdl.Event) -> bool {
	if u32(ev.type) != h.rebuild.event_type || ev.user.data1 != rawptr(uintptr(h.rebuild.id)) || ev.user.code != DRIVER_INPUT_MARKER {
		return false
	}
	h.driver_input_done = max(h.driver_input_done, u64(uintptr(ev.user.data2)))
	return true
}

@(private = "package")
host_register_cli_ops :: proc(srv: ^driver.Server, h: ^Host) -> driver.Host_Op_Error {
	if err := driver.server_register_op(srv, {name = "about", access = .Read, ctx = h, handle = host_about_op}); err != .None {
		return err
	}
	if err := driver.server_register_op(srv, {name = "focus", access = .Read, ctx = h, handle = host_focus_op}); err != .None {
		return err
	}
	if err := driver.server_register_op(srv, {name = "focus-set", access = .Mutate, ctx = h, handle = host_focus_set_op}); err != .None {
		return err
	}
	if err := driver.server_register_op(srv, {name = "text-selection", access = .Read, ctx = h, handle = host_text_selection_op}); err != .None {
		return err
	}
	if err := driver.server_register_op(srv, {name = "text-select", access = .Mutate, ctx = h, handle = host_text_selection_op}); err != .None {
		return err
	}
	if err := driver.server_register_op(srv, {name = "ime-area", access = .Read, ctx = h, handle = host_ime_area_op}); err != .None {
		return err
	}
	return driver.server_register_op(srv, {name = "input", access = .Mutate, ctx = h, handle = host_input_op})
}

@(private = "package")
host_app_name :: proc() -> string {
	exe := len(os.args) > 0 ? os.args[0] : ""
	if path, err := os.get_executable_path(context.temp_allocator); err == nil && len(path) > 0 {
		exe = path
	}
	return driver.app_name_of_exe(exe)
}

@(private = "package")
host_about_op :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (reply: string, applied: bool) {
	h := (^Host)(ctx)
	b: strings.Builder
	strings.builder_init(&b)
	exe, _ := os.get_executable_path(context.temp_allocator)
	title := len(h.app.title) > 0 ? h.app.title : "Dagda"
	fmt.sbprintf(&b, `{{"ok":true,"pid":%d,"app":`, os.get_pid())
	driver.write_json_string(&b, host_app_name())
	strings.write_string(&b, `,"title":`)
	driver.write_json_string(&b, title)
	strings.write_string(&b, `,"exe":`)
	driver.write_json_string(&b, exe)
	fmt.sbprintf(&b, `,"frame_serial":%d,"input_queued":%d,"input_done":%d`, h.frame_serial, h.driver_input_queued, h.driver_input_done)
	ww, wh: i32
	pw, ph: i32
	if h.window != nil {
		// Logical points, as every other bound the driver reports (#435).
		if lw, lh, ok := window_logical_size(h.window); ok {
			ww, wh = i32(math.round(lw)), i32(math.round(lh))
		}
		_ = sdl.GetWindowSizeInPixels(h.window, &pw, &ph)
	}
	strings.write_string(&b, `,"windows":[{"title":`)
	driver.write_json_string(&b, title)
	fmt.sbprintf(&b, `,"width":%d,"height":%d,"pixel_width":%d,"pixel_height":%d}]`, ww, wh, pw, ph)
	// A development build says which sources it was built from (#167,
	// build_info.odin); the CLI refuses to drive it once they change.
	if info, dev := build_info(); dev {
		strings.write_string(&b, `,"build":{"fingerprint":`)
		driver.write_json_string(&b, info.fingerprint)
		strings.write_string(&b, `,"source_dir":`)
		driver.write_json_string(&b, info.source_dir)
		strings.write_string(&b, `,"dagda_root":`)
		driver.write_json_string(&b, info.dagda_root)
		strings.write_byte(&b, '}')
	}
	strings.write_byte(&b, '}')
	return strings.to_string(b), false
}

@(private = "file")
input_error :: proc(code: string, detail: string) -> string {
	b: strings.Builder
	strings.builder_init(&b)
	strings.write_string(&b, `{"ok":false,"error":`)
	driver.write_json_string(&b, code)
	strings.write_string(&b, `,"detail":`)
	driver.write_json_string(&b, detail)
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

@(private = "package")
host_input_op :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (reply: string, applied: bool) {
	h := (^Host)(ctx)
	if h.window == nil || h.rebuild.event_type == 0 {
		return input_error("Not_Ready", "the window is not open"), false
	}
	kind, has_kind := driver.get_string(req.obj, "kind")
	if !has_kind {
		return input_error("Malformed_Request", `"kind" is required`), false
	}
	saved := trace_inject_source
	trace_inject_source = .Driver_Input
	defer trace_inject_source = saved
	// A supplied "modifiers" is checked before any kind is dispatched, so
	// nothing is queued for a bad one: null, a number or an array is
	// refused rather than read as absent (which would send a plain click),
	// and so is "modifiers" on a kind that takes none (key, text, move,
	// right-click).
	mods: Key_Mods
	if _, present := req.obj["modifiers"]; present {
		names, is_str := driver.get_string(req.obj, "modifiers")
		ok_mods := false
		if is_str {
			mods, ok_mods = parse_pointer_modifiers(names)
		}
		if !ok_mods || (kind != "click" && kind != "double-click" && kind != "wheel") {
			return input_error("Malformed_Request", `"modifiers" is a string of shift, ctrl, alt, cmd or primary joined by "+", on a click, double-click or wheel`), false
		}
	}
	pushed := false
	switch kind {
	case "click", "double-click", "triple-click", "right-click", "move":
		fx, ok_x := driver.get_number(req.obj, "x")
		fy, ok_y := driver.get_number(req.obj, "y")
		if !ok_x || !ok_y || fx != fx || fy != fy {
			return input_error("Malformed_Request", `"x" and "y" are required numbers`), false
		}
		switch kind {
		case "click":        pushed = push_sdl_modified_click(h.window, fx, fy, mods)
		case "double-click": pushed = push_sdl_modified_click(h.window, fx, fy, mods, double = true)
		case "triple-click": pushed = push_sdl_triple_click(h.window, fx, fy)
		case "right-click":  pushed = push_sdl_right_click(h.window, fx, fy)
		case "move":         pushed = push_sdl_hover(h.window, fx, fy)
		}
	case "wheel":
		is_finite_f32 :: proc(v: f32) -> bool {
			return !math.is_nan(v) && !math.is_inf(v)
		}
		fx, ok_x := driver.get_number(req.obj, "x")
		fy, ok_y := driver.get_number(req.obj, "y")
		if !ok_x || !ok_y || !is_finite_f32(fx) || !is_finite_f32(fy) {
			return input_error("Malformed_Request", `"x" and "y" are required finite numbers`), false
		}
		dx, dy: f32 = 0, 0
		has_dx, has_dy := false, false
		if _, p := req.obj["dx"]; p {
			v, ok_dx := driver.get_number(req.obj, "dx")
			if !ok_dx || !is_finite_f32(v) {
				return input_error("Malformed_Request", `"dx" must be a finite number`), false
			}
			dx = v
			has_dx = true
		}
		if _, p := req.obj["dy"]; p {
			v, ok_dy := driver.get_number(req.obj, "dy")
			if !ok_dy || !is_finite_f32(v) {
				return input_error("Malformed_Request", `"dy" must be a finite number`), false
			}
			dy = v
			has_dy = true
		}
		if !has_dx && !has_dy {
			return input_error("Malformed_Request", `"dx" or "dy" is required for wheel input`), false
		}
		flipped := false
		if fv, p := req.obj["flipped"]; p {
			b, ok_b := fv.(bool)
			if !ok_b {
				return input_error("Malformed_Request", `"flipped" must be a boolean`), false
			}
			flipped = b
		}
		pushed = push_sdl_wheel(h.window, fx, fy, dx, dy, mods, flipped)
	case "key":
		name, ok_name := driver.get_string(req.obj, "key")
		if !ok_name || len(name) == 0 {
			return input_error("Malformed_Request", `"key" is required`), false
		}
		if strings.has_prefix(name, "primary+") {
			name = fmt.tprintf("%s+%s", ODIN_OS == .Darwin ? "cmd" : "ctrl", name[len("primary+"):])
		}
		if !push_sdl_key(h.window, name) {
			return input_error("Unknown_Key", name), false
		}
		pushed = true
	case "text":
		text, ok_text := driver.get_string(req.obj, "text")
		if !ok_text {
			return input_error("Malformed_Request", `"text" is required`), false
		}
		pushed = push_sdl_text_input(h, text)
	case "preedit":
		text, ok_text := driver.get_string(req.obj, "text")
		if !ok_text {
			return input_error("Malformed_Request", `"text" is required`), false
		}
		pushed = push_sdl_preedit(h, text)
	case:
		return input_error("Malformed_Request", fmt.tprintf("unknown input kind %q", kind)), false
	}
	if !pushed {
		return input_error("Input_Refused", string(sdl.GetError())), false
	}
	h.driver_input_queued += 1
	seq := h.driver_input_queued
	marker := sdl.Event{}
	marker.user = {
		type     = sdl.EventType(h.rebuild.event_type),
		code     = DRIVER_INPUT_MARKER,
		data1    = rawptr(uintptr(h.rebuild.id)),
		data2    = rawptr(uintptr(seq)),
	}
	// Without the marker nothing will report when the input was handled:
	// say so ("tracked":false) rather than claim it, and never advance
	// input_done for it.
	tracked := sdl.PushEvent(&marker)
	b: strings.Builder
	strings.builder_init(&b)
	strings.write_string(&b, `{"ok":true,"kind":`)
	driver.write_json_string(&b, kind)
	fmt.sbprintf(&b, `,"seq":%d,"tracked":%v}`, seq, tracked)
	return strings.to_string(b), false
}

// host_register_app_title writes this process's registry record for socket_path
// with the given display title and returns the absolute socket path it recorded
// (owned; "" when the registry is unavailable, which is reported and otherwise
// harmless).
@(private = "package")
host_register_app_title :: proc(title: string, socket_path: string, auth: bool) -> string {
	abs_socket := socket_path
	if !filepath_is_abs(socket_path) {
		if cwd, err := os.get_working_directory(context.temp_allocator); err == nil {
			abs_socket = fmt.tprintf("%s%c%s", cwd, os.Path_Separator, socket_path)
		}
	}
	exe, _ := os.get_executable_path(context.temp_allocator)
	rec := driver.Registry_Record{
		pid        = os.get_pid(),
		app        = host_app_name(),
		title      = len(title) > 0 ? title : "Dagda",
		exe        = exe,
		socket     = abs_socket,
		started_ms = i64(time.time_to_unix_nano(time.now()) / 1_000_000),
		auth       = auth,
	}
	if !driver.registry_register(rec) {
		fmt.eprintln("dagda: the driver socket is open but the app is not registered for discovery (no private runtime directory)")
		return ""
	}
	return strings.clone(abs_socket)
}

// host_register_app writes this process's registry record for socket_path
// and returns the absolute socket path it recorded (owned; "" when the
// registry is unavailable, which is reported and otherwise harmless).
@(private = "package")
host_register_app :: proc(h: ^Host, socket_path: string, auth: bool) -> string {
	return host_register_app_title(h.app.title, socket_path, auth)
}

@(private = "file")
filepath_is_abs :: proc(p: string) -> bool {
	when ODIN_OS == .Windows {
		return len(p) >= 3 && p[1] == ':' && (p[2] == '\\' || p[2] == '/') || strings.has_prefix(p, "\\\\")
	} else {
		return strings.has_prefix(p, "/")
	}
}
