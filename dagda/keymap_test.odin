#+test
#+build !js
package dagda

import "core:mem"
import "core:testing"

@(private = "file")
seq_of :: proc(t: ^testing.T, text: string) -> Key_Sequence {
	s, err := key_sequence_parse(text)
	testing.expectf(t, err == "", "parse %q: %s", text, err)
	return s
}

@(private = "file")
lookup_text :: proc(idx: ^Keymap_Index, contexts: []string, text: string) -> Key_Lookup {
	s, _ := key_sequence_parse(text)
	return keymap_lookup(idx, contexts, s.strokes[:s.count])
}

@(test)
test_keymap_keystroke_parse_aliases_and_errors :: proc(t: ^testing.T) {
	ks, err := keystroke_parse("Ctrl-Shift-S")
	testing.expect_value(t, err, "")
	testing.expect_value(t, ks.mods, Key_Modifiers{.Ctrl, .Shift})
	testing.expect_value(t, ks.key, "s")

	ks, err = keystroke_parse("alt+UP")
	testing.expect_value(t, ks.mods, Key_Modifiers{.Alt})
	testing.expect_value(t, ks.key, "up")

	ks, _ = keystroke_parse("esc")
	testing.expect_value(t, ks.key, "escape")
	ks, _ = keystroke_parse("option-return")
	testing.expect_value(t, ks.mods, Key_Modifiers{.Alt})
	testing.expect_value(t, ks.key, "enter")

	ks, _ = keystroke_parse("primary-k")
	when ODIN_OS == .Darwin {
		testing.expect_value(t, ks.mods, Key_Modifiers{.Cmd})
	} else {
		testing.expect_value(t, ks.mods, Key_Modifiers{.Ctrl})
	}

	_, err = keystroke_parse("hyper-k", context.temp_allocator)
	testing.expect(t, err != "")
	_, err = keystroke_parse("ctrl-ctrl-k", context.temp_allocator)
	testing.expect(t, err != "")
	_, err = keystroke_parse("ctrl-", context.temp_allocator)
	testing.expect(t, err != "")
	_, err = keystroke_parse("ctrl-nosuchkey", context.temp_allocator)
	testing.expect(t, err != "")

	s := seq_of(t, "  ctrl-k   ctrl-s ")
	testing.expect_value(t, s.count, 2)
	_, err = key_sequence_parse("a b c d e", context.temp_allocator)
	testing.expect(t, err != "")
	_, err = key_sequence_parse("   ", context.temp_allocator)
	testing.expect(t, err != "")
}

@(test)
test_keymap_labels_match_menu_shortcut_style :: proc(t: ^testing.T) {
	buf: [64]u8
	when ODIN_OS == .Darwin {
		testing.expect_value(t, key_sequence_label_buf(buf[:], seq_of(t, "primary-shift-s")), "Cmd+Shift+S")
		testing.expect_value(t, key_sequence_label_buf(buf[:], seq_of(t, "alt-up")), "Option+Up")
		testing.expect_value(t, key_sequence_label_buf(buf[:], seq_of(t, "cmd-k cmd-s")), "Cmd+K Cmd+S")
	} else {
		testing.expect_value(t, key_sequence_label_buf(buf[:], seq_of(t, "primary-shift-s")), "Ctrl+Shift+S")
		testing.expect_value(t, key_sequence_label_buf(buf[:], seq_of(t, "alt-up")), "Alt+Up")
		testing.expect_value(t, key_sequence_label_buf(buf[:], seq_of(t, "ctrl-k ctrl-s")), "Ctrl+K Ctrl+S")
	}
	testing.expect_value(t, key_sequence_label_buf(buf[:], seq_of(t, "f5")), "F5")
	testing.expect_value(t, key_sequence_label_buf(buf[:], seq_of(t, "shift-pagedown")), "Shift+PageDown")
	// Truncation never splits a keystroke.
	small: [8]u8
	testing.expect_value(t, key_sequence_label_buf(small[:], seq_of(t, "ctrl-k ctrl-s")), "Ctrl+K")
	l := key_sequence_label(seq_of(t, "escape"), context.temp_allocator)
	testing.expect_value(t, l, "Esc")
}

