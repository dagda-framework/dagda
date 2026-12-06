package sdlhost

import "base:runtime"
import "core:c"
import "core:encoding/json"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "dagda:dagda"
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
	native_open:      bool,
	automated:        bool,
	armed:            bool,
	kind:             File_Dialog_Kind,
	title:            string,
	default_location: string,
	allow_many:       bool,
}

// File_Dialog_Armed holds an optional pre-armed driver answer for the next
// show_open_dialog / show_save_dialog call. On desktop backends, pre-arming an
// answer (or enabling automated mode via {"op":"dialog-mode","automated":true})
// prevents launching a native OS panel that SDL cannot dismiss programmatically.
@(private = "package")
File_Dialog_Armed :: struct {
	active:        bool,
	status:        File_Dialog_Status,
	paths:         [dynamic]string,
	filter_index:  int,
	error_message: string,
}

// File_Dialog_Box is shared between the host thread and SDL's async native
// dialog callback thread. It is owned by a process-lifetime, thread-safe
// allocator (runtime.heap_allocator()) and uses runtime.default_context() in
// the SDL callback so late completion after sdlhost.run returns (when the
// caller's allocator/context lifetime has ended) never touches host memory.
@(private = "package")
File_Dialog_Box :: struct {
	mu:            sync.Mutex,
	ref_count:     int,
	closed:        bool, // host closed or completed
	completed:     bool, // result populated and ready for host delivery
	status:        File_Dialog_Status,
	paths:         [dynamic]string,
	filter_index:  int,
	error_message: string,
	wake_event:    u32, // SDL user event type to wake WaitEventTimeout without forcing a rebuild
	wake_id:       u64, // Rebuild_Handle.id of the owning host so stale wakes never match a later host
	allocator:     runtime.Allocator,
	c_title:       cstring,
	c_location:    cstring,
	c_filters:     []sdl.DialogFileFilter,
	c_filter_strs: [dynamic]cstring,
}

@(private = "package")
File_Dialog_State :: struct {
	pending:          bool,
	native_open:      bool, // true while a real OS panel was launched via SDL3
	automated_mode:   bool, // driver-requested automated mode (never launches native OS panel)
	kind:             File_Dialog_Kind,
	title:            string,
	default_location: string,
	allow_many:       bool,
	cb:               File_Dialog_Callback,
	user_data:        rawptr,
	allocator:        runtime.Allocator,
	box:              ^File_Dialog_Box,
	armed:            File_Dialog_Armed,
}

@(private = "file")
file_dialog_armed_clear :: proc(armed: ^File_Dialog_Armed, alloc: runtime.Allocator) {
	for p in armed.paths {
		delete(p, alloc)
	}
	delete(armed.paths)
	delete(armed.error_message, alloc)
	armed^ = {}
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
	// Never restore a saved host/app Odin context: SDL may invoke this callback
	// on another thread and after sdlhost.run returns.
	context = runtime.default_context()
	alloc := box.allocator
	if alloc.procedure == nil {
		alloc = runtime.heap_allocator()
	}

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
		// Push the wake event while holding box.mu so teardown setting
		// box.closed cannot race ahead of PushEvent. Tag data1 with wake_id
		// (Rebuild_Handle.id) so a stale wake never matches a subsequent host.
		if box.wake_event != 0 {
			ev: sdl.Event
			ev.type = sdl.EventType(box.wake_event)
			ev.user.data1 = rawptr(uintptr(box.wake_id))
			_ = sdl.PushEvent(&ev)
		}
	}
	sync.mutex_unlock(&box.mu)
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
	d.native_open = false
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
	alloc := d.allocator.procedure != nil ? d.allocator : context.allocator
	file_dialog_clear_local(d)
	file_dialog_armed_clear(&d.armed, alloc)
	d^ = {}
}

@(private = "package")
file_dialog_pending_info :: proc(h: ^Host) -> File_Dialog_Pending_Info {
	if h == nil {
		return {}
	}
	return {
		pending          = h.file_dialog.pending,
		native_open      = h.file_dialog.native_open,
		automated        = h.file_dialog.automated_mode,
		armed            = h.file_dialog.armed.active,
		kind             = h.file_dialog.kind,
		title            = h.file_dialog.title,
		default_location = h.file_dialog.default_location,
		allow_many       = h.file_dialog.allow_many,
	}
}

