package dagda

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:strings"

// Keymaps: data that binds keystrokes, or sequences of up to
// KEY_SEQUENCE_MAX keystrokes, to named actions in key contexts. This file is
// pure (no SDL): the host converts key events to Keystroke values and names
// the key contexts on the focused path, innermost first. See docs/keymaps.md.

Key_Modifier :: enum u8 { Ctrl, Alt, Shift, Cmd }
Key_Modifiers :: bit_set[Key_Modifier; u8]

// Keystroke is one key press with its exact modifiers. key is one of the
// canonical names in KEY_NAMES (static storage; never freed).
Keystroke :: struct {
	mods: Key_Modifiers,
	key:  string,
}

KEY_SEQUENCE_MAX :: 4

// Key_Sequence is one to KEY_SEQUENCE_MAX keystrokes ("ctrl-k ctrl-s").
Key_Sequence :: struct {
	strokes: [KEY_SEQUENCE_MAX]Keystroke,
	count:   int,
}

// Named_Action is an app command that keys, menu items, controls and
// drivers can all perform. name is stable and dotted ("outline.move_up");
// label is the human name drivers and keymap editors list ("Move Up").
// A disabled action still owns its keys: a binding to it consumes the key
// press and does nothing, as a disabled menu item's shortcut always has.
Named_Action :: struct {
	name:     string,
	label:    string,
	disabled: bool,
}

// Keymap_Layer orders keymap sources. A higher layer wins over a lower one
// for the same keys in the same context.
Keymap_Layer :: enum u8 {
	Standard, // Dagda's built-in standard shortcuts (STANDARD_KEYMAP)
	App,      // the app's default keymap
	User,     // the user's keymap file
}

// Key_Binding is one parsed binding. An empty action is an unbinding
// ("action": null): it removes the same keys in the same context from lower
// layers and earlier entries. context "" is the window root and applies
// everywhere.
Key_Binding :: struct {
	keys:    Key_Sequence,
	key_context: string,
	action:  string,
	arg:     string,
	layer:   Keymap_Layer,
	order:   int, // position in its source
}

// Keymap owns the bindings of one source and every string they use.
Keymap :: struct {
	layer:    Keymap_Layer,
	bindings: [dynamic]Key_Binding,
	arena:    virtual.Arena,
	ready:    bool,
}

Keymap_Error :: struct {
	binding: int,    // index into "bindings", or -1 for the document itself
	message: string, // allocated with the allocator passed to keymap_parse
}

// KEY_NAMES lists every key a keymap can name, in canonical form.
KEY_NAMES := [?]string{
	"a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m",
	"n", "o", "p", "q", "r", "s", "t", "u", "v", "w", "x", "y", "z",
	"0", "1", "2", "3", "4", "5", "6", "7", "8", "9",
	"f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12",
	"f13", "f14", "f15", "f16", "f17", "f18", "f19", "f20", "f21", "f22", "f23", "f24",
	"up", "down", "left", "right", "home", "end", "pageup", "pagedown",
	"enter", "escape", "space", "tab", "backspace", "delete", "insert",
	"minus", "equal", "comma", "period", "slash", "semicolon", "quote",
	"bracketleft", "bracketright", "backslash", "backquote",
}

@(private = "file")
KEY_ALIASES := [?][2]string{
	{"esc", "escape"}, {"return", "enter"}, {"del", "delete"}, {"ins", "insert"},
	{"pgup", "pageup"}, {"pgdn", "pagedown"}, {"page_up", "pageup"}, {"page_down", "pagedown"},
	{"arrowup", "up"}, {"arrowdown", "down"}, {"arrowleft", "left"}, {"arrowright", "right"},
}

