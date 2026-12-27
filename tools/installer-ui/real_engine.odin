package installer_ui

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "dagda:dagda/installer"
import "dagda:dagda/sdlhost"

// Real_Engine drives dagda/installer for a setup.exe payload (#427).
// The stub unpacks this window next to the app's SDL3 and FreeType and starts
// it with --payload <setup.exe>; install work runs on a worker thread.

// A locked file means the app is still open: give up quickly and show the
// "close the app, then retry" state instead of a 30 second spinner.
REAL_RETRY_TIMEOUT_MS :: u32(2_000)

Real_Options :: struct {
	payload:         string,
	install_dir:     string,
	log_path:        string,
	allow_downgrade: bool,
	wait_pid:        u32,
}

Real_Engine :: struct {
	mu:          sync.Mutex,
	opts:        Real_Options,
	log_path:    string, // owned; always set so a failure can point at it
	desc:        installer.Description,
	meta:        Metadata,
	state:       Install_State,
	bytes_done:  i64,
	bytes_total: i64,
	error_text:  string, // owned
	exe_path:    string, // owned, set when Done
	handle:      sdlhost.Rebuild_Handle,
	worker:      ^thread.Thread,
	icon_bytes:  []u8,
	exit_code:   int,
}

real_engine_init :: proc(re: ^Real_Engine, opts: Real_Options) {
	re^ = {}
	re.opts = opts
	re.exit_code = installer.EXIT_ERROR

	desc, derr := installer.describe_install(opts.payload, installer.Apply_Options{
		install_dir_override = opts.install_dir,
		allow_downgrade      = opts.allow_downgrade,
	})
	re.desc = desc

	if len(opts.log_path) > 0 {
		re.log_path = strings.clone(opts.log_path)
	} else {
		tmp := os.temp_directory(context.temp_allocator) or_else "."
		name := len(desc.name) > 0 ? desc.name : "Setup"
		re.log_path, _ = filepath.join({tmp, fmt.tprintf("%s setup.log", name)})
	}

	// The packager puts the app icon beside this window as icon.png.
	if exe, err := os.get_executable_path(context.temp_allocator); err == nil {
		icon_path, _ := filepath.join({filepath.dir(exe), "icon.png"}, context.temp_allocator)
		if data, rerr := os.read_entire_file(icon_path, context.allocator); rerr == nil {
			re.icon_bytes = data
		}
	}

	re.meta = Metadata{
		app_name          = len(desc.name) > 0 ? desc.name : "Setup",
		version           = desc.version,
		installed_version = desc.installed_version,
		publisher         = desc.publisher,
		machine_wide_copy = desc.machine_wide_copy,
	}
	if len(re.icon_bytes) > 0 {
		re.meta.icon = {format = .PNG, bytes = re.icon_bytes, scale = 1}
	}

	if derr != .None {
		re.state = .Failed
		re.error_text = fmt.aprintf("This installer is damaged or incomplete (%v).", derr)
		return
	}
	switch desc.mode {
	case .Install, .Uninstall:
		re.meta.mode = .Install
		re.state = .Ready
	case .Upgrade:
		re.meta.mode = .Upgrade
		re.state = .Ready
	case .Reinstall:
		re.meta.mode = .Reinstall
		re.state = .Ready
	case .Downgrade_Refused:
		re.meta.mode = .Already_Newer
		re.state = .Already_Newer
		re.exit_code = installer.EXIT_DOWNGRADE_REFUSED
	}
}

real_engine_destroy :: proc(re: ^Real_Engine) {
	real_engine_close(re)
	installer.description_destroy(&re.desc)
	delete(re.log_path)
	delete(re.error_text)
	delete(re.exe_path)
	delete(re.icon_bytes)
	re^ = {}
}

real_engine_interface :: proc(re: ^Real_Engine) -> Engine {
	return Engine{
		user_data          = re,
		metadata           = real_engine_metadata,
		snapshot           = real_engine_snapshot,
		set_rebuild_handle = real_engine_set_handle,
		install            = real_engine_install,
		retry              = real_engine_install,
		open_app           = real_engine_open_app,
		close              = real_engine_close,
	}
}

// real_engine_exit_code is the process exit code once the window closes:
// 0 after a successful install, otherwise the engine's code (1 if the
// window was closed before installing).
real_engine_exit_code :: proc(re: ^Real_Engine) -> int {
	sync.mutex_lock(&re.mu)
	defer sync.mutex_unlock(&re.mu)
	return re.exit_code
}

@(private = "file")
real_engine_metadata :: proc(user_data: rawptr) -> Metadata {
	return (^Real_Engine)(user_data).meta
}