// file_dialog_build_native_box allocates and populates all C strings and filter
// arrays required by SDL_ShowFileDialogWithProperties. Every allocation and
// append is checked; on any failure, all partial allocations are freed and nil
// is returned so the host never indexes a missing filter or launches with
// truncated options.
@(private = "package")
file_dialog_build_native_box :: proc(
	title: string,
	loc: string,
	filters: []File_Dialog_Filter,
	wake_event: u32,
	wake_id: u64,
	alloc: runtime.Allocator,
) -> (box: ^File_Dialog_Box, ok: bool) {
	b, box_err := new(File_Dialog_Box, alloc)
	if box_err != nil || b == nil {
		return nil, false
	}
	b^ = {
		ref_count  = 1,
		wake_event = wake_event,
		wake_id    = wake_id,
		allocator  = alloc,
	}
	b.c_filter_strs.allocator = alloc
	defer if !ok {
		file_dialog_box_release(b)
	}

	if len(title) > 0 {
		ct, cerr := strings.clone_to_cstring(title, alloc)
		if cerr != nil || ct == nil || len(string(ct)) != len(title) {
			delete(ct, alloc)
			return nil, false
		}
		b.c_title = ct
	}
	if len(loc) > 0 {
		cl, cerr := strings.clone_to_cstring(loc, alloc)
		if cerr != nil || cl == nil || len(string(cl)) != len(loc) {
			delete(cl, alloc)
			return nil, false
		}
		b.c_location = cl
	}
	if len(filters) > 0 {
		cf, ferr := make([]sdl.DialogFileFilter, len(filters), alloc)
		if ferr != nil || len(cf) != len(filters) {
			delete(cf, alloc)
			return nil, false
		}
		b.c_filters = cf
		for f, i in filters {
			cn, nerr := strings.clone_to_cstring(f.name, alloc)
			if nerr != nil || cn == nil || len(string(cn)) != len(f.name) {
				delete(cn, alloc)
				return nil, false
			}
			prev_n := len(b.c_filter_strs)
			_, anerr := append(&b.c_filter_strs, cn)
			if anerr != nil || len(b.c_filter_strs) != prev_n + 1 {
				delete(cn, alloc)
				return nil, false
			}

			cp, perr := strings.clone_to_cstring(f.pattern, alloc)
			if perr != nil || cp == nil || len(string(cp)) != len(f.pattern) {
				delete(cp, alloc)
				return nil, false
			}
			prev_p := len(b.c_filter_strs)
			_, aperr := append(&b.c_filter_strs, cp)
			if aperr != nil || len(b.c_filter_strs) != prev_p + 1 {
				delete(cp, alloc)
				return nil, false
			}

			b.c_filters[i] = {name = cn, pattern = cp}
		}
	}
	ok = true
	return b, true
}

