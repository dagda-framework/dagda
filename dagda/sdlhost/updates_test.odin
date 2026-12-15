#+test
package sdlhost

import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "dagda:dagda/driver"
import "dagda:dagda/update"
import sdl "vendor:sdl3"

@(private = "file")
offline_fetch :: proc(data: rawptr, req: update.Fetch_Request) -> (update.Fetch_Result, string) {
	return .Failed, "offline"
}

@(private = "file")
Update_Seen :: struct {
	calls:      int,
	last:       update.State,
	thread_id:  u64,
}

@(private = "file")
update_seen :: proc(user_data: rawptr, s: update.Status) {
	seen := (^Update_Seen)(user_data)
	seen.calls += 1
	seen.last = s.state
	seen.thread_id = u64(sdl.GetCurrentThreadID())
}

@(test)
test_update_ops_report_state_and_wake_the_host :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO}), "SDL_Init(VIDEO)") {
		return
	}
	defer sdl.Quit()

	h: Host
	srv: driver.Server
	testing.expect_value(t, updates_register_ops(&srv, &h), driver.Host_Op_Error.None)
	frame := host_driver_frame(&h)^

	// No updater: both ops say so.
	r0, _ := driver.server_dispatch_line(&srv, frame, nil, nil, {}, false, `{"op":"update"}`)
	defer delete(r0)
	testing.expect(t, strings.contains(r0, `"error":"Update_Unavailable"`), r0)

	seen: Update_Seen
	u: update.Updater
	update.init(&u, {
		manifest_url    = "https://example.com/u.json",
		public_key      = "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a",
		app_id          = "dev.dagda.Test",
		current_version = "1.0.0",
		platform        = update.PLATFORM_LINUX_X86_64,
		fetch           = offline_fetch,
		on_change       = update_seen,
		user_data       = &seen,
	})
	defer update.destroy(&u)
	h.app.updater = &u
	handle, registered := rebuild_register()
	testing.expect(t, registered)
	h.rebuild = handle
	defer {
		rebuild_mark_closing(handle)
		rebuild_unregister(handle)
	}
	host_updates_attach(&h)

	r1, applied1 := driver.server_dispatch_line(&srv, frame, nil, nil, {}, false, `{"op":"update"}`)
	defer delete(r1)
	testing.expect(t, strings.contains(r1, `"update":{"state":"idle","error":null,"detail":"","current_version":"1.0.0","version":"","notes":"","downloaded":0,"total":0,"revision":0,"busy":false}`), r1)
	testing.expect(t, !applied1)

	r2, _ := driver.server_dispatch_line(&srv, frame, nil, nil, {}, false, `{"op":"update-action","action":"frobnicate"}`)
	defer delete(r2)
	testing.expect(t, strings.contains(r2, `"error":"Invalid_Action"`), r2)
	r3, _ := driver.server_dispatch_line(&srv, frame, nil, nil, {}, false, `{"op":"update-action","action":"download"}`)
	defer delete(r3)
	testing.expect(t, strings.contains(r3, `"started":false`), r3)

	r4, _ := driver.server_dispatch_line(&srv, frame, nil, nil, {}, false, `{"op":"update-action","action":"check"}`)
	defer delete(r4)
	testing.expect(t, strings.contains(r4, `"started":true`), r4)
	start := time.tick_now()
	for update.busy(&u) && time.tick_since(start) < 10 * time.Second {
		time.sleep(5 * time.Millisecond)
	}

	// The worker woke this window through its rebuild handle.
	woke := false
	ev: sdl.Event
	for sdl.PollEvent(&ev) {
		if u32(ev.type) == handle.event_type && ev.user.data1 == rawptr(uintptr(handle.id)) {
			if rebuild_consume_wake(handle).rebuild {
				woke = true
			}
		}
	}
	testing.expect(t, woke, "the worker's state change wakes the host")
	testing.expect_value(t, seen.calls, 0)
	host_updates_pump(&h)
	testing.expect_value(t, seen.calls, 1)
	testing.expect_value(t, seen.last, update.State.Failed)
	testing.expect_value(t, seen.thread_id, u64(sdl.GetCurrentThreadID()))
	host_updates_pump(&h)
	testing.expect_value(t, seen.calls, 1)

	r5, _ := driver.server_dispatch_line(&srv, frame, nil, nil, {}, false, `{"op":"update"}`)
	defer delete(r5)
	testing.expect(t, strings.contains(r5, `"state":"failed","error":"network","detail":"offline"`), r5)

	// After the window detaches, the ops refuse again and nothing wakes it.
	host_updates_detach(&h)
	r6, _ := driver.server_dispatch_line(&srv, frame, nil, nil, {}, false, `{"op":"update-action","action":"check"}`)
	defer delete(r6)
	testing.expect(t, strings.contains(r6, `"error":"Update_Unavailable"`), r6)
}