// key_name_canonical returns the static canonical name for a key name or
// alias, case-insensitively.
key_name_canonical :: proc(name: string) -> (canonical: string, ok: bool) {
	buf: [32]u8
	if len(name) == 0 || len(name) > len(buf) {
		return "", false
	}
	for i in 0 ..< len(name) {
		c := name[i]
		buf[i] = (c >= 'A' && c <= 'Z') ? c + 32 : c
	}
	lower := string(buf[:len(name)])
	for k in KEY_NAMES {
		if k == lower {
			return k, true
		}
	}
	for a in KEY_ALIASES {
		if a[0] == lower {
			return key_name_canonical(a[1])
		}
	}
	return "", false
}

// The modifier "primary" is Cmd on macOS and Ctrl elsewhere.
primary_key_modifier :: proc() -> Key_Modifier {
	when ODIN_OS == .Darwin {
		return .Cmd
	} else {
		return .Ctrl
	}
}

@(private = "file")
modifier_from_name :: proc(name: string) -> (m: Key_Modifier, ok: bool) {
	NAMES :: [?]struct {
		name: string,
		mod:  Key_Modifier,
		primary: bool,
	}{
		{"ctrl", .Ctrl, false}, {"control", .Ctrl, false},
		{"alt", .Alt, false}, {"option", .Alt, false}, {"opt", .Alt, false},
		{"shift", .Shift, false},
		{"cmd", .Cmd, false}, {"command", .Cmd, false}, {"super", .Cmd, false},
		{"win", .Cmd, false}, {"meta", .Cmd, false}, {"gui", .Cmd, false},
		{"primary", .Ctrl, true}, {"mod", .Ctrl, true},
	}
	for n in NAMES {
		if strings.equal_fold(n.name, name) {
			return n.primary ? primary_key_modifier() : n.mod, true
		}
	}
	return {}, false
}

// keystroke_parse reads one keystroke such as "ctrl-k", "alt+up" or
// "primary-shift-s". Modifiers and the key are joined by '-' or '+'.
// err is "" on success; otherwise it is allocated with allocator.
keystroke_parse :: proc(text: string, allocator := context.allocator) -> (ks: Keystroke, err: string) {
	if len(text) == 0 {
		return {}, fmt.aprint("empty keystroke", allocator = allocator)
	}
	rest := text
	for {
		sep := -1
		for i in 0 ..< len(rest) {
			if rest[i] == '-' || rest[i] == '+' {
				sep = i
				break
			}
		}
		if sep < 0 {
			break
		}
		part := rest[:sep]
		m, ok := modifier_from_name(part)
		if !ok {
			return {}, fmt.aprintf("unknown modifier %q in %q", part, text, allocator = allocator)
		}
		if m in ks.mods {
			return {}, fmt.aprintf("modifier %q repeated in %q", part, text, allocator = allocator)
		}
		ks.mods += {m}
		rest = rest[sep + 1:]
	}
	key, ok := key_name_canonical(rest)
	if !ok {
		return {}, fmt.aprintf("unknown key %q in %q", rest, text, allocator = allocator)
	}
	ks.key = key
	return ks, ""
}

// key_sequence_parse reads space-separated keystrokes ("ctrl-k ctrl-s").
// err is "" on success; otherwise it is allocated with allocator.
key_sequence_parse :: proc(text: string, allocator := context.allocator) -> (seq: Key_Sequence, err: string) {
	rest := strings.trim_space(text)
	if len(rest) == 0 {
		return {}, fmt.aprint("empty keys", allocator = allocator)
	}
	for part in strings.fields_iterator(&rest) {
		if seq.count == KEY_SEQUENCE_MAX {
			return {}, fmt.aprintf("more than %d keystrokes in %q", KEY_SEQUENCE_MAX, text, allocator = allocator)
		}
		ks, e := keystroke_parse(part, allocator)
		if e != "" {
			return {}, e
		}
		seq.strokes[seq.count] = ks
		seq.count += 1
	}
	return seq, ""
}

keystroke_equal :: proc(a, b: Keystroke) -> bool {
	return a.mods == b.mods && a.key == b.key
}

