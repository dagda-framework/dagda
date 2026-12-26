package installer_ui

import "dagda:dagda/sdlhost"

// Install_Mode describes what the installer is about to do relative to any
// existing installation found on the machine.
Install_Mode :: enum u8 {
	Install,
	Upgrade,
	Reinstall,
	Already_Newer,
}

// Install_State is the lifecycle state rendered by the installer window.
Install_State :: enum u8 {
	Ready,
	Installing,
	Waiting_For_App,
	Done,
	Failed,
	Already_Newer,
}

Icon_Format :: enum u8 {
	None,
	RGBA,
	PNG,
	SVG,
}

// Icon holds the app icon bytes provided by the engine.
// For RGBA, width and height are pixel dimensions and scale is the density
// (e.g. 2 for a 192x192 asset displayed at 96x96 logical points).
Icon :: struct {
	format: Icon_Format,
	width:  int,
	height: int,
	scale:  f32,
	bytes:  []u8,
}

// Metadata is the static description of the application being installed.
// An empty publisher string means the installer signature is unverified;
// the UI renders the localized "Unverified publisher" label as a plain fact.
Metadata :: struct {
	app_name:          string,
	version:           string,
	installed_version: string,
	publisher:         string,
	mode:              Install_Mode,
	icon:              Icon,
	// A machine-wide copy installed by Inno Setup stays: changing it needs
	// administrator rights, so this installs a separate per-user copy (#428).
	machine_wide_copy: bool,
}

// Snapshot is a thread-safe point-in-time view of the engine's progress.
// error_text and log_path are slices into the caller-supplied scratch buffers.
Snapshot :: struct {
	state:       Install_State,
	bytes_done:  i64,
	bytes_total: i64,
	error_text:  string,
	log_path:    string,
}

// Engine is the narrow interface between the installer UI and the backend
// (either the fake demo engine here or dagda/installer once #426 lands).
//
// Threading contract:
//   - metadata, snapshot, set_rebuild_handle, install, retry, open_app, and
//     close are called on the host thread.
//   - The engine may run installation work on a background thread; whenever
//     its Snapshot changes it calls sdlhost.request_rebuild(handle).
Engine :: struct {
	user_data:          rawptr,
	metadata:           proc(user_data: rawptr) -> Metadata,
	snapshot:           proc(user_data: rawptr, err_buf: []u8, log_buf: []u8) -> Snapshot,
	set_rebuild_handle: proc(user_data: rawptr, handle: sdlhost.Rebuild_Handle),
	install:            proc(user_data: rawptr) -> bool,
	retry:              proc(user_data: rawptr) -> bool,
	open_app:           proc(user_data: rawptr) -> bool,
	close:              proc(user_data: rawptr),
}
