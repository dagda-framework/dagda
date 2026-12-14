package sdlhost

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// System notifications, unread badge, and window attention (#348).
//
// Host-thread API:
//   - post_notification(n)
//   - withdraw_notification(id)
//   - request_notification_permission(cb, user_data)
//   - notification_permission()
//   - set_unread_badge(badge)
//   - unread_badge()
//   - request_attention(mode)
//
// Activation arrives on the host thread via App.on_notification after the host
// brings the window forward. Apps that never use these calls incur no startup
// or per-frame overhead (host_poll_notifications checks one bool and returns).
//
// Driver ops (registered on both run and run_multi):
//   - "notifications"         (Read)   list active notifications, badge, attention, permission
//   - "notification-activate" (Mutate) simulate activating a posted notification by ID
//   - "notification-mode"     (Mutate) configure automated/simulated mode and permission

// Notification describes a native desktop notification to post.
Notification :: struct {
	id:         string, // app-defined stable identifier; empty is rejected
	title:      string, // heading text; empty is rejected
	body:       string, // body text shown under the title
	image_path: string, // optional path to a local image file (PNG/JPEG)
}

// Notification_Event is delivered on the host thread to App.on_notification
// when a posted notification is activated. id is borrowed only for the
// duration of the callback; copy it if you need to retain it.
Notification_Event :: struct {
	id: string,
}

// Notification_Handler handles notification activation on the host thread.
// The host brings the window forward before calling it. Return true to
// request one frame rebuild.
Notification_Handler :: #type proc(user_data: rawptr, ev: Notification_Event) -> bool

// Notification_Error reports why a notification call did not succeed.
Notification_Error :: enum {
	None,
	No_Host,       // called off the host thread or inside a view/canvas builder
	Invalid_Id,    // empty notification ID
	Invalid_Title, // empty notification title
	Not_Bundled,   // macOS: bare binary has no .app bundle identifier for UNUserNotificationCenter
	Denied,        // user or OS denied notification permission
	Not_Found,     // withdraw_notification: no active notification has this ID
	Unavailable,   // desktop notification service is unavailable
	Failed,        // platform backend returned an error
}

// Notification_Permission reports the desktop notification authorization state.
Notification_Permission :: enum {
	Unknown,
	Granted,
	Denied,
}

// Notification_Permission_Callback receives the result of
// request_notification_permission on the host thread. Return true to request
// one frame rebuild.
Notification_Permission_Callback :: #type proc(user_data: rawptr, permission: Notification_Permission, err: Notification_Error) -> bool

// Badge_Kind selects how an unread badge is shown on the dock or taskbar icon.
Badge_Kind :: enum {
	None,  // clear any badge
	Count, // numeric unread count (values <= 0 clear the badge)
	Dot,   // non-numeric indicator dot
}

// Unread_Badge describes the unread badge on the app's dock or taskbar icon.
Unread_Badge :: struct {
	kind:  Badge_Kind,
	count: int, // used when kind == .Count; values <= 0 clear the badge
}

// Attention_Mode controls how request_attention draws attention to the window
// via SDL_FlashWindow.
Attention_Mode :: enum {
	Cancel,        // stop any active flash (SDL_FLASH_CANCEL)
	Briefly,       // flash briefly (SDL_FLASH_BRIEFLY)
	Until_Focused, // flash until the window receives focus (SDL_FLASH_UNTIL_FOCUSED)
}

// notification_error_string returns a human-readable description of err.
notification_error_string :: proc(err: Notification_Error) -> string {
	switch err {
	case .None:          return ""
	case .No_Host:       return "notification calls require a live host thread callback"
	case .Invalid_Id:    return "notification ID must not be empty"
	case .Invalid_Title: return "notification title must not be empty"
	case .Not_Bundled:   return "macOS notifications require a bundled .app with a CFBundleIdentifier"
	case .Denied:        return "notification permission denied"
	case .Not_Found:     return "no active notification with that ID"
	case .Unavailable:   return "desktop notification service unavailable"
	case .Failed:        return "desktop notification backend failed"
	}
	return "unknown notification error"
}

