package main

import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

// Credential store example (#351).
//
// Demonstrates storing, retrieving, rotating and deleting a session token in
// the OS credential store from a background worker thread, publishing only
// non-secret status updates back to the host via sdlhost.request_rebuild.
// Secrets never enter UI elements, logs, traces or driver responses.

ID_TITLE  :: dagda.Object_Id(1)
ID_TARGET :: dagda.Object_Id(2)
ID_STATUS :: dagda.Object_Id(3)
ID_SAVE   :: dagda.Object_Id(4)
ID_LOAD   :: dagda.Object_Id(5)
ID_ROTATE :: dagda.Object_Id(6)
ID_DELETE :: dagda.Object_Id(7)

Cred_Op :: enum {
	None,
	Save,
	Load,
	Rotate,
	Delete,
}

State :: struct {
	mu:            sync.Mutex,
	cond:          sync.Cond,
	stop:          bool,
	pending_op:    Cred_Op,
	handle:        sdlhost.Rebuild_Handle,
	worker:        ^thread.Thread,

	// Configuration (read-only after startup).
	service:       string,
	account:       string,
	initial_token: string,
	rotated_token: string,

	// Non-secret status published by the worker under mu.
	status_text:   [128]u8,
	status_len:    int,
	seq:           int,
	logged_seq:    int,

	// Host-thread borrowed view storage.
	target_buf:    [160]u8,
	target_len:    int,
	view_status:   [160]u8,
	view_stat_len: int,
	elements:      [7]dagda.Element,
}

env_or :: proc(name: string, fallback: string) -> string {
	if v, ok := os.lookup_env(name, context.allocator); ok {
		if len(v) > 0 {
			return v
		}
		delete(v)
	}
	cloned, _ := strings.clone(fallback)
	return cloned
}

set_status_locked :: proc(s: ^State, msg: string) {
	n := copy(s.status_text[:], msg)
	s.status_len = n
	s.seq += 1
}

error_to_status :: proc(err: sdlhost.Credential_Error) -> string {
	#partial switch err {
	case .Not_Found:
		return "not found"
	case .Unavailable:
		return "unavailable"
	case .Locked:
		return "locked"
	case .Access_Denied:
		return "access denied"
	case .Unsupported:
		return "unsupported"
	}
	return sdlhost.credential_error_string(err)
}

worker_main :: proc(data: rawptr) {
	s := (^State)(data)
	for {
		sync.mutex_lock(&s.mu)
		for !s.stop && s.pending_op == .None {
			sync.cond_wait(&s.cond, &s.mu)
		}
		if s.stop {
			sync.mutex_unlock(&s.mu)
			return
		}
		op := s.pending_op
		s.pending_op = .None
		handle := s.handle
		sync.mutex_unlock(&s.mu)

		status: string
		switch op {
		case .None:
			continue
		case .Save:
			err := sdlhost.credential_set(s.service, s.account, s.initial_token)
			status = err == .None ? "saved" : error_to_status(err)
		case .Rotate:
			err := sdlhost.credential_set(s.service, s.account, s.rotated_token)
			status = err == .None ? "rotated" : error_to_status(err)
		case .Load:
			secret, err := sdlhost.credential_get(s.service, s.account)
			defer sdlhost.credential_secret_destroy(&secret)
			if err != .None {
				status = error_to_status(err)
			} else if secret == s.initial_token {
				status = "loaded (initial)"
			} else if secret == s.rotated_token {
				status = "loaded (rotated)"
			} else {
				status = "loaded (other)"
			}
		case .Delete:
			err := sdlhost.credential_delete(s.service, s.account)
			status = err == .None ? "deleted" : error_to_status(err)
		}

		sync.mutex_lock(&s.mu)
		set_status_locked(s, status)
		sync.mutex_unlock(&s.mu)
		_ = sdlhost.request_rebuild(handle)
	}
}

