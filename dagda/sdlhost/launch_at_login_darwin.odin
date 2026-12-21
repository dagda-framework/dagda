#+build darwin
package sdlhost

import "base:intrinsics"
import "core:dynlib"
import "core:sync"
import NS "core:sys/darwin/Foundation"
import objc "core:sys/darwin/ObjectiveC"

// macOS SMAppService.mainAppService backend for launch_at_login (#432).
//
// Requires macOS 13+ and a bundled .app (darwin_has_app_bundle()). Unbundled
// dev binaries return .Unavailable / false cleanly without touching
// ServiceManagement.framework. SMAppService passes no custom launch arguments,
// so args is ignored on macOS; apps wanting a hidden login start should set
// Tray_Config.start_hidden whenever launch_at_login() == .On.

foreign import sm_objc "system:objc"

@(private = "file", default_calling_convention = "c")
foreign sm_objc {
	@(link_name = "objc_autoreleasePoolPush")
	darwin_sm_pool_push :: proc() -> rawptr ---
	@(link_name = "objc_autoreleasePoolPop")
	darwin_sm_pool_pop  :: proc(pool: rawptr) ---
}

@(private = "file")
SM_Obj :: ^NS.Object

@(private = "file")
sm_send :: intrinsics.objc_send

@(private = "file")
g_darwin_sm_mu: sync.Mutex
@(private = "file")
g_darwin_sm_loaded: bool
@(private = "file")
g_darwin_sm_lib: dynlib.Library

@(private = "file")
darwin_load_service_management :: proc() -> SM_Obj {
	sync.mutex_lock(&g_darwin_sm_mu)
	defer sync.mutex_unlock(&g_darwin_sm_mu)
	if !g_darwin_sm_loaded {
		lib, ok := dynlib.load_library("/System/Library/Frameworks/ServiceManagement.framework/ServiceManagement")
		if ok {
			g_darwin_sm_lib = lib
		}
		g_darwin_sm_loaded = true
	}
	return (SM_Obj)(objc.objc_lookUpClass("SMAppService"))
}

@(private = "file")
darwin_main_app_service :: proc() -> SM_Obj {
	if !darwin_has_app_bundle() {
		return nil
	}
	cls := darwin_load_service_management()
	if cls == nil {
		return nil
	}
	return sm_send(SM_Obj, cls, "mainAppService")
}

@(private = "package")
launch_at_login_platform :: proc(cfg: Launch_At_Login_Config) -> Launch_At_Login {
	_ = cfg
	pool := darwin_sm_pool_push()
	defer darwin_sm_pool_pop(pool)

	svc := darwin_main_app_service()
	if svc == nil {
		return .Unavailable
	}
	raw_status := sm_send(NS.Integer, svc, "status")
	return darwin_sm_status_to_launch_at_login(i64(raw_status))
}

@(private = "package")
set_launch_at_login_platform :: proc(cfg: Launch_At_Login_Config, enabled: bool, args: []string) -> bool {
	_ = cfg
	_ = args // SMAppService.mainAppService does not pass launch arguments.
	pool := darwin_sm_pool_push()
	defer darwin_sm_pool_pop(pool)

	svc := darwin_main_app_service()
	if svc == nil {
		return false
	}
	ns_err: SM_Obj = nil
	if enabled {
		if sm_send(bool, svc, "registerAndReturnError:", &ns_err) {
			return true
		}
		st := darwin_sm_status_to_launch_at_login(i64(sm_send(NS.Integer, svc, "status")))
		return st == .On || st == .Needs_Approval
	}
	if sm_send(bool, svc, "unregisterAndReturnError:", &ns_err) {
		return true
	}
	st := darwin_sm_status_to_launch_at_login(i64(sm_send(NS.Integer, svc, "status")))
	return st == .Off
}
