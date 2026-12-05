package main

import "core:os"
import "core:path/filepath"
import "core:testing"
import "dagda:dagda"

@(private = "file")
destroy_state :: proc(s: ^State) {
	for &field in s.fields {
		delete(field.text)
		for previous in field.history { delete(previous) }
		delete(field.history)
	}
}

@(private = "file")
write_temp :: proc(t: ^testing.T, name, body: string) -> string {
	dir, err := os.temp_directory(context.allocator)
	testing.expect(t, err == nil)
	defer delete(dir)
	path, _ := filepath.join({dir, name}, context.allocator)
	testing.expect(t, os.write_entire_file(path, transmute([]byte)body) == nil)
	return path
}

@(test)
test_fixture_contract :: proc(t: ^testing.T) {
	good: State
	defer destroy_state(&good)
	testing.expect(t, load_fixture(&good, "examples/editor-replay/fixtures/document.json"))
	testing.expect_value(t, good.fields[int(HEADING) - 1].text, "Team offsite")
	testing.expect_value(t, good.fields[int(WRITER) - 1].text, "Meet at the OLD at noon.")

	// Same text, but the writer's id moved: the contract rejects it.
	swapped := write_temp(t, "editor-replay-bad-fixture.json", `{"contract":"dagda.editor-replay/v1",
		"heading":{"id":1,"role":"heading","text":"H"},
		"collaborator_insert":{"id":3,"role":"paragraph.collaborator","text":"C"},
		"writer":{"id":2,"role":"paragraph.writer","text":"W"}}`)
	defer { _ = os.remove(swapped); delete(swapped) }
	bad: State
	defer destroy_state(&bad)
	testing.expect(t, !load_fixture(&bad, swapped))

	multi := write_temp(t, "editor-replay-multiline-heading.json", `{"contract":"dagda.editor-replay/v1",
		"heading":{"id":1,"role":"heading","text":"H\nH"},
		"collaborator_insert":{"id":2,"role":"paragraph.collaborator","text":"C"},
		"writer":{"id":3,"role":"paragraph.writer","text":"W"}}`)
	defer { _ = os.remove(multi); delete(multi) }
	bad2: State
	defer destroy_state(&bad2)
	testing.expect(t, !load_fixture(&bad2, multi))
}

@(test)
test_selective_undo_and_stale_checks :: proc(t: ^testing.T) {
	s: State
	defer destroy_state(&s)
	testing.expect(t, load_fixture(&s, "examples/editor-replay/fixtures/document.json"))

	text :: proc(s: string) -> dagda.Edit_Argument { return {kind = .Text, text = s} }
	at :: proc(rev: dagda.Revision) -> dagda.Action_Target { return {id = HEADING, base_revision = rev} }

	testing.expect_value(t, check_edit(&s, at(0), "undo", {kind = .None}), dagda.Edit_Result.Not_Handled)
	testing.expect_value(t, handle(&s, at(0), "rename", text("Renamed")), dagda.Edit_Result.Applied)
	testing.expect_value(t, check_edit(&s, at(0), "rename", text("Again")), dagda.Edit_Result.Stale_Revision)
	testing.expect(t, apply_text(&s, WRITER, "Writer edit"))

	// Undoing the heading pops only the heading's history.
	testing.expect_value(t, handle(&s, at(1), "undo", {kind = .None}), dagda.Edit_Result.Applied)
	testing.expect_value(t, s.fields[int(HEADING) - 1].text, "Team offsite")
	testing.expect_value(t, s.fields[int(HEADING) - 1].revision, dagda.Revision(2))
	testing.expect_value(t, s.fields[int(WRITER) - 1].text, "Writer edit")
	testing.expect_value(t, len(s.fields[int(WRITER) - 1].history), 1)

	// A composition in the heading blocks a driver commit but not validation.
	s.composing = HEADING
	testing.expect_value(t, check_edit(&s, at(2), "rename", text("Busy")), dagda.Edit_Result.Applied)
	testing.expect_value(t, handle(&s, at(2), "rename", text("Busy")), dagda.Edit_Result.Busy_Composing)
	testing.expect_value(t, s.fields[int(HEADING) - 1].revision, dagda.Revision(2))
}