@(private = "package")
Posted_Notification :: struct {
	id:            string,
	title:         string,
	body:          string,
	image_path:    string,
	native_posted: bool,
}

// Notification_Inbox is shared between the host thread and asynchronous OS
// notification callbacks (macOS UNUserNotificationCenter, Windows WinRT
// TypedEventHandler). Owned by runtime.heap_allocator() and ref-counted so
// late OS callbacks after host teardown never touch freed host memory.
@(private = "package")
Notification_Inbox :: struct {
	mu:          sync.Mutex,
	ref_count:   int,
	closed:      bool,
	activations: [dynamic]string,
	perm_ready:  bool,
	perm_value:  Notification_Permission,
	perm_err:    Notification_Error,
	wake_event:  u32,
	wake_id:     u64,
	allocator:   runtime.Allocator,
}

@(private = "package")
Notification_State :: struct {
	active:             bool,
	automated_mode:     bool,
	automated_perm_set: bool,
	permission:         Notification_Permission,
	perm_cb:            Notification_Permission_Callback,
	perm_cb_data:       rawptr,
	perm_pending:       bool,
	badge:              Unread_Badge,
	attention:          Attention_Mode,
	raise_count:        u64,
	posted:             [dynamic]Posted_Notification,
	inbox:              ^Notification_Inbox,
	platform:           Notification_Platform_State,
	allocator:          runtime.Allocator,
}

@(private = "package")
notification_current_host :: proc() -> ^Host {
	if dispatch_host != nil {
		return dispatch_host
	}
	return callback_host
}

@(private = "package")
notification_use_native :: proc(h: ^Host) -> bool {
	if h == nil || h.notifications.automated_mode || h.window == nil {
		return false
	}
	drv_c := sdl.GetCurrentVideoDriver()
	drv := drv_c != nil ? string(drv_c) : ""
	return len(drv) > 0 && drv != "dummy" && drv != "offscreen"
}

@(private = "package")
notification_inbox_retain :: proc(box: ^Notification_Inbox) {
	if box == nil {
		return
	}
	sync.mutex_lock(&box.mu)
	box.ref_count += 1
	sync.mutex_unlock(&box.mu)
}

@(private = "package")
notification_inbox_release :: proc(box: ^Notification_Inbox) {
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
	for id in box.activations {
		delete(id, alloc)
	}
	delete(box.activations)
	free(box, alloc)
}

@(private = "package")
notification_ensure_inbox :: proc(h: ^Host) -> ^Notification_Inbox {
	if h == nil {
		return nil
	}
	if h.notifications.inbox != nil {
		// Keep wake_event/wake_id current once h.rebuild is registered.
		sync.mutex_lock(&h.notifications.inbox.mu)
		if h.rebuild.event_type != 0 {
			h.notifications.inbox.wake_event = h.rebuild.event_type
			h.notifications.inbox.wake_id = h.rebuild.id
		}
		sync.mutex_unlock(&h.notifications.inbox.mu)
		return h.notifications.inbox
	}
	alloc := runtime.heap_allocator()
	box, err := new(Notification_Inbox, alloc)
	if err != nil || box == nil {
		return nil
	}
	box^ = {
		ref_count  = 1,
		wake_event = h.rebuild.event_type,
		wake_id    = h.rebuild.id,
		allocator  = alloc,
	}
	box.activations.allocator = alloc
	h.notifications.inbox = box
	h.notifications.active = true
	return box
}

@(private = "package")
notification_inbox_wake_locked :: proc(box: ^Notification_Inbox) {
	if box.wake_event != 0 {
		ev: sdl.Event
		ev.type = sdl.EventType(box.wake_event)
		ev.user.data1 = rawptr(uintptr(box.wake_id))
		_ = sdl.PushEvent(&ev)
	}
}