key_sequence_equal :: proc(a, b: Key_Sequence) -> bool {
	if a.count != b.count {
		return false
	}
	for i in 0 ..< a.count {
		if !keystroke_equal(a.strokes[i], b.strokes[i]) {
			return false
		}
	}
	return true
}

// key_sequence_has_prefix reports whether prefix is a strict prefix of seq.
key_sequence_has_prefix :: proc(seq: Key_Sequence, prefix: []Keystroke) -> bool {
	if len(prefix) >= seq.count {
		return false
	}
	for ks, i in prefix {
		if !keystroke_equal(seq.strokes[i], ks) {
			return false
		}
	}
	return true
}

@(private = "file")
KEY_LABELS := [?][2]string{
	{"up", "Up"}, {"down", "Down"}, {"left", "Left"}, {"right", "Right"},
	{"home", "Home"}, {"end", "End"}, {"pageup", "PageUp"}, {"pagedown", "PageDown"},
	{"enter", "Enter"}, {"escape", "Esc"}, {"space", "Space"}, {"tab", "Tab"},
	{"backspace", "Backspace"}, {"delete", "Delete"}, {"insert", "Insert"},
	{"minus", "-"}, {"equal", "="}, {"comma", ","}, {"period", "."}, {"slash", "/"},
	{"semicolon", ";"}, {"quote", "'"}, {"bracketleft", "["}, {"bracketright", "]"},
	{"backslash", "\\"}, {"backquote", "`"},
}

// keystroke_write appends the platform label ("Ctrl+Shift+S", "Cmd+K",
// "Alt+Up"; "Option" for Alt on macOS) to b.
keystroke_write :: proc(b: ^strings.Builder, ks: Keystroke) {
	if .Ctrl in ks.mods {
		strings.write_string(b, "Ctrl+")
	}
	if .Cmd in ks.mods {
		when ODIN_OS == .Darwin {
			strings.write_string(b, "Cmd+")
		} else when ODIN_OS == .Windows {
			strings.write_string(b, "Win+")
		} else {
			strings.write_string(b, "Super+")
		}
	}
	if .Alt in ks.mods {
		when ODIN_OS == .Darwin {
			strings.write_string(b, "Option+")
		} else {
			strings.write_string(b, "Alt+")
		}
	}
	if .Shift in ks.mods {
		strings.write_string(b, "Shift+")
	}
	for l in KEY_LABELS {
		if l[0] == ks.key {
			strings.write_string(b, l[1])
			return
		}
	}
	// Letters upper-case; digits and F-keys as written ("F5").
	for i in 0 ..< len(ks.key) {
		c := ks.key[i]
		strings.write_byte(b, (c >= 'a' && c <= 'z') ? c - 32 : c)
	}
}

// key_sequence_label returns the label of seq ("Ctrl+K Ctrl+S"), allocated
// with allocator.
key_sequence_label :: proc(seq: Key_Sequence, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for i in 0 ..< seq.count {
		if i > 0 {
			strings.write_byte(&b, ' ')
		}
		keystroke_write(&b, seq.strokes[i])
	}
	return strings.to_string(b)
}

// key_sequence_label_buf writes the label of seq into buf and returns the
// written part, truncated to len(buf) bytes (never mid-keystroke).
key_sequence_label_buf :: proc(buf: []u8, seq: Key_Sequence) -> string {
	n := 0
	tmp: [64]u8
	for i in 0 ..< seq.count {
		b := strings.builder_from_bytes(tmp[:])
		if i > 0 {
			strings.write_byte(&b, ' ')
		}
		keystroke_write(&b, seq.strokes[i])
		s := strings.to_string(b)
		if n + len(s) > len(buf) {
			break
		}
		copy(buf[n:], s)
		n += len(s)
	}
	return string(buf[:n])
}