@(test)
test_keymap_parse_errors_name_the_binding :: proc(t: ^testing.T) {
	km: Keymap
	defer keymap_destroy(&km)
	cases := [?]struct {
		data:  string,
		index: int,
	}{
		{"not json", -1},
		{"[]", -1},
		{`{"bind": []}`, -1},
		{`{"bindings": [1]}`, 0},
		{`{"bindings": [{"keys": "up", "action": "a"}, {"keys": "up"}]}`, 1},
		{`{"bindings": [{"keys": "hyper-up", "action": "a"}]}`, 0},
		{`{"bindings": [{"keys": "up", "action": ""}]}`, 0},
		{`{"bindings": [{"keys": "up", "action": 3}]}`, 0},
		{`{"bindings": [{"keys": "up", "action": "a", "when": "x"}]}`, 0},
		{`{"bindings": [{"keys": "up", "action": "a", "context": 2}]}`, 0},
		{`{"bindings": [{"keys": "up", "action": "a", "platform": "beos"}]}`, 0},
		{`{"bindings": [{"keys": "up", "action": "a", "arg": 1}]}`, 0},
	}
	for c in cases {
		err, ok := keymap_parse(&km, c.data, .User, context.temp_allocator)
		testing.expectf(t, !ok, "accepted %s", c.data)
		testing.expectf(t, err.binding == c.index, "%s: binding %d want %d (%s)", c.data, err.binding, c.index, err.message)
		testing.expect(t, len(err.message) > 0)
		testing.expect_value(t, len(km.bindings), 0)
	}
	// A good keymap after a failure parses normally.
	_, ok := keymap_parse(&km, `{"bindings": [{"keys": "up", "action": null}]}`, .User)
	testing.expect(t, ok)
	testing.expect_value(t, len(km.bindings), 1)
	testing.expect_value(t, km.bindings[0].action, "")
}

@(test)
test_keymap_platform_filter :: proc(t: ^testing.T) {
	km: Keymap
	defer keymap_destroy(&km)
	_, ok := keymap_parse(&km, `{"bindings": [
		{"keys": "f1", "action": "linux", "platform": "linux"},
		{"keys": "f2", "action": "mac", "platform": "macos"},
		{"keys": "f3", "action": "win", "platform": ["windows"]},
		{"keys": "f4", "action": "desktop", "platform": ["linux", "macos", "windows"]}
	]}`, .App)
	testing.expect(t, ok)
	testing.expect_value(t, len(km.bindings), 2)
	when ODIN_OS == .Darwin {
		testing.expect_value(t, km.bindings[0].action, "mac")
	} else when ODIN_OS == .Windows {
		testing.expect_value(t, km.bindings[0].action, "win")
	} else {
		testing.expect_value(t, km.bindings[0].action, "linux")
	}
	testing.expect_value(t, km.bindings[1].action, "desktop")
	testing.expect_value(t, km.bindings[1].order, 3)
}

@(test)
test_keymap_layers_unbind_and_innermost_context :: proc(t: ^testing.T) {
	std, app, user: Keymap
	defer keymap_destroy(&std)
	defer keymap_destroy(&app)
	defer keymap_destroy(&user)
	_, ok := keymap_parse(&std, `{"bindings": [{"keys": "ctrl-s", "action": "std.save"}]}`, .Standard)
	testing.expect(t, ok)
	_, ok = keymap_parse(&app, `{"bindings": [
		{"keys": "up", "action": "outline.move_up", "context": "outline"},
		{"keys": "down", "action": "outline.move_down", "context": "outline"},
		{"keys": "ctrl-s", "action": "app.first"},
		{"keys": "ctrl-s", "action": "app.save"},
		{"keys": "escape", "action": "app.close"},
		{"keys": "escape", "action": "dialog.cancel", "context": "dialog"}
	]}`, .App)
	testing.expect(t, ok)
	_, ok = keymap_parse(&user, `{"bindings": [
		{"keys": "alt-up", "action": "outline.move_up", "context": "outline"},
		{"keys": "up", "action": null, "context": "outline"}
	]}`, .User)
	testing.expect(t, ok)

	idx: Keymap_Index
	defer keymap_index_destroy(&idx)
	maps := [?]^Keymap{&std, &user, &app}
	testing.expect(t, keymap_index_build(&idx, maps[:]) == nil)

	// Within a layer the last entry wins; a higher layer beats a lower one.
	r := lookup_text(&idx, nil, "ctrl-s")
	testing.expect(t, r.exact)
	testing.expect_value(t, r.binding.action, "app.save")

	// The user unbinding removed outline Up; Alt+Up now moves up.
	outline := []string{"outline"}
	r = lookup_text(&idx, outline, "up")
	testing.expect(t, !r.exact && !r.longer)
	r = lookup_text(&idx, outline, "alt-up")
	testing.expect(t, r.exact)
	testing.expect_value(t, r.binding.action, "outline.move_up")
	testing.expect_value(t, r.depth, 0)
	r = lookup_text(&idx, outline, "down")
	testing.expect_value(t, r.binding.action, "outline.move_down")

	// Outside the outline its bindings do not apply.
	r = lookup_text(&idx, []string{"editor"}, "alt-up")
	testing.expect(t, !r.exact)
	r = lookup_text(&idx, nil, "down")
	testing.expect(t, !r.exact)

	// Innermost wins; the root applies everywhere below it.
	r = lookup_text(&idx, []string{"dialog", "outline"}, "escape")
	testing.expect_value(t, r.binding.action, "dialog.cancel")
	r = lookup_text(&idx, []string{"outline"}, "escape")
	testing.expect_value(t, r.binding.action, "app.close")
	testing.expect_value(t, r.depth, 1)

	// Modifiers match exactly.
	r = lookup_text(&idx, nil, "ctrl-alt-s")
	testing.expect(t, !r.exact)
	r = lookup_text(&idx, nil, "ctrl-shift-s")
	testing.expect(t, !r.exact)
}

