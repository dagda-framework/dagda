package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "dagda:dagda"
import "dagda:dagda/driver"
import "dagda:dagda/sdlhost"

HEADING :: dagda.Object_Id(1)
FIRST :: dagda.Object_Id(2)
WRITER :: dagda.Object_Id(3)
INSERTED :: dagda.Object_Id(4)
STATUS :: dagda.Object_Id(5)
NOTE :: dagda.Object_Id(6)

// Built with -define:VERIFY_CLIPPED_LABEL=true, the window also shows a note
// whose text is too long for its box, clipped at its edge: the label that
// `dagda verify` must report (#165, docs/verify.md). A normal build has none.
VERIFY_CLIPPED_LABEL :: #config(VERIFY_CLIPPED_LABEL, false)

// Seeded-scheduling test mode (#181): with -define:SEEDED_COLLABORATION=true
// the remote insertion worker is released by a driven-clock host timer
// instead of immediately on composition, so a test scheduler controls
// exactly when the worker runs and can barrier on its host delivery.
// Default builds keep the immediate worker-thread behaviour unchanged.
SEEDED_COLLABORATION :: #config(SEEDED_COLLABORATION, false)
SEEDED_INSERT_DELAY_MS :: u64(150)

// Development source capture (#168): with -define:DAGDA_SOURCE_LOCATIONS=true
// (which `dagda verify` sets in its own build) every element records the line
// that declares it, so verify's report and the in-window inspector (#184,
// -define:DAGDA_INSPECTOR=true) say where it comes from. One entry per element
// slot; release storage is zero-sized.
DEV_SOURCES :: #config(DAGDA_SOURCE_LOCATIONS, false)
when DEV_SOURCES {
	Sources_Table :: [6]dagda.Source_Location_Entry
} else {
	Sources_Table :: struct {}
}

Field :: struct {
	text: string,
	history: [dynamic]string,
	revision: dagda.Revision,
}

State :: struct {
	fields: [4]Field,
	elements: [6]dagda.Canvas_Element,
	status: [160]u8,
	handle: sdlhost.Rebuild_Handle,
	worker: ^thread.Thread,
	mu: sync.Mutex,
	inserted: bool,
	insert_scheduled: bool,
	starts, ends: int,
	sources: Sources_Table,
}

publish_insert :: proc(data: rawptr) {
	s := (^State)(data)
	sync.mutex_lock(&s.mu)
	s.inserted = true
	sync.mutex_unlock(&s.mu)
	_ = sdlhost.request_rebuild(s.handle)
}

// Seeded mode only: the driven timer releases the actual insertion worker
// (the same publish_insert the default mode starts immediately), so the
// worker -> request_rebuild -> host-delivery path is what runs; the test
// scheduler's completion barrier then waits for that delivery.
publish_insert_timer :: proc(data: rawptr, id: sdlhost.Timer_Id) -> bool {
	s := (^State)(data)
	if s.worker == nil {
		s.worker = thread.create_and_start_with_data(s, publish_insert)
	}
	return false // no state changed yet; the worker's rebuild request wakes the host
}

composition :: proc(data: rawptr, id: dagda.Object_Id, active: bool) {
	s := (^State)(data)
	if id != WRITER { return }
	if active {
		s.starts += 1
		// Deliver one simulated remote paragraph insertion during the first preedit.
		when SEEDED_COLLABORATION {
			if !s.insert_scheduled {
				s.insert_scheduled = true
				_ = sdlhost.set_timer(SEEDED_INSERT_DELAY_MS, publish_insert_timer, s)
			}
		} else {
			if s.worker == nil {
				s.worker = thread.create_and_start_with_data(s, publish_insert)
			}
		}
	} else {
		s.ends += 1
	}
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^State)(data)
	sync.mutex_lock(&s.mu)
	inserted := s.inserted
	sync.mutex_unlock(&s.mu)
	order := [?]dagda.Object_Id{HEADING, FIRST, INSERTED, WRITER}
	roles := [?]string{"heading", "paragraph.first", "paragraph.writer", "paragraph.inserted"}
	count := 0
	for id in order {
		if id == INSERTED && !inserted { continue }
		i := int(id)-1
		field, field_source := dagda.annotate_canvas_element({info = {id = id, role = roles[i]}, kind = .Label, text = s.fields[i].text, bounds = {40, 16 + 76*f32(count), 560, 64}})
		s.elements[count] = field
		when DEV_SOURCES { s.sources[count] = field_source }
		count += 1
	}
	status := fmt.bprintf(s.status[:], "starts=%d ends=%d heading_history=%d writer_history=%d",
		s.starts, s.ends, len(s.fields[0].history), len(s.fields[2].history))
	// Wide enough for the counters to grow a digit each.
	status_el, status_source := dagda.annotate_canvas_element({info = {id = STATUS, role = "status"}, kind = .Label, text = status, bounds = {16, 330, 608, 52}})
	s.elements[count] = status_el
	when DEV_SOURCES { s.sources[count] = status_source }
	count += 1
	when VERIFY_CLIPPED_LABEL {
		note, note_source := dagda.annotate_canvas_element({info = {id = NOTE, role = "note"}, kind = .Label, text = "Edits from collaborators appear here as they arrive", bounds = {16, 396, 240, 48}})
		s.elements[count] = note
		when DEV_SOURCES { s.sources[count] = note_source }
		count += 1
		return {size = {640, 460}, elements = s.elements[:count]}
	}
	return {size = {640, 400}, elements = s.elements[:count]}
}

