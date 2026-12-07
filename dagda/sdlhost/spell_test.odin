#+test
package sdlhost

import "core:mem"

import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// #158: the spelling menu through the host, with a small inline word list
// (the bundled provider) so results do not depend on the machine.

@(private = "file")
ST_FIELD :: dagda.Object_Id(1)
@(private = "file")
ST_WORDS :: "the\nreceive\nrelieve\nreport\nplan\nfinal\nnew\n"
@(private = "file")
ST_TEXT :: "Recieve the report"

@(private = "file")
ST_App :: struct {
	text:      string,
	bufs:      [2][256]u8, // alternated, so a frame built earlier keeps the old bytes
	cur:       int,
	version:   u64,
	versioned: bool,
	commits:   int,
	proposals: int,
	adds:      int,
	added:     [64]u8,
	added_len: int,
	add_origin: Action_Origin,
	elements:  [1]dagda.Canvas_Element,
	editable:  [1]dagda.Object_Id,
}

@(private = "file")
st_set :: proc(a: ^ST_App, text: string) {
	a.cur = 1 - a.cur
	n := copy(a.bufs[a.cur][:], text)
	a.text = string(a.bufs[a.cur][:n])
	a.version += 1
}

// st_external is an edit the host has not seen (no rebuild) and that, for an
// unversioned field, leaves no version trace.
@(private = "file")
st_external :: proc(a: ^ST_App, text: string) {
	v := a.version
	st_set(a, text)
	if !a.versioned {
		a.version = v
	}
}

@(private = "file")
st_canvas :: proc(data: rawptr) -> dagda.Canvas {
	a := (^ST_App)(data)
	a.elements = {{info = {id = ST_FIELD, role = "spell.field"}, kind = .Label, text = a.text, bounds = {20, 20, 600, 40}}}
	return {size = {640, 240}, elements = a.elements[:]}
}

@(private = "file")
st_commit :: proc(data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	a := (^ST_App)(data)
	a.commits += 1
	st_set(a, text)
	return true
}

@(private = "file")
st_before :: proc(data: rawptr, p: Text_Edit_Proposal) -> Text_Edit_Decision {
	(^ST_App)(data).proposals += 1
	return {}
}

@(private = "file")
st_version :: proc(data: rawptr, id: dagda.Object_Id) -> (u64, bool) {
	a := (^ST_App)(data)
	return a.version, a.versioned
}

@(private = "file")
st_add :: proc(data: rawptr, id: dagda.Object_Id, word: string) {
	a := (^ST_App)(data)
	a.adds += 1
	a.added_len = copy(a.added[:], word)
	a.add_origin = dispatch_action_origin
}

@(private = "file")
st_setup :: proc(t: ^testing.T, h: ^Host, a: ^ST_App, targets: []dagda.Object_Id, versioned: bool) -> bool {
	st_set(a, ST_TEXT)
	a.versioned = versioned
	a.editable = {ST_FIELD}
	h.viewport = {640, 240}
	h.app = App{
		user_data             = a,
		canvas                = st_canvas,
		text_edit             = {enabled = true, on_commit = st_commit},
		editable_text_targets = a.editable[:],
		on_text_before_commit = st_before,
		text_version_of       = versioned ? st_version : nil,
		spell_check           = {
			targets     = targets,
			provider    = .Bundled,
			fallback    = transmute([]u8)string(ST_WORDS),
			on_add_word = st_add,
		},
	}
	if !testing.expect(t, font_init(&h.font) && host_rebuild_frame(h)) {
		return false
	}
	return testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, ST_FIELD, a.editable[:], nil))
}

@(private = "file")
st_teardown :: proc(h: ^Host) {
	spell_destroy(h)
	host_clear_pending_text_cmd_edit(h)
	text_edit_destroy(&h.text_edit)
	dagda.frame_destroy(&h.driver_frame)
	dagda.frame_destroy(&h.frame)
	font_destroy(&h.font)
}

// st_open opens the menu on "Recieve" with the caret in it, as Shift+F10.
@(private = "file")
st_open :: proc(t: ^testing.T, h: ^Host) -> bool {
	dagda.set_caret(&h.text_edit.session, app_text(h), 2, false)
	ev: sdl.Event
	ev.type = .KEY_DOWN
	ev.key.key = sdl.K_F10
	ev.key.mod = sdl.KMOD_LSHIFT
	consumed, _ := spell_handle_key_event(h, &ev)
	return testing.expect(t, consumed && spell_menu_is_open(h), "the menu did not open on Recieve")
}

@(private = "file")
st_row :: proc(h: ^Host, kind: Spell_Menu_Row_Kind) -> int {
	for r, i in h.spell.menu.rows {
		if r.kind == kind {
			return i
		}
	}
	return -1
}

@(private = "file")
app_text :: proc(h: ^Host) -> string {
	return (^ST_App)(h.app.user_data).text
}