// keymap_destroy frees every binding and string of km.
keymap_destroy :: proc(km: ^Keymap) {
	if km.ready {
		virtual.arena_destroy(&km.arena)
	}
	km^ = {}
}

@(private = "file")
platform_name :: proc() -> string {
	when ODIN_OS == .Darwin {
		return "macos"
	} else when ODIN_OS == .Windows {
		return "windows"
	} else {
		return "linux"
	}
}

// keymap_parse reads keymap JSON:
//
//	{"bindings": [
//	  {"keys": "alt-up", "action": "outline.move_up", "context": "outline"},
//	  {"keys": "up", "action": null, "context": "outline"},
//	  {"keys": "ctrl-k ctrl-s", "action": "app.keymap", "platform": "linux"}
//	]}
//
// "context" (default: the root) and "arg" are optional; "platform" ("linux",
// "macos" or "windows", or a list of them) limits a binding to those
// platforms. On error km is left empty and err describes the first problem;
// err.message is allocated with error_allocator.
keymap_parse :: proc(
	km: ^Keymap,
	data: string,
	layer: Keymap_Layer,
	error_allocator := context.allocator,
) -> (
	err: Keymap_Error,
	ok: bool,
) {
	keymap_destroy(km)
	km.layer = layer
	defer if !ok {
		keymap_destroy(km)
		km.layer = layer
	}
	fail :: proc(index: int, msg: string, allocator: mem.Allocator) -> Keymap_Error {
		m, _ := strings.clone(msg, allocator)
		return {binding = index, message = m}
	}
	OOM :: "out of memory"

	// Every temporary allocation of this call lives in scratch, released on
	// return whatever the outcome; the caller's temp allocator is untouched.
	scratch_arena: virtual.Arena
	if virtual.arena_init_growing(&scratch_arena) != nil {
		return fail(-1, OOM, error_allocator), false
	}
	defer virtual.arena_destroy(&scratch_arena)
	scratch := virtual.arena_allocator(&scratch_arena)

	if virtual.arena_init_growing(&km.arena) != nil {
		return fail(-1, OOM, error_allocator), false
	}
	km.ready = true
	alloc := virtual.arena_allocator(&km.arena)
	km.bindings = make([dynamic]Key_Binding, alloc)

	root, jerr := json.parse_string(data, json.DEFAULT_SPECIFICATION, true, scratch)
	if jerr != nil {
		return fail(-1, fmt.aprintf("not valid JSON: %v", jerr, allocator = scratch), error_allocator), false
	}
	obj, is_obj := root.(json.Object)
	if !is_obj {
		return fail(-1, "the keymap must be a JSON object with a \"bindings\" list", error_allocator), false
	}
	list, has_list := obj["bindings"].(json.Array)
	if !has_list {
		return fail(-1, "missing \"bindings\" list", error_allocator), false
	}
	for entry, i in list {
		e, is_entry := entry.(json.Object)
		if !is_entry {
			return fail(i, "a binding must be an object", error_allocator), false
		}
		for k in e {
			switch k {
			case "keys", "action", "context", "arg", "platform":
			case:
				return fail(i, fmt.aprintf("unknown field %q", k, allocator = scratch), error_allocator), false
			}
		}
		keys_text, has_keys := e["keys"].(json.String)
		if !has_keys {
			return fail(i, "\"keys\" must be a string", error_allocator), false
		}
		seq, perr := key_sequence_parse(keys_text, scratch)
		if perr != "" {
			return fail(i, perr, error_allocator), false
		}
		if _, has_action := e["action"]; !has_action {
			return fail(i, "missing \"action\" (use null to unbind)", error_allocator), false
		}
		action := ""
		#partial switch a in e["action"] {
		case json.String:
			if len(a) == 0 {
				return fail(i, "\"action\" is empty; use null to unbind", error_allocator), false
			}
			action = a
		case json.Null:
		case:
			return fail(i, "\"action\" must be a string or null", error_allocator), false
		}
		ctx := ""
		if c, has := e["context"]; has {
			cs, is_str := c.(json.String)
			if !is_str {
				return fail(i, "\"context\" must be a string", error_allocator), false
			}
			ctx = cs
		}
		arg := ""
		if a, has := e["arg"]; has {
			as, is_str := a.(json.String)
			if !is_str {
				return fail(i, "\"arg\" must be a string", error_allocator), false
			}
			arg = as
		}
		if p, has := e["platform"]; has {
			matches := false
			names: [dynamic]string
			names.allocator = scratch
			#partial switch pv in p {
			case json.String:
				if _, aerr := append(&names, pv); aerr != nil {
					return fail(i, OOM, error_allocator), false
				}
			case json.Array:
				for x in pv {
					xs, is_str := x.(json.String)
					if !is_str {
						return fail(i, "\"platform\" must be a string or a list of strings", error_allocator), false
					}
					if _, aerr := append(&names, xs); aerr != nil {
						return fail(i, OOM, error_allocator), false
					}
				}
			case:
				return fail(i, "\"platform\" must be a string or a list of strings", error_allocator), false
			}
			for n in names {
				switch n {
				case "linux", "macos", "windows":
				case:
					return fail(i, fmt.aprintf("unknown platform %q", n, allocator = scratch), error_allocator), false
				}
				if n == platform_name() {
					matches = true
				}
			}
			if !matches {
				continue
			}
		}
		c_ctx, e1 := strings.clone(ctx, alloc)
		c_action, e2 := strings.clone(action, alloc)
		c_arg, e3 := strings.clone(arg, alloc)
		if e1 != nil || e2 != nil || e3 != nil {
			return fail(i, OOM, error_allocator), false
		}
		if _, aerr := append(&km.bindings, Key_Binding{
			keys        = seq,
			key_context = c_ctx,
			action      = c_action,
			arg         = c_arg,
			layer       = layer,
			order       = i,
		}); aerr != nil {
			return fail(i, OOM, error_allocator), false
		}
	}
	return {}, true
}