@(test)
test_keymap_sequences_prefix_and_known_filter :: proc(t: ^testing.T) {
	km: Keymap
	defer keymap_destroy(&km)
	_, ok := keymap_parse(&km, `{"bindings": [
		{"keys": "ctrl-k ctrl-s", "action": "app.keymap"},
		{"keys": "ctrl-k", "action": "app.kill", "context": "editor"},
		{"keys": "ctrl-k ctrl-c", "action": "editor.comment", "context": "editor"},
		{"keys": "g g", "action": "app.top", "context": "outline"},
		{"keys": "ctrl-j", "action": "app.undeclared"}
	]}`, .App)
	testing.expect(t, ok)
	idx: Keymap_Index
	defer keymap_index_destroy(&idx)
	maps := [?]^Keymap{&km}
	testing.expect(t, keymap_index_build(&idx, maps[:]) == nil)

	r := lookup_text(&idx, nil, "ctrl-k")
	testing.expect(t, !r.exact && r.longer)
	r = lookup_text(&idx, nil, "ctrl-k ctrl-s")
	testing.expect(t, r.exact && !r.longer)
	testing.expect_value(t, r.binding.action, "app.keymap")
	r = lookup_text(&idx, nil, "ctrl-k x")
	testing.expect(t, !r.exact && !r.longer)

	// In the editor, Ctrl+K alone is a command and also starts Ctrl+K Ctrl+C.
	editor := []string{"editor"}
	r = lookup_text(&idx, editor, "ctrl-k")
	testing.expect(t, r.exact && r.longer)
	testing.expect_value(t, r.binding.action, "app.kill")
	r = lookup_text(&idx, editor, "ctrl-k ctrl-s")
	testing.expect_value(t, r.binding.action, "app.keymap")

	// A longer binding in an outer context does not delay an inner exact one.
	km2: Keymap
	defer keymap_destroy(&km2)
	_, ok = keymap_parse(&km2, `{"bindings": [
		{"keys": "g", "action": "outline.go", "context": "outline"},
		{"keys": "g g", "action": "app.top"}
	]}`, .App)
	maps2 := [?]^Keymap{&km2}
	testing.expect(t, keymap_index_build(&idx, maps2[:]) == nil)
	r = lookup_text(&idx, []string{"outline"}, "g")
	testing.expect(t, r.exact && !r.longer)
	r = lookup_text(&idx, nil, "g")
	testing.expect(t, !r.exact && r.longer)

	// Undeclared actions never match.
	testing.expect(t, keymap_index_build(&idx, maps[:]) == nil)
	declared :: proc(data: rawptr, action: string) -> bool {
		return action != "app.undeclared"
	}
	s, _ := key_sequence_parse("ctrl-j")
	r = keymap_lookup(&idx, nil, s.strokes[:1], declared, nil)
	testing.expect(t, !r.exact)
	r = keymap_lookup(&idx, nil, s.strokes[:1])
	testing.expect(t, r.exact)
}

