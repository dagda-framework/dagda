package installer_ui

import "core:sync"
import "core:thread"
import "core:time"
import "dagda:dagda/sdlhost"

Demo_State :: enum u8 {
	Ready,
	Upgrade,
	Reinstall,
	Unverified,
	Installing,
	Waiting,
	Done,
	Failed,
	Already_Newer,
	Machine_Wide,
}

DEMO_BYTES_TOTAL :: i64(48_600_000) // ~46.3 MB / 48.6 MB
DEMO_DEFAULT_STEP_MS :: 50
DEMO_STEPS :: 10

parse_demo_state :: proc(s: string) -> (Demo_State, bool) {
	switch s {
	case "ready":         return .Ready, true
	case "upgrade":       return .Upgrade, true
	case "reinstall":     return .Reinstall, true
	case "unverified":    return .Unverified, true
	case "installing":    return .Installing, true
	case "waiting":       return .Waiting, true
	case "done":          return .Done, true
	case "failed":        return .Failed, true
	case "already-newer": return .Already_Newer, true
	case "machine-wide":  return .Machine_Wide, true
	}
	return .Ready, false
}

Fake_Engine :: struct {
	mu:          sync.Mutex,
	meta:        Metadata,
	state:       Install_State,
	bytes_done:  i64,
	bytes_total: i64,
	error_text:  string,
	log_path:    string,
	handle:      sdlhost.Rebuild_Handle,
	worker:      ^thread.Thread,
	stop:        bool,
	step_ms:     int,
	opened:      bool,
	icon_pixels: []u8,
}

fake_engine_init :: proc(fe: ^Fake_Engine, demo: Demo_State, step_ms := DEMO_DEFAULT_STEP_MS) {
	fe^ = {}
	fe.step_ms = step_ms > 0 ? step_ms : DEMO_DEFAULT_STEP_MS
	fe.bytes_total = DEMO_BYTES_TOTAL
	fe.icon_pixels = make_demo_icon()
	fe.meta = Metadata{
		app_name  = "Acme Studio",
		version   = "1.3.0",
		publisher = "Acme Labs Inc.",
		mode      = .Install,
		icon      = {
			format = .RGBA,
			width  = DEMO_ICON_SIZE,
			height = DEMO_ICON_SIZE,
			scale  = 2,
			bytes  = fe.icon_pixels,
		},
	}

	switch demo {
	case .Ready:
		fe.state = .Ready
	case .Upgrade:
		fe.meta.mode = .Upgrade
		fe.meta.installed_version = "1.2.0"
		fe.state = .Ready
	case .Reinstall:
		fe.meta.mode = .Reinstall
		fe.meta.installed_version = "1.3.0"
		fe.state = .Ready
	case .Unverified:
		fe.meta.publisher = ""
		fe.state = .Ready
	case .Installing:
		fe.state = .Installing
		fe.bytes_done = DEMO_BYTES_TOTAL * 58 / 100
	case .Waiting:
		fe.state = .Waiting_For_App
	case .Done:
		fe.state = .Done
		fe.bytes_done = DEMO_BYTES_TOTAL
	case .Failed:
		fe.state = .Failed
		fe.error_text = "Could not write application files. Another process may be locking the destination folder."
		fe.log_path = "C:\\Users\\alex\\AppData\\Local\\Acme Studio\\install.log"
	case .Already_Newer:
		fe.meta.mode = .Already_Newer
		fe.meta.installed_version = "1.4.0"
		fe.state = .Already_Newer
	case .Machine_Wide:
		fe.meta.machine_wide_copy = true
		fe.state = .Ready
	}
}

fake_engine_destroy :: proc(fe: ^Fake_Engine) {
	fake_engine_close(fe)
	delete(fe.icon_pixels)
	fe.icon_pixels = nil
}

fake_engine_interface :: proc(fe: ^Fake_Engine) -> Engine {
	return Engine{
		user_data          = fe,
		metadata           = fake_engine_metadata,
		snapshot           = fake_engine_snapshot,
		set_rebuild_handle = fake_engine_set_handle,
		install            = fake_engine_start_install,
		retry              = fake_engine_retry,
		open_app           = fake_engine_open_app,
		close              = fake_engine_close,
	}
}

