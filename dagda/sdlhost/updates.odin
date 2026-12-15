package sdlhost

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/driver"
import "dagda:dagda/update"

// App updates (#353, docs/updates.md). App.updater is an app-owned
// update.Updater. While run is live the host:
//
//   - installs a waker, so the updater's worker thread wakes this window
//     through its rebuild handle (the same path as request_rebuild);
//   - on that wake, calls update.pump on the host thread, which delivers the
//     change to Config.on_change, then rebuilds the frame;
//   - closes the window once an install-and-relaunch reaches Relaunching, so
//     the helper can start the new version;
//   - answers two driver ops:
//       {"op":"update"}                          (.Read)   the status
//       {"op":"update-action","action":"check"}  (.Mutate) start an action:
//         check, download, install, install-relaunch or cancel
//
// Apps without an updater pay one nil check per rebuild wake.

// The waker data packs the window's rebuild handle by value (never a
// pointer to the Host, which a late wake could outlive): SDL user event
// types are 0x8000-0xFFFF, so the type fits in the low 16 bits.
@(private = "file")
updates_waker_data :: proc(handle: Rebuild_Handle) -> rawptr {
	return rawptr(uintptr(handle.id << 16 | u64(handle.event_type & 0xFFFF)))
}

@(private = "file")
updates_wake :: proc(data: rawptr) {
	packed := u64(uintptr(data))
	_ = request_rebuild({id = packed >> 16, event_type = u32(packed & 0xFFFF)})
}

// host_updates_attach points App.updater's waker at this window.
@(private = "package")
host_updates_attach :: proc(h: ^Host) {
	if u := h.app.updater; u != nil && h.rebuild.id != 0 {
		update.set_waker(u, updates_wake, updates_waker_data(h.rebuild))
	}
}

// host_updates_detach removes the waker when this window's run ends, unless
// another window has taken the updater since.
@(private = "package")
host_updates_detach :: proc(h: ^Host) {
	if u := h.app.updater; u != nil && update.waker_data_of(u) == updates_waker_data(h.rebuild) {
		update.set_waker(u, nil, nil)
	}
}

@(private = "file")
host_updates_attached :: proc(h: ^Host) -> bool {
	u := h.app.updater
	return u != nil && h.rebuild.id != 0 && update.waker_data_of(u) == updates_waker_data(h.rebuild)
}

// host_updates_pump runs on a rebuild wake: it delivers an updater change
// to Config.on_change (host thread) and, once an install-and-relaunch is
// done, asks the window to close.
@(private = "package")
host_updates_pump :: proc(h: ^Host) {
	if h.app.updater == nil || !host_updates_attached(h) {
		return
	}
	if update.pump(h.app.updater) && update.status(h.app.updater).state == .Relaunching {
		_ = request_close(h.rebuild)
	}
}

@(private = "package")
updates_register_ops :: proc(srv: ^driver.Server, h: ^Host) -> driver.Host_Op_Error {
	if err := driver.server_register_op(srv, {name = "update", access = .Read, ctx = h, handle = updates_driver_op}); err != .None {
		return err
	}
	return driver.server_register_op(srv, {name = "update-action", access = .Mutate, ctx = h, handle = updates_driver_op})
}

@(private = "file")
updates_driver_op :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (string, bool) {
	h := (^Host)(ctx)
	if h == nil || !host_updates_attached(h) {
		return driver.reply_error("Update_Unavailable"), false
	}
	u := h.app.updater
	if req.op == "update" {
		b := strings.builder_make()
		strings.write_string(&b, `{"ok":true,"update":`)
		write_update_status(&b, update.status(u), update.busy(u))
		strings.write_byte(&b, '}')
		return strings.to_string(b), false
	}
	action, has_action := req.obj["action"].(json.String)
	if !has_action {
		return driver.reply_error("Invalid_Action"), false
	}
	started := false
	switch action {
	case "check":
		started = update.check(u)
	case "download":
		started = update.download(u)
	case "install":
		started = update.install(u, false)
	case "install-relaunch":
		started = update.install(u, true)
	case "cancel":
		started = update.busy(u)
		update.cancel(u)
	case:
		return driver.reply_error("Invalid_Action"), false
	}
	b := strings.builder_make()
	fmt.sbprintf(&b, `{{"ok":true,"started":%v,"update":`, started)
	write_update_status(&b, update.status(u), update.busy(u))
	strings.write_byte(&b, '}')
	return strings.to_string(b), false
}

// write_update_status writes a Status as the "update" op's JSON object.
@(private = "package")
write_update_status :: proc(b: ^strings.Builder, s: update.Status, busy: bool) {
	strings.write_string(b, `{"state":`)
	driver.write_json_string(b, update.state_name(s.state))
	strings.write_string(b, `,"error":`)
	if s.error == .None {
		strings.write_string(b, "null")
	} else {
		driver.write_json_string(b, update.error_name(s.error))
	}
	strings.write_string(b, `,"detail":`)
	driver.write_json_string(b, s.detail)
	strings.write_string(b, `,"current_version":`)
	driver.write_json_string(b, s.current_version)
	strings.write_string(b, `,"version":`)
	driver.write_json_string(b, s.version)
	strings.write_string(b, `,"notes":`)
	driver.write_json_string(b, s.notes)
	fmt.sbprintf(b, `,"downloaded":%d,"total":%d,"revision":%d,"busy":%v}}`, s.downloaded, s.total, s.revision, busy)
}