@(private = "package")
notification_inbox_push_activation :: proc(box: ^Notification_Inbox, id: string) {
	if box == nil || len(id) == 0 {
		return
	}
	sync.mutex_lock(&box.mu)
	if !box.closed {
		alloc := box.allocator
		if alloc.procedure == nil {
			alloc = runtime.heap_allocator()
		}
		if cloned, cerr := strings.clone(id, alloc); cerr == nil && len(cloned) == len(id) {
			box.activations.allocator = alloc
			prev_len := len(box.activations)
			_, aerr := append(&box.activations, cloned)
			if aerr != nil || len(box.activations) != prev_len + 1 {
				delete(cloned, alloc)
			} else {
				notification_inbox_wake_locked(box)
			}
		} else {
			delete(cloned, alloc)
		}
	}
	sync.mutex_unlock(&box.mu)
}

@(private = "package")
notification_inbox_push_permission :: proc(box: ^Notification_Inbox, perm: Notification_Permission, err: Notification_Error) {
	if box == nil {
		return
	}
	sync.mutex_lock(&box.mu)
	if !box.closed {
		box.perm_ready = true
		box.perm_value = perm
		box.perm_err = err
		notification_inbox_wake_locked(box)
	}
	sync.mutex_unlock(&box.mu)
}

@(private = "file")
posted_notification_destroy :: proc(p: ^Posted_Notification, alloc: runtime.Allocator) {
	delete(p.id, alloc)
	delete(p.title, alloc)
	delete(p.body, alloc)
	delete(p.image_path, alloc)
	p^ = {}
}

@(private = "file")
notification_state_allocator :: proc(st: ^Notification_State) -> runtime.Allocator {
	if st.allocator.procedure == nil {
		st.allocator = context.allocator
	}
	return st.allocator
}

@(private = "file")
notification_store_upsert :: proc(st: ^Notification_State, n: Notification, native_posted: bool) -> bool {
	alloc := notification_state_allocator(st)
	st.posted.allocator = alloc

	id_c, e1 := strings.clone(n.id, alloc)
	title_c, e2 := strings.clone(n.title, alloc)
	body_c, e3 := strings.clone(n.body, alloc)
	img_c, e4 := strings.clone(n.image_path, alloc)
	if e1 != nil || e2 != nil || e3 != nil || e4 != nil {
		delete(id_c, alloc)
		delete(title_c, alloc)
		delete(body_c, alloc)
		delete(img_c, alloc)
		return false
	}
	entry := Posted_Notification{
		id            = id_c,
		title         = title_c,
		body          = body_c,
		image_path    = img_c,
		native_posted = native_posted,
	}
	for &existing in st.posted {
		if existing.id == n.id {
			posted_notification_destroy(&existing, alloc)
			existing = entry
			return true
		}
	}
	prev_len := len(st.posted)
	_, aerr := append(&st.posted, entry)
	if aerr != nil || len(st.posted) != prev_len + 1 {
		posted_notification_destroy(&entry, alloc)
		return false
	}
	return true
}

@(private = "file")
notification_store_remove :: proc(st: ^Notification_State, id: string) -> (found: bool, native_posted: bool) {
	alloc := notification_state_allocator(st)
	for &existing, i in st.posted {
		if existing.id == id {
			native_posted = existing.native_posted
			posted_notification_destroy(&existing, alloc)
			ordered_remove(&st.posted, i)
			return true, native_posted
		}
	}
	return false, false
}

@(private = "package")
host_raise_window :: proc(h: ^Host) {
	if h == nil {
		return
	}
	h.notifications.raise_count += 1
	if h.window != nil && notification_use_native(h) {
		flags := sdl.GetWindowFlags(h.window)
		if .MINIMIZED in flags {
			_ = sdl.RestoreWindow(h.window)
		}
		_ = sdl.RaiseWindow(h.window)
	}
}

