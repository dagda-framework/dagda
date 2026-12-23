package sdlhost

import "base:runtime"
import "core:crypto/sha2"
import "core:encoding/json"
import "core:mem"
import "core:os"
import "core:sync"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Named actions and keymaps (#178). See docs/keymaps.md.
//
// An action is performed by a key binding, by a menu item or control mapped
// to it in App.action_controls, or by a driver "perform" request. All of
// them reach App.on_action once, with the same Action_Invocation shape.
//
// Bindings come from three layers: Dagda's standard shortcuts
// (STANDARD_KEYMAP), the app's App.keymap, and the user's file at
// App.user_keymap_path, which the host reloads when it changes. A binding
// applies when focus is inside its key context: App.key_contexts names
// elements and scopes, matched against the focused path (#179) from the
// innermost entry outward.
//
// Routing within host_dispatch_key_event:
//   - The standard actions (dagda.save, ...) resolve where the standard menu
//     shortcuts always have: after open menus and popups, before the text
//     field, never while an IME composes and never on key repeat.
//   - A key that continues a pending sequence is taken at the same place, so
//     the second key of "ctrl-k ctrl-s" never reaches a focused field.
//   - Every other binding resolves after the focused text field, Tab and
//     toolbar arrows, undo/redo/paste and focused-button activation, and
//     before App.on_key. A field therefore keeps the keys it edits with.

// Action_Source says what performed an action.
Action_Source :: enum {
	Key,     // a key binding
	Control, // a menu item or element mapped in App.action_controls
	Name,    // a driver "perform" request naming the action
	Palette, // chosen in the command palette or shortcut sheet (#246)
}

// Action_Invocation describes one performance of an action. name, arg and
// strings are borrowed for the call.
Action_Invocation :: struct {
	name:    string,
	arg:     string,
	origin:  Action_Origin, // .Local for keys and local controls, .Driver for drivers
	source:  Action_Source,
	control: dagda.Object_Id, // the menu item or element, when source == .Control
	repeat:  bool,            // a key-repeat event (source == .Key)
}

// Action_Handler performs inv and returns true when the app changed (the
// host rebuilds), like App.handle.
Action_Handler :: #type proc(user_data: rawptr, inv: Action_Invocation) -> bool

// Action_Control maps a menu item or element to the action it performs.
// Activating it (click, Enter/Space, menu choice, driver invoke) calls
// App.on_action instead of App.handle, and the menu row or tooltip shows the
// action's current binding.
Action_Control :: struct {
	id:     dagda.Object_Id,
	action: string,
	arg:    string,
}

// Key_Context names a key context: an element or #179 focus scope by ID.
// Bindings with "context": name apply while that ID is on the focused path.
Key_Context :: struct {
	id:   dagda.Object_Id,
	name: string,
}

// Keymap_Status reports the outcome of loading one keymap source. ok=false
// keeps the previous bindings of that source. error.message and path are
// borrowed for the call.
Keymap_Status :: struct {
	layer: dagda.Keymap_Layer,
	path:  string, // the user keymap file, for the .User layer
	ok:    bool,
	error: dagda.Keymap_Error,
}

// KEYMAP_SEQUENCE_TIMEOUT_MS is how long a started sequence waits for its
// next key. When it expires, an exact binding for the keys so far runs (the
// Ctrl+K of an editor that also binds Ctrl+K Ctrl+C); otherwise nothing.
KEYMAP_SEQUENCE_TIMEOUT_MS :: 1000

// KEYMAP_POLL_MS is how often the host checks the user keymap file.
KEYMAP_POLL_MS :: 250

// The standard shortcuts, as actions. Menu_Shortcut entries map an item to
// one of them; the item is activated exactly as before.
STANDARD_KEYMAP :: `{"bindings": [
	{"keys": "primary-p", "action": "dagda.print"},
	{"keys": "primary-s", "action": "dagda.save"},
	{"keys": "primary-f", "action": "dagda.find"},
	{"keys": "primary-n", "action": "dagda.new"},
	{"keys": "primary-o", "action": "dagda.open"},
	{"keys": "primary-shift-s", "action": "dagda.save_as"},
	{"keys": "primary-b", "action": "dagda.bold"},
	{"keys": "primary-i", "action": "dagda.italic"},
	{"keys": "primary-u", "action": "dagda.underline"},
	{"keys": "primary-shift-p", "action": "dagda.show_palette"},
	{"keys": "primary-slash", "action": "dagda.show_keymap"}
]}`

@(private = "package")
STANDARD_ACTIONS := [?]struct {
	name:     string,
	shortcut: Standard_Shortcut,
	label:    string,
}{
	{"dagda.print", .Print, "Print"},
	{"dagda.save", .Save, "Save"},
	{"dagda.find", .Find, "Find"},
	{"dagda.new", .New, "New"},
	{"dagda.open", .Open, "Open"},
	{"dagda.save_as", .Save_As, "Save As"},
	{"dagda.bold", .Bold, "Bold"},
	{"dagda.italic", .Italic, "Italic"},
	{"dagda.underline", .Underline, "Underline"},
}

@(private = "package")
standard_action_shortcut :: proc(name: string) -> (sc: Standard_Shortcut, ok: bool) {
	if !strings.has_prefix(name, "dagda.") {
		return .None, false
	}
	for s in STANDARD_ACTIONS {
		if s.name == name {
			return s.shortcut, true
		}
	}
	return .None, false
}

@(private = "package")
standard_action_name :: proc(sc: Standard_Shortcut) -> string {
	for s in STANDARD_ACTIONS {
		if s.shortcut == sc {
			return s.name
		}
	}
	return ""
}

@(private = "package")
Keymap_Label :: struct {
	keys: dagda.Key_Sequence,
	text: string,
}

// The standard layer, its index and every binding label are process-wide:
// built once on first use, never freed (bounded: one entry per distinct key
// sequence ever shown). A host that adds no App.keymap and no user file
// allocates nothing of its own.
@(private = "package")
keymap_global: struct {
	once:     sync.Once,
	standard: dagda.Keymap,
	index:    dagda.Keymap_Index,
	mu:       sync.Mutex,
	labels:   [dynamic]Keymap_Label,
}

@(private = "package")
keymap_global_init :: proc() {
	sync.once_do(&keymap_global.once, proc() {
		context.allocator = runtime.heap_allocator()
		g := &keymap_global
		_, ok := dagda.keymap_parse(&g.standard, STANDARD_KEYMAP, .Standard)
		assert(ok, "STANDARD_KEYMAP must parse")
		maps := [1]^dagda.Keymap{&g.standard}
		_ = dagda.keymap_index_build(&g.index, maps[:])
		g.labels.allocator = runtime.heap_allocator()
	})
}

@(private = "package")
Keymap_State :: struct {
	app:    dagda.Keymap,
	user:   dagda.Keymap,
	index:  dagda.Keymap_Index, // standard + app + user; used when custom
	custom: bool,               // an app or user layer is loaded

	app_source: string, // the App.keymap text last parsed (borrowed from App)

	user_path:      string, // the path last loaded (borrowed from App)
	user_state:     Keymap_File_State,
	user_hash:      [sha2.DIGEST_SIZE_256]u8,
	user_next_poll: u64,

	pending:          [dagda.KEY_SEQUENCE_MAX]dagda.Keystroke,
	pending_count:    int,
	pending_deadline: u64,
	fallback:         dagda.Key_Binding,
	has_fallback:     bool,
	// The focused path when the sequence started. A sequence (and its
	// fallback) belongs to that focus: any change cancels it unrun.
	pending_path:     dagda.Focus_Path,
	pending_focused:  bool,

	app_synced: bool,
}

// keymap_index returns the bindings in effect for h.
@(private = "package")
keymap_index :: proc(h: ^Host) -> ^dagda.Keymap_Index {
	keymap_global_init()
	if h.keymap.custom {
		return &h.keymap.index
	}
	return &keymap_global.index
}

@(private = "package")
keymap_state_destroy :: proc(k: ^Keymap_State) {
	dagda.keymap_destroy(&k.app)
	dagda.keymap_destroy(&k.user)
	dagda.keymap_index_destroy(&k.index)
	k^ = {}
}

@(private = "package")
keymap_report :: proc(h: ^Host, st: Keymap_Status) {
	if h.app.on_keymap_status != nil {
		h.app.on_keymap_status(h.app.user_data, st)
	}
}

// keymap_stage_layer parses data for layer into a new keymap and rebuilds
// a new index from it and the other current layers. Only when both succeed
// does it replace the layer and the index; otherwise the previous keymap,
// index, shortcuts and labels stay in use.
@(private = "package")
keymap_stage_layer :: proc(h: ^Host, layer: dagda.Keymap_Layer, data: string, path: string = "") -> bool {
	assert(layer != .Standard)
	keymap_global_init()
	k := &h.keymap
	next: dagda.Keymap
	err, ok := dagda.keymap_parse(&next, data, layer)
	defer delete(err.message)
	if !ok {
		keymap_report(h, {layer = layer, path = path, ok = false, error = err})
		return false
	}
	maps: [3]^dagda.Keymap = {&keymap_global.standard, &k.app, &k.user}
	maps[int(layer)] = &next
	idx: dagda.Keymap_Index
	if dagda.keymap_index_build(&idx, maps[:]) != nil {
		dagda.keymap_destroy(&next)
		dagda.keymap_index_destroy(&idx)
		keymap_report(h, {layer = layer, path = path, ok = false, error = {binding = -1, message = "out of memory"}})
		return false
	}
	old := layer == .App ? &k.app : &k.user
	dagda.keymap_destroy(old)
	old^ = next
	dagda.keymap_index_destroy(&k.index)
	k.index = idx
	k.custom = true
	keymap_cancel_pending(h)
	keymap_report(h, {layer = layer, path = path, ok = true})
	return true
}

// keymap_clear_layer empties a layer (no App.keymap, or the user file
// removed), staged like keymap_stage_layer.
@(private = "package")
keymap_clear_layer :: proc(h: ^Host, layer: dagda.Keymap_Layer) -> bool {
	return keymap_stage_layer(h, layer, `{"bindings": []}`)
}

// keymap_sync_app_layer (re)parses App.keymap the first time and whenever
// the app points it at different text. Called on every rebuild.
@(private = "package")
keymap_sync_app_layer :: proc(h: ^Host) {
	k := &h.keymap
	src := h.app.keymap
	if k.app_synced && raw_data(src) == raw_data(k.app_source) && len(src) == len(k.app_source) {
		return
	}
	k.app_synced = true
	k.app_source = src
	if len(src) == 0 {
		if k.custom && len(k.app.bindings) > 0 {
			_ = keymap_clear_layer(h, .App)
		}
	} else {
		_ = keymap_stage_layer(h, .App, src)
	}
}

@(private = "package")
Keymap_File_State :: enum { Unloaded, Found, Missing, Error }

@(private = "file")
keymap_content_digest :: proc(data: []u8) -> (digest: [sha2.DIGEST_SIZE_256]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sha2.final(&ctx, digest[:])
	return
}

// keymap_poll_user reloads App.user_keymap_path when its contents changed,
// at most every KEYMAP_POLL_MS. A missing file is an empty user layer; an
// unreadable or invalid one keeps the last good user bindings. Returns true
// when the bindings changed.
@(private = "package")
keymap_poll_user :: proc(h: ^Host, now: u64, force := false) -> bool {
	k := &h.keymap
	path := h.app.user_keymap_path
	if !force && now < k.user_next_poll && path == k.user_path {
		return false
	}
	k.user_next_poll = now + KEYMAP_POLL_MS
	if len(path) == 0 {
		if len(k.user_path) > 0 {
			k.user_path = ""
			k.user_state = .Unloaded
			k.user_hash = {}
			if k.custom && len(k.user.bindings) > 0 {
				return keymap_clear_layer(h, .User)
			}
		}
		return false
	}
	data, rerr := os.read_entire_file_from_path(path, context.allocator)
	if rerr != nil {
		if rerr == os.General_Error.Not_Exist {
			if !force && path == k.user_path && k.user_state == .Missing {
				return false
			}
			k.user_path = path
			k.user_state = .Missing
			k.user_hash = {}
			if k.custom && len(k.user.bindings) > 0 {
				return keymap_clear_layer(h, .User)
			}
			return false
		}
		// Unreadable (permissions, I/O): keep the last good user bindings
		// and retry at the next poll, reporting once per unreadable stretch.
		if force || path != k.user_path || k.user_state != .Error {
			keymap_report(h, {layer = .User, path = path, ok = false, error = {binding = -1, message = "cannot read the keymap file"}})
		}
		k.user_path = path
		k.user_state = .Error
		k.user_hash = {}
		return false
	}
	defer delete(data)
	digest := keymap_content_digest(data)
	if !force && path == k.user_path && k.user_state == .Found && digest == k.user_hash {
		return false
	}
	k.user_path = path
	k.user_state = .Found
	k.user_hash = digest
	return keymap_stage_layer(h, .User, string(data), path)
}

// keymap_wait_ms bounds the event wait so a pending sequence times out and
// the user file is polled on time.
@(private = "package")
keymap_wait_ms :: proc(h: ^Host, now: u64, wait: i32) -> i32 {
	w := wait
	k := &h.keymap
	if k.pending_count > 0 {
		left := k.pending_deadline > now ? i32(k.pending_deadline - now) : 0
		w = min(w, left)
	}
	if len(h.app.user_keymap_path) > 0 || len(k.user_path) > 0 {
		left := k.user_next_poll > now ? i32(k.user_next_poll - now) : 0
		w = min(w, left)
	}
	return max(w, 0)
}

// keymap_tick expires a pending sequence (running its fallback binding) and
// polls the user keymap. Returns true when the app needs a rebuild.
@(private = "package")
keymap_tick :: proc(h: ^Host, now: u64) -> (rebuild: bool) {
	k := &h.keymap
	if k.pending_count > 0 && !keymap_pending_valid(h) {
		// Focus moved, a composition began or a menu opened: the sequence
		// and its fallback belonged to the old state; nothing runs.
		keymap_cancel_pending(h)
		h.needs_redraw = true
	}
	if k.pending_count > 0 && now >= k.pending_deadline {
		fb, has := k.fallback, k.has_fallback
		keymap_cancel_pending(h)
		if has {
			_, rebuild = keymap_run_binding(h, fb, false)
		}
	}
	if keymap_poll_user(h, now) {
		rebuild = true // labels may change
	}
	return rebuild
}

// keymap_pending_valid reports whether a started sequence may still
// continue or run its fallback: focus is on the same path, no IME composes
// and no menu is open.
@(private = "package")
keymap_pending_valid :: proc(h: ^Host) -> bool {
	k := &h.keymap
	if k.pending_count == 0 || menu_is_composing(h) || menu_is_open(&h.menu) {
		return false
	}
	path, focused := host_focus_path(h)
	if focused != k.pending_focused || path.count != k.pending_path.count {
		return false
	}
	for e, i in path.entries[:path.count] {
		if e.id != k.pending_path.entries[i].id || e.is_scope != k.pending_path.entries[i].is_scope {
			return false
		}
	}
	return true
}

@(private = "package")
keymap_cancel_pending :: proc(h: ^Host) {
	k := &h.keymap
	k.pending_count = 0
	k.has_fallback = false
	k.fallback = {}
	k.pending_path = {}
	k.pending_focused = false
}

// keymap_contexts writes the key context names on the focused path into
// buf, innermost first.
@(private = "package")
keymap_contexts :: proc(h: ^Host, buf: []string) -> []string {
	if len(h.app.key_contexts) == 0 {
		return buf[:0]
	}
	path, focused := host_focus_path(h)
	if !focused {
		return buf[:0]
	}
	n := 0
	for e in path.entries[:path.count] {
		for kc in h.app.key_contexts {
			if kc.id == e.id && len(kc.name) > 0 && n < len(buf) {
				buf[n] = kc.name
				n += 1
				break
			}
		}
	}
	return buf[:n]
}

@(private = "package")
KEYMAP_CONTEXTS_MAX :: dagda.FOCUS_PATH_MAX

// keymap_action_known: standard actions are known while a menu item claims
// their shortcut without conflict; app actions while App.actions declares
// them and App.on_action is set.
@(private = "package")
keymap_action_known :: proc(data: rawptr, action: string) -> bool {
	return keymap_resolve_action((^Host)(data), action).kind != .Unknown
}

Keymap_Action_Kind :: enum {
	Unknown,  // not performable: undeclared, no App.on_action, or a standard action no menu item claims
	App,      // declared in App.actions, performed by App.on_action
	Standard, // a dagda.* action, performed by activating the menu item that claims it
	Host,     // dagda.show_palette or dagda.show_keymap, while App.command_palette is enabled (#246)
}

Keymap_Action_Target :: struct {
	kind:    Keymap_Action_Kind,
	enabled: bool,
	item:    dagda.Object_Id, // .Standard: the claiming menu item
}

// keymap_resolve_action is the one answer to "can this action run, and
// how": keys, mapped controls and menu items, driver perform and the
// actions listing all use it.
@(private = "package")
keymap_resolve_action :: proc(h: ^Host, name: string) -> Keymap_Action_Target {
	if h == nil {
		return {}
	}
	if _, host := palette_host_action(name); host {
		if !h.app.command_palette.enabled {
			return {}
		}
		return {kind = .Host, enabled = true}
	}
	if sc, std := standard_action_shortcut(name); std {
		item, bound := menu_resolve_shortcut(h, sc)
		if !bound {
			return {}
		}
		// Known exactly while a menu item claims it, as the built-in
		// shortcut always was (labels and conflict suppression unchanged).
		// Performing it chooses that item.
		id := item.info.id
		enabled := item.enabled
		if c, mapped := action_control_of(h, id); mapped {
			if _, cstd := standard_action_shortcut(c.action); !cstd {
				// The item stands for an app action: it runs only when
				// that action can (app actions never recurse).
				t := keymap_resolve_action(h, c.action)
				enabled = enabled && t.kind == .App && t.enabled
			}
		}
		return {kind = .Standard, enabled = enabled, item = id}
	}
	if h.app.on_action == nil {
		return {}
	}
	a, declared := keymap_find_action(h, name)
	if !declared {
		return {}
	}
	return {kind = .App, enabled = !a.disabled}
}

// keymap_perform runs inv.name if it resolves. A known but disabled action
// is consumed without running.
@(private = "package")
keymap_perform :: proc(h: ^Host, inv: Action_Invocation) -> (consumed: bool, rebuild: bool) {
	t := keymap_resolve_action(h, inv.name)
	switch t.kind {
	case .Unknown:
		return false, false
	case .App:
		if !t.enabled {
			return true, false
		}
		return true, keymap_invoke(h, inv)
	case .Standard:
		if !t.enabled {
			return true, false
		}
		return true, menu_item_perform(h, t.item, inv)
	case .Host:
		surface, _ := palette_host_action(inv.name)
		_ = palette_open(h, surface)
		return true, false
	}
	return false, false
}

// menu_item_perform activates a standard action's menu item as choosing it
// would: an item mapped to an app action runs that action; otherwise
// App.handle gets the item. It never resolves a standard action again, so
// an item mapped to its own standard action cannot recurse.
@(private = "package")
menu_item_perform :: proc(h: ^Host, item: dagda.Object_Id, inv: Action_Invocation) -> bool {
	if c, mapped := action_control_of(h, item); mapped {
		if _, std := standard_action_shortcut(c.action); !std {
			next := inv
			next.name = c.action
			next.arg = c.arg
			next.control = item
			_, rebuild := keymap_perform(h, next)
			return rebuild
		}
	}
	d := Action_Dispatch{handler = h.app.handle, user_data = h.app.user_data, origin = inv.origin, host = h}
	return action_dispatch_handle(&d, h, item, .Activate)
}

@(private = "package")
keymap_standard_only :: proc(data: rawptr, action: string) -> bool {
	_, host := palette_host_action(action)
	if _, std := standard_action_shortcut(action); !std && !host {
		return false
	}
	return keymap_action_known(data, action)
}

@(private = "package")
keymap_find_action :: proc(h: ^Host, name: string) -> (a: dagda.Named_Action, ok: bool) {
	for x in h.app.actions {
		if x.name == name {
			return x, true
		}
	}
	return {}, false
}

// keystroke_from_event converts a key press to a keystroke; ok=false for
// modifier keys and keys a keymap cannot name.
@(private = "package")
keystroke_from_event :: proc(ev: ^sdl.Event) -> (ks: dagda.Keystroke, ok: bool) {
	if ev.type != .KEY_DOWN {
		return {}, false
	}
	k := ev.key.key
	name := ""
	switch {
	case k >= sdl.K_A && k <= sdl.K_Z:
		name = dagda.KEY_NAMES[int(k - sdl.K_A)]
	case k >= sdl.K_0 && k <= sdl.K_9:
		name = dagda.KEY_NAMES[26 + int(k - sdl.K_0)]
	case k >= sdl.K_F1 && k <= sdl.K_F12:
		name = dagda.KEY_NAMES[36 + int(k - sdl.K_F1)]
	case k >= sdl.K_F13 && k <= sdl.K_F24:
		name = dagda.KEY_NAMES[48 + int(k - sdl.K_F13)]
	case:
		switch k {
		case sdl.K_UP:                     name = "up"
		case sdl.K_DOWN:                   name = "down"
		case sdl.K_LEFT:                   name = "left"
		case sdl.K_RIGHT:                  name = "right"
		case sdl.K_HOME:                   name = "home"
		case sdl.K_END:                    name = "end"
		case sdl.K_PAGEUP:                 name = "pageup"
		case sdl.K_PAGEDOWN:               name = "pagedown"
		case sdl.K_RETURN, sdl.K_KP_ENTER: name = "enter"
		case sdl.K_ESCAPE:                 name = "escape"
		case sdl.K_SPACE:                  name = "space"
		case sdl.K_TAB:                    name = "tab"
		case sdl.K_BACKSPACE:              name = "backspace"
		case sdl.K_DELETE:                 name = "delete"
		case sdl.K_INSERT:                 name = "insert"
		case sdl.K_MINUS:                  name = "minus"
		case sdl.K_EQUALS:                 name = "equal"
		case sdl.K_COMMA:                  name = "comma"
		case sdl.K_PERIOD:                 name = "period"
		case sdl.K_SLASH:                  name = "slash"
		case sdl.K_SEMICOLON:              name = "semicolon"
		case sdl.K_APOSTROPHE:             name = "quote"
		case sdl.K_LEFTBRACKET:            name = "bracketleft"
		case sdl.K_RIGHTBRACKET:           name = "bracketright"
		case sdl.K_BACKSLASH:              name = "backslash"
		case sdl.K_GRAVE:                  name = "backquote"
		case:
			return {}, false
		}
	}
	ks.key = name
	mod := ev.key.mod
	if mod & sdl.KMOD_CTRL != {}  { ks.mods += {.Ctrl} }
	if mod & sdl.KMOD_ALT != {}   { ks.mods += {.Alt} }
	if mod & sdl.KMOD_SHIFT != {} { ks.mods += {.Shift} }
	if mod & sdl.KMOD_GUI != {}   { ks.mods += {.Cmd} }
	return ks, true
}

// keymap_lookup_event matches the pending keys plus ks in the current
// contexts.
@(private = "package")
keymap_lookup_event :: proc(h: ^Host, ks: dagda.Keystroke, known: proc(rawptr, string) -> bool) -> dagda.Key_Lookup {
	k := &h.keymap
	strokes: [dagda.KEY_SEQUENCE_MAX]dagda.Keystroke
	n := 0
	for i in 0 ..< k.pending_count {
		strokes[n] = k.pending[i]
		n += 1
	}
	if n >= len(strokes) {
		return {}
	}
	strokes[n] = ks
	n += 1
	ctx_buf: [KEYMAP_CONTEXTS_MAX]string
	contexts := keymap_contexts(h, ctx_buf[:])
	return dagda.keymap_lookup(keymap_index(h), contexts, strokes[:n], known, h)
}

@(private = "package")
keymap_push_pending :: proc(h: ^Host, ks: dagda.Keystroke, r: dagda.Key_Lookup) {
	k := &h.keymap
	if k.pending_count < len(k.pending) {
		k.pending[k.pending_count] = ks
		k.pending_count += 1
	}
	k.pending_deadline = host_clock_now(h) + KEYMAP_SEQUENCE_TIMEOUT_MS
	k.pending_path, k.pending_focused = host_focus_path(h)
	k.has_fallback = r.exact
	k.fallback = r.binding
	h.needs_redraw = true
}

// keymap_handle_early runs at the standard-shortcut stage (see the routing
// note above). consumed stops dispatch.
@(private = "package")
keymap_handle_early :: proc(h: ^Host, ev: ^sdl.Event) -> (consumed: bool, rebuild: bool) {
	k := &h.keymap
	if ev.type != .KEY_DOWN {
		return false, false
	}
	if menu_is_composing(h) {
		keymap_cancel_pending(h)
		return false, false
	}
	ks, named := keystroke_from_event(ev)
	if k.pending_count > 0 && !keymap_pending_valid(h) {
		keymap_cancel_pending(h) // started under another focus: drop it unrun
	}
	if k.pending_count > 0 {
		if !named {
			return false, false // a modifier press keeps the sequence going
		}
		if ev.key.repeat {
			return true, false
		}
		r := keymap_lookup_event(h, ks, keymap_action_known)
		if r.longer {
			keymap_push_pending(h, ks, r)
			return true, false
		}
		fb, has_fb := k.fallback, k.has_fallback
		keymap_cancel_pending(h)
		if r.exact {
			return keymap_run_binding(h, r.binding, false)
		}
		if has_fb {
			// The keys so far were a command after all; this key starts over.
			_, rebuild = keymap_run_binding(h, fb, false)
			c, rb := keymap_handle_early(h, ev)
			return c, rebuild || rb
		}
		// Not a command: the key is spent, as in other editors.
		h.needs_redraw = true
		return true, false
	}
	if !named || ev.key.repeat {
		return false, false
	}
	r := keymap_lookup_event(h, ks, keymap_standard_only)
	if r.longer {
		full := keymap_lookup_event(h, ks, keymap_action_known)
		keymap_push_pending(h, ks, full)
		return true, false
	}
	if r.exact {
		return keymap_run_binding(h, r.binding, false)
	}
	return false, false
}

// keymap_id_has_context reports whether id itself is named as context_name in
// App.key_contexts (as opposed to inheriting context_name from an enclosing
// focus scope).
@(private = "package")
keymap_id_has_context :: proc(h: ^Host, id: dagda.Object_Id, context_name: string) -> bool {
	if id == 0 || len(context_name) == 0 {
		return false
	}
	for kc in h.app.key_contexts {
		if kc.id == id && kc.name == context_name {
			return true
		}
	}
	return false
}

// keymap_field_scoped_stroke reports the focused-field chords (#289, #437) an
// app can claim through a key_contexts binding before text editing handles
// them: unmodified Escape, Enter, Shift+Enter, Up, Down, PageUp, and PageDown.
@(private = "package")
keymap_field_scoped_stroke :: proc(ks: dagda.Keystroke) -> bool {
	switch ks.key {
	case "escape", "up", "down", "pageup", "pagedown":
		return ks.mods == {}
	case "enter":
		return ks.mods == {} || ks.mods == {.Shift}
	}
	return false
}

// keymap_scoped_stroke reports the chords #251 and #289 let an app claim
// before default focus traversal and focused-text handling: Tab / Shift+Tab,
// Ctrl+Enter (Cmd+Enter on any platform that sends it), and — inside a focused
// field — unmodified Escape, Enter, and Shift+Enter. Alt chords and every
// other key are never scoped.
@(private = "package")
keymap_scoped_stroke :: proc(ks: dagda.Keystroke) -> bool {
	if keymap_field_scoped_stroke(ks) {
		return true
	}
	switch ks.key {
	case "tab":
		return ks.mods == {} || ks.mods == {.Shift}
	case "enter":
		return ks.mods == {.Ctrl} || ks.mods == {.Cmd}
	}
	return false
}

// keymap_handle_scoped runs after menus, popups, tooltips, KeyTips, command
// palette, pointer cancel and spelling (which keep precedence) and before
// focused-text handling, focus traversal and the late keymap. It performs only
// a complete single-stroke binding for a scoped chord that is active in the
// current focus contexts; anything else — no binding, a binding inactive in
// this context, a longer sequence, an active IME composition, an active text
// drag on Escape, or a pending sequence — falls through untouched, so
// unclaimed Tab keeps traversal and multiline indentation, unclaimed
// Ctrl+Enter keeps its text behaviour, and unclaimed Escape / Enter /
// Shift+Enter keep their text and button behaviour.
@(private = "package")
keymap_handle_scoped :: proc(h: ^Host, ev: ^sdl.Event) -> (consumed: bool, rebuild: bool) {
	if ev.type != .KEY_DOWN || len(keymap_index(h).bindings) == 0 {
		return false, false
	}
	if dagda.is_composing(&h.text_edit.session) || h.keymap.pending_count > 0 {
		return false, false
	}
	ks, named := keystroke_from_event(ev)
	if !named || !keymap_scoped_stroke(ks) {
		return false, false
	}
	field_scoped := keymap_field_scoped_stroke(ks)
	if field_scoped {
		// Field-scoped Escape, Enter and Shift+Enter (#289) only intercept
		// inside a focused text field. Unfocused fields and focused buttons
		// fall through to button activation and the late keymap unchanged.
		if !h.text_edit.focused {
			return false, false
		}
		// Escape cancels an active text drag before reaching any app binding.
		if ks.key == "escape" && h.text_edit.dragging {
			return false, false
		}
	}
	r := keymap_lookup_event(h, ks, keymap_action_known)
	if !r.exact || r.binding.keys.count != 1 {
		return false, false
	}
	if field_scoped {
		// Require an explicit key_contexts binding so unscoped global Escape
		// or Enter bindings never hijack a focused text field.
		if len(r.binding.key_context) == 0 {
			return false, false
		}
		// In a multiline field, Enter, Shift+Enter, Up, Down, PageUp, and
		// PageDown keep paragraph/line editing unless the app explicitly
		// attached the matched context to the multiline field itself.
		if (ks.key == "enter" || ks.key == "up" || ks.key == "down" || ks.key == "pageup" || ks.key == "pagedown") &&
		   text_edit_is_multiline(h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets, h.text_edit.active_id) &&
		   !keymap_id_has_context(h, h.text_edit.active_id, r.binding.key_context) {
			return false, false
		}
	}
	return keymap_run_binding(h, r.binding, ev.key.repeat)
}

// keymap_handle_late runs just before App.on_key for keys nothing earlier
// took.
@(private = "package")
keymap_handle_late :: proc(h: ^Host, ev: ^sdl.Event) -> (consumed: bool, rebuild: bool) {
	if ev.type != .KEY_DOWN || len(keymap_index(h).bindings) == 0 {
		return false, false
	}
	ks, named := keystroke_from_event(ev)
	if !named {
		return false, false
	}
	r := keymap_lookup_event(h, ks, keymap_action_known)
	if ev.key.repeat {
		// Repeats re-run single-key commands; they never start sequences.
		if r.exact && r.binding.keys.count == 1 {
			if _, std := standard_action_shortcut(r.binding.action); !std {
				return keymap_run_binding(h, r.binding, true)
			}
		}
		return false, false
	}
	if r.longer {
		keymap_push_pending(h, ks, r)
		return true, false
	}
	if r.exact {
		return keymap_run_binding(h, r.binding, false)
	}
	return false, false
}

// keymap_run_binding performs a matched binding. A disabled action, or a
// standard action whose menu item is disabled, still consumes the key.
@(private = "package")
keymap_run_binding :: proc(h: ^Host, b: dagda.Key_Binding, repeat: bool) -> (consumed: bool, rebuild: bool) {
	return keymap_perform(h, {name = b.action, arg = b.arg, origin = .Local, source = .Key, repeat = repeat})
}

// keymap_invoke calls App.on_action with the same host-thread scope as
// App.handle.
@(private = "package")
keymap_invoke :: proc(h: ^Host, inv: Action_Invocation) -> bool {
	if h.app.on_action == nil {
		return false
	}
	prev_host := dispatch_host
	dispatch_host = h
	defer dispatch_host = prev_host
	prev := dispatch_action_origin
	dispatch_action_origin = inv.origin
	defer dispatch_action_origin = prev
	scope := focus_restore_enter(true)
	rebuild := h.app.on_action(h.app.user_data, inv)
	if h.text_cmd_needs_rebuild {
		h.text_cmd_needs_rebuild = false
		rebuild = true
	}
	focus_restore_leave(scope, rebuild)
	return rebuild
}

// action_control_of returns the action App.action_controls maps id to.
@(private = "package")
action_control_of :: proc(h: ^Host, id: dagda.Object_Id) -> (c: Action_Control, ok: bool) {
	if h == nil {
		return {}, false
	}
	for x in h.app.action_controls {
		if x.id == id && len(x.action) > 0 {
			return x, true
		}
	}
	return {}, false
}

// action_control_activate performs the action mapped to control id, from a
// click, keyboard activation, menu choice or driver invoke. handled=false
// leaves the activation to App.handle (no mapping).
@(private = "package")
action_control_activate :: proc(h: ^Host, id: dagda.Object_Id, origin: Action_Origin) -> (handled: bool, rebuild: bool) {
	c, ok := action_control_of(h, id)
	if !ok {
		return false, false
	}
	// The menu item that claims a standard action, mapped to that same
	// action, is just that item: App.handle gets it.
	if _, std := standard_action_shortcut(c.action); std {
		if t := keymap_resolve_action(h, c.action); t.kind == .Standard && t.item == id {
			return false, false
		}
	}
	// A mapped control always means its action. One that cannot run now
	// (undeclared, withdrawn, disabled) does nothing; it never falls back
	// to App.handle.
	_, rebuild = keymap_perform(h, {name = c.action, arg = c.arg, origin = origin, source = .Control, control = id})
	return true, rebuild
}

// keymap_label returns the stable label text for keys.
@(private = "package")
keymap_label :: proc(h: ^Host, keys: dagda.Key_Sequence) -> string {
	_ = h
	keymap_global_init()
	g := &keymap_global
	sync.mutex_guard(&g.mu)
	for l in g.labels {
		if dagda.key_sequence_equal(l.keys, keys) {
			return l.text
		}
	}
	buf: [128]u8
	text, err := strings.clone(dagda.key_sequence_label_buf(buf[:], keys), runtime.heap_allocator())
	if err != nil {
		return ""
	}
	if _, aerr := append(&g.labels, Keymap_Label{keys, text}); aerr != nil {
		delete(text, runtime.heap_allocator())
		return ""
	}
	return text
}

// keymap_action_label returns the label of the binding that performs
// action (with arg) in the current focus contexts, or "" when none is
// active there.
@(private = "package")
keymap_action_label :: proc(h: ^Host, action: string, arg: string, match_arg: bool) -> string {
	ctx_buf: [KEYMAP_CONTEXTS_MAX]string
	contexts := keymap_contexts(h, ctx_buf[:])
	keys, active, found := dagda.keymap_binding_for(keymap_index(h), contexts, action, arg, match_arg, keymap_action_known, h)
	if !found || !active {
		return ""
	}
	return keymap_label(h, keys)
}

// keymap_control_label is the binding label for a menu item or control
// mapped in App.action_controls, or "".
@(private = "package")
keymap_control_label :: proc(h: ^Host, id: dagda.Object_Id) -> string {
	c, ok := action_control_of(h, id)
	if !ok {
		return ""
	}
	return keymap_action_label(h, c.action, c.arg, true)
}

// keymap_pending_label is the label of a started sequence ("Ctrl+K"), or "".
@(private = "package")
keymap_pending_label :: proc(h: ^Host) -> string {
	k := &h.keymap
	if k.pending_count == 0 {
		return ""
	}
	seq: dagda.Key_Sequence
	for i in 0 ..< k.pending_count {
		seq.strokes[i] = k.pending[i]
	}
	seq.count = k.pending_count
	return keymap_label(h, seq)
}


// Driver discovery (#178):
//   {"op":"actions"}  -> the actions an agent can perform, with the binding
//                        active for the current focus, every binding, the
//                        key contexts on the focused path and any started
//                        sequence (Read).
//   {"op":"perform","action":NAME[,"arg":ARG]} -> performs it, through the
//                        same App.on_action call as a key or control
//                        (origin .Driver, source .Name) (Mutate).
@(private = "package")
keymap_register_ops :: proc(srv: ^driver.Server, h: ^Host) -> driver.Host_Op_Error {
	if srv == nil || h == nil {
		return .Invalid
	}
	if err := driver.server_register_op(srv, {name = "actions", access = .Read, ctx = h, handle = keymap_driver_op}); err != .None {
		return err
	}
	return driver.server_register_op(srv, {name = "perform", access = .Mutate, ctx = h, handle = keymap_driver_op})
}

@(private = "package")
keymap_driver_op :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (reply: string, applied: bool) {
	_ = frame
	h := (^Host)(ctx)
	if h == nil {
		return driver.reply_error("Host_Unavailable"), false
	}
	if req.op == "actions" {
		return keymap_actions_json(h), false
	}
	name, has_name := driver.get_string(req.obj, "action")
	if !has_name || len(name) == 0 {
		return driver.reply_error("Missing_Action"), false
	}
	arg := ""
	if v, has := req.obj["arg"]; has {
		s, is_str := v.(json.String)
		if !is_str {
			return driver.reply_error("Invalid_Arg"), false
		}
		arg = s
	}
	t := keymap_resolve_action(h, name)
	if t.kind == .Unknown {
		return driver.reply_error("Unknown_Action"), false
	}
	if !t.enabled {
		return driver.reply_error("Action_Disabled"), false
	}
	_, done := keymap_perform(h, {name = name, arg = arg, origin = .Driver, source = .Name})
	b := strings.builder_make()
	strings.write_string(&b, "{\"ok\":true,\"action\":")
	driver.write_json_string(&b, name)
	strings.write_string(&b, ",\"applied\":")
	strings.write_string(&b, done ? "true" : "false")
	strings.write_byte(&b, '}')
	return strings.to_string(b), done
}

@(private = "package")
keymap_actions_json :: proc(h: ^Host) -> string {
	ctx_buf: [KEYMAP_CONTEXTS_MAX]string
	contexts := keymap_contexts(h, ctx_buf[:])
	idx := keymap_index(h)
	b := strings.builder_make()
	strings.write_string(&b, "{\"ok\":true,\"contexts\":[")
	for c, i in contexts {
		if i > 0 { strings.write_byte(&b, ',') }
		driver.write_json_string(&b, c)
	}
	strings.write_string(&b, "],\"pending\":")
	if p := keymap_pending_label(h); len(p) > 0 {
		driver.write_json_string(&b, p)
	} else {
		strings.write_string(&b, "null")
	}
	strings.write_string(&b, ",\"actions\":[")
	first := true
	write_action :: proc(b: ^strings.Builder, h: ^Host, idx: ^dagda.Keymap_Index, contexts: []string, name, label: string, enabled: bool, item: Maybe(dagda.Object_Id), first: ^bool) {
		if !first^ { strings.write_byte(b, ',') }
		first^ = false
		strings.write_string(b, "{\"name\":")
		driver.write_json_string(b, name)
		strings.write_string(b, ",\"label\":")
		driver.write_json_string(b, label)
		strings.write_string(b, ",\"enabled\":")
		strings.write_string(b, enabled ? "true" : "false")
		// Each menu item or control that performs the action, with the
		// shortcut text its menu row or tooltip shows right now.
		strings.write_string(b, ",\"controls\":[")
		nc := 0
		if id, has := item.?; has {
			strings.write_string(b, "{\"id\":")
			strings.write_u64(b, u64(id))
			strings.write_string(b, ",\"shown\":")
			driver.write_json_string(b, menu_item_shortcut_label(h, id))
			strings.write_byte(b, '}')
			nc += 1
		}
		for c in h.app.action_controls {
			if c.action != name {
				continue
			}
			if nc > 0 { strings.write_byte(b, ',') }
			nc += 1
			strings.write_string(b, "{\"id\":")
			strings.write_u64(b, u64(c.id))
			if len(c.arg) > 0 {
				strings.write_string(b, ",\"arg\":")
				driver.write_json_string(b, c.arg)
			}
			strings.write_string(b, ",\"shown\":")
			driver.write_json_string(b, menu_item_shortcut_label(h, c.id))
			strings.write_byte(b, '}')
		}
		strings.write_byte(b, ']')
		if id, has := item.?; has {
			strings.write_string(b, ",\"item\":")
			strings.write_u64(b, u64(id))
		}
		strings.write_string(b, ",\"keys\":")
		keys, active, found := dagda.keymap_binding_for(idx, contexts, name, "", false, keymap_action_known, h)
		if found && active {
			driver.write_json_string(b, keymap_label(h, keys))
		} else {
			strings.write_string(b, "null")
		}
		strings.write_string(b, ",\"bindings\":[")
		n := 0
		for kb in idx.bindings {
			if kb.action != name {
				continue
			}
			if n > 0 { strings.write_byte(b, ',') }
			n += 1
			strings.write_string(b, "{\"keys\":")
			driver.write_json_string(b, keymap_label(h, kb.keys))
			strings.write_string(b, ",\"context\":")
			if len(kb.key_context) > 0 {
				driver.write_json_string(b, kb.key_context)
			} else {
				strings.write_string(b, "null")
			}
			if len(kb.arg) > 0 {
				strings.write_string(b, ",\"arg\":")
				driver.write_json_string(b, kb.arg)
			}
			strings.write_string(b, ",\"layer\":")
			switch kb.layer {
			case .Standard: strings.write_string(b, "\"standard\"")
			case .App:      strings.write_string(b, "\"app\"")
			case .User:     strings.write_string(b, "\"user\"")
			}
			kk := kb.keys
			r := dagda.keymap_lookup(idx, contexts, kk.strokes[:kk.count], keymap_action_known, h)
			fires := r.exact && r.binding.action == kb.action && r.binding.arg == kb.arg && r.binding.key_context == kb.key_context
			strings.write_string(b, ",\"active\":")
			strings.write_string(b, fires ? "true" : "false")
			strings.write_byte(b, '}')
		}
		strings.write_string(b, "]}")
	}
	// Only what perform would accept is listed, with the same enabled.
	for s in STANDARD_ACTIONS {
		t := keymap_resolve_action(h, s.name)
		if t.kind != .Standard {
			continue
		}
		write_action(&b, h, idx, contexts, s.name, s.label, t.enabled, t.item, &first)
	}
	for a in h.app.actions {
		t := keymap_resolve_action(h, a.name)
		if t.kind != .App {
			continue
		}
		write_action(&b, h, idx, contexts, a.name, a.label, t.enabled, nil, &first)
	}
	for name in ([?]string{PALETTE_ACTION, KEYMAP_SHEET_ACTION}) {
		if keymap_resolve_action(h, name).kind == .Host {
			write_action(&b, h, idx, contexts, name, palette_host_action_label(name), true, nil, &first)
		}
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b)
}

// parse_keymap_control_key reads a control-stdin or script key name in
// keymap syntax (one keystroke, '+' or '-' separated, optional "+repeat").
@(private = "package")
parse_keymap_control_key :: proc(name: string) -> (key: sdl.Keycode, mod: sdl.Keymod, repeat: bool, ok: bool) {
	text := name
	if strings.has_suffix(text, "+repeat") {
		text = text[:len(text) - len("+repeat")]
		repeat = true
	}
	// Parse errors are formatted into a stack buffer: this runs once per
	// control line in the host loop.
	buf: [256]u8
	arena: mem.Arena
	mem.arena_init(&arena, buf[:])
	ks, err := dagda.keystroke_parse(text, mem.arena_allocator(&arena))
	if err != "" {
		return 0, {}, false, false
	}
	key, ok = keycode_of_key_name(ks.key)
	if !ok {
		return 0, {}, false, false
	}
	if .Ctrl in ks.mods  { mod |= sdl.KMOD_LCTRL }
	if .Alt in ks.mods   { mod |= sdl.KMOD_LALT }
	if .Shift in ks.mods { mod |= sdl.KMOD_LSHIFT }
	if .Cmd in ks.mods   { mod |= sdl.KMOD_LGUI }
	return key, mod, repeat, true
}

@(private = "package")
keycode_of_key_name :: proc(name: string) -> (k: sdl.Keycode, ok: bool) {
	for n, i in dagda.KEY_NAMES {
		if n != name {
			continue
		}
		switch {
		case i < 26: return sdl.Keycode(u32(sdl.K_A) + u32(i)), true
		case i < 36: return sdl.Keycode(u32(sdl.K_0) + u32(i - 26)), true
		case i < 48: return sdl.Keycode(u32(sdl.K_F1) + u32(i - 36)), true
		case i < 60: return sdl.Keycode(u32(sdl.K_F13) + u32(i - 48)), true
		}
		break
	}
	switch name {
	case "up":           return sdl.K_UP, true
	case "down":         return sdl.K_DOWN, true
	case "left":         return sdl.K_LEFT, true
	case "right":        return sdl.K_RIGHT, true
	case "home":         return sdl.K_HOME, true
	case "end":          return sdl.K_END, true
	case "pageup":       return sdl.K_PAGEUP, true
	case "pagedown":     return sdl.K_PAGEDOWN, true
	case "enter":        return sdl.K_RETURN, true
	case "escape":       return sdl.K_ESCAPE, true
	case "space":        return sdl.K_SPACE, true
	case "tab":          return sdl.K_TAB, true
	case "backspace":    return sdl.K_BACKSPACE, true
	case "delete":       return sdl.K_DELETE, true
	case "insert":       return sdl.K_INSERT, true
	case "minus":        return sdl.K_MINUS, true
	case "equal":        return sdl.K_EQUALS, true
	case "comma":        return sdl.K_COMMA, true
	case "period":       return sdl.K_PERIOD, true
	case "slash":        return sdl.K_SLASH, true
	case "semicolon":    return sdl.K_SEMICOLON, true
	case "quote":        return sdl.K_APOSTROPHE, true
	case "bracketleft":  return sdl.K_LEFTBRACKET, true
	case "bracketright": return sdl.K_RIGHTBRACKET, true
	case "backslash":    return sdl.K_BACKSLASH, true
	case "backquote":    return sdl.K_GRAVE, true
	}
	return 0, false
}
