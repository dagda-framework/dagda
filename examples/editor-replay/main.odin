// Editor replay: one heading and two paragraphs, loaded from a fixture document.
//
// A writer composes in the writer paragraph (injected SDL preedit under
// --control-stdin), a simulated remote collaborator inserts a paragraph above
// it from a worker thread during the writer's first preedit, and a separate
// driver process previews, commits, and selectively undoes a heading rename.
//
// Undo is owned by this app and is per field: keyboard undo in a field and the
// driver's "undo" edit on the heading each pop only that field's history, so
// they never revert another participant's edit.
//
// With --trace-log <path>, every app callback appends one JSON line (sequence,
// callback kind, origin, target id/role, revision, history depth, thread) so a
// replay can check callback order. Document text is never logged; each record
// carries the byte length and FNV-1a 64 digest of the field instead. Text is
// added only when --diagnostic-text is also given.
package main

import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "dagda:dagda"
import "dagda:dagda/driver"
import "dagda:dagda/sdlhost"
import sdl "vendor:sdl3"

// The document contract: three fields with fixed ids and roles. The fixture
// supplies their text; the ids and roles must match these constants.
CONTRACT :: "dagda.editor-replay/v1"
HEADING :: dagda.Object_Id(1)
COLLAB :: dagda.Object_Id(2)
WRITER :: dagda.Object_Id(3)
CARET_COLOR :: sdl.Color{255, 176, 32, 255}
STATUS :: dagda.Object_Id(4)
FIELD_COUNT :: 3

ROLES := [FIELD_COUNT]string{"heading", "paragraph.collaborator", "paragraph.writer"}

Field :: struct {
	text:     string,
	history:  [dynamic]string,
	revision: dagda.Revision,
}

State :: struct {
	fields:          [FIELD_COUNT]Field,
	elements:        [FIELD_COUNT + 1]dagda.Canvas_Element,
	status:          [200]u8,
	handle:          sdlhost.Rebuild_Handle,
	worker:          ^thread.Thread,
	mu:              sync.Mutex, // guards inserted and the trace log
	inserted:        bool,
	starts, ends:    int,
	composing:       dagda.Object_Id, // 0 when no composition is active
	log_path:        string,
	log_buf:         [dynamic]u8,
	log_seq:         int,
	diagnostic_text: bool,
	main_thread:     int,
}

field_of :: proc(s: ^State, id: dagda.Object_Id) -> ^Field {
	if id < HEADING || id > WRITER { return nil }
	return &s.fields[int(id) - 1]
}

role_of :: proc(id: dagda.Object_Id) -> string {
	if id < HEADING || id > WRITER { return "" }
	return ROLES[int(id) - 1]
}

// trace appends one JSON object to the callback log. Caller supplies the
// fields after "seq"; this adds seq, thread, and the target field's state.
trace :: proc(s: ^State, kind, origin: string, id: dagda.Object_Id, extra := "") {
	if len(s.log_path) == 0 { return }
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	s.log_seq += 1
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "{{\"seq\":%d,\"kind\":%q,\"origin\":%q,\"id\":%d,\"role\":%q", s.log_seq, kind, origin, u64(id), role_of(id))
	fmt.sbprintf(&b, ",\"main_thread\":%v", sync.current_thread_id() == s.main_thread)
	if f := field_of(s, id); f != nil {
		fmt.sbprintf(&b, ",\"revision\":%d,\"history\":%d,\"text_len\":%d,\"text_fnv\":\"%016x\"",
			u64(f.revision), len(f.history), len(f.text), hash.fnv64a(transmute([]byte)f.text))
		if s.diagnostic_text {
			strings.write_string(&b, ",\"text\":")
			driver.write_json_string(&b, f.text)
		}
	}
	if len(extra) > 0 {
		strings.write_byte(&b, ',')
		strings.write_string(&b, extra)
	}
	strings.write_string(&b, "}\n")
	append(&s.log_buf, strings.to_string(b))
	_ = os.write_entire_file(s.log_path, s.log_buf[:])
}

publish_insert :: proc(data: rawptr) {
	s := (^State)(data)
	sync.mutex_lock(&s.mu)
	s.inserted = true
	sync.mutex_unlock(&s.mu)
	trace(s, "collaborator_insert", "collaborator.worker", COLLAB, fmt.tprintf("\"before\":%d", u64(WRITER)))
	_ = sdlhost.request_rebuild(s.handle)
}