@(private = "package")
notification_badge_normalize :: proc(badge: Unread_Badge) -> Unread_Badge {
	switch badge.kind {
	case .None:
		return {kind = .None, count = 0}
	case .Count:
		if badge.count <= 0 {
			return {kind = .None, count = 0}
		}
		return {kind = .Count, count = badge.count}
	case .Dot:
		return {kind = .Dot, count = 0}
	}
	return {kind = .None, count = 0}
}

// post_notification posts a native desktop notification with a title, body,
// optional image_path, and app-defined ID. Posting with an ID that is already
// active replaces it in place.
//
// Safe to call from host-thread callbacks (App.handle, App.on_ready,
// App.on_key, App.on_action, App.on_notification, timers). Returns .No_Host
// off the host thread or inside App.view / App.canvas builders.
//
// On macOS, posting a native notification requires a bundled .app with a
// CFBundleIdentifier; a bare binary returns .Not_Bundled cleanly without
// crashing. On headless video drivers (dummy, offscreen) or when driver
// automated mode is active, the notification is recorded in the host without
// contacting the OS desktop service so tests can inspect and activate it.
post_notification :: proc(n: Notification) -> Notification_Error {
	h := notification_current_host()
	if h == nil || dispatch_in_builder {
		return .No_Host
	}
	if len(n.id) == 0 {
		return .Invalid_Id
	}
	if len(n.title) == 0 {
		return .Invalid_Title
	}
	if h.notifications.permission == .Denied {
		return .Denied
	}

	use_native := notification_use_native(h)
	if use_native {
		if err := notification_platform_post(h, n); err != .None {
			return err
		}
	}
	if !notification_store_upsert(&h.notifications, n, use_native) {
		if use_native {
			notification_platform_withdraw(h, n.id)
		}
		return .Failed
	}
	h.notifications.active = true
	return .None
}

// withdraw_notification withdraws a previously posted notification by its
// app-defined ID, removing it from both the host list and the OS notification
// center if posted natively.
withdraw_notification :: proc(id: string) -> Notification_Error {
	h := notification_current_host()
	if h == nil || dispatch_in_builder {
		return .No_Host
	}
	if len(id) == 0 {
		return .Invalid_Id
	}
	found, native_posted := notification_store_remove(&h.notifications, id)
	if !found {
		return .Not_Found
	}
	if native_posted {
		notification_platform_withdraw(h, id)
	}
	return .None
}

// request_notification_permission requests desktop notification authorization
// where the OS requires it (macOS UNUserNotificationCenter). On Linux and
// Windows, or in headless/automated mode, resolves immediately via the host
// event loop without prompting. If cb is non-nil, it is invoked on the host
// thread once the result is known.
//
// On macOS bare binaries without a .app bundle identifier, returns .Not_Bundled
// immediately without calling UNUserNotificationCenter or showing any prompt.
request_notification_permission :: proc(cb: Notification_Permission_Callback = nil, user_data: rawptr = nil) -> Notification_Error {
	h := notification_current_host()
	if h == nil || dispatch_in_builder {
		return .No_Host
	}
	if !notification_use_native(h) {
		if !h.notifications.automated_perm_set {
			h.notifications.permission = .Granted
		}
		h.notifications.active = true
		if cb != nil {
			h.notifications.perm_cb = cb
			h.notifications.perm_cb_data = user_data
			h.notifications.perm_pending = true
			box := notification_ensure_inbox(h)
			if box != nil {
				notification_inbox_push_permission(box, h.notifications.permission, .None)
			}
		}
		return .None
	}
	h.notifications.active = true
	if cb != nil {
		h.notifications.perm_cb = cb
		h.notifications.perm_cb_data = user_data
		h.notifications.perm_pending = true
	}
	err := notification_platform_request_permission(h)
	if err != .None {
		h.notifications.perm_cb = nil
		h.notifications.perm_cb_data = nil
		h.notifications.perm_pending = false
	}
	return err
}