// file_dialog_configure_props builds the SDL_PropertiesID for a native file
// dialog, checking SDL_CreateProperties and every property setter so a failed
// property call never launches a dialog with missing or wrong options.
@(private = "package")
file_dialog_configure_props :: proc(
	window: ^sdl.Window,
	kind: File_Dialog_Kind,
	allow_many: bool,
	box: ^File_Dialog_Box,
) -> (props: sdl.PropertiesID, ok: bool) {
	p := sdl.CreateProperties()
	if p == 0 {
		return 0, false
	}
	defer if !ok {
		sdl.DestroyProperties(p)
	}

	if !sdl.SetPointerProperty(p, sdl.PROP_FILE_DIALOG_WINDOW_POINTER, window) {
		return 0, false
	}
	if box.c_title != nil {
		if !sdl.SetStringProperty(p, sdl.PROP_FILE_DIALOG_TITLE_STRING, box.c_title) {
			return 0, false
		}
	}
	if box.c_location != nil {
		if !sdl.SetStringProperty(p, sdl.PROP_FILE_DIALOG_LOCATION_STRING, box.c_location) {
			return 0, false
		}
	}
	if len(box.c_filters) > 0 {
		if !sdl.SetPointerProperty(p, sdl.PROP_FILE_DIALOG_FILTERS_POINTER, raw_data(box.c_filters)) {
			return 0, false
		}
		if !sdl.SetNumberProperty(p, sdl.PROP_FILE_DIALOG_NFILTERS_NUMBER, i64(len(box.c_filters))) {
			return 0, false
		}
	}
	if kind == .Open {
		if !sdl.SetBooleanProperty(p, sdl.PROP_FILE_DIALOG_MANY_BOOLEAN, allow_many) {
			return 0, false
		}
	}
	ok = true
	return p, true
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
	h.file_dialog.native_open = false
	h.file_dialog.kind = kind
	h.file_dialog.title = title_clone
	h.file_dialog.default_location = loc
	h.file_dialog.allow_many = kind == .Open && allow_many
	h.file_dialog.cb = cb
	h.file_dialog.user_data = user_data

	// If the driver pre-armed an answer, consume it into an async host-thread
	// box without launching a native OS panel.
	if h.file_dialog.armed.active {
		box, box_err := new(File_Dialog_Box, alloc)
		if box_err != nil || box == nil {
			file_dialog_clear_local(&h.file_dialog)
			return false
		}
		armed := h.file_dialog.armed
		h.file_dialog.armed = {}

		status := armed.status
		filter_idx := armed.filter_index
		err_msg := armed.error_message
		paths := armed.paths
		if status == .Ok && len(paths) > 1 && !h.file_dialog.allow_many {
			for p in paths {
				delete(p, alloc)
			}
			delete(paths)
			paths = nil
			delete(err_msg, alloc)
			status = .Error
			filter_idx = -1
			if msg, merr := strings.clone("Too many paths for single-select dialog", alloc); merr == nil {
				err_msg = msg
			} else {
				err_msg = ""
			}
		}

		box^ = {
			ref_count     = 1, // host only (no SDL worker callback)
			completed     = true,
			status        = status,
			paths         = paths,
			filter_index  = filter_idx,
			error_message = err_msg,
			wake_event    = h.rebuild.event_type,
			wake_id       = h.rebuild.id,
			allocator     = alloc,
		}
		h.file_dialog.box = box
		if box.wake_event != 0 {
			ev: sdl.Event
			ev.type = sdl.EventType(box.wake_event)
			ev.user.data1 = rawptr(uintptr(box.wake_id))
			_ = sdl.PushEvent(&ev)
		}
		return true
	}

	// On headless SDL video drivers (dummy / offscreen), unit hosts without a
	// native window, or when explicit automated dialog mode is active, keep the
	// dialog pending for driver/test answers instead of launching an OS panel.
	use_native := false
	if !h.file_dialog.automated_mode && h.window != nil {
		drv_c := sdl.GetCurrentVideoDriver()
		drv := drv_c != nil ? string(drv_c) : ""
		use_native = len(drv) > 0 && drv != "dummy" && drv != "offscreen"
	}
	if !use_native {
		return true
	}

	// Native in-flight box uses process-lifetime, thread-safe heap ownership
	// independent of the host/app allocator.
	box, box_ok := file_dialog_build_native_box(title, loc, filters, h.rebuild.event_type, h.rebuild.id, runtime.heap_allocator())
	if !box_ok {
		file_dialog_clear_local(&h.file_dialog)
		return false
	}

	props, props_ok := file_dialog_configure_props(h.window, kind, allow_many, box)
	if !props_ok {
		file_dialog_box_release(box)
		file_dialog_clear_local(&h.file_dialog)
		return false
	}
	defer sdl.DestroyProperties(props)

	// Hand off one reference to SDL's async callback and keep one on the host.
	box.ref_count = 2
	h.file_dialog.box = box
	h.file_dialog.native_open = true

	sdl_type: sdl.FileDialogType = kind == .Open ? .OPENFILE : .SAVEFILE
	sdl.ShowFileDialogWithProperties(sdl_type, file_dialog_sdl_cb, box, props)
	return true
}

// show_open_dialog opens a native Open file dialog (Linux XDG Desktop Portal,
// macOS NSOpenPanel, Windows IFileDialog via SDL3) for the active host window.
// Permitted call sites: host-thread action, key, and dialog callbacks.
// Returns false outside host callbacks, inside App.view/canvas builders, if cb
// is nil, while another dialog is already pending, or if setup fails.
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

// host_poll_file_dialog checks whether an async native or pre-armed dialog has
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