@(test)
test_spell_marks_and_choose :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: ST_App
	h: Host
	targets := [1]dagda.Object_Id{ST_FIELD}
	ok := st_setup(t, &h, &a, targets[:], true)
	defer st_teardown(&h)
	if !ok {
		return
	}
	e, found := dagda.spelling_of(h.frame, ST_FIELD)
	testing.expect(t, found && e.provider == "bundled")
	testing.expect_value(t, len(e.words), 1)
	if len(e.words) == 1 {
		testing.expect_value(t, e.words[0], dagda.Spell_Range{0, 7})
	}
	if !st_open(t, &h) {
		return
	}
	testing.expect_value(t, h.spell.menu.rows[0].text, "Receive") // capital kept
	// The driver row IDs are published for an open menu.
	testing.expect(t, h.spell.menu.rows[0].id != 0)
	handled, accepted := spell_driver_choose(&h, h.spell.menu.rows[0].id)
	testing.expect(t, handled && accepted)
	testing.expect_value(t, a.text, "Receive the report")
	testing.expect_value(t, a.commits, 1)
	testing.expect_value(t, a.proposals, 1)
	testing.expect(t, !spell_menu_is_open(&h))
	testing.expect(t, host_rebuild_frame(&h))
	e, _ = dagda.spelling_of(h.frame, ST_FIELD)
	testing.expect_value(t, len(e.words), 0)
}

// A menu opened before an unversioned external edit (the app's text changed
// without the host having rebuilt) writes nothing, whether the suggestion
// comes from the keyboard (Local) or the driver. The driver used to trust
// its last published frame here.
@(test)
test_spell_stale_unversioned_edit :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	for origin in ([2]Action_Origin{.Local, .Driver}) {
		a: ST_App
		h: Host
		targets := [1]dagda.Object_Id{ST_FIELD}
		ok := st_setup(t, &h, &a, targets[:], false)
		if ok && st_open(t, &h) {
			// The external edit: same length, same word range, other text.
			st_external(&a, "Recieve the plan  ")
			if origin == .Driver {
				handled, accepted := spell_driver_choose(&h, h.spell.menu.rows[0].id)
				testing.expect(t, handled && !accepted)
			} else {
				_, accepted := spell_choose(&h, 0, .Local)
				testing.expect(t, !accepted)
			}
			testing.expectf(t, a.commits == 0 && a.proposals == 0, "%v: wrote over the external edit", origin)
			testing.expect_value(t, a.text, "Recieve the plan  ")
			testing.expect_value(t, h.spell.last_refusal, Spell_Refusal.Text_Changed)
			testing.expect(t, !h.has_pending_text_cmd_edit)
		}
		st_teardown(&h)
	}
}

// A versioned field: a version bump with identical text still refuses.
@(test)
test_spell_stale_versioned_edit :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	for origin in ([2]Action_Origin{.Local, .Driver}) {
		a: ST_App
		h: Host
		targets := [1]dagda.Object_Id{ST_FIELD}
		ok := st_setup(t, &h, &a, targets[:], true)
		if ok && st_open(t, &h) {
			a.version += 1
			if origin == .Driver {
				_, accepted := spell_driver_choose(&h, h.spell.menu.rows[0].id)
				testing.expect(t, !accepted)
			} else {
				_, accepted := spell_choose(&h, 0, .Local)
				testing.expect(t, !accepted)
			}
			testing.expect_value(t, a.commits, 0)
			testing.expect_value(t, a.text, ST_TEXT)
			testing.expect_value(t, h.spell.last_refusal, Spell_Refusal.Version_Changed)
		}
		st_teardown(&h)
	}
}

// Ignore and Add after a stale edit do nothing either: no dictionary change,
// no callback.
@(test)
test_spell_stale_ignore_add :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	for kind in ([2]Spell_Menu_Row_Kind{.Ignore, .Add}) {
		a: ST_App
		h: Host
		targets := [1]dagda.Object_Id{ST_FIELD}
		ok := st_setup(t, &h, &a, targets[:], false)
		if ok && st_open(t, &h) {
			st_external(&a, "Recieve teh report")
			_, accepted := spell_driver_choose(&h, h.spell.menu.rows[st_row(&h, kind)].id)
			testing.expect(t, !accepted)
			testing.expect_value(t, a.adds, 0)
			testing.expect_value(t, len(h.spell.accepted), 0)
		}
		st_teardown(&h)
	}
}