// notification_permission returns the last known notification authorization
// state for the active host window, or .Unknown off the host thread.
notification_permission :: proc() -> Notification_Permission {
	h := notification_current_host()
	if h == nil {
		return .Unknown
	}
	return h.notifications.permission
}

// set_unread_badge updates the unread badge (numeric count, dot, or cleared)
// on the app's dock icon (macOS), taskbar icon (Windows), or launcher icon
// (Linux Unity/LauncherEntry D-Bus where available).
//
// Safe on the host thread outside view/canvas builders. Returns true when the
// badge state was applied (or recorded in headless/automated mode).
set_unread_badge :: proc(badge: Unread_Badge) -> bool {
	h := notification_current_host()
	if h == nil || dispatch_in_builder {
		return false
	}
	norm := notification_badge_normalize(badge)
	h.notifications.badge = norm
	h.notifications.active = true
	if notification_use_native(h) {
		return notification_platform_set_badge(h, norm)
	}
	return true
}

// unread_badge returns the active host window's current logical badge state.
unread_badge :: proc() -> Unread_Badge {
	h := notification_current_host()
	if h == nil {
		return {}
	}
	return h.notifications.badge
}

// request_attention draws attention to the active host window using
// SDL_FlashWindow (.Briefly, .Until_Focused, or .Cancel).
//
// Safe on the host thread outside view/canvas builders.
request_attention :: proc(mode: Attention_Mode) -> bool {
	h := notification_current_host()
	if h == nil || dispatch_in_builder {
		return false
	}
	h.notifications.attention = mode
	h.notifications.active = true
	if notification_use_native(h) {
		op: sdl.FlashOperation
		switch mode {
		case .Cancel:        op = .CANCEL
		case .Briefly:       op = .BRIEFLY
		case .Until_Focused: op = .UNTIL_FOCUSED
		}
		return sdl.FlashWindow(h.window, op)
	}
	return true
}

// host_notifications_on_focus_gained clears .Until_Focused attention state
// when the window regains input focus.
@(private = "package")
host_notifications_on_focus_gained :: proc(h: ^Host) {
	if h != nil && h.notifications.attention == .Until_Focused {
		h.notifications.attention = .Cancel
	}
}

// host_dispatch_notification_activation removes id (if present in the posted
// list), raises the window, and invokes App.on_notification on the host thread.
@(private = "package")
host_dispatch_notification_activation :: proc(h: ^Host, id: string, require_posted: bool) -> (found: bool, needs_rebuild: bool) {
	if h == nil || len(id) == 0 {
		return false, false
	}
	// Clone id before mutating h.notifications.posted, which may own id's backing memory.
	id_copy, cerr := strings.clone(id)
	if cerr != nil {
		return false, false
	}
	defer delete(id_copy)

	in_store, native_posted := notification_store_remove(&h.notifications, id_copy)
	if require_posted && !in_store {
		return false, false
	}
	if require_posted && native_posted {
		notification_platform_withdraw(h, id_copy)
	}

	host_raise_window(h)

	if h.app.on_notification == nil {
		return true, false
	}
	prev_disp := dispatch_host
	prev_cb := callback_host
	dispatch_host = h
	callback_host = h
	defer {
		dispatch_host = prev_disp
		callback_host = prev_cb
	}
	scope := focus_restore_enter(true)
	needs_rebuild = h.app.on_notification(h.app.user_data, Notification_Event{id = id_copy})
	focus_restore_leave(scope, needs_rebuild)
	return true, needs_rebuild
}

