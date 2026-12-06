package sdlhost

import "base:runtime"
import "core:c"
import "core:encoding/json"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// File_Dialog_Filter describes one selectable file filter in a native Open or
// Save dialog. pattern is a semicolon-separated list of extensions without
// leading dots (for example "vdeck;pptx" or "*").
File_Dialog_Filter :: struct {
	name:    string,
	pattern: string,
}

File_Dialog_Kind :: enum {
	Open,
	Save,
}

File_Dialog_Status :: enum {
	Ok,
	Cancelled,
	Error,
}

// File_Dialog_Result is delivered on the host thread to the callback passed to
// show_open_dialog or show_save_dialog. paths and error_message are borrowed
// only for the duration of the callback; copy any string you need to retain.
File_Dialog_Result :: struct {
	kind:          File_Dialog_Kind,
	status:        File_Dialog_Status,
	paths:         []string,
	filter_index:  int,
	error_message: string,
}

// File_Dialog_Callback handles a completed native or driver-answered dialog on
// the host thread. Return true to request one frame rebuild.
File_Dialog_Callback :: #type proc(user_data: rawptr, result: File_Dialog_Result) -> bool

Open_Dialog_Options :: struct {
	title:            string,
	filters:          []File_Dialog_Filter,
	default_location: string,
	default_name:     string,
	allow_many:       bool,
}

Save_Dialog_Options :: struct {
	title:            string,
	filters:          []File_Dialog_Filter,
	default_location: string,
	default_name:     string,
}

// File_Dialog_Pending_Info describes the currently pending dialog for driver
// inspection. Strings are borrowed from Host.file_dialog.
@(private = "package")
File_Dialog_Pending_Info :: struct {
	pending:          bool,
	kind:             File_Dialog_Kind,
	title:            string,
	default_location: string,
	allow_many:       bool,
}

// File_Dialog_Box is shared between the host thread and SDL's async native
// dialog callback thread. It is freed only when ref_count reaches 0, so
// closing the window while a native OS dialog is still open never causes a
// use-after-free.
@(private = "package")
File_Dialog_Box :: struct {
	mu:            sync.Mutex,
	ref_count:     int,
	closed:        bool, // host closed or answered via driver
	completed:     bool, // result populated and ready for host delivery
	status:        File_Dialog_Status,
	paths:         [dynamic]string,
	filter_index:  int,
	error_message: string,
	wake_event:    u32, // SDL user event type to wake WaitEventTimeout without forcing a rebuild
	allocator:     runtime.Allocator,
	ctx:           runtime.Context,
	c_title:       cstring,
	c_location:    cstring,
	c_filters:     []sdl.DialogFileFilter,
	c_filter_strs: [dynamic]cstring,
}

@(private = "package")
File_Dialog_State :: struct {
	pending:          bool,
	kind:             File_Dialog_Kind,
	title:            string,
	default_location: string,
	allow_many:       bool,
	cb:               File_Dialog_Callback,
	user_data:        rawptr,
	allocator:        runtime.Allocator,
	box:              ^File_Dialog_Box,
}

@(private = "package")
file_dialog_box_release :: proc(box: ^File_Dialog_Box) {
	if box == nil {
		return
	}
	should_free := false
	sync.mutex_lock(&box.mu)
	box.ref_count -= 1
	should_free = box.ref_count <= 0
	sync.mutex_unlock(&box.mu)
	if !should_free {
		return
	}
	alloc := box.allocator
	for p in box.paths {
		delete(p, alloc)
	}
	delete(box.paths)
	delete(box.error_message, alloc)
	delete(box.c_title, alloc)
	delete(box.c_location, alloc)
	for s in box.c_filter_strs {
		delete(s, alloc)
	}
	delete(box.c_filter_strs)
	delete(box.c_filters, alloc)
	free(box, alloc)
}