// file_dialog_parse_driver_paths extracts validated driver-supplied paths into
// out, checking every append so zero/partial allocation failures never produce
// a truncated .Ok path list.
@(private = "package")
file_dialog_parse_driver_paths :: proc(
	obj: json.Object,
	out: ^[dynamic]string,
	clone_strings: bool,
	str_alloc: runtime.Allocator,
) -> (err_code: string, ok: bool) {
	if path_val, has_path := obj["path"]; has_path {
		p_str, is_str := path_val.(json.String)
		if !is_str || len(p_str) == 0 {
			return "Invalid_Path", false
		}
		stored := p_str
		if clone_strings {
			cloned, cerr := strings.clone(p_str, str_alloc)
			if cerr != nil || len(cloned) != len(p_str) {
				delete(cloned, str_alloc)
				return "Out_Of_Memory", false
			}
			stored = cloned
		}
		prev_len := len(out^)
		_, aerr := append(out, stored)
		if aerr != nil || len(out^) != prev_len + 1 {
			if clone_strings {
				delete(stored, str_alloc)
			}
			return "Out_Of_Memory", false
		}
		return "", true
	}

	if paths_val, has_paths := obj["paths"]; has_paths {
		arr, is_arr := paths_val.(json.Array)
		if !is_arr || len(arr) == 0 {
			return "Invalid_Paths", false
		}
		for item in arr {
			p_str, is_str := item.(json.String)
			if !is_str || len(p_str) == 0 {
				return "Invalid_Paths", false
			}
			stored := p_str
			if clone_strings {
				cloned, cerr := strings.clone(p_str, str_alloc)
				if cerr != nil || len(cloned) != len(p_str) {
					delete(cloned, str_alloc)
					return "Out_Of_Memory", false
				}
				stored = cloned
			}
			prev_len := len(out^)
			_, aerr := append(out, stored)
			if aerr != nil || len(out^) != prev_len + 1 {
				if clone_strings {
					delete(stored, str_alloc)
				}
				return "Out_Of_Memory", false
			}
		}
		return "", true
	}

	return "Missing_Dialog_Answer", false
}

// file_dialog_register_ops registers the dialog host operations on srv using
// the shared named-op registry (aligned with #146 and #175).
@(private = "package")
file_dialog_register_ops :: proc(srv: ^driver.Server, h: ^Host) {
	if srv == nil || h == nil {
		return
	}
	_ = driver.server_register_op(srv, {
		name   = "dialog",
		access = .Read,
		ctx    = h,
		handle = host_driver_dialog_op,
	})
	_ = driver.server_register_op(srv, {
		name   = "dialog-mode",
		access = .Mutate,
		ctx    = h,
		handle = host_driver_dialog_op,
	})
	_ = driver.server_register_op(srv, {
		name   = "dialog-answer",
		access = .Mutate,
		ctx    = h,
		handle = host_driver_dialog_op,
	})
}

