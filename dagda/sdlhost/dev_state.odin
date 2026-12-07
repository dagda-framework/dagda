package sdlhost

// Development restarts (`dagda dev`, docs/dev-loop.md).
//
// `dagda dev` starts the app with two environment variables:
//
//	DAGDA_DEV_STATE  file the host restores from at startup and writes at exit
//	DAGDA_DEV_STOP   file whose appearance asks the app to close
//
// The state file holds the window's position and size and, when the app
// opts in through App.on_save_dev_state / App.on_restore_dev_state, bytes
// the app chooses to keep across the restart. Neither variable set: none of
// this runs. A headless run (--snap, --tree) never reads or writes either.
//
// The file is written only by a run that reached its first frame, so a
// restarted build that fails during startup leaves the last good state for
// the next one. Window placement follows the video driver: on Wayland an app
// can neither read nor set its window position, so only size and the
// maximized flag are kept there.

import "dagda:dagda"
import "base:runtime"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import sdl "vendor:sdl3"

DEV_STATE_ENV :: "DAGDA_DEV_STATE"
DEV_STOP_ENV :: "DAGDA_DEV_STOP"
DEV_STATE_FORMAT :: 1

// Appends the app's state to `out`. Runs on the host thread at exit, after
// the last frame, while the window still exists.
Dev_State_Save :: proc(user_data: rawptr, out: ^[dynamic]u8)
// Receives the bytes the previous run saved. Runs on the host thread before
// the first frame is built, so the first view already shows the restored state.
Dev_State_Restore :: proc(user_data: rawptr, data: []u8)

Dev_Window_State :: struct {
	x:         i32 `json:"x"`,
	y:         i32 `json:"y"`,
	width:     i32 `json:"width"`,
	height:    i32 `json:"height"`,
	// false when the video driver cannot report or place windows (Wayland).
	position:  bool `json:"position"`,
	maximized: bool `json:"maximized"`,
}

Dev_State_File :: struct {
	format:    int `json:"format"`,
	window:    Dev_Window_State `json:"window"`,
	has_window: bool `json:"has_window"`,
	// Standard base64 of the app's bytes; empty when the app did not opt in.
	app_state: string `json:"app_state"`,
	// Host-owned UI state (#261); absent in state files written by older
	// builds, which then simply restore no UI state.
	ui:     Dev_UI_State `json:"ui"`,
	has_ui: bool `json:"has_ui"`,
}

// Dev_UI_State is the host-owned UI state saved at exit and restored on
// the next start, after the app's own state has restored the content and
// before the first present: the focused element by stable ID, the
// directional caret/selection of the focused editable field, and scroll
// offsets by container ID. Element IDs that no longer exist are skipped.
Dev_UI_State :: struct {
	focused_id: dagda.Object_Id `json:"focused_id"`,
	has_focus:  bool `json:"has_focus"`,
	text_id:    dagda.Object_Id `json:"text_id"`,
	anchor:     int `json:"anchor"`,
	caret:      int `json:"caret"`,
	has_text:   bool `json:"has_text"`,
	scroll:     []Dev_Scroll_State `json:"scroll"`,
}

Dev_Scroll_State :: struct {
	id: dagda.Object_Id `json:"id"`,
	x:  f32 `json:"x"`,
	y:  f32 `json:"y"`,
}

@(private)
Dev_Session :: struct {
	state_path: string,
	stop_path:  string,
	watcher:    ^thread.Thread,
	quit:       bool,
	handle:     Rebuild_Handle,
	// Set once the first frame is built and the rebuild handle exists; a run
	// that never got this far does not overwrite the state file.
	ready:      bool,
	// The window's size before any restore: the windowed size to keep when
	// the first saved run exits maximized.
	initial_w:  i32,
	initial_h:  i32,
	// UI state read at startup, applied after the first frame is built.
	ui:     Dev_UI_State,
	has_ui: bool,
}

@(private)
dev_env :: proc(name: string) -> string {
	v, ok := os.lookup_env(name, context.allocator)
	if !ok {
		return ""
	}
	if len(v) == 0 {
		delete(v)
		return ""
	}
	return v
}

// Reads the state file written by the previous run. ok is false when there
// is no file yet or it cannot be used (then the app starts as usual).
dev_state_read :: proc(path: string, allocator := context.allocator) -> (st: Dev_State_File, ok: bool) {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		return {}, false
	}
	if json.unmarshal(data, &st, allocator = allocator) != nil || st.format != DEV_STATE_FORMAT {
		return {}, false
	}
	return st, true
}