@(test)
test_keymap_binding_for_active_and_fallback :: proc(t: ^testing.T) {
	app, user: Keymap
	defer keymap_destroy(&app)
	defer keymap_destroy(&user)
	_, ok := keymap_parse(&app, `{"bindings": [
		{"keys": "up", "action": "outline.move_up", "context": "outline"},
		{"keys": "ctrl-1", "action": "slide.go", "arg": "1"},
		{"keys": "ctrl-2", "action": "slide.go", "arg": "2"},
		{"keys": "f2", "action": "outline.rename", "context": "outline"},
		{"keys": "f2", "action": "field.rename", "context": "field"}
	]}`, .App)
	testing.expect(t, ok)
	idx: Keymap_Index
	defer keymap_index_destroy(&idx)
	maps := [?]^Keymap{&app, &user}
	testing.expect(t, keymap_index_build(&idx, maps[:]) == nil)

	buf: [64]u8
	keys, active, found := keymap_binding_for(&idx, []string{"outline"}, "outline.move_up")
	testing.expect(t, found && active)
	testing.expect_value(t, key_sequence_label_buf(buf[:], keys), "Up")

	// The menu shows the user's rebinding once it is loaded.
	_, ok = keymap_parse(&user, `{"bindings": [
		{"keys": "alt-up", "action": "outline.move_up", "context": "outline"},
		{"keys": "up", "action": null, "context": "outline"}
	]}`, .User)
	testing.expect(t, keymap_index_build(&idx, maps[:]) == nil)
	keys, active, found = keymap_binding_for(&idx, []string{"outline"}, "outline.move_up")
	testing.expect(t, found && active)
	when ODIN_OS == .Darwin {
		testing.expect_value(t, key_sequence_label_buf(buf[:], keys), "Option+Up")
	} else {
		testing.expect_value(t, key_sequence_label_buf(buf[:], keys), "Alt+Up")
	}

	// Outside its context the binding is reported, but not as active.
	keys, active, found = keymap_binding_for(&idx, nil, "outline.move_up")
	testing.expect(t, found && !active)

	// Arguments select the binding.
	keys, active, found = keymap_binding_for(&idx, nil, "slide.go", "2", true)
	testing.expect(t, found && active)
	testing.expect_value(t, key_sequence_label_buf(buf[:], keys), "Ctrl+2")

	// Keys an inner context takes for another action are not shown.
	keys, active, found = keymap_binding_for(&idx, []string{"field", "outline"}, "outline.rename")
	testing.expect(t, found && !active)
	_, _, found = keymap_binding_for(&idx, nil, "no.such")
	testing.expect(t, !found)
}

// Counts every call; used as context.temp_allocator to prove parsing and
// index builds never touch the caller's temp arena.
@(private = "file")
Call_Counter :: struct {
	calls:   int,
	backing: mem.Allocator,
}

@(private = "file")
counting_allocator_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	c := (^Call_Counter)(data)
	c.calls += 1
	return c.backing.procedure(c.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// Fails every allocation after the first `budget` calls.
@(private = "file")
Budget :: struct {
	left:    int,
	backing: mem.Allocator,
}

@(private = "file")
budget_allocator_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	b := (^Budget)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
		if b.left <= 0 {
			return nil, .Out_Of_Memory
		}
		b.left -= 1
	}
	return b.backing.procedure(b.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

GOOD_KEYMAP :: `{"bindings": [
	{"keys": "alt-up", "action": "outline.move_up", "context": "outline"},
	{"keys": "up", "action": null, "context": "outline"},
	{"keys": "ctrl-k ctrl-s", "action": "app.keymap", "platform": ["linux", "macos", "windows"]}
]}`

@(test)
test_keymap_repeated_reload_uses_no_temp_allocator_and_no_leaks :: proc(t: ^testing.T) {
	counter := Call_Counter{backing = context.temp_allocator}
	context.temp_allocator = mem.Allocator{counting_allocator_proc, &counter}

	km: Keymap
	defer keymap_destroy(&km)
	idx: Keymap_Index
	defer keymap_index_destroy(&idx)
	maps := [?]^Keymap{&km}
	bad := [?]string{
		"not json",
		`{"bindings": [{"keys": "hyper-up", "action": "a"}]}`,
		`{"bindings": [{"keys": "up", "action": "a", "platform": "beos"}]}`,
		`{"bindings": [{"keys": "a b c d e", "action": "a"}]}`,
	}
	for round in 0 ..< 200 {
		_, ok := keymap_parse(&km, GOOD_KEYMAP, .User)
		testing.expect(t, ok)
		testing.expect(t, keymap_index_build(&idx, maps[:]) == nil)
		testing.expect_value(t, len(idx.bindings), 2)
		err, bad_ok := keymap_parse(&km, bad[round % len(bad)], .User)
		testing.expect(t, !bad_ok)
		testing.expect(t, len(err.message) > 0)
		delete(err.message)
	}
	testing.expect_value(t, counter.calls, 0)
	// The test runner's tracking allocator reports anything left allocated.
}

@(test)
test_keymap_index_build_failure_keeps_previous_index :: proc(t: ^testing.T) {
	km: Keymap
	defer keymap_destroy(&km)
	_, ok := keymap_parse(&km, GOOD_KEYMAP, .User)
	testing.expect(t, ok)
	idx: Keymap_Index
	defer keymap_index_destroy(&idx)
	maps := [?]^Keymap{&km}
	testing.expect(t, keymap_index_build(&idx, maps[:]) == nil)
	before := len(idx.bindings)
	testing.expect_value(t, before, 2)

	for budget in 0 ..< 2 {
		b := Budget{left = budget, backing = context.allocator}
		err := keymap_index_build(&idx, maps[:], mem.Allocator{budget_allocator_proc, &b})
		testing.expect(t, err != nil)
		testing.expect_value(t, len(idx.bindings), before)
		r := lookup_text(&idx, []string{"outline"}, "alt-up")
		testing.expect(t, r.exact)
	}
}