@(private = "file")
real_engine_snapshot :: proc(user_data: rawptr, err_buf: []u8, log_buf: []u8) -> Snapshot {
	re := (^Real_Engine)(user_data)
	sync.mutex_lock(&re.mu)
	defer sync.mutex_unlock(&re.mu)
	s := Snapshot{
		state       = re.state,
		bytes_done  = re.bytes_done,
		bytes_total = re.bytes_total,
	}
	if re.state == .Failed {
		s.error_text = string(err_buf[:copy(err_buf, re.error_text)])
		s.log_path = string(log_buf[:copy(log_buf, re.log_path)])
	}
	return s
}

@(private = "file")
real_engine_set_handle :: proc(user_data: rawptr, handle: sdlhost.Rebuild_Handle) {
	re := (^Real_Engine)(user_data)
	sync.mutex_lock(&re.mu)
	re.handle = handle
	sync.mutex_unlock(&re.mu)
}

// Called on the worker thread for every chunk the engine writes.
@(private = "file")
real_progress :: proc(p: installer.Progress, user_data: rawptr) {
	re := (^Real_Engine)(user_data)
	sync.mutex_lock(&re.mu)
	switch p.state {
	case .Waiting_For_App:
		re.state = .Waiting_For_App
	case .Idle, .Ready, .Done, .Failed, .Already_Newer:
		// Final states come from the Result.
	case .Unpacking, .Installing, .Updating_Registry, .Creating_Shortcut, .Cleaning_Up, .Uninstalling, .Rolling_Back:
		re.state = .Installing
		if p.bytes_total > 0 {
			re.bytes_done = i64(p.bytes_done)
			re.bytes_total = i64(p.bytes_total)
		}
	}
	h := re.handle
	sync.mutex_unlock(&re.mu)
	_ = sdlhost.request_rebuild(h)
}

@(private = "file")
real_worker :: proc(data: rawptr) {
	re := (^Real_Engine)(data)
	res := installer.apply_install(re.opts.payload, installer.Apply_Options{
		install_dir_override = re.opts.install_dir,
		allow_downgrade      = re.opts.allow_downgrade,
		wait_pid             = re.opts.wait_pid,
		log_path             = re.log_path,
		retry_timeout_ms     = REAL_RETRY_TIMEOUT_MS,
		progress             = real_progress,
		progress_data        = re,
	})
	defer installer.result_destroy(&res)

	sync.mutex_lock(&re.mu)
	re.exit_code = res.exit_code
	switch {
	case res.ok:
		re.state = .Done
		re.bytes_done = re.bytes_total
		delete(re.exe_path)
		re.exe_path = strings.clone(res.exe_path)
	case res.exit_code == installer.EXIT_APP_RUNNING:
		re.state = .Waiting_For_App
	case res.state == .Already_Newer:
		re.state = .Already_Newer
	case:
		re.state = .Failed
		delete(re.error_text)
		re.error_text = strings.clone(res.error_message)
	}
	h := re.handle
	sync.mutex_unlock(&re.mu)
	_ = sdlhost.request_rebuild(h)
}

@(private = "file")
real_engine_install :: proc(user_data: rawptr) -> bool {
	re := (^Real_Engine)(user_data)
	sync.mutex_lock(&re.mu)
	can_start := re.state == .Ready || re.state == .Waiting_For_App || re.state == .Failed
	if can_start {
		re.state = .Installing
		re.bytes_done = 0
		re.bytes_total = 0
	}
	sync.mutex_unlock(&re.mu)
	if !can_start {
		return false
	}
	if re.worker != nil {
		thread.join(re.worker)
		thread.destroy(re.worker)
		re.worker = nil
	}
	re.worker = thread.create_and_start_with_data(re, real_worker)
	return true
}

@(private = "file")
real_engine_open_app :: proc(user_data: rawptr) -> bool {
	re := (^Real_Engine)(user_data)
	sync.mutex_lock(&re.mu)
	ok := re.state == .Done && len(re.exe_path) > 0
	exe := re.exe_path
	h := re.handle
	sync.mutex_unlock(&re.mu)
	if !ok {
		return false
	}
	// The process handle is not kept: the window closes right after.
	if _, err := os.process_start({command = {exe}, working_dir = filepath.dir(exe)}); err != nil {
		return false
	}
	_ = sdlhost.request_close(h)
	return true
}

@(private = "file")
real_engine_close :: proc(user_data: rawptr) {
	re := (^Real_Engine)(user_data)
	// apply_install is not cancellable once started: wait for it so the
	// install folder is never left half moved.
	if re.worker != nil {
		thread.join(re.worker)
		thread.destroy(re.worker)
		re.worker = nil
	}
}