@(private = "file")
fake_engine_metadata :: proc(user_data: rawptr) -> Metadata {
	fe := (^Fake_Engine)(user_data)
	return fe.meta
}

@(private = "file")
copy_to_buf :: proc(dst: []u8, src: string) -> string {
	n := copy(dst, src)
	return string(dst[:n])
}

@(private = "file")
fake_engine_snapshot :: proc(user_data: rawptr, err_buf: []u8, log_buf: []u8) -> Snapshot {
	fe := (^Fake_Engine)(user_data)
	sync.mutex_lock(&fe.mu)
	defer sync.mutex_unlock(&fe.mu)
	return Snapshot{
		state       = fe.state,
		bytes_done  = fe.bytes_done,
		bytes_total = fe.bytes_total,
		error_text  = copy_to_buf(err_buf, fe.error_text),
		log_path    = copy_to_buf(log_buf, fe.log_path),
	}
}

@(private = "file")
fake_engine_set_handle :: proc(user_data: rawptr, handle: sdlhost.Rebuild_Handle) {
	fe := (^Fake_Engine)(user_data)
	sync.mutex_lock(&fe.mu)
	fe.handle = handle
	sync.mutex_unlock(&fe.mu)
}

@(private = "file")
fake_worker_proc :: proc(data: rawptr) {
	fe := (^Fake_Engine)(data)
	for step in 1 ..= DEMO_STEPS {
		time.sleep(time.Duration(fe.step_ms) * time.Millisecond)
		sync.mutex_lock(&fe.mu)
		if fe.stop {
			sync.mutex_unlock(&fe.mu)
			return
		}
		fe.bytes_done = fe.bytes_total * i64(step) / DEMO_STEPS
		if step == DEMO_STEPS {
			fe.state = .Done
		}
		h := fe.handle
		sync.mutex_unlock(&fe.mu)
		_ = sdlhost.request_rebuild(h)
	}
}

@(private = "file")
fake_engine_start_worker :: proc(fe: ^Fake_Engine) -> bool {
	if fe.worker != nil {
		thread.join(fe.worker)
		thread.destroy(fe.worker)
		fe.worker = nil
	}
	sync.mutex_lock(&fe.mu)
	fe.stop = false
	fe.state = .Installing
	fe.bytes_done = 0
	fe.error_text = ""
	sync.mutex_unlock(&fe.mu)
	fe.worker = thread.create_and_start_with_data(fe, fake_worker_proc)
	return true
}

@(private = "file")
fake_engine_start_install :: proc(user_data: rawptr) -> bool {
	fe := (^Fake_Engine)(user_data)
	sync.mutex_lock(&fe.mu)
	can_start := fe.state == .Ready
	sync.mutex_unlock(&fe.mu)
	if !can_start {
		return false
	}
	return fake_engine_start_worker(fe)
}

@(private = "file")
fake_engine_retry :: proc(user_data: rawptr) -> bool {
	fe := (^Fake_Engine)(user_data)
	sync.mutex_lock(&fe.mu)
	can_retry := fe.state == .Waiting_For_App || fe.state == .Failed
	sync.mutex_unlock(&fe.mu)
	if !can_retry {
		return false
	}
	return fake_engine_start_worker(fe)
}

@(private = "file")
fake_engine_open_app :: proc(user_data: rawptr) -> bool {
	fe := (^Fake_Engine)(user_data)
	sync.mutex_lock(&fe.mu)
	if fe.state != .Done {
		sync.mutex_unlock(&fe.mu)
		return false
	}
	fe.opened = true
	h := fe.handle
	sync.mutex_unlock(&fe.mu)
	_ = sdlhost.request_close(h)
	return true
}

@(private = "file")
fake_engine_close :: proc(user_data: rawptr) {
	fe := (^Fake_Engine)(user_data)
	sync.mutex_lock(&fe.mu)
	fe.stop = true
	w := fe.worker
	fe.worker = nil
	sync.mutex_unlock(&fe.mu)
	if w != nil {
		thread.join(w)
		thread.destroy(w)
	}
}
