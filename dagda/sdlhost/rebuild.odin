package sdlhost

import "core:sync"
import sdl "vendor:sdl3"

// A thread-safe request to rebuild one specific live SDL host
// window. The app acquires the window's Rebuild_Handle while
// its sdlhost.run call is live (through App.rebuild_handle or
// the App.on_ready callback, both on the host thread) and may
// copy it to a worker. The worker publishes its model update
// under the app's own synchronization, then calls
// request_rebuild. The host wakes on its owning thread, calls
// the app's view or canvas builder again through the normal
// rebuild path (including focus and text-session
// reconciliation), and presents the new frame.
//
// Lifetime: a handle names one run of one window by generation.
// Copying it is safe, but it is only meaningful while that
// window is live. After the window closes, request_rebuild
// returns Closed (while shutdown is in progress) or Stale
// (once that generation is gone); a stale handle can never
// wake a later window, because generations are never reused.
Rebuild_Handle :: struct {
	id:         u64,
	event_type: u32,
}

Rebuild_Result :: enum {
	Posted, // a wake was queued for the live window
	Closed, // the window is shutting down
	Stale,  // no live window has this generation
}

@(private)
Rebuild_Entry :: struct {
	id:                   u64,
	event_type:           u32,
	closing:              bool,
	pending:              bool, // one wake is already queued for this window
	rebuild:              bool, // request_rebuild asked for a frame rebuild
	close:                bool, // request_close asked this window to close
	fullscreen_requested: bool,       // request_fullscreen asked to change fullscreen state
	fullscreen_target:    bool,
	fullscreen_display:   Display_Id, // optional target display (#297); 0 = current display
	tasks:                bool,       // task pool has completed work to drain on the host thread (#160)
}

@(private)
Wake_Kind :: enum {
	Rebuild,
	Close,
	Fullscreen,
	Tasks,
}

@(private)
Wake_Request :: struct {
	rebuild:              bool,
	close:                bool,
	fullscreen_requested: bool,
	fullscreen_target:    bool,
	fullscreen_display:   Display_Id,
	tasks:                bool,
}

@(private)
rebuild_registry_mutex: sync.Mutex
@(private)
rebuild_next_id: u64 = 1
// Fixed storage: the registry itself never allocates, so a
// request racing shutdown cannot fail on allocation either.
@(private)
rebuild_live: [64]Rebuild_Entry
@(private)
rebuild_live_count: int

@(private)
rebuild_register :: proc() -> (Rebuild_Handle, bool) {
	event_type := sdl.RegisterEvents(1)
	if event_type == 0 {
		return {}, false
	}
	sync.mutex_lock(&rebuild_registry_mutex)
	if rebuild_live_count >= len(rebuild_live) {
		sync.mutex_unlock(&rebuild_registry_mutex)
		return {}, false
	}
	id := rebuild_next_id
	rebuild_next_id += 1
	rebuild_live[rebuild_live_count] = {id = id, event_type = u32(event_type)}
	rebuild_live_count += 1
	sync.mutex_unlock(&rebuild_registry_mutex)
	return {id = id, event_type = u32(event_type)}, true
}

@(private)
rebuild_find :: proc(id: u64) -> (Rebuild_Entry, bool) {
	for entry in rebuild_live[:rebuild_live_count] {
		if entry.id == id {
			return entry, true
		}
	}
	return {}, false
}

@(private)
rebuild_mark_closing :: proc(handle: Rebuild_Handle) {
	sync.mutex_lock(&rebuild_registry_mutex)
	for &entry in rebuild_live[:rebuild_live_count] {
		if entry.id == handle.id {
			entry.closing = true
		}
	}
	sync.mutex_unlock(&rebuild_registry_mutex)
}

@(private)
rebuild_unregister :: proc(handle: Rebuild_Handle) {
	sync.mutex_lock(&rebuild_registry_mutex)
	for entry, i in rebuild_live[:rebuild_live_count] {
		if entry.id == handle.id {
			rebuild_live_count -= 1
			rebuild_live[i] = rebuild_live[rebuild_live_count]
			break
		}
	}
	sync.mutex_unlock(&rebuild_registry_mutex)
}