composition :: proc(data: rawptr, id: dagda.Object_Id, active: bool) {
	s := (^State)(data)
	if active {
		s.starts += 1
		s.composing = id
	} else {
		s.ends += 1
		s.composing = 0
	}
	trace(s, active ? "composition_start" : "composition_end", "local.text-input", id)
	// The collaborator's paragraph arrives during the writer's first preedit.
	if active && id == WRITER && s.worker == nil {
		s.worker = thread.create_and_start_with_data(s, publish_insert)
	}
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^State)(data)
	sync.mutex_lock(&s.mu)
	inserted := s.inserted
	sync.mutex_unlock(&s.mu)
	order := [?]dagda.Object_Id{HEADING, COLLAB, WRITER}
	count := 0
	for id in order {
		if id == COLLAB && !inserted { continue }
		f := field_of(s, id)
		s.elements[count] = {
			info = {id = id, role = role_of(id)}, kind = .Label, text = f.text,
			bounds = {40, 16 + 84 * f32(count), 560, 72},
		}
		count += 1
	}
	status := fmt.bprintf(s.status[:],
		"starts=%d ends=%d composing=%d collab_rev=%d\nheading_rev=%d heading_hist=%d writer_rev=%d writer_hist=%d",
		s.starts, s.ends, u64(s.composing), u64(s.fields[1].revision),
		u64(s.fields[0].revision), len(s.fields[0].history),
		u64(s.fields[2].revision), len(s.fields[2].history))
	s.elements[count] = {info = {id = STATUS, role = "status"}, kind = .Label, text = status, bounds = {40, 300, 560, 84}}
	return {size = {640, 400}, elements = s.elements[:count + 1]}
}

apply_text :: proc(s: ^State, id: dagda.Object_Id, value: string) -> bool {
	f := field_of(s, id)
	if f == nil { return false }
	if (id == HEADING && !dagda.valid_single_line(value)) || !dagda.valid_multiline(value) { return false }
	if f.text == value { return false }
	cloned, err := strings.clone(value)
	if err != nil || len(cloned) != len(value) {
		delete(cloned)
		return false
	}
	depth := len(f.history)
	_, push_err := append(&f.history, f.text)
	if push_err != nil || len(f.history) != depth + 1 {
		delete(cloned)
		return false
	}
	f.text = cloned
	f.revision += 1
	return true
}

// undo_field pops only this field's history: the app's selective undo.
undo_field :: proc(s: ^State, id: dagda.Object_Id) -> bool {
	f := field_of(s, id)
	if f == nil || len(f.history) == 0 { return false }
	delete(f.text)
	f.text = pop(&f.history)
	f.revision += 1
	return true
}

commit :: proc(data: rawptr, id: dagda.Object_Id, value: string) -> bool {
	s := (^State)(data)
	ok := apply_text(s, id, value)
	trace(s, "text_commit", "local.text-input", id, fmt.tprintf("\"accepted\":%v", ok))
	return ok
}

undo :: proc(data: rawptr, id: dagda.Object_Id) -> bool {
	s := (^State)(data)
	ok := undo_field(s, id)
	trace(s, "text_undo", "local.undo-key", id, fmt.tprintf("\"accepted\":%v", ok))
	return ok
}

revision :: proc(data: rawptr, id: dagda.Object_Id) -> (dagda.Revision, bool) {
	if id != HEADING { return 0, false }
	return ((^State)(data)).fields[0].revision, true
}

check_edit :: proc(s: ^State, target: dagda.Action_Target, edit: string, arg: dagda.Edit_Argument) -> dagda.Edit_Result {
	f := field_of(s, target.id)
	if target.id != HEADING || f == nil { return .Unknown_Object }
	if target.base_revision != f.revision { return .Stale_Revision }
	switch edit {
	case "rename":
		if arg.kind != .Text || !dagda.valid_single_line(arg.text) || f.text == arg.text { return .Not_Handled }
	case "undo":
		if arg.kind != .None || len(f.history) == 0 { return .Not_Handled }
	case:
		return .Not_Handled
	}
	return .Applied
}

validate :: proc(data: rawptr, target: dagda.Action_Target, edit: string, arg: dagda.Edit_Argument) -> dagda.Edit_Result {
	s := (^State)(data)
	res := check_edit(s, target, edit, arg)
	trace(s, "driver_validate", "driver", target.id,
		fmt.tprintf("\"edit\":%q,\"base_revision\":%d,\"result\":\"%v\"", edit, u64(target.base_revision), res))
	return res
}

