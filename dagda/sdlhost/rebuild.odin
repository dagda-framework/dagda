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
	id:         u64,
	event_type: u32,
	closing:    bool,
	pending:    bool, // one wake is already queued for this window
	close:      bool, // request_close asked this window to close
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
	return rebuild_post(handle, false)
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
	return rebuild_post(handle, true)
}

@(private)
rebuild_post :: proc(handle: Rebuild_Handle, close: bool) -> Rebuild_Result {
	if handle.id == 0 || handle.event_type == 0 {
		return .Stale
	}
	sync.mutex_lock(&rebuild_registry_mutex)
	entry, found := rebuild_find(handle.id)
	if !found {
		sync.mutex_unlock(&rebuild_registry_mutex)
		return .Stale
	}
	if entry.closing || entry.event_type != handle.event_type {
		result := entry.closing ? Rebuild_Result.Closed : Rebuild_Result.Stale
		sync.mutex_unlock(&rebuild_registry_mutex)
		return result
	}
	if close {
		for &live in rebuild_live[:rebuild_live_count] {
			if live.id == handle.id {
				live.close = true
			}
		}
	}
	if entry.pending {
		// Covered by the wake already queued: still Posted,
		// and the host will present the latest published state
		// (or close, when a close was recorded above).
		sync.mutex_unlock(&rebuild_registry_mutex)
		return .Posted
	}
	// find the live entry and mark its wake pending before posting
	for &live in rebuild_live[:rebuild_live_count] {
		if live.id == handle.id {
			live.pending = true
		}
	}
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
		// Leave no pending wake or close behind, so a later
		// request can retry.
		for &live in rebuild_live[:rebuild_live_count] {
			if live.id == handle.id {
				live.pending = false
				if close {
					live.close = false
				}
			}
		}
	}
	sync.mutex_unlock(&rebuild_registry_mutex)
	return posted ? .Posted : .Closed
}

// rebuild_consume_pending clears the pending wake as the host
// starts handling it, before the frame is built: a request
// that arrives during that rebuild queues a fresh wake. It
// reports whether request_close asked the window to close.
@(private)
rebuild_consume_pending :: proc(handle: Rebuild_Handle) -> (close: bool) {
	sync.mutex_lock(&rebuild_registry_mutex)
	for &entry in rebuild_live[:rebuild_live_count] {
		if entry.id == handle.id {
			entry.pending = false
			close = entry.close
		}
	}
	sync.mutex_unlock(&rebuild_registry_mutex)
	return
}