// host_poll_notifications drains any asynchronous permission results and
// native notification activations onto the host thread. Fast-paths out with a
// single boolean check when the app has not used notifications.
@(private = "package")
host_poll_notifications :: proc(h: ^Host) -> (needs_rebuild: bool) {
	if h == nil || !h.notifications.active {
		return false
	}
	if notification_use_native(h) {
		notification_platform_poll(h)
	}
	box := h.notifications.inbox
	if box == nil {
		return false
	}

	perm_ready := false
	perm_val: Notification_Permission
	perm_err: Notification_Error
	activations: [dynamic]string
	alloc := box.allocator
	if alloc.procedure == nil {
		alloc = runtime.heap_allocator()
	}

	sync.mutex_lock(&box.mu)
	if !box.closed {
		if box.perm_ready {
			perm_ready = true
			perm_val = box.perm_value
			perm_err = box.perm_err
			box.perm_ready = false
		}
		if len(box.activations) > 0 {
			activations = box.activations
			box.activations = nil
			box.activations.allocator = alloc
		}
	}
	sync.mutex_unlock(&box.mu)

	defer {
		for id in activations {
			delete(id, alloc)
		}
		delete(activations)
	}

	if perm_ready {
		h.notifications.permission = perm_val
		cb := h.notifications.perm_cb
		cb_data := h.notifications.perm_cb_data
		h.notifications.perm_cb = nil
		h.notifications.perm_cb_data = nil
		h.notifications.perm_pending = false
		if cb != nil {
			prev_disp := dispatch_host
			prev_cb := callback_host
			dispatch_host = h
			callback_host = h
			scope := focus_restore_enter(true)
			rb := cb(cb_data, perm_val, perm_err)
			focus_restore_leave(scope, rb)
			dispatch_host = prev_disp
			callback_host = prev_cb
			if rb {
				needs_rebuild = true
			}
		}
	}

	for id in activations {
		_, rb := host_dispatch_notification_activation(h, id, false)
		if rb {
			needs_rebuild = true
		}
	}
	return needs_rebuild
}

// host_destroy_notifications tears down notification state and platform
// backends cleanly when a host window closes.
@(private = "package")
host_destroy_notifications :: proc(h: ^Host) {
	if h == nil {
		return
	}
	if !h.notifications.active && len(h.notifications.posted) == 0 && h.notifications.inbox == nil {
		return
	}
	notification_platform_destroy(h)
	if h.notifications.inbox != nil {
		box := h.notifications.inbox
		h.notifications.inbox = nil
		sync.mutex_lock(&box.mu)
		box.closed = true
		sync.mutex_unlock(&box.mu)
		notification_inbox_release(box)
	}
	alloc := notification_state_allocator(&h.notifications)
	for &p in h.notifications.posted {
		posted_notification_destroy(&p, alloc)
	}
	delete(h.notifications.posted)
	h.notifications = {}
}

// --- Driver ops -----------------------------------------------------------

@(private = "file")
notification_permission_name :: proc(p: Notification_Permission) -> string {
	switch p {
	case .Unknown: return "unknown"
	case .Granted: return "granted"
	case .Denied:  return "denied"
	}
	return "unknown"
}

@(private = "file")
notification_badge_kind_name :: proc(k: Badge_Kind) -> string {
	switch k {
	case .None:  return "none"
	case .Count: return "count"
	case .Dot:   return "dot"
	}
	return "none"
}

@(private = "file")
notification_attention_name :: proc(m: Attention_Mode) -> string {
	switch m {
	case .Cancel:        return "none"
	case .Briefly:       return "briefly"
	case .Until_Focused: return "until_focused"
	}
	return "none"
}

@(private = "package")
notification_register_ops :: proc(srv: ^driver.Server, h: ^Host) -> driver.Host_Op_Error {
	if srv == nil || h == nil {
		return .Invalid
	}
	if err := driver.server_register_op(srv, {
		name   = "notifications",
		access = .Read,
		ctx    = h,
		handle = host_driver_notification_op,
	}); err != .None {
		return err
	}
	if err := driver.server_register_op(srv, {
		name   = "notification-activate",
		access = .Mutate,
		ctx    = h,
		handle = host_driver_notification_op,
	}); err != .None {
		return err
	}
	return driver.server_register_op(srv, {
		name   = "notification-mode",
		access = .Mutate,
		ctx    = h,
		handle = host_driver_notification_op,
	})
}