handle :: proc(data: rawptr, target: dagda.Action_Target, edit: string, arg: dagda.Edit_Argument) -> dagda.Edit_Result {
	s := (^State)(data)
	res := check_edit(s, target, edit, arg)
	if res == .Applied && s.composing == target.id { res = .Busy_Composing }
	if res == .Applied {
		applied := edit == "undo" ? undo_field(s, target.id) : apply_text(s, target.id, arg.text)
		if !applied { res = .Not_Handled }
	}
	trace(s, "driver_commit", "driver", target.id,
		fmt.tprintf("\"edit\":%q,\"base_revision\":%d,\"result\":\"%v\"", edit, u64(target.base_revision), res))
	return res
}

json_text :: proc(obj: json.Object, key: string) -> (string, bool) {
	v, ok := obj[key].(json.Object)
	if !ok { return "", false }
	text, is_text := v["text"].(json.String)
	return text, is_text
}

// load_fixture reads the document fixture and checks it against the contract.
load_fixture :: proc(s: ^State, path: string) -> bool {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintf("cannot read fixture %s\n", path)
		return false
	}
	defer delete(data)
	value, perr := json.parse(data, parse_integers = true)
	if perr != nil {
		fmt.eprintf("fixture %s is not valid JSON\n", path)
		return false
	}
	defer json.destroy_value(value)
	obj, is_obj := value.(json.Object)
	contract, _ := obj["contract"].(json.String)
	if !is_obj || contract != CONTRACT {
		fmt.eprintf("fixture %s does not declare contract %s\n", path, CONTRACT)
		return false
	}
	keys := [FIELD_COUNT]string{"heading", "collaborator_insert", "writer"}
	for key, i in keys {
		entry, has := obj[key].(json.Object)
		id, _ := entry["id"].(json.Integer)
		role, _ := entry["role"].(json.String)
		text, has_text := json_text(obj, key)
		if !has || !has_text || dagda.Object_Id(id) != dagda.Object_Id(i + 1) || role != ROLES[i] {
			fmt.eprintf("fixture %s: %s must have id %d, role %s, and text\n", path, key, i + 1, ROLES[i])
			return false
		}
		if (i == 0 && !dagda.valid_single_line(text)) || !dagda.valid_multiline(text) {
			fmt.eprintf("fixture %s: %s text is not valid for its field\n", path, key)
			return false
		}
		s.fields[i].text = strings.clone(text)
	}
	return true
}

usage :: proc() {
	fmt.eprintln("usage: editor-replay --fixture <document.json> [--trace-log <path>] [--diagnostic-text] [--size WxH] [--socket <path>] [--control-stdin]")
}

main :: proc() {
	s: State
	s.main_thread = sync.current_thread_id()
	fixture := ""
	host_args := make([dynamic]string, 0, len(os.args))
	defer delete(host_args)
	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		switch args[i] {
		case "--fixture", "--trace-log":
			if i + 1 >= len(args) {
				usage()
				os.exit(2)
			}
			if args[i] == "--fixture" { fixture = args[i + 1] } else { s.log_path = args[i + 1] }
			i += 1
		case "--diagnostic-text":
			s.diagnostic_text = true
		case:
			append(&host_args, args[i])
		}
	}
	opts, ok := sdlhost.parse_cli_args(host_args[:])
	if !ok || len(fixture) == 0 {
		usage()
		os.exit(2)
	}
	if !load_fixture(&s, fixture) { os.exit(2) }
	trace(&s, "ready", "app", HEADING, fmt.tprintf("\"contract\":%q,\"diagnostic_text\":%v", CONTRACT, s.diagnostic_text))

	ids := [?]dagda.Object_Id{HEADING, COLLAB, WRITER}
	edits := [?]dagda.Advertised_Edit{
		{object_id = HEADING, edit = "rename", argument = .Text},
		{object_id = HEADING, edit = "undo", argument = .None},
	}
	code := sdlhost.run({
		title = "Editor replay", width = 640, height = 400, user_data = &s,
		canvas = canvas, rebuild_handle = &s.handle, on_composition = composition,
		editable_text_targets = ids[:], multiline_text_targets = ids[1:],
		text_edit = {enabled = true, on_commit = commit, on_undo = undo},
		// A caret color no glyph uses, so the replay can find it in a screenshot.
		editing_colors = {caret = CARET_COLOR},
		edits = driver.Edit_Source{edits = edits[:], handler = handle, validate = validate, user_data = &s, revision_of = revision},
	}, opts)
	if s.worker != nil {
		thread.join(s.worker)
		thread.destroy(s.worker)
	}
	for &field in s.fields {
		delete(field.text)
		for previous in field.history { delete(previous) }
		delete(field.history)
	}
	delete(s.log_buf)
	if code != 0 { os.exit(code) }
}