app_ready :: proc(user_data: rawptr, handle: sdlhost.Rebuild_Handle) {
	s := (^State)(user_data)
	sync.mutex_lock(&s.mu)
	s.handle = handle
	sync.mutex_unlock(&s.mu)
	s.worker = thread.create_and_start_with_data(s, worker_main)
}

app_view :: proc(user_data: rawptr) -> dagda.View {
	s := (^State)(user_data)
	sync.mutex_lock(&s.mu)
	raw_status := string(s.status_text[:s.status_len])
	stat := fmt.bprintf(s.view_status[:], "Status: %s", raw_status)
	s.view_stat_len = len(stat)
	cur_seq := s.seq
	sync.mutex_unlock(&s.mu)

	if cur_seq != s.logged_seq {
		s.logged_seq = cur_seq
		log.infof("credentials: %s", string(s.view_status[:s.view_stat_len]))
	}

	tgt := fmt.bprintf(s.target_buf[:], "%s / %s", s.service, s.account)
	s.target_len = len(tgt)

	s.elements = {
		{info = {id = ID_TITLE, role = "credentials.title"}, kind = .Label, text = "Credential Store"},
		{info = {id = ID_TARGET, role = "credentials.target"}, kind = .Label, text = string(s.target_buf[:s.target_len])},
		{info = {id = ID_STATUS, role = "credentials.status"}, kind = .Label, text = string(s.view_status[:s.view_stat_len])},
		{info = {id = ID_SAVE, role = "credentials.save"}, kind = .Button, text = "Save Token"},
		{info = {id = ID_LOAD, role = "credentials.load"}, kind = .Button, text = "Load Token"},
		{info = {id = ID_ROTATE, role = "credentials.rotate"}, kind = .Button, text = "Rotate Token"},
		{info = {id = ID_DELETE, role = "credentials.delete"}, kind = .Button, text = "Delete Token"},
	}
	return {elements = s.elements[:]}
}

app_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate {
		return false
	}
	s := (^State)(user_data)
	op: Cred_Op
	switch id {
	case ID_SAVE:   op = .Save
	case ID_LOAD:   op = .Load
	case ID_ROTATE: op = .Rotate
	case ID_DELETE: op = .Delete
	case:           return false
	}

	sync.mutex_lock(&s.mu)
	s.pending_op = op
	set_status_locked(s, "working...")
	sync.cond_signal(&s.cond)
	sync.mutex_unlock(&s.mu)
	return true
}

main :: proc() {
	state: State
	state.service = env_or("DAGDA_CRED_SERVICE", "dev.dagda.example.credentials")
	state.account = env_or("DAGDA_CRED_ACCOUNT", "session")
	state.initial_token = env_or("DAGDA_CRED_TOKEN", "example-session-token-v1")
	state.rotated_token = env_or("DAGDA_CRED_ROTATED_TOKEN", "example-session-token-v2")
	set_status_locked(&state, "ready")
	defer {
		delete(state.service)
		delete(state.account)
		sdlhost.credential_secret_destroy(&state.initial_token)
		sdlhost.credential_secret_destroy(&state.rotated_token)
	}

	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: credentials [--socket <socket-path>] [--control-stdin] [--snap <png>] [--tree <json>]")
		os.exit(2)
	}

	handle_storage: sdlhost.Rebuild_Handle
	app := sdlhost.App{
		title          = "Dagda — Credential Store",
		width          = 560,
		height         = 368,
		user_data      = &state,
		view           = app_view,
		handle         = app_handle,
		rebuild_handle = &handle_storage,
		on_ready       = app_ready,
	}
	code := sdlhost.run(app, opts)

	sync.mutex_lock(&state.mu)
	state.stop = true
	sync.cond_signal(&state.cond)
	sync.mutex_unlock(&state.mu)
	if state.worker != nil {
		thread.join(state.worker)
		thread.destroy(state.worker)
	}
	if code != 0 {
		os.exit(code)
	}
}