@(test)
test_spell_ignore_and_add :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	for kind in ([2]Spell_Menu_Row_Kind{.Ignore, .Add}) {
		a: ST_App
		h: Host
		targets := [1]dagda.Object_Id{ST_FIELD}
		ok := st_setup(t, &h, &a, targets[:], true)
		if ok && st_open(t, &h) {
			_, accepted := spell_choose(&h, st_row(&h, kind), .Local)
			testing.expect(t, accepted)
			testing.expect_value(t, a.commits, 0)
			testing.expect_value(t, a.text, ST_TEXT)
			testing.expect_value(t, a.adds, kind == .Add ? 1 : 0)
			if kind == .Add {
				testing.expect_value(t, string(a.added[:a.added_len]), "Recieve")
				testing.expect_value(t, a.add_origin, Action_Origin.Local)
			}
			testing.expect(t, host_rebuild_frame(&h))
			e, _ := dagda.spelling_of(h.frame, ST_FIELD)
			testing.expect_value(t, len(e.words), 0)
		}
		st_teardown(&h)
	}
}

// During a composition the menu does not open, and a menu already open
// cannot write.
@(test)
test_spell_composing :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: ST_App
	h: Host
	targets := [1]dagda.Object_Id{ST_FIELD}
	ok := st_setup(t, &h, &a, targets[:], true)
	defer st_teardown(&h)
	if !ok || !st_open(t, &h) {
		return
	}
	testing.expect_value(t, dagda.begin_composition(&h.text_edit.session, "に", 0, 0), dagda.Edit_Error.None)
	defer dagda.cancel_composition(&h.text_edit.session)
	_, accepted := spell_choose(&h, 0, .Local)
	testing.expect(t, !accepted)
	testing.expect_value(t, h.spell.last_refusal, Spell_Refusal.Composing)
	testing.expect_value(t, a.commits, 0)
	testing.expect(t, !spell_try_open_at_caret(&h))
	marks, _ := spell_marks(&h, ST_FIELD)
	testing.expect_value(t, len(marks), 0)
}

// The failing allocator: every allocation fails; frees and the rest go to
// the real allocator, so nothing leaks under the tracking allocator.
@(private = "file")
st_failing_allocator :: proc(parent: ^mem.Allocator) -> mem.Allocator {
	return {
		data = parent,
		procedure = proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
			#partial switch mode {
			case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
				return nil, .Out_Of_Memory
			}
			p := (^mem.Allocator)(data)
			return p.procedure(p.data, mode, size, alignment, old_memory, old_size, loc)
		},
	}
}

// Out of memory while choosing or opening fails closed: no edit, no
// proposal, no dictionary change, no on_add_word, and the field keeps its
// text (a failed copy of the suggestion must not become an empty
// replacement that deletes the word).
@(test)
test_spell_allocation_failure_fails_closed :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	for kind in ([3]Spell_Menu_Row_Kind{.Suggestion, .Ignore, .Add}) {
		a: ST_App
		h: Host
		targets := [1]dagda.Object_Id{ST_FIELD}
		ok := st_setup(t, &h, &a, targets[:], true)
		if ok && st_open(t, &h) {
			index := st_row(&h, kind)
			accepted: bool
			{
				parent := context.allocator
				context.allocator = st_failing_allocator(&parent)
				_, accepted = spell_choose(&h, index, .Local)
			}
			testing.expectf(t, !accepted, "%v accepted without memory", kind)
			testing.expect_value(t, h.spell.last_refusal, Spell_Refusal.Out_Of_Memory)
			testing.expect_value(t, a.text, ST_TEXT)
			testing.expect_value(t, a.commits, 0)
			testing.expect_value(t, a.proposals, 0)
			testing.expect_value(t, a.adds, 0)
			testing.expect_value(t, len(h.spell.accepted), 0)
			testing.expect(t, !h.has_pending_text_cmd_edit)
			testing.expect(t, !spell_menu_is_open(&h))
			// The word is still marked.
			testing.expect(t, host_rebuild_frame(&h))
			e, _ := dagda.spelling_of(h.frame, ST_FIELD)
			testing.expect_value(t, len(e.words), 1)
		}
		st_teardown(&h)
	}
	// Opening without memory for the snapshot opens nothing.
	a: ST_App
	h: Host
	targets := [1]dagda.Object_Id{ST_FIELD}
	ok := st_setup(t, &h, &a, targets[:], true)
	defer st_teardown(&h)
	if !ok {
		return
	}
	dagda.set_caret(&h.text_edit.session, a.text, 2, false)
	opened: bool
	{
		parent := context.allocator
		context.allocator = st_failing_allocator(&parent)
		opened = spell_try_open_at_caret(&h)
	}
	testing.expect(t, !opened && !spell_menu_is_open(&h))
	testing.expect_value(t, len(h.spell.menu.rows), 0)
}

@(test)
test_spell_untargeted_field_is_not_checked :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: ST_App
	h: Host
	ok := st_setup(t, &h, &a, nil, true)
	defer st_teardown(&h)
	if !ok {
		return
	}
	_, found := dagda.spelling_of(h.frame, ST_FIELD)
	testing.expect(t, !found)
	dagda.set_caret(&h.text_edit.session, a.text, 2, false)
	testing.expect(t, !spell_try_open_at_caret(&h))

}