@(private = "package")
file_dialog_sdl_cb :: proc "c" (userdata: rawptr, filelist: [^]cstring, filter: c.int) {
	box := (^File_Dialog_Box)(userdata)
	if box == nil {
		return
	}
	context = box.ctx
	alloc := box.allocator

	wake_event: u32
	should_wake := false

	sync.mutex_lock(&box.mu)
	if !box.closed && !box.completed {
		box.filter_index = int(filter)
		if filelist == nil {
			box.status = .Error
			err_c := sdl.GetError()
			err_s := err_c != nil ? string(err_c) : "File dialog failed"
			if cloned, cerr := strings.clone(err_s, alloc); cerr == nil && len(cloned) == len(err_s) {
				box.error_message = cloned
			} else {
				delete(cloned, alloc)
			}
		} else if filelist[0] == nil {
			box.status = .Cancelled
		} else {
			box.status = .Ok
			box.paths.allocator = alloc
			alloc_failed := false
			for i := 0; filelist[i] != nil; i += 1 {
				s := string(filelist[i])
				cloned, cerr := strings.clone(s, alloc)
				if cerr != nil || len(cloned) != len(s) {
					delete(cloned, alloc)
					alloc_failed = true
					break
				}
				prev_len := len(box.paths)
				_, aerr := append(&box.paths, cloned)
				if aerr != nil || len(box.paths) != prev_len + 1 {
					delete(cloned, alloc)
					alloc_failed = true
					break
				}
			}
			// Never report a truncated .Ok path list on partial allocation failure.
			if alloc_failed {
				for p in box.paths {
					delete(p, alloc)
				}
				clear(&box.paths)
				box.status = .Error
				box.filter_index = -1
				if msg, merr := strings.clone("Out of memory", alloc); merr == nil && len(msg) == len("Out of memory") {
					box.error_message = msg
				} else {
					delete(msg, alloc)
				}
			}
		}
		box.completed = true
		wake_event = box.wake_event
		should_wake = true
	}
	sync.mutex_unlock(&box.mu)

	// Wake WaitEventTimeout without requesting an unconditional frame rebuild;
	// host_poll_file_dialog will rebuild only if the app callback returns true.
	if should_wake && wake_event != 0 {
		ev: sdl.Event
		ev.type = sdl.EventType(wake_event)
		_ = sdl.PushEvent(&ev)
	}
	file_dialog_box_release(box)
}

@(private = "file")
file_dialog_join_location :: proc(default_location: string, default_name: string, allocator: runtime.Allocator) -> (string, bool) {
	if len(default_location) == 0 && len(default_name) == 0 {
		return "", true
	}
	if len(default_location) == 0 {
		cloned, err := strings.clone(default_name, allocator)
		if err != nil || len(cloned) != len(default_name) {
			delete(cloned, allocator)
			return "", false
		}
		return cloned, true
	}
	if len(default_name) == 0 {
		cloned, err := strings.clone(default_location, allocator)
		if err != nil || len(cloned) != len(default_location) {
			delete(cloned, allocator)
			return "", false
		}
		return cloned, true
	}
	joined, err := filepath.join({default_location, default_name}, allocator)
	if err != nil {
		return "", false
	}
	return joined, true
}

@(private = "package")
file_dialog_clear_local :: proc(d: ^File_Dialog_State) {
	alloc := d.allocator.procedure != nil ? d.allocator : context.allocator
	delete(d.title, alloc)
	delete(d.default_location, alloc)
	d.title = ""
	d.default_location = ""
	d.pending = false
	d.allow_many = false
	d.cb = nil
	d.user_data = nil
	if d.box != nil {
		sync.mutex_lock(&d.box.mu)
		d.box.closed = true
		sync.mutex_unlock(&d.box.mu)
		file_dialog_box_release(d.box)
		d.box = nil
	}
}

@(private = "package")
file_dialog_destroy :: proc(d: ^File_Dialog_State) {
	file_dialog_clear_local(d)
	d^ = {}
}