// Keymap_Index is the effective binding table of several keymaps, in
// precedence order (highest first), with every shadowed binding and every
// unbinding removed. It borrows the keymaps' strings.
Keymap_Index :: struct {
	bindings: [dynamic]Key_Binding,
}

keymap_index_destroy :: proc(idx: ^Keymap_Index) {
	delete(idx.bindings)
	idx^ = {}
}

// keymap_index_build rebuilds idx from maps (any order). For each context
// and key sequence, the entry from the highest layer wins, and within a
// layer the last entry wins. A winning unbinding leaves nothing. The new
// table is staged: on an allocation error idx keeps its previous contents.
// idx.bindings uses allocator (context.allocator by default).
keymap_index_build :: proc(idx: ^Keymap_Index, maps: []^Keymap, allocator := context.allocator) -> (err: mem.Allocator_Error) {
	total := 0
	for km in maps {
		if km != nil {
			total += len(km.bindings)
		}
	}
	all := make([dynamic]Key_Binding, 0, total, allocator) or_return
	defer delete(all)
	for km in maps {
		if km == nil {
			continue
		}
		for b in km.bindings {
			append(&all, b) or_return
		}
	}
	next := make([dynamic]Key_Binding, 0, total, allocator) or_return
	defer if err != nil {
		delete(next)
	}
	// Highest precedence first: layer descending, then order descending.
	n := len(all)
	for i in 1 ..< max(n, 1) {
		j := i
		for j > 0 && binding_before(all[j], all[j - 1]) {
			all[j], all[j - 1] = all[j - 1], all[j]
			j -= 1
		}
	}
	outer: for b, i in all {
		for prev in all[:i] {
			if prev.key_context == b.key_context && key_sequence_equal(prev.keys, b.keys) {
				continue outer // shadowed by a higher-precedence entry
			}
		}
		if len(b.action) == 0 {
			continue
		}
		append(&next, b) or_return
	}
	delete(idx.bindings)
	idx.bindings = next
	return nil
}