@(private = "package")
host_driver_notification_op :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (reply: string, applied: bool) {
	_ = frame
	h := (^Host)(ctx)
	if h == nil {
		return driver.reply_error("Host_Unavailable"), false
	}

	switch req.op {
	case "notifications":
		b: strings.Builder
		strings.builder_init(&b)
		strings.write_string(&b, `{"ok":true,"automated":`)
		strings.write_string(&b, h.notifications.automated_mode ? "true" : "false")
		strings.write_string(&b, `,"permission":`)
		driver.write_json_string(&b, notification_permission_name(h.notifications.permission))
		strings.write_string(&b, `,"badge":{"kind":`)
		driver.write_json_string(&b, notification_badge_kind_name(h.notifications.badge.kind))
		fmt.sbprintf(&b, `,"count":%d},"attention":`, h.notifications.badge.count)
		driver.write_json_string(&b, notification_attention_name(h.notifications.attention))
		fmt.sbprintf(&b, `,"raise_count":%d,"notifications":[`, h.notifications.raise_count)
		for p, i in h.notifications.posted {
			if i > 0 {
				strings.write_byte(&b, ',')
			}
			strings.write_string(&b, `{"id":`)
			driver.write_json_string(&b, p.id)
			strings.write_string(&b, `,"title":`)
			driver.write_json_string(&b, p.title)
			strings.write_string(&b, `,"body":`)
			driver.write_json_string(&b, p.body)
			strings.write_string(&b, `,"image_path":`)
			driver.write_json_string(&b, p.image_path)
			strings.write_byte(&b, '}')
		}
		strings.write_string(&b, "]}")
		return strings.to_string(b), false

	case "notification-activate":
		id_val, has_id := req.obj["id"]
		id_str, is_str := id_val.(json.String)
		if !has_id || !is_str || len(id_str) == 0 {
			return driver.reply_error("Invalid_Notification_Id"), false
		}
		found, needs_rebuild := host_dispatch_notification_activation(h, id_str, true)
		if !found {
			return driver.reply_error("Notification_Not_Found"), false
		}
		b: strings.Builder
		strings.builder_init(&b)
		strings.write_string(&b, `{"ok":true,"id":`)
		driver.write_json_string(&b, id_str)
		strings.write_string(&b, `,"activated":true,"raised":true}`)
		return strings.to_string(b), needs_rebuild

	case "notification-mode":
		changed := false
		if auto_val, has_auto := req.obj["automated"]; has_auto {
			auto_bool, is_bool := auto_val.(json.Boolean)
			if !is_bool {
				return driver.reply_error("Invalid_Notification_Mode"), false
			}
			h.notifications.automated_mode = auto_bool
			changed = true
		}
		if perm_val, has_perm := req.obj["permission"]; has_perm {
			perm_str, is_str := perm_val.(json.String)
			if !is_str {
				return driver.reply_error("Invalid_Notification_Permission"), false
			}
			switch perm_str {
			case "unknown":
				h.notifications.permission = .Unknown
				h.notifications.automated_perm_set = true
			case "granted":
				h.notifications.permission = .Granted
				h.notifications.automated_perm_set = true
			case "denied":
				h.notifications.permission = .Denied
				h.notifications.automated_perm_set = true
			case:
				return driver.reply_error("Invalid_Notification_Permission"), false
			}
			changed = true
		}
		if !changed {
			return driver.reply_error("Invalid_Notification_Mode"), false
		}
		b: strings.Builder
		strings.builder_init(&b)
		strings.write_string(&b, `{"ok":true,"automated":`)
		strings.write_string(&b, h.notifications.automated_mode ? "true" : "false")
		strings.write_string(&b, `,"permission":`)
		driver.write_json_string(&b, notification_permission_name(h.notifications.permission))
		strings.write_byte(&b, '}')
		return strings.to_string(b), false
	}

	return driver.reply_error("Unknown_Operation"), false
}