// request_rebuild is safe to call from any thread, including
// concurrently with host shutdown. Multiple requests may be
// coalesced into one presented frame; a host that keeps
// receiving them eventually presents the last published update.
request_rebuild :: proc(handle: Rebuild_Handle) -> Rebuild_Result {
	return rebuild_post(handle, .Rebuild, false)
}

// request_close asks one live window to close, from any thread,
// including concurrently with host shutdown. It is how an app
// finishes a close it deferred from App.on_close_request (for
// example after the writer chose Save or Discard). The host
// wakes on its owning thread and ends its run as it does after
// an accepted close: run returns 0. on_close_request is not
// called again. Posted means the close is queued; Closed and
// Stale mean the window is already shutting down or gone. A
// close shares the window's single queued wake with rebuild
// requests, so it is never lost behind one.
request_close :: proc(handle: Rebuild_Handle) -> Rebuild_Result {
	return rebuild_post(handle, .Close, false)
}

// request_fullscreen asks one live window to enter or leave borderless
// desktop fullscreen on its current display, from any thread. Posted
// means only that the request was queued for the host thread — it does
// not mean the transition has taken effect. SDL or the desktop
// compositor may complete the transition asynchronously or decline it.
// Observe the actual window state through App.on_fullscreen.
//
// Ordinary rebuilds while a transition is pending or active never
// re-issue the request. An explicit reversal is forwarded even when the
// observed window state already matches, since desktop events can lag.
// Shares the window's single queued wake with
// request_rebuild and request_close; back-to-back calls before the host
// wakes coalesce to the latest requested target.
request_fullscreen :: proc(handle: Rebuild_Handle, fullscreen: bool) -> Rebuild_Result {
	return rebuild_post(handle, .Fullscreen, fullscreen, 0)
}

// request_fullscreen_on_display asks one live window to enter borderless
// desktop fullscreen on display (when fullscreen is true and display != 0),
// or leave fullscreen (when fullscreen is false), from any thread (#297).
// Posted means only that the request was queued for the host thread. If the
// display does not exist or the desktop compositor declines placement or
// fullscreen, window_display and App.on_fullscreen continue to report the
// actual observed state. Shares the window's single coalesced wake with
// request_fullscreen, request_rebuild, and request_close.
request_fullscreen_on_display :: proc(handle: Rebuild_Handle, fullscreen: bool, display: Display_Id) -> Rebuild_Result {
	return rebuild_post(handle, .Fullscreen, fullscreen, fullscreen ? display : 0)
}

// rebuild_post_tasks wakes the live host window to drain completed background
// tasks on the host thread (#160). Shares the single coalesced wake event with
// request_rebuild, request_close, and request_fullscreen.
@(private = "package")
rebuild_post_tasks :: proc(handle: Rebuild_Handle) -> Rebuild_Result {
	return rebuild_post(handle, .Tasks, false)
}