@(private = "file")
binding_before :: proc(a, b: Key_Binding) -> bool {
	if a.layer != b.layer {
		return a.layer > b.layer
	}
	return a.order > b.order
}

// Key_Lookup is the result of matching keystrokes against an index.
Key_Lookup :: struct {
	binding:   Key_Binding, // valid when exact
	exact:     bool,
	depth:     int,  // context depth of the exact match: 0 innermost, len(contexts) root
	longer:    bool, // some binding continues the keystrokes (a sequence prefix)
}

// keymap_lookup matches strokes (a pending prefix plus the newest keystroke)
// for focus inside contexts (innermost first; the root is implicit). A
// binding applies when its context is the root or one of contexts; the
// innermost match wins. known filters actions the app does not declare
// (nil accepts every action). longer reports a longer binding, in a context
// at least as inner as the exact match, that the strokes begin.
keymap_lookup :: proc(
	idx: ^Keymap_Index,
	contexts: []string,
	strokes: []Keystroke,
	known: proc(data: rawptr, action: string) -> bool = nil,
	known_data: rawptr = nil,
) -> (
	res: Key_Lookup,
) {
	res.depth = len(contexts) + 1
	longer_depth := len(contexts) + 1
	for b in idx.bindings {
		d := context_depth(contexts, b.key_context)
		if d < 0 {
			continue
		}
		if known != nil && !known(known_data, b.action) {
			continue
		}
		if b.keys.count == len(strokes) {
			same := true
			for ks, i in strokes {
				if !keystroke_equal(b.keys.strokes[i], ks) {
					same = false
					break
				}
			}
			if same && d < res.depth {
				res.binding = b
				res.exact = true
				res.depth = d
			}
		} else if key_sequence_has_prefix(b.keys, strokes) && d < longer_depth {
			longer_depth = d
		}
	}
	res.longer = longer_depth <= res.depth && longer_depth <= len(contexts)
	if !res.exact {
		res.depth = 0
	}
	return res
}

@(private = "file")
context_depth :: proc(contexts: []string, name: string) -> int {
	if len(name) == 0 {
		return len(contexts)
	}
	for c, i in contexts {
		if c == name {
			return i
		}
	}
	return -1
}

// keymap_binding_for returns the keys that perform action (with arg, when
// match_arg) for focus inside contexts: the binding that would actually
// fire there, innermost context first. With none active, it falls back to
// the action's highest-precedence binding in any context and reports
// active=false.
keymap_binding_for :: proc(
	idx: ^Keymap_Index,
	contexts: []string,
	action: string,
	arg: string = "",
	match_arg := false,
	known: proc(data: rawptr, action: string) -> bool = nil,
	known_data: rawptr = nil,
) -> (
	keys: Key_Sequence,
	active: bool,
	ok: bool,
) {
	best := -1
	best_depth := len(contexts) + 1
	fallback := -1
	for b, i in idx.bindings {
		if b.action != action || (match_arg && b.arg != arg) {
			continue
		}
		if fallback < 0 {
			fallback = i
		}
		d := context_depth(contexts, b.key_context)
		if d < 0 || d >= best_depth {
			continue
		}
		// Only if these keys really perform the action here.
		keys := b.keys
		r := keymap_lookup(idx, contexts, keys.strokes[:keys.count], known, known_data)
		if !r.exact || r.binding.action != b.action || r.binding.arg != b.arg || r.binding.key_context != b.key_context {
			continue
		}
		best = i
		best_depth = d
	}
	if best >= 0 {
		return idx.bindings[best].keys, true, true
	}
	if fallback >= 0 {
		return idx.bindings[fallback].keys, false, true
	}
	return {}, false, false
}