@(private = "package")
file_dialog_pending_info :: proc(h: ^Host) -> File_Dialog_Pending_Info {
	if h == nil || !h.file_dialog.pending {
		return {}
	}
	return {
		pending          = true,
		kind             = h.file_dialog.kind,
		title            = h.file_dialog.title,
		default_location = h.file_dialog.default_location,
		allow_many       = h.file_dialog.allow_many,
	}
}

@(private = "file")
file_dialog_start :: proc(
	h: ^Host,
	kind: File_Dialog_Kind,
	title: string,
	filters: []File_Dialog_Filter,
	default_location: string,
	default_name: string,
	allow_many: bool,
	cb: File_Dialog_Callback,
	user_data: rawptr,
) -> bool {
	if h == nil || dispatch_in_builder || cb == nil || h.file_dialog.pending {
		return false
	}
	alloc := h.file_dialog.allocator.procedure != nil ? h.file_dialog.allocator : context.allocator
	h.file_dialog.allocator = alloc

	loc, loc_ok := file_dialog_join_location(default_location, default_name, alloc)
	if !loc_ok {
		return false
	}
	title_clone, title_err := strings.clone(title, alloc)
	if title_err != nil || len(title_clone) != len(title) {
		delete(title_clone, alloc)
		delete(loc, alloc)
		return false
	}

	h.file_dialog.pending = true
	h.file_dialog.kind = kind
	h.file_dialog.title = title_clone
	h.file_dialog.default_location = loc
	h.file_dialog.allow_many = kind == .Open && allow_many
	h.file_dialog.cb = cb
	h.file_dialog.user_data = user_data

	// On headless SDL video drivers (dummy / offscreen) or unit hosts without a
	// native window, keep the dialog pending for driver/test answers instead of
	// invoking a live desktop portal.
	use_native := false
	if h.window != nil {
		drv_c := sdl.GetCurrentVideoDriver()
		drv := drv_c != nil ? string(drv_c) : ""
		use_native = len(drv) > 0 && drv != "dummy" && drv != "offscreen"
	}
	if !use_native {
		return true
	}

	box, box_err := new(File_Dialog_Box, alloc)
	if box_err != nil || box == nil {
		file_dialog_clear_local(&h.file_dialog)
		return false
	}
	box^ = {
		ref_count  = 2, // 1 for host, 1 for SDL callback
		wake_event = h.rebuild.event_type,
		allocator  = alloc,
		ctx        = context,
	}
	box.c_filter_strs.allocator = alloc
	if len(title) > 0 {
		box.c_title, _ = strings.clone_to_cstring(title, alloc)
	}
	if len(loc) > 0 {
		box.c_location, _ = strings.clone_to_cstring(loc, alloc)
	}
	if len(filters) > 0 {
		box.c_filters = make([]sdl.DialogFileFilter, len(filters), alloc)
		for f, i in filters {
			cn, _ := strings.clone_to_cstring(f.name, alloc)
			cp, _ := strings.clone_to_cstring(f.pattern, alloc)
			append(&box.c_filter_strs, cn, cp)
			box.c_filters[i] = {name = cn, pattern = cp}
		}
	}
	h.file_dialog.box = box

	props := sdl.CreateProperties()
	defer sdl.DestroyProperties(props)
	_ = sdl.SetPointerProperty(props, sdl.PROP_FILE_DIALOG_WINDOW_POINTER, h.window)
	if box.c_title != nil {
		_ = sdl.SetStringProperty(props, sdl.PROP_FILE_DIALOG_TITLE_STRING, box.c_title)
	}
	if box.c_location != nil {
		_ = sdl.SetStringProperty(props, sdl.PROP_FILE_DIALOG_LOCATION_STRING, box.c_location)
	}
	if len(box.c_filters) > 0 {
		_ = sdl.SetPointerProperty(props, sdl.PROP_FILE_DIALOG_FILTERS_POINTER, raw_data(box.c_filters))
		_ = sdl.SetNumberProperty(props, sdl.PROP_FILE_DIALOG_NFILTERS_NUMBER, i64(len(box.c_filters)))
	}
	if kind == .Open {
		_ = sdl.SetBooleanProperty(props, sdl.PROP_FILE_DIALOG_MANY_BOOLEAN, allow_many)
	}
	sdl_type: sdl.FileDialogType = kind == .Open ? .OPENFILE : .SAVEFILE
	sdl.ShowFileDialogWithProperties(sdl_type, file_dialog_sdl_cb, box, props)
	return true
}