commit :: proc(data: rawptr, id: dagda.Object_Id, value: string) -> bool {
	if id < HEADING || id > INSERTED { return false }
	if (id == HEADING && !dagda.valid_single_line(value)) || !dagda.valid_multiline(value) { return false }
	f := &((^State)(data)).fields[int(id)-1]
	if f.text == value { return false }
	cloned, err := strings.clone(value)
	if err != nil || len(cloned) != len(value) {
		delete(cloned)
		return false
	}
	previous_depth := len(f.history)
	_, push_err := append(&f.history, f.text)
	if push_err != nil || len(f.history) != previous_depth + 1 {
		delete(cloned)
		return false
	}
	f.text = cloned
	f.revision += 1
	return true
}

undo :: proc(data: rawptr, id: dagda.Object_Id) -> bool {
	if id < HEADING || id > INSERTED { return false }
	f := &((^State)(data)).fields[int(id)-1]
	if len(f.history) == 0 { return false }
	delete(f.text)
	f.text = pop(&f.history)
	f.revision += 1
	return true
}

revision :: proc(data: rawptr, id: dagda.Object_Id) -> (dagda.Revision, bool) {
	if id != HEADING { return 0, false }
	return ((^State)(data)).fields[0].revision, true
}

validate_rename :: proc(data: rawptr, target: dagda.Action_Target, edit: string, arg: dagda.Edit_Argument) -> dagda.Edit_Result {
	rev, ok := revision(data, target.id)
	if !ok { return .Unknown_Object }
	if target.base_revision != rev { return .Stale_Revision }
	if edit != "rename" || arg.kind != .Text { return .Not_Handled }
	if !dagda.valid_single_line(arg.text) { return .Not_Handled }
	if ((^State)(data)).fields[0].text == arg.text { return .Not_Handled }
	return .Applied
}

rename :: proc(data: rawptr, target: dagda.Action_Target, edit: string, arg: dagda.Edit_Argument) -> dagda.Edit_Result {
	if vres := validate_rename(data, target, edit, arg); vres != .Applied { return vres }
	preedit := sdlhost.current_composition()
	if preedit.active && preedit.field_id == target.id { return .Busy_Composing }
	if !commit(data, target.id, arg.text) { return .Not_Handled }
	return .Applied
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok { os.exit(2) }
	s: State
	initial := [?]string{"Report", "First paragraph", "Write OLD here", "Remote paragraph"}
	for value, i in initial { s.fields[i].text = strings.clone(value) }
	ids := [?]dagda.Object_Id{HEADING, FIRST, WRITER, INSERTED}
	edits := [?]dagda.Advertised_Edit{{object_id = HEADING, edit = "rename", argument = .Text}}
	// Editable fields have no accessible name of their own (their text is
	// their value), so name each for screen readers.
	names := [?]sdlhost.Accessibility_Node{
		{id = HEADING, name = "Heading"},
		{id = FIRST, name = "First paragraph"},
		{id = WRITER, name = "Your paragraph"},
		{id = INSERTED, name = "Remote paragraph"},
	}
	// The note's text is clipped to its box (an explicit style clips a label
	// to its interior) rather than painted past it.
	// The status line is a counter readout; at 20 points it fits its box in
	// the default UI font.
	styles := [?]dagda.Label_Style_Entry{{id = NOTE, style = {align = .Left}}, {id = STATUS, style = {font_size = 20}}}
	app := sdlhost.App{
		title = "Paragraph interleaving", width = 640, height = 400, user_data = &s,
		canvas = canvas, rebuild_handle = &s.handle, on_composition = composition,
		editable_text_targets = ids[:], multiline_text_targets = ids[1:],
		accessibility_nodes = names[:], label_styles = styles[:],
		text_edit = {enabled = true, on_commit = commit, on_undo = undo},
		edits = driver.Edit_Source{edits = edits[:], handler = rename, validate = validate_rename, user_data = &s, revision_of = revision},
	}
	when DEV_SOURCES { app.source_locations = s.sources[:] }
	code := sdlhost.run(app, opts)
	if s.worker != nil { thread.destroy(s.worker) }
	for &field in s.fields {
		delete(field.text)
		for previous in field.history { delete(previous) }
		delete(field.history)
	}
	if code != 0 { os.exit(code) }
}