// Writes st to path through a temporary file and a rename, so the next run
// never reads half a file.
dev_state_write :: proc(path: string, st: Dev_State_File) -> bool {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"format":%d,"has_window":%v,"window":{{"x":%d,"y":%d,"width":%d,"height":%d,"position":%v,"maximized":%v}},"app_state":`,
		DEV_STATE_FORMAT, st.has_window, st.window.x, st.window.y, st.window.width, st.window.height, st.window.position, st.window.maximized)
	// base64 output needs no JSON escaping.
	fmt.sbprintf(&b, `"%s"`, st.app_state)
	if st.has_ui {
		u := st.ui
		fmt.sbprintf(&b, `,"ui":{{"focused_id":%d,"has_focus":%v,"text_id":%d,"anchor":%d,"caret":%d,"has_text":%v,"scroll":[`,
			u64(u.focused_id), u.has_focus, u64(u.text_id), u.anchor, u.caret, u.has_text)
		for sc, i in u.scroll {
			if i > 0 {
				strings.write_byte(&b, ',')
			}
			fmt.sbprintf(&b, `{{"id":%d,"x":%v,"y":%v}}`, u64(sc.id), sc.x, sc.y)
		}
		strings.write_string(&b, "]}")
	}
	fmt.sbprintf(&b, `,"has_ui":%v}`, st.has_ui)
	strings.write_byte(&b, '\n')
	tmp := strings.concatenate({path, ".tmp"}, context.temp_allocator)
	if os.write_entire_file(tmp, b.buf[:]) != nil {
		return false
	}
	if os.rename(tmp, path) != nil {
		_ = os.remove(tmp)
		return false
	}
	return true
}

@(private)
dev_position_supported :: proc() -> bool {
	return string(sdl.GetCurrentVideoDriver()) != "wayland"
}

// Restores the window and the app's state, before the first frame. Returns
// the session; it is inert when the environment variables are not set.
@(private)
dev_session_begin :: proc(window: ^sdl.Window, app: App, headless: bool) -> (s: Dev_Session) {
	if headless {
		return
	}
	return dev_session_begin_at(window, app, dev_env(DEV_STATE_ENV), dev_env(DEV_STOP_ENV))
}

// dev_session_begin with the paths given rather than read from the
// environment (tests use it: the environment is shared by every thread).
// Takes ownership of both strings.
dev_session_begin_at :: proc(window: ^sdl.Window, app: App, state_path, stop_path: string) -> (s: Dev_Session) {
	s.state_path = state_path
	s.stop_path = stop_path
	if len(s.state_path) == 0 {
		return
	}
	_ = sdl.GetWindowSize(window, &s.initial_w, &s.initial_h)
	st, ok := dev_state_read(s.state_path, context.temp_allocator)
	if !ok {
		fmt.eprintf("dagda dev: no saved state yet at %s\n", s.state_path)
		return
	}
	// Copy only the scalar fields: s.ui.scroll stays nil until owned
	// entries are assigned below, so an optional/malformed file with
	// has_ui=false but a non-empty ui.scroll can never make the session
	// free the reader's temp-allocator slice at exit.
	s.ui = {focused_id = st.ui.focused_id, has_focus = st.ui.has_focus,
		text_id = st.ui.text_id, anchor = st.ui.anchor, caret = st.ui.caret, has_text = st.ui.has_text}
	s.has_ui = st.has_ui
	if s.has_ui && len(st.ui.scroll) > 0 {
		// Own the entries: they must survive user callbacks and the first
		// rebuild, which allocate freely on context.temp_allocator.
		owned := make([]Dev_Scroll_State, len(st.ui.scroll))
		copy(owned, st.ui.scroll)
		s.ui.scroll = owned
	}
	if st.has_window {
		// The windowed size and position first, so un-maximizing returns
		// there; then maximize, which needs neither.
		sized := st.window.width > 0 && st.window.height > 0
		if sized {
			_ = sdl.SetWindowSize(window, st.window.width, st.window.height)
		}
		placed := false
		if sized && st.window.position && dev_position_supported() {
			p := sdl.Point{st.window.x, st.window.y}
			// Only onto a display that still exists.
			if sdl.GetDisplayForPoint(p) != 0 {
				placed = sdl.SetWindowPosition(window, st.window.x, st.window.y)
			}
		}
		if st.window.maximized {
			_ = sdl.MaximizeWindow(window)
		}
		_ = sdl.SyncWindow(window)
		fmt.eprint("dagda dev: restored window")
		if sized {
			fmt.eprintf(" %dx%d", st.window.width, st.window.height)
		}
		if placed {
			fmt.eprintf(" at %d,%d", st.window.x, st.window.y)
		}
		if st.window.maximized {
			fmt.eprint(", maximized")
		}
		fmt.eprintln()
	}
	if len(st.app_state) > 0 && app.on_restore_dev_state != nil {
		bytes, err := base64.decode(st.app_state, allocator = context.temp_allocator)
		if err == nil {
			app.on_restore_dev_state(app.user_data, bytes)
			fmt.eprintf("dagda dev: restored %d bytes of app state\n", len(bytes))
		} else {
			fmt.eprintln("dagda dev: saved app state is not valid base64; ignored")
		}
	}
	return
}

@(private)
dev_watch_proc :: proc(t: ^thread.Thread) {
	s := (^Dev_Session)(t.data)
	for !sync.atomic_load_explicit(&s.quit, .Acquire) {
		if os.exists(s.stop_path) {
			_ = request_close(s.handle)
			return
		}
		time.sleep(10 * time.Millisecond)
	}
}

// Starts watching for the stop file once the rebuild handle exists.
@(private)
dev_session_watch :: proc(s: ^Dev_Session, handle: Rebuild_Handle) {
	if len(s.state_path) == 0 && len(s.stop_path) == 0 {
		return
	}
	s.handle = handle
	s.ready = true
	if len(s.stop_path) == 0 {
		return
	}
	s.watcher = thread.create(dev_watch_proc)
	if s.watcher == nil {
		return
	}
	s.watcher.data = s
	s.watcher.init_context = runtime.default_context()
	thread.start(s.watcher)
}

// The window geometry to save. SDL reports a maximized window's maximized
// size, not the size it returns to, so a maximized window keeps the previous
// run's windowed geometry or, with none saved yet, the size this run opened
// at (with no position). Never a zero size.
dev_window_to_save :: proc(cur: Dev_Window_State, maximized: bool, prev: Dev_State_File, have_prev: bool, initial_w, initial_h: i32) -> Dev_Window_State {
	if !maximized {
		return cur
	}
	w: Dev_Window_State
	if have_prev && prev.has_window && prev.window.width > 0 && prev.window.height > 0 {
		w = prev.window
	} else {
		w = {width = initial_w, height = initial_h}
	}
	w.maximized = true
	return w
}

// dev_capture_ui snapshots the host-owned UI state to save at exit: the
// focused element, the focused field's directional selection, and the
// scroll offsets of the containers in the current frame.
@(private)
dev_capture_ui :: proc(h: ^Host) -> (ui: Dev_UI_State, meaningful: bool) {
	te := &h.text_edit
	if te.focused {
		ui.focused_id = te.active_id
		ui.has_focus = true
		ui.text_id = te.active_id
		ui.anchor = te.session.anchor
		ui.caret = te.session.caret
		ui.has_text = true
		meaningful = true
	} else if h.focus.has_focus {
		ui.focused_id = h.focus.focused_id
		ui.has_focus = true
		meaningful = true
	}
	scroll := make([dynamic]Dev_Scroll_State, context.temp_allocator)
	for sc in h.frame.scroll_containers {
		if off, ok := scroll_get_raw_offset(&h.scroll, sc.id); ok && dagda.scroll_finite(off.x) && dagda.scroll_finite(off.y) {
			append(&scroll, Dev_Scroll_State{id = sc.id, x = off.x, y = off.y})
		}
	}
	if len(scroll) > 0 {
		ui.scroll = scroll[:]
		meaningful = true
	}
	return ui, meaningful
}

// dev_session_seed_scroll seeds the host's scroll entries from saved
// state before the first frame is resolved, so the normal resolution
// computes child bounds, clips and visible rows from the restored
// offsets (clamped there) and the first presented frame already paints
// and hit-tests the restored rows.
@(private)
dev_session_seed_scroll :: proc(s: ^Dev_Session, h: ^Host) {
	if len(s.state_path) == 0 || !s.has_ui {
		return
	}
	for saved in s.ui.scroll {
		scroll_set_raw_offset(&h.scroll, saved.id, {x = saved.x, y = saved.y})
	}
}

// dev_apply_ui restores saved focus and selection on the first built
// frame, after the app's state has restored the content and before the
// first present. Missing elements are skipped; the selection clamps to
// the restored text. Restoration is modal-aware: nothing outside an
// open modal's trap takes focus (Object_Id 0 is a valid focus target).
@(private)
dev_apply_ui :: proc(h: ^Host, ui: Dev_UI_State) {
	te := &h.text_edit
	if ui.has_text && host_in_modal(h, ui.text_id) {
		if el, found := dagda.find(h.frame, ui.text_id); found &&
		   text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, ui.text_id) {
			focused := text_edit_focus_id(te, h.ime_window, &h.font, h.frame, h.app.text_edit,
				ui.text_id, h.app.editable_text_targets, h.app.multiline_text_targets)
			if focused || (te.focused && te.active_id == ui.text_id) {
				te.session.anchor = dagda.clamp_grapheme_boundary(el.text, ui.anchor)
				te.session.caret = dagda.clamp_grapheme_boundary(el.text, ui.caret)
				text_edit_update_ime_area(te, h.ime_window, &h.font, h.frame, h.app.text_edit,
					h.app.editable_text_targets, h.app.multiline_text_targets)
				h.needs_redraw = true
				return
			}
		}
	}
	if ui.has_focus && host_in_modal(h, ui.focused_id) {
		// Only a real Tab target may take the focus ring: an ID that now
		// names a plain label (or other ineligible element) is skipped,
		// never focused through the unchecked setter.
		if el, found := dagda.find(h.frame, ui.focused_id); found &&
		   is_tab_target(el, h.app.text_edit, h.app.editable_text_targets) {
			if host_set_keyboard_focus(h, ui.focused_id) {
				h.needs_redraw = true
			}
		}
	}
}

// dev_session_apply_ui applies any UI state read at startup; called in
// run() right after the first frame is built.
@(private)
dev_session_apply_ui :: proc(s: ^Dev_Session, h: ^Host) {
	if len(s.state_path) == 0 || !s.has_ui {
		return
	}
	s.has_ui = false
	dev_apply_ui(h, s.ui)
}

// Stops the watcher and writes the state file. Runs at exit while the
// window still exists.
@(private)
dev_session_end :: proc(s: ^Dev_Session, window: ^sdl.Window, app: App, host: ^Host = nil) {
	if s.watcher != nil {
		sync.atomic_store_explicit(&s.quit, true, .Release)
		thread.join(s.watcher)
		thread.destroy(s.watcher)
		s.watcher = nil
	}
	defer {
		delete(s.state_path)
		delete(s.stop_path)
		delete(s.ui.scroll)
	}
	if len(s.state_path) == 0 || window == nil {
		return
	}
	if !s.ready {
		fmt.eprintf("dagda dev: startup did not reach the first frame; kept the previous state in %s\n", s.state_path)
		return
	}
	st := Dev_State_File{format = DEV_STATE_FORMAT}
	flags := sdl.GetWindowFlags(window)
	if .FULLSCREEN not_in flags {
		cur: Dev_Window_State
		maximized := .MAXIMIZED in flags
		if !maximized {
			_ = sdl.GetWindowSize(window, &cur.width, &cur.height)
			cur.position = dev_position_supported() && sdl.GetWindowPosition(window, &cur.x, &cur.y)
		}
		prev, have_prev := dev_state_read(s.state_path, context.temp_allocator)
		st.window = dev_window_to_save(cur, maximized, prev, have_prev, s.initial_w, s.initial_h)
		st.has_window = true
	} else if prev, ok := dev_state_read(s.state_path, context.temp_allocator); ok {
		// Fullscreen says nothing about the window; keep the last geometry.
		st.window = prev.window
		st.has_window = prev.has_window
	}
	saved_bytes := 0
	if app.on_save_dev_state != nil {
		raw := make([dynamic]u8, context.temp_allocator)
		app.on_save_dev_state(app.user_data, &raw)
		if len(raw) > 0 {
			enc, err := base64.encode(raw[:], allocator = context.temp_allocator)
			if err == nil {
				st.app_state = enc
				saved_bytes = len(raw)
			}
		}
	}
	// Capture host UI state last, just before the write: its scroll slice
	// is temp-allocator backed, and the app's save callback above (like
	// any user callback) may allocate freely on that allocator.
	if host != nil {
		st.ui, st.has_ui = dev_capture_ui(host)
	}
	if !dev_state_write(s.state_path, st) {
		fmt.eprintf("dagda dev: could not write %s\n", s.state_path)
		return
	}
	fmt.eprintf("dagda dev: saved window %dx%d", st.window.width, st.window.height)
	if st.window.position {
		fmt.eprintf(" at %d,%d", st.window.x, st.window.y)
	}
	if st.window.maximized {
		fmt.eprint(", maximized")
	}
	fmt.eprintf(", %d bytes of app state\n", saved_bytes)
}