// show_open_dialog opens a native Open file dialog (Linux XDG Desktop Portal,
// macOS NSOpenPanel, Windows IFileDialog via SDL3) for the active host window.
// Permitted call sites: host-thread action, key, and dialog callbacks.
// Returns false outside host callbacks, inside App.view/canvas builders, if cb
// is nil, or while another dialog is already pending.
show_open_dialog :: proc(opts: Open_Dialog_Options, cb: File_Dialog_Callback, user_data: rawptr = nil) -> bool {
	return file_dialog_start(
		dispatch_host,
		.Open,
		opts.title,
		opts.filters,
		opts.default_location,
		opts.default_name,
		opts.allow_many,
		cb,
		user_data,
	)
}

// show_save_dialog opens a native Save file dialog for the active host window.
// Same call-site, pending-guard, and host-thread callback contract as
// show_open_dialog.
show_save_dialog :: proc(opts: Save_Dialog_Options, cb: File_Dialog_Callback, user_data: rawptr = nil) -> bool {
	return file_dialog_start(
		dispatch_host,
		.Save,
		opts.title,
		opts.filters,
		opts.default_location,
		opts.default_name,
		false,
		cb,
		user_data,
	)
}

// host_complete_file_dialog delivers a dialog result on the host thread,
// clearing pending state BEFORE invoking the app callback so the callback may
// safely chain a follow-up dialog if desired.
@(private = "package")
host_complete_file_dialog :: proc(
	h: ^Host,
	status: File_Dialog_Status,
	paths: []string,
	filter_index: int,
	error_message: string,
) -> (delivered: bool, needs_rebuild: bool) {
	if h == nil || !h.file_dialog.pending {
		return false, false
	}
	kind := h.file_dialog.kind
	cb := h.file_dialog.cb
	cb_data := h.file_dialog.user_data
	file_dialog_clear_local(&h.file_dialog)

	if cb == nil {
		return true, false
	}
	prev_host := dispatch_host
	dispatch_host = h
	defer dispatch_host = prev_host
	scope := focus_restore_enter(true)
	res := File_Dialog_Result{
		kind          = kind,
		status        = status,
		paths         = paths,
		filter_index  = filter_index,
		error_message = error_message,
	}
	needs_rebuild = cb(cb_data, res)
	focus_restore_leave(scope, needs_rebuild)
	return true, needs_rebuild
}

// host_poll_file_dialog checks whether an async native SDL dialog callback has
// completed and delivers its result on the host thread.
@(private = "package")
host_poll_file_dialog :: proc(h: ^Host) -> (needs_rebuild: bool) {
	if h == nil || !h.file_dialog.pending || h.file_dialog.box == nil {
		return false
	}
	box := h.file_dialog.box
	alloc := box.allocator // save by value before host_complete_file_dialog releases box
	ready := false
	status: File_Dialog_Status
	filter_idx: int
	paths: [dynamic]string
	err_msg: string

	sync.mutex_lock(&box.mu)
	if box.completed && !box.closed {
		ready = true
		status = box.status
		filter_idx = box.filter_index
		paths = box.paths
		box.paths = nil
		err_msg = box.error_message
		box.error_message = ""
	}
	sync.mutex_unlock(&box.mu)

	if !ready {
		return false
	}
	defer {
		for p in paths {
			delete(p, alloc)
		}
		delete(paths)
		delete(err_msg, alloc)
	}
	_, needs_rebuild = host_complete_file_dialog(h, status, paths[:], filter_idx, err_msg)
	return needs_rebuild
}