// host_driver_dialog_op handles registered dialog host ops ("dialog",
// "dialog-mode", and "dialog-answer") over the --socket driver.
@(private = "package")
host_driver_dialog_op :: proc(ctx: rawptr, frame: dagda.Frame, op: string, line: string) -> (reply: string, applied: bool) {
	_ = frame
	h := (^Host)(ctx)
	if h == nil {
		return driver.reply_error("Host_Unavailable"), false
	}
	parsed, err := json.parse_string(line)
	if err != nil {
		return driver.reply_error("Malformed_Request"), false
	}
	defer json.destroy_value(parsed)

	obj, is_obj := parsed.(json.Object)
	if !is_obj {
		return driver.reply_error("Malformed_Request"), false
	}

	if op == "dialog" {
		info := file_dialog_pending_info(h)
		b: strings.Builder
		strings.builder_init(&b)
		if !info.pending {
			strings.write_string(&b, "{\"ok\":true,\"pending\":false,\"automated\":")
			strings.write_string(&b, info.automated ? "true" : "false")
			strings.write_string(&b, ",\"armed\":")
			strings.write_string(&b, info.armed ? "true}" : "false}")
		} else {
			strings.write_string(&b, "{\"ok\":true,\"pending\":true,\"native_open\":")
			strings.write_string(&b, info.native_open ? "true" : "false")
			strings.write_string(&b, ",\"automated\":")
			strings.write_string(&b, info.automated ? "true" : "false")
			strings.write_string(&b, ",\"kind\":")
			driver.write_json_string(&b, info.kind == .Open ? "open" : "save")
			strings.write_string(&b, ",\"title\":")
			driver.write_json_string(&b, info.title)
			strings.write_string(&b, ",\"default_location\":")
			driver.write_json_string(&b, info.default_location)
			strings.write_string(&b, info.allow_many ? ",\"allow_many\":true}" : ",\"allow_many\":false}")
		}
		return strings.to_string(b), false
	}

	if op == "dialog-mode" {
		auto_val, has_auto := obj["automated"]
		auto_bool, is_bool := auto_val.(json.Boolean)
		if !has_auto || !is_bool {
			return driver.reply_error("Invalid_Dialog_Mode"), false
		}
		if h.file_dialog.pending && h.file_dialog.native_open {
			return driver.reply_error("Native_Dialog_Open"), false
		}
		h.file_dialog.automated_mode = auto_bool
		return strings.clone(auto_bool ? "{\"ok\":true,\"automated\":true}" : "{\"ok\":true,\"automated\":false}"), false
	}

	if op == "dialog-answer" {
		arm := false
		if arm_val, has_arm := obj["arm"]; has_arm {
			if a_bool, is_bool := arm_val.(json.Boolean); is_bool {
				arm = a_bool
			} else {
				return driver.reply_error("Invalid_Arm"), false
			}
		}

		// Desktop safety policy: SDL3 has no dismissal handle for an already-open
		// native OS panel, so never call the app callback while the OS panel stays
		// modal. Callers on desktop backends must pre-arm (arm:true) or enable
		// automated mode (dialog-mode) before opening the dialog.
		if !arm {
			if !h.file_dialog.pending {
				return driver.reply_error("No_Pending_Dialog"), false
			}
			if h.file_dialog.native_open {
				return driver.reply_error("Native_Dialog_Open"), false
			}
		} else if h.file_dialog.pending && h.file_dialog.native_open {
			return driver.reply_error("Native_Dialog_Open"), false
		}

		alloc := h.file_dialog.allocator.procedure != nil ? h.file_dialog.allocator : context.allocator
		h.file_dialog.allocator = alloc

		filter_idx := -1
		if f_val, has_f := obj["filter"]; has_f {
			if f_i, ok := f_val.(json.Integer); ok {
				filter_idx = int(f_i)
			} else if f_f, ok_f := f_val.(json.Float); ok_f {
				filter_idx = int(f_f)
			}
		}

		if cancel_val, has_cancel := obj["cancel"]; has_cancel {
			if c_bool, ok := cancel_val.(json.Boolean); ok && c_bool {
				if arm {
					file_dialog_armed_clear(&h.file_dialog.armed, alloc)
					h.file_dialog.armed = {active = true, status = .Cancelled, filter_index = -1}
					return strings.clone("{\"ok\":true,\"armed\":true,\"status\":\"cancelled\"}"), false
				}
				_, needs_rebuild := host_complete_file_dialog(h, .Cancelled, nil, -1, "")
				return strings.clone("{\"ok\":true,\"status\":\"cancelled\"}"), needs_rebuild
			}
		}
		if err_val, has_err := obj["error"]; has_err {
			if err_str, ok := err_val.(json.String); ok {
				if arm {
					cloned_err, cerr := strings.clone(err_str, alloc)
					if cerr != nil || len(cloned_err) != len(err_str) {
						delete(cloned_err, alloc)
						return driver.reply_error("Out_Of_Memory"), false
					}
					file_dialog_armed_clear(&h.file_dialog.armed, alloc)
					h.file_dialog.armed = {
						active        = true,
						status        = .Error,
						filter_index  = -1,
						error_message = cloned_err,
					}
					return strings.clone("{\"ok\":true,\"armed\":true,\"status\":\"error\"}"), false
				}
				_, needs_rebuild := host_complete_file_dialog(h, .Error, nil, -1, err_str)
				return strings.clone("{\"ok\":true,\"status\":\"error\"}"), needs_rebuild
			}
		}

		paths: [dynamic]string
		paths.allocator = arm ? alloc : context.allocator
		parsed_ok := false
		defer if !arm || !parsed_ok {
			if arm {
				for p in paths {
					delete(p, alloc)
				}
			}
			delete(paths)
		}

		err_code, ok_paths := file_dialog_parse_driver_paths(obj, &paths, arm, alloc)
		if !ok_paths {
			return driver.reply_error(err_code), false
		}

		if arm {
			file_dialog_armed_clear(&h.file_dialog.armed, alloc)
			h.file_dialog.armed = {
				active       = true,
				status       = .Ok,
				paths        = paths,
				filter_index = filter_idx,
			}
			parsed_ok = true
			return strings.clone("{\"ok\":true,\"armed\":true,\"status\":\"ok\"}"), false
		}

		if len(paths) > 1 && !h.file_dialog.allow_many {
			return driver.reply_error("Too_Many_Paths"), false
		}

		_, needs_rebuild := host_complete_file_dialog(h, .Ok, paths[:], filter_idx, "")
		return strings.clone("{\"ok\":true,\"status\":\"ok\"}"), needs_rebuild
	}

	return driver.reply_error("Unknown_Operation"), false
}