@(private)
rebuild_post :: proc(handle: Rebuild_Handle, kind: Wake_Kind, fullscreen: bool, fullscreen_display: Display_Id = 0) -> Rebuild_Result {
	if handle.id == 0 || handle.event_type == 0 {
		return .Stale
	}
	sync.mutex_lock(&rebuild_registry_mutex)
	entry_idx := -1
	for entry, i in rebuild_live[:rebuild_live_count] {
		if entry.id == handle.id {
			entry_idx = i
			break
		}
	}
	if entry_idx < 0 {
		sync.mutex_unlock(&rebuild_registry_mutex)
		return .Stale
	}
	live := &rebuild_live[entry_idx]
	if live.closing || live.event_type != handle.event_type {
		result := live.closing ? Rebuild_Result.Closed : Rebuild_Result.Stale
		sync.mutex_unlock(&rebuild_registry_mutex)
		return result
	}
	prev_rebuild := live.rebuild
	prev_close := live.close
	prev_fs_req := live.fullscreen_requested
	prev_fs_target := live.fullscreen_target
	prev_fs_display := live.fullscreen_display
	prev_tasks := live.tasks
	switch kind {
	case .Rebuild:
		live.rebuild = true
	case .Close:
		live.close = true
	case .Fullscreen:
		live.fullscreen_requested = true
		live.fullscreen_target = fullscreen
		live.fullscreen_display = fullscreen_display
	case .Tasks:
		live.tasks = true
	}
	if live.pending {
		// Covered by the wake already queued: still Posted,
		// and the host will apply the coalesced request(s).
		sync.mutex_unlock(&rebuild_registry_mutex)
		return .Posted
	}
	live.pending = true
	// The registry mutex is held across the post, synchronizing
	// with teardown: a request cannot validate against the old
	// lifetime, wait, and then post into a later one.
	ev: sdl.Event
	ev.type = sdl.EventType(handle.event_type)
	ev.user.windowID = 0
	ev.user.code = 0
	ev.user.data1 = rawptr(uintptr(handle.id))
	ev.user.data2 = nil
	posted := sdl.PushEvent(&ev)
	if !posted {
		// Leave no pending wake behind, so a later request can retry.
		live.pending = false
		live.rebuild = prev_rebuild
		live.close = prev_close
		live.fullscreen_requested = prev_fs_req
		live.fullscreen_target = prev_fs_target
		live.fullscreen_display = prev_fs_display
		live.tasks = prev_tasks
	}
	sync.mutex_unlock(&rebuild_registry_mutex)
	return posted ? .Posted : .Closed
}

// rebuild_consume_wake clears the pending wake as the host starts
// handling it, before the frame is built: a request that arrives
// during handling queues a fresh wake.
@(private)
rebuild_consume_wake :: proc(handle: Rebuild_Handle) -> (wake: Wake_Request) {
	sync.mutex_lock(&rebuild_registry_mutex)
	for &entry in rebuild_live[:rebuild_live_count] {
		if entry.id == handle.id {
			wake = {
				rebuild              = entry.rebuild,
				close                = entry.close,
				fullscreen_requested = entry.fullscreen_requested,
				fullscreen_target    = entry.fullscreen_target,
				fullscreen_display   = entry.fullscreen_display,
				tasks                = entry.tasks,
			}
			entry.pending = false
			entry.rebuild = false
			entry.fullscreen_requested = false
			entry.fullscreen_display = 0
			entry.tasks = false
		}
	}
	sync.mutex_unlock(&rebuild_registry_mutex)
	return
}

// rebuild_consume_pending clears the pending wake and reports whether
// request_close asked the window to close.
@(private)
rebuild_consume_pending :: proc(handle: Rebuild_Handle) -> (close: bool) {
	return rebuild_consume_wake(handle).close
}

// rebuild_has_pending_rebuild reports whether request_rebuild or completed
// background tasks have queued a wake that has not yet been consumed.
@(private = "package")
rebuild_has_pending_rebuild :: proc(handle: Rebuild_Handle) -> bool {
	if handle.event_type == 0 {
		return false
	}
	sync.mutex_lock(&rebuild_registry_mutex)
	has := false
	for entry in rebuild_live[:rebuild_live_count] {
		if entry.id == handle.id {
			has = entry.rebuild || entry.tasks
			break
		}
	}
	sync.mutex_unlock(&rebuild_registry_mutex)
	return has
}

// rebuild_consume_rebuild_only consumes a pending request_rebuild / tasks wake
// while preserving any pending close or fullscreen request for the main event loop.
@(private = "package")
rebuild_consume_rebuild_only :: proc(handle: Rebuild_Handle) -> (rebuild: bool, tasks: bool) {
	if handle.event_type == 0 {
		return false, false
	}
	sync.mutex_lock(&rebuild_registry_mutex)
	for &entry in rebuild_live[:rebuild_live_count] {
		if entry.id == handle.id {
			if entry.rebuild || entry.tasks {
				rebuild = entry.rebuild
				tasks = entry.tasks
				entry.rebuild = false
				entry.tasks = false
				if !entry.close && !entry.fullscreen_requested {
					entry.pending = false
				}
			}
			break
		}
	}
	sync.mutex_unlock(&rebuild_registry_mutex)
	return rebuild, tasks
}