// host_driver_dialog_dispatch handles {"op":"dialog"} and {"op":"dialog-answer", ...}
// over the --socket driver so acceptance tests can inspect and answer pending
// Open/Save dialogs deterministically without a person.
@(private = "package")
host_driver_dialog_dispatch :: proc(ctx: rawptr, line: string) -> (reply: string, applied: bool, handled: bool) {
	h := (^Host)(ctx)
	if h == nil {
		return "", false, false
	}
	parsed, err := json.parse_string(line)
	if err != nil {
		return "", false, false
	}
	defer json.destroy_value(parsed)

	obj, is_obj := parsed.(json.Object)
	if !is_obj {
		return "", false, false
	}
	op_val, has_op := obj["op"]
	if !has_op {
		return "", false, false
	}
	op, is_str := op_val.(json.String)
	if !is_str {
		return "", false, false
	}

	if op == "dialog" {
		info := file_dialog_pending_info(h)
		b: strings.Builder
		strings.builder_init(&b)
		if !info.pending {
			strings.write_string(&b, "{\"ok\":true,\"pending\":false}")
		} else {
			strings.write_string(&b, "{\"ok\":true,\"pending\":true,\"kind\":")
			driver.write_json_string(&b, info.kind == .Open ? "open" : "save")
			strings.write_string(&b, ",\"title\":")
			driver.write_json_string(&b, info.title)
			strings.write_string(&b, ",\"default_location\":")
			driver.write_json_string(&b, info.default_location)
			strings.write_string(&b, info.allow_many ? ",\"allow_many\":true}" : ",\"allow_many\":false}")
		}
		return strings.to_string(b), false, true
	}

	if op == "dialog-answer" {
		if !h.file_dialog.pending {
			return driver.reply_error("No_Pending_Dialog"), false, true
		}
		if cancel_val, has_cancel := obj["cancel"]; has_cancel {
			if c_bool, ok := cancel_val.(json.Boolean); ok && c_bool {
				_, needs_rebuild := host_complete_file_dialog(h, .Cancelled, nil, -1, "")
				return strings.clone("{\"ok\":true,\"status\":\"cancelled\"}"), needs_rebuild, true
			}
		}
		if err_val, has_err := obj["error"]; has_err {
			if err_str, ok := err_val.(json.String); ok {
				_, needs_rebuild := host_complete_file_dialog(h, .Error, nil, -1, err_str)
				return strings.clone("{\"ok\":true,\"status\":\"error\"}"), needs_rebuild, true
			}
		}

		paths: [dynamic]string
		defer delete(paths)
		if path_val, has_path := obj["path"]; has_path {
			if p_str, ok := path_val.(json.String); ok && len(p_str) > 0 {
				append(&paths, p_str)
			} else {
				return driver.reply_error("Invalid_Path"), false, true
			}
		} else if paths_val, has_paths := obj["paths"]; has_paths {
			arr, is_arr := paths_val.(json.Array)
			if !is_arr || len(arr) == 0 {
				return driver.reply_error("Invalid_Paths"), false, true
			}
			for item in arr {
				p_str, ok := item.(json.String)
				if !ok || len(p_str) == 0 {
					return driver.reply_error("Invalid_Paths"), false, true
				}
				append(&paths, p_str)
			}
		} else {
			return driver.reply_error("Missing_Dialog_Answer"), false, true
		}

		if len(paths) > 1 && !h.file_dialog.allow_many {
			return driver.reply_error("Too_Many_Paths"), false, true
		}

		filter_idx := -1
		if f_val, has_f := obj["filter"]; has_f {
			if f_i, ok := f_val.(json.Integer); ok {
				filter_idx = int(f_i)
			} else if f_f, ok_f := f_val.(json.Float); ok_f {
				filter_idx = int(f_f)
			}
		}

		_, needs_rebuild := host_complete_file_dialog(h, .Ok, paths[:], filter_idx, "")
		return strings.clone("{\"ok\":true,\"status\":\"ok\"}"), needs_rebuild, true
	}

	return "", false, false
}
