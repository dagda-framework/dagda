package sdlhost

import "base:runtime"
import "core:encoding/json"
import "core:math"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Command palette and shortcut sheet (#246, docs/command-palette.md).
//
// Two host-owned modal surfaces built from the same data as the keymap
// (#178): App.actions, the standard actions menu items claim, and the
// bindings active for the current focus.
//
//   - The command palette (dagda.show_palette, Ctrl+Shift+P) searches the
//     actions by label and name. Enter performs the highlighted one through
//     keymap_perform, as a key binding would, with source .Palette. App
//     modes behind a query prefix supply their own rows; a chosen row
//     performs the mode's action with the row's arg.
//   - The shortcut sheet (dagda.show_keymap, Ctrl+/) lists every action with
//     the binding active now, grouped, and marks sequences and conflicts.
//
// Both are opt-in through App.command_palette. While one is open it owns the
// keyboard, text input and pointer (palette_route_event is the host's one
// hook into its event routing), and it never moves the app's focus: the
// focused field, caret, selection and focus path are as they were when it
// closes, so the action runs in the context it was chosen in.

// Palette_Row is one row an app mode supplies. The host copies its strings
// before rows returns to it, so they may be temp memory.
Palette_Row :: struct {
	label:    string,
	detail:   string, // shown after the label, dimmed (optional)
	arg:      string, // passed to the mode's action
	disabled: bool,
	reason:   string, // why it is disabled (optional)
}

// Palette_Mode is a query prefix with its own rows. A query that starts with
// prefix is in the mode; the rest of the query goes to the rows callback.
// Choosing a row performs action (a Named_Action) with the row's arg.
// commands = true makes a mode that lists the commands instead of calling
// rows (">" in many editors).
Palette_Mode :: struct {
	prefix:   string,
	label:    string, // the mode's name, shown as the field's hint ("Go to slide")
	action:   string,
	commands: bool,
}

// Palette_Rows_Proc returns the rows of mode for query (the text after the
// prefix), in the order to show them. The slice and its strings are borrowed
// until the next call or until the palette closes.
Palette_Rows_Proc :: #type proc(user_data: rawptr, mode: Palette_Mode, query: string) -> []Palette_Row

// Palette_Action_Info adds what the palette and sheet show about an action
// declared in App.actions: why it is disabled, and the sheet's group.
// dagda.Named_Action keeps its three fields, so existing literals compile.
Palette_Action_Info :: struct {
	name:     string, // a Named_Action name
	category: string, // the shortcut sheet's group (else its menu, else "Other")
	reason:   string, // why it is disabled, shown greyed after its label
}

// Command_Palette turns on the command palette and the shortcut sheet.
// Tables are borrowed for the run, like the other App tables.
Command_Palette :: struct {
	enabled: bool,
	modes:   []Palette_Mode,
	rows:    Palette_Rows_Proc,
	info:    []Palette_Action_Info,
}

@(private = "file")
palette_info :: proc(h: ^Host, name: string) -> Palette_Action_Info {
	for i in h.app.command_palette.info {
		if i.name == name {
			return i
		}
	}
	return {}
}

// utf8_prefix is the longest prefix of text of at most max bytes that ends
// on a rune boundary.
@(private = "file")
utf8_prefix :: proc(text: string, max: int) -> string {
	n := 0
	for n < len(text) {
		_, w := utf8.decode_rune_in_string(text[n:])
		if n + w > max {
			break
		}
		n += w
	}
	return text[:n]
}

// The host actions that open the two surfaces. They are known while
// App.command_palette.enabled; the standard keymap binds them, and an app or
// user keymap can rebind or unbind them like any action.
PALETTE_ACTION :: "dagda.show_palette"
KEYMAP_SHEET_ACTION :: "dagda.show_keymap"

Palette_Surface :: enum u8 {
	Closed,
	Commands, // the command palette
	Keymap,   // the shortcut sheet
}

Palette_Entry_Kind :: enum u8 {
	Action, // a named action
	Mode,   // a row an app mode supplied
	Group,  // a shortcut-sheet group heading; never chosen
}

// Palette_Entry is one listed row. Strings borrow App tables, static names,
// the keymap's label cache, the mode rows slice or the palette's arena.
Palette_Entry :: struct {
	kind:     Palette_Entry_Kind,
	name:     string, // the action performed
	arg:      string,
	label:    string,
	detail:   string,
	keys:     string, // the binding active now ("" for none)
	group:    string,
	reason:   string,
	enabled:  bool,
	recent:   bool,
	chord:    bool, // keys is a sequence of more than one keystroke
	conflict: bool, // the same keys are bound to another action here
	score:    int,
	order:    int,
	// uid names the row to assistive technology: a hash of what it runs
	// and shows, stable across filtering and reordering, never a position.
	uid:      dagda.Object_Id,
}

PALETTE_QUERY_MAX :: 256
PALETTE_RECENT_MAX :: 8
PALETTE_W :: f32(600)
PALETTE_PAD :: f32(8)
PALETTE_FIELD_H :: f32(40)
PALETTE_ROW_H :: f32(30)
PALETTE_FONT_PX :: f32(15)
PALETTE_MAX_ROWS :: 12

// Palette_Metrics sizes the palette for the app's Chrome_Font (#307); with
// none set it is the constants above.
@(private = "package")
Palette_Metrics :: struct {
	font_px, row_h, field_h, pad, width: f32,
	face: Run_Face,
}

@(private = "package")
palette_metrics :: proc(h: ^Host) -> Palette_Metrics {
	px := chrome_font_px(h)
	k := px / PALETTE_FONT_PX
	return {
		font_px = px,
		row_h   = chrome_metric(PALETTE_ROW_H, k),
		field_h = chrome_metric(PALETTE_FIELD_H, k),
		pad     = chrome_metric(PALETTE_PAD, k),
		width   = chrome_metric(PALETTE_W, k),
		face    = chrome_font_face(h),
	}
}

Palette_State :: struct {
	surface:       Palette_Surface,
	query:         [PALETTE_QUERY_MAX]u8,
	query_len:     int,
	preedit:       [PALETTE_QUERY_MAX]u8,
	preedit_len:   int,
	entries:       [dynamic]Palette_Entry,
	highlighted:   int, // index into entries, -1 for none
	first_row:     int,
	mode:          int, // index into App.command_palette.modes, -1 for none
	started_input: bool, // the palette started SDL text input and stops it
	swallow_up:    bool,
	arena:         virtual.Arena,
	arena_ready:   bool,
	// Recently performed actions, most recent first. Names borrow
	// App.actions or static storage.
	recent:        [PALETTE_RECENT_MAX]string,
	recent_count:  int,
}

palette_is_open :: proc(h: ^Host) -> bool {
	return h != nil && h.cmd_palette.surface != .Closed
}

palette_query :: proc(h: ^Host) -> string {
	return string(h.cmd_palette.query[:h.cmd_palette.query_len])
}

palette_destroy :: proc(h: ^Host) {
	p := &h.cmd_palette
	delete(p.entries)
	if p.arena_ready {
		virtual.arena_destroy(&p.arena)
	}
	p^ = {}
}

@(private = "file")
palette_arena :: proc(h: ^Host) -> ^virtual.Arena {
	p := &h.cmd_palette
	if !p.arena_ready {
		if virtual.arena_init_growing(&p.arena) != nil {
			return nil
		}
		p.arena_ready = true
	}
	return &p.arena
}

// palette_host_action resolves the two host actions: known while the app
// turns the palette on.
@(private = "package")
palette_host_action :: proc(name: string) -> (surface: Palette_Surface, is_host: bool) {
	switch name {
	case PALETTE_ACTION:
		return .Commands, true
	case KEYMAP_SHEET_ACTION:
		return .Keymap, true
	}
	return .Closed, false
}

@(private = "package")
palette_host_action_label :: proc(name: string) -> string {
	switch name {
	case PALETTE_ACTION:
		return "Command Palette"
	case KEYMAP_SHEET_ACTION:
		return "Keyboard Shortcuts"
	}
	return ""
}

// palette_key_surface is the surface a single keystroke's active binding
// opens (dagda.show_palette or dagda.show_keymap), if any.
palette_key_surface :: proc(h: ^Host, ev: ^sdl.Event) -> (surface: Palette_Surface, ok: bool) {
	if !h.app.command_palette.enabled || ev.type != .KEY_DOWN || ev.key.repeat {
		return .Closed, false
	}
	ks, named := keystroke_from_event(ev)
	if !named {
		return .Closed, false
	}
	ctx_buf: [KEYMAP_CONTEXTS_MAX]string
	contexts := keymap_contexts(h, ctx_buf[:])
	strokes := [1]dagda.Keystroke{ks}
	r := dagda.keymap_lookup(keymap_index(h), contexts, strokes[:], keymap_action_known, h)
	if !r.exact {
		return .Closed, false
	}
	return palette_host_action(r.binding.action)
}

// palette_open opens surface, or switches an open palette to it. It fails
// while the palette is off or an IME composes in a field.
palette_open :: proc(h: ^Host, surface: Palette_Surface) -> bool {
	if surface == .Closed || !h.app.command_palette.enabled || menu_is_composing(h) {
		return false
	}
	p := &h.cmd_palette
	_ = menu_close(h)
	_ = control_popup_close(h)
	// KeyTip hints (#245) end: the palette owns the keyboard now, and they
	// do not come back when it closes.
	_ = keytips_leave(h)
	keymap_cancel_pending(h)
	if p.surface == .Closed && h.ime_window != nil && !sdl.TextInputActive(h.ime_window) {
		p.started_input = sdl.StartTextInput(h.ime_window)
	}
	p.surface = surface
	p.query_len = 0
	p.preedit_len = 0
	p.first_row = 0
	p.swallow_up = false
	palette_refresh(h)
	palette_highlight_first(h)
	palette_sync_ime_area(h)
	h.needs_redraw = true
	host_sync_driver_frame(h)
	return true
}

// palette_close closes the palette without performing anything. The app's
// focus, field and caret were never changed; the field's IME area is put
// back.
palette_close :: proc(h: ^Host) -> bool {
	p := &h.cmd_palette
	if p.surface == .Closed {
		return false
	}
	// Text input it started stays on if a field took editing focus while it
	// was open (request_text_focus, #251).
	if p.started_input && h.ime_window != nil && !h.text_edit.focused {
		_ = sdl.StopTextInput(h.ime_window)
	}
	p.started_input = false
	p.surface = .Closed
	// Cleared, not just emptied: nothing may keep reading the old query.
	p.query, p.preedit = {}, {}
	p.query_len, p.preedit_len = 0, 0
	p.highlighted, p.first_row, p.mode = -1, 0, -1
	clear(&p.entries)
	if p.arena_ready {
		virtual.arena_free_all(&p.arena)
	}
	text_edit_update_ime_area(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets)
	h.needs_redraw = true
	host_sync_driver_frame(h)
	return true
}

// palette_set_query replaces the query and lists again.
palette_set_query :: proc(h: ^Host, text: string) {
	p := &h.cmd_palette
	q := utf8_prefix(text, PALETTE_QUERY_MAX)
	copy(p.query[:], q)
	p.query_len = len(q)
	palette_requery(h)
}

@(private = "file")
palette_requery :: proc(h: ^Host) {
	palette_refresh(h)
	palette_highlight_first(h)
	h.cmd_palette.first_row = 0
	palette_scroll_to_highlight(h)
	palette_sync_ime_area(h)
	h.needs_redraw = true
	host_sync_driver_frame(h)
}

// palette_note_recent moves name to the front of the recent list.
@(private = "file")
palette_note_recent :: proc(h: ^Host, name: string) {
	p := &h.cmd_palette
	at := -1
	for i in 0 ..< p.recent_count {
		if p.recent[i] == name {
			at = i
			break
		}
	}
	if at < 0 {
		at = min(p.recent_count, PALETTE_RECENT_MAX - 1)
		if p.recent_count < PALETTE_RECENT_MAX {
			p.recent_count += 1
		}
	}
	for i := at; i > 0; i -= 1 {
		p.recent[i] = p.recent[i - 1]
	}
	p.recent[0] = name
}

@(private = "file")
palette_recent_rank :: proc(h: ^Host, name: string) -> int {
	p := &h.cmd_palette
	for i in 0 ..< p.recent_count {
		if p.recent[i] == name {
			return i
		}
	}
	return -1
}

// palette_action_label is the label drivers and the palette show for name.
@(private = "package")
palette_action_label :: proc(h: ^Host, name: string) -> string {
	if l := palette_host_action_label(name); len(l) > 0 {
		return l
	}
	for s in STANDARD_ACTIONS {
		if s.name == name {
			return s.label
		}
	}
	if a, ok := keymap_find_action(h, name); ok {
		return a.label
	}
	return name
}

// palette_menu_title is the title of the top-level menu that holds item,
// directly or through submenus, or "".
@(private = "file")
palette_menu_title :: proc(h: ^Host, item: dagda.Object_Id, depth := 0) -> string {
	if depth > MENU_MAX_DEPTH + 1 {
		return ""
	}
	for m in h.app.menus {
		for it in m.items {
			if it.info.id == item {
				return m.text
			}
		}
	}
	for s in h.app.submenus {
		for it in s.items {
			if it.info.id == item {
				return palette_menu_title(h, s.item_id, depth + 1)
			}
		}
	}
	return ""
}

// palette_action_group: the action's category, else the menu holding a
// control mapped to it (or the item claiming a standard action), else
// "Other".
@(private = "file")
palette_action_group :: proc(h: ^Host, name: string, category: string, item: dagda.Object_Id, has_item: bool) -> string {
	if len(category) > 0 {
		return category
	}
	if has_item {
		if t := palette_menu_title(h, item); len(t) > 0 {
			return t
		}
	}
	for c in h.app.action_controls {
		if c.action == name {
			if t := palette_menu_title(h, c.id); len(t) > 0 {
				return t
			}
		}
	}
	if _, host := palette_host_action(name); host {
		return "Help"
	}
	return "Other"
}

// palette_add_action appends the entry for one known action, with its active
// binding and, for the sheet, its group, sequence and conflict marks.
@(private = "file")
palette_add_action :: proc(h: ^Host, name, label, category, reason: string, enabled: bool, item: dagda.Object_Id, has_item: bool, contexts: []string, order: int) {
	p := &h.cmd_palette
	idx := keymap_index(h)
	e := Palette_Entry{kind = .Action, name = name, label = label, enabled = enabled, order = order}
	if !enabled {
		e.reason = reason
	}
	keys, active, found := dagda.keymap_binding_for(idx, contexts, name, "", false, keymap_action_known, h)
	if found && active {
		e.keys = keymap_label(h, keys)
		e.chord = keys.count > 1
	}
	// Conflicts come from the layers themselves: the index keeps only the
	// binding that wins for each keys and context, so the one it shadows is
	// not in it.
	alloc := virtual.arena_allocator(palette_arena(h))
	layers := palette_layers(h)
	scan: for layer in layers {
		if layer == nil {
			continue
		}
		for b in layer.bindings {
			if b.action == "" || (len(b.key_context) > 0 && !slice.contains(contexts, b.key_context)) {
				continue
			}
			bk := b.keys
			if b.action == name && !(found && active && dagda.key_sequence_equal(bk, keys)) {
				// Its own binding, taken here by another action.
				r := dagda.keymap_lookup(idx, contexts, bk.strokes[:bk.count], keymap_action_known, h)
				if r.exact && len(r.binding.action) > 0 && r.binding.action != name {
					e.conflict = true
					e.chord = e.chord || bk.count > 1
					e.detail = strings.concatenate({keymap_label(h, bk), " runs ", palette_action_label(h, r.binding.action)}, alloc)
					break scan
				}
			} else if b.action != name && found && active && dagda.key_sequence_equal(bk, keys) && keymap_action_known(h, b.action) {
				// Another action bound to the same keys here loses to it.
				e.conflict = true
				e.detail = strings.concatenate({"also bound to ", palette_action_label(h, b.action)}, alloc)
				break scan
			}
		}
	}
	e.group = palette_action_group(h, name, category, item, has_item)
	rank := palette_recent_rank(h, name)
	e.recent = rank >= 0
	_, _ = append(&p.entries, e)
}

// palette_layers are the keymap's layers, lowest first (nil when absent).
@(private = "file")
palette_layers :: proc(h: ^Host) -> [3]^dagda.Keymap {
	keymap_global_init()
	out: [3]^dagda.Keymap
	out[0] = &keymap_global.standard
	if h.keymap.app.ready {
		out[1] = &h.keymap.app
	}
	if h.keymap.user.ready {
		out[2] = &h.keymap.user
	}
	return out
}

// palette_refresh lists the entries for the current surface and query.
palette_refresh :: proc(h: ^Host) {
	defer palette_assign_uids(h)
	p := &h.cmd_palette
	clear(&p.entries)
	if p.arena_ready {
		virtual.arena_free_all(&p.arena)
	}
	p.mode = -1
	if p.surface == .Closed {
		return
	}
	query := palette_query(h)
	cfg := h.app.command_palette
	if p.surface == .Commands {
		best := 0
		for m, i in cfg.modes {
			if len(m.prefix) > best && strings.has_prefix(query, m.prefix) {
				best, p.mode = len(m.prefix), i
			}
		}
		if p.mode >= 0 {
			query = query[len(cfg.modes[p.mode].prefix):]
			if m := cfg.modes[p.mode]; !m.commands {
				palette_list_mode(h, m, query)
				return
			}
		}
	}
	ctx_buf: [KEYMAP_CONTEXTS_MAX]string
	contexts := keymap_contexts(h, ctx_buf[:])
	order := 0
	for a in h.app.actions {
		t := keymap_resolve_action(h, a.name)
		if t.kind != .App {
			continue
		}
		info := palette_info(h, a.name)
		palette_add_action(h, a.name, a.label, info.category, info.reason, t.enabled, 0, false, contexts, order)
		order += 1
	}
	for s in STANDARD_ACTIONS {
		t := keymap_resolve_action(h, s.name)
		if t.kind != .Standard {
			continue
		}
		palette_add_action(h, s.name, s.label, "", "", t.enabled, t.item, true, contexts, order)
		order += 1
	}
	for name in ([?]string{KEYMAP_SHEET_ACTION, PALETTE_ACTION}) {
		if p.surface == .Commands && name == PALETTE_ACTION {
			continue // the palette does not list itself
		}
		if keymap_resolve_action(h, name).kind != .Host {
			continue
		}
		palette_add_action(h, name, palette_host_action_label(name), "", "", true, 0, false, contexts, order)
		order += 1
	}
	// Filter and rank.
	n := 0
	for e in p.entries {
		e := e
		s, ok := dagda.fuzzy_score(query, e.label)
		if ns, nok := dagda.fuzzy_score(query, e.name); nok && (!ok || ns - 2 > s) {
			s, ok = ns - 2, true
		}
		if !ok && p.surface == .Keymap && len(e.keys) > 0 {
			s, ok = dagda.fuzzy_score(query, e.keys)
		}
		if !ok {
			continue
		}
		e.score = s
		p.entries[n] = e
		n += 1
	}
	resize(&p.entries, n)
	if p.surface == .Commands {
		// Best match first; then recently used, most recent first; then the
		// declared order. With no query, the recent actions lead.
		slice.stable_sort_by(p.entries[:], proc(a, b: Palette_Entry) -> bool {
			if a.score != b.score {
				return a.score > b.score
			}
			if a.recent != b.recent {
				return a.recent
			}
			return a.order < b.order
		})
		if p.recent_count > 1 {
			// Order the recent ones among equals by recency.
			palette_sort_recent(h)
		}
		return
	}
	palette_group(h)
}

// palette_sort_recent orders runs of equal-score recent entries by recency.
@(private = "file")
palette_sort_recent :: proc(h: ^Host) {
	p := &h.cmd_palette
	for i := 0; i < len(p.entries); {
		j := i
		for j < len(p.entries) && p.entries[j].recent && p.entries[j].score == p.entries[i].score {
			j += 1
		}
		if j - i > 1 {
			run := p.entries[i:j]
			for a in 1 ..< len(run) {
				for b := a; b > 0 && palette_recent_rank(h, run[b].name) < palette_recent_rank(h, run[b - 1].name); b -= 1 {
					run[b], run[b - 1] = run[b - 1], run[b]
				}
			}
		}
		i = max(j, i + 1)
	}
}

// palette_group orders the sheet's entries by group, in the order each group
// first appears, with a heading entry before each.
@(private = "file")
palette_group :: proc(h: ^Host) {
	p := &h.cmd_palette
	if len(p.entries) == 0 {
		return
	}
	groups: [dynamic]string
	defer delete(groups)
	for e in p.entries {
		if !slice.contains(groups[:], e.group) {
			_, _ = append(&groups, e.group)
		}
	}
	flat := make([dynamic]Palette_Entry, 0, len(p.entries) + len(groups))
	for g in groups {
		_, _ = append(&flat, Palette_Entry{kind = .Group, label = g, group = g})
		for e in p.entries {
			if e.group == g {
				_, _ = append(&flat, e)
			}
		}
	}
	delete(p.entries)
	p.entries = flat
}

@(private = "file")
palette_list_mode :: proc(h: ^Host, m: Palette_Mode, query: string) {
	p := &h.cmd_palette
	cfg := h.app.command_palette
	if cfg.rows == nil {
		return
	}
	rows := cfg.rows(h.app.user_data, m, query)
	t := keymap_resolve_action(h, m.action)
	runnable := t.kind != .Unknown && t.enabled
	// Copied into the palette's arena, freed at the next listing or close:
	// rows may come from temp memory, which the host frees after this pass.
	arena := palette_arena(h)
	if arena == nil {
		return
	}
	keep := virtual.arena_allocator(arena)
	own :: proc(s: string, a: runtime.Allocator) -> string {
		if len(s) == 0 { return "" }
		c, err := strings.clone(s, a)
		return err == nil ? c : ""
	}
	for r, i in rows {
		_, _ = append(&p.entries, Palette_Entry{
			kind = .Mode, name = m.action, arg = own(r.arg, keep), label = own(r.label, keep), detail = own(r.detail, keep),
			enabled = runnable && !r.disabled, reason = own(r.reason, keep), order = i,
		})
	}
}

palette_choosable :: proc(e: Palette_Entry) -> bool {
	return e.kind != .Group && e.enabled
}

@(private = "file")
palette_highlight_first :: proc(h: ^Host) {
	p := &h.cmd_palette
	p.highlighted = -1
	for e, i in p.entries {
		if palette_choosable(e) {
			p.highlighted = i
			return
		}
	}
}

// palette_step moves the highlight by delta choosable rows, stopping at the
// ends.
@(private = "file")
palette_step :: proc(h: ^Host, delta: int) {
	p := &h.cmd_palette
	if len(p.entries) == 0 {
		return
	}
	dir := delta < 0 ? -1 : 1
	left := abs(delta)
	at := p.highlighted
	if at < 0 {
		at = dir > 0 ? -1 : len(p.entries)
	}
	best := p.highlighted
	for i := at + dir; i >= 0 && i < len(p.entries) && left > 0; i += dir {
		if palette_choosable(p.entries[i]) {
			best = i
			left -= 1
		}
	}
	if best != p.highlighted {
		p.highlighted = best
		palette_scroll_to_highlight(h)
		h.needs_redraw = true
		host_sync_driver_frame(h)
	}
}

// Geometry, in window coordinates.

@(private = "package")
palette_visible_rows :: proc(h: ^Host) -> int {
	pm := palette_metrics(h)
	vp_h := h.viewport.height > 0 ? h.viewport.height : 540
	room := vp_h - palette_top(h) - 3 * pm.pad - pm.field_h - 16
	fit := max(int(room / pm.row_h), 1)
	return clamp(max(len(h.cmd_palette.entries), 1), 1, min(fit, PALETTE_MAX_ROWS))
}

@(private = "file")
palette_top :: proc(h: ^Host) -> f32 {
	return (menu_bar_visible(h) ? menu_metrics(h).bar_h : 0) + 24
}

palette_rect :: proc(h: ^Host) -> dagda.Rect {
	pm := palette_metrics(h)
	vp_w := h.viewport.width > 0 ? h.viewport.width : 960
	w := min(pm.width, max(vp_w - 32, 120))
	ht := 3 * pm.pad + pm.field_h + f32(palette_visible_rows(h)) * pm.row_h
	return {x = math.floor((vp_w - w) * 0.5), y = palette_top(h), width = w, height = ht}
}

palette_field_rect :: proc(h: ^Host) -> dagda.Rect {
	pm := palette_metrics(h)
	r := palette_rect(h)
	return {x = r.x + pm.pad, y = r.y + pm.pad, width = r.width - 2 * pm.pad, height = pm.field_h}
}

// palette_row_rect is entry index's rect, or an empty rect when scrolled out.
palette_row_rect :: proc(h: ^Host, index: int) -> dagda.Rect {
	p := &h.cmd_palette
	vis := palette_visible_rows(h)
	if index < p.first_row || index >= p.first_row + vis || index >= len(p.entries) {
		return {}
	}
	pm := palette_metrics(h)
	f := palette_field_rect(h)
	return {x = f.x, y = f.y + f.height + pm.pad + f32(index - p.first_row) * pm.row_h, width = f.width, height = pm.row_h}
}

palette_scroll_to_highlight :: proc(h: ^Host) {
	p := &h.cmd_palette
	vis := palette_visible_rows(h)
	if p.highlighted >= 0 {
		if p.highlighted < p.first_row {
			p.first_row = p.highlighted
			// Keep a group's heading in view above its first row.
			if p.first_row > 0 && p.entries[p.first_row - 1].kind == .Group {
				p.first_row -= 1
			}
		} else if p.highlighted >= p.first_row + vis {
			p.first_row = p.highlighted - vis + 1
		}
	}
	p.first_row = clamp(p.first_row, 0, max(len(p.entries) - vis, 0))
}

@(private = "file")
palette_sync_ime_area :: proc(h: ^Host) {
	if h.ime_window == nil || !palette_is_open(h) {
		return
	}
	f := palette_field_rect(h)
	pm := palette_metrics(h)
	tx := f.x + 10 + font_measure_width_face(&h.font, palette_query(h), pm.font_px, pm.face)
	area := sdl.Rect{x = i32(f.x), y = i32(f.y), w = i32(f.width), h = i32(f.height)}
	_ = set_text_input_area_logical(h.ime_window, area, i32(tx - f.x))
}

// Running.

// palette_run closes the palette and performs entry index, as a key binding
// would, with source .Palette. Only a choosable entry runs.
palette_run :: proc(h: ^Host, index: int, origin: Action_Origin) -> (ran: bool, rebuild: bool) {
	p := &h.cmd_palette
	if !palette_is_open(h) || index < 0 || index >= len(p.entries) || !palette_choosable(p.entries[index]) {
		return false, false
	}
	e := p.entries[index]
	if e.kind == .Action {
		// An action's name borrows App.actions or static storage.
		palette_note_recent(h, e.name)
	}
	// A mode row's strings are the app's, borrowed until the next rows call,
	// and may even slice the query buffer: copy them before closing, which
	// clears the query, and before on_action, which may reopen the palette.
	name := strings.clone(e.name)
	defer delete(name)
	arg := strings.clone(e.arg)
	defer delete(arg)
	_ = palette_close(h)
	if surface, host := palette_host_action(name); host {
		_ = palette_open(h, surface) // the sheet, chosen from the palette
		return true, false
	}
	_, rebuild = keymap_perform(h, {name = name, arg = arg, origin = origin, source = .Palette})
	return true, rebuild
}

// Event routing: the one hook the host calls while the palette is open.

// palette_route_event takes every keyboard, text and pointer event while the
// palette is open. consumed=false only when it is closed.
palette_route_event :: proc(h: ^Host, ev: ^sdl.Event) -> (consumed: bool, rebuild: bool) {
	if !palette_is_open(h) {
		return false, false
	}
	#partial switch ev.type {
	case .KEY_DOWN, .KEY_UP:
		return true, palette_handle_key(h, ev)
	case .TEXT_EDITING, .TEXT_INPUT:
		palette_handle_text(h, ev)
		return true, false
	case .MOUSE_BUTTON_DOWN, .MOUSE_BUTTON_UP, .MOUSE_MOTION, .MOUSE_WHEEL:
		return true, palette_handle_mouse(h, ev)
	}
	return false, false
}

@(private = "file")
palette_handle_key :: proc(h: ^Host, ev: ^sdl.Event) -> (rebuild: bool) {
	p := &h.cmd_palette
	if ev.type != .KEY_DOWN {
		return false
	}
	// A composition owns its keys (Enter commits it, Escape cancels it).
	if p.preedit_len > 0 {
		return false
	}
	key := ev.key.key
	mod := ev.key.mod
	primary := (mod & (sdl.KMOD_CTRL | sdl.KMOD_GUI)) != {}
	// The open binding of the other surface switches to it; this one's
	// closes.
	if surface, opens := palette_key_surface(h, ev); opens {
		if surface == p.surface {
			_ = palette_close(h)
		} else {
			_ = palette_open(h, surface)
		}
		return false
	}
	switch key {
	case sdl.K_ESCAPE:
		_ = palette_close(h)
	case sdl.K_RETURN, sdl.K_KP_ENTER:
		if !ev.key.repeat {
			_, rebuild = palette_run(h, p.highlighted, .Local)
		}
	case sdl.K_UP:
		palette_step(h, -1)
	case sdl.K_DOWN:
		palette_step(h, 1)
	case sdl.K_PAGEUP:
		palette_step(h, -palette_visible_rows(h))
	case sdl.K_PAGEDOWN:
		palette_step(h, palette_visible_rows(h))
	case sdl.K_HOME:
		palette_step(h, -len(p.entries))
	case sdl.K_END:
		palette_step(h, len(p.entries))
	case sdl.K_BACKSPACE:
		if p.query_len > 0 {
			q := palette_query(h)
			cut := len(q)
			if primary || (mod & sdl.KMOD_ALT) != {} {
				// The last word, and the spaces after it.
				for cut > 0 && q[cut - 1] == ' ' {
					cut -= 1
				}
				for cut > 0 && q[cut - 1] != ' ' {
					cut -= 1
				}
			} else {
				_, w := utf8.decode_last_rune_in_string(q)
				cut -= w
			}
			p.query_len = cut
			palette_requery(h)
		}
	case sdl.K_V:
		if primary {
			if text, ok := clipboard_get(h.clipboard); ok {
				defer delete(text)
				palette_insert(h, text)
			}
		}
	}
	return
}

// palette_insert appends typed or pasted text to the query: one line, no
// control characters.
@(private = "file")
palette_insert :: proc(h: ^Host, text: string) {
	p := &h.cmd_palette
	changed := false
	for r in text {
		if r < 0x20 || r == 0x7f {
			if r == '\n' || r == '\r' || r == '\t' {
				break
			}
			continue
		}
		buf, n := utf8.encode_rune(r)
		if p.query_len + n > PALETTE_QUERY_MAX {
			break
		}
		copy(p.query[p.query_len:], buf[:n])
		p.query_len += n
		changed = true
	}
	if changed {
		palette_requery(h)
	}
}

@(private = "file")
palette_handle_text :: proc(h: ^Host, ev: ^sdl.Event) {
	p := &h.cmd_palette
	if ev.type == .TEXT_EDITING {
		text := utf8_prefix(string(ev.edit.text), PALETTE_QUERY_MAX)
		copy(p.preedit[:], text)
		p.preedit_len = len(text)
		palette_sync_ime_area(h)
		h.needs_redraw = true
		host_sync_driver_frame(h)
		return
	}
	p.preedit_len = 0
	palette_insert(h, string(ev.text.text))
	h.needs_redraw = true
}

@(private = "file")
palette_entry_at :: proc(h: ^Host, pt: dagda.Point) -> int {
	for i in h.cmd_palette.first_row ..< len(h.cmd_palette.entries) {
		r := palette_row_rect(h, i)
		if r.width <= 0 {
			break
		}
		if dagda.contains(r, pt) {
			return i
		}
	}
	return -1
}

@(private = "file")
palette_handle_mouse :: proc(h: ^Host, ev: ^sdl.Event) -> (rebuild: bool) {
	p := &h.cmd_palette
	#partial switch ev.type {
	case .MOUSE_MOTION:
		i := palette_entry_at(h, {ev.motion.x, ev.motion.y})
		if i >= 0 && i != p.highlighted && palette_choosable(p.entries[i]) {
			p.highlighted = i
			h.needs_redraw = true
			host_sync_driver_frame(h)
		}
	case .MOUSE_WHEEL:
		vis := palette_visible_rows(h)
		step := ev.wheel.y > 0 ? -1 : (ev.wheel.y < 0 ? 1 : 0)
		p.first_row = clamp(p.first_row + step, 0, max(len(p.entries) - vis, 0))
		h.needs_redraw = true
	case .MOUSE_BUTTON_DOWN:
		pt := dagda.Point{ev.button.x, ev.button.y}
		p.swallow_up = true
		if !dagda.contains(palette_rect(h), pt) {
			_ = palette_close(h)
			return false
		}
		if ev.button.button != sdl.BUTTON_LEFT {
			return false
		}
		if i := palette_entry_at(h, pt); i >= 0 {
			_, rebuild = palette_run(h, i, .Local)
		}
	case .MOUSE_BUTTON_UP:
		p.swallow_up = false
	}
	return
}

// palette_swallow_release reports a release whose press the palette took,
// after it closed.
palette_swallow_release :: proc(h: ^Host, ev: ^sdl.Event) -> bool {
	if ev.type == .MOUSE_BUTTON_UP && h.cmd_palette.swallow_up {
		h.cmd_palette.swallow_up = false
		return true
	}
	return false
}

// palette_reconcile runs after each frame rebuild: the actions, their
// enabled state, the focus contexts or the bindings may have changed. Rows
// are listed again and the highlight follows its action (or mode row).
// palette_assign_uids gives every row its identity: an FNV-1a hash of its
// kind, action, arg and label, with a repeat count mixed in so identical rows
// stay distinct. A row that disappears takes its identity with it.
@(private = "file")
palette_assign_uids :: proc(h: ^Host) {
	p := &h.cmd_palette
	for &e, i in p.entries {
		base := palette_uid_base(e)
		repeats := u64(0)
		for prev in p.entries[:i] {
			if palette_uid_base(prev) == base {
				repeats += 1
			}
		}
		x := (base ~ repeats) * 0x100000001b3
		e.uid = dagda.Object_Id(x == 0 ? 1 : x)
	}
}

@(private = "file")
palette_uid_base :: proc(e: Palette_Entry) -> u64 {
	fnv :: proc(x: u64, s: string) -> u64 {
		x := x
		for b in transmute([]u8)s {
			x = (x ~ u64(b)) * 0x100000001b3
		}
		return (x ~ 0xff) * 0x100000001b3 // terminator: "ab","c" != "a","bc"
	}
	x := (u64(0xcbf29ce484222325) ~ u64(e.kind)) * 0x100000001b3
	return fnv(fnv(fnv(x, e.name), e.arg), e.label)
}

// palette_row_by_uid is the row an assistive identity names now, or -1 when
// it is gone (filtered out, or the palette closed).
palette_row_by_uid :: proc(h: ^Host, uid: dagda.Object_Id) -> int {
	if !palette_is_open(h) || uid == 0 {
		return -1
	}
	for e, i in h.cmd_palette.entries {
		if e.uid == uid {
			return i
		}
	}
	return -1
}

palette_reconcile :: proc(h: ^Host) {
	p := &h.cmd_palette
	if p.surface == .Closed {
		return
	}
	if !h.app.command_palette.enabled {
		_ = palette_close(h)
		return
	}
	// The highlight follows its row's identity, which is what it runs and
	// shows, wherever the rebuild puts it.
	uid := p.highlighted >= 0 && p.highlighted < len(p.entries) ? p.entries[p.highlighted].uid : 0
	palette_refresh(h)
	p.highlighted = -1
	if i := palette_row_by_uid(h, uid); i >= 0 && palette_choosable(p.entries[i]) {
		p.highlighted = i
	}
	if p.highlighted < 0 {
		palette_highlight_first(h)
	}
	palette_scroll_to_highlight(h)
	h.needs_redraw = true
}

// Drawing, over everything else the host paints.

palette_draw :: proc(h: ^Host, scale_x, scale_y: f32) {
	if !palette_is_open(h) {
		return
	}
	p := &h.cmd_palette
	r := h.renderer
	ch := host_chrome(h)
	win_clip := menu_window_clip_px(h, scale_x, scale_y)

	// A scrim over the window.
	prev: sdl.BlendMode
	_ = sdl.GetRenderDrawBlendMode(r, &prev)
	_ = sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)
	sdl.SetRenderDrawColor(r, 0, 0, 0, 96)
	all := sdl.FRect{f32(win_clip.x), f32(win_clip.y), f32(win_clip.w), f32(win_clip.h)}
	fill_rect_snapped(r, all)
	_ = sdl.SetRenderDrawBlendMode(r, prev)

	pm := palette_metrics(h)
	panel := palette_rect(h)
	panel_px := scale_frect({panel.x, panel.y, panel.width, panel.height}, scale_x, scale_y)
	clip := sdl.Rect{
		x = max(i32(math.floor(panel_px.x)), win_clip.x),
		y = max(i32(math.floor(panel_px.y)), win_clip.y),
	}
	clip.w = max(min(i32(math.ceil(panel_px.x + panel_px.w)), win_clip.x + win_clip.w) - clip.x, 0)
	clip.h = max(min(i32(math.ceil(panel_px.y + panel_px.h)), win_clip.y + win_clip.h) - clip.y, 0)
	panel_bb := chrome_surface_prepare_blur(h, .Popup, .Palette, 0, panel, scale_x, scale_y, clip) // #443
	popup_shadow_draw(h, panel, win_clip, scale_x, scale_y, .Command_Palette) // #310
	sdl.SetRenderClipRect(r, &clip)
	defer host_reset_clip(h)
	fill :: proc(r: ^sdl.Renderer, rect: dagda.Rect, c: sdl.Color, sx, sy: f32) {
		px := scale_frect({rect.x, rect.y, rect.width, rect.height}, sx, sy)
		sdl.SetRenderDrawColor(r, c.r, c.g, c.b, c.a)
		fill_rect_snapped(r, px)
	}
	panel_surface := chrome_surface_fill(h, .Popup, .Palette, 0, panel, scale_x, scale_y, clip, panel_bb) // #313
	if !panel_surface {
		fill(r, panel, ch.popup, scale_x, scale_y)
	}

	// The search field: query, then any preedit underlined, then the caret.
	f := palette_field_rect(h)
	fill(r, f, ch.field_bg, scale_x, scale_y)
	f_px := scale_frect({f.x, f.y, f.width, f.height}, scale_x, scale_y)
	sdl.SetRenderDrawColor(r, ch.field_focus.r, ch.field_focus.g, ch.field_focus.b, ch.field_focus.a)
	stroke_rect_snapped(r, f_px)
	tx := f.x + 10
	ty := optical_text_y(&h.font, f, pm.font_px, pm.face, scale_y)
	q := palette_query(h)
	pre := string(p.preedit[:p.preedit_len])
	if len(q) == 0 && len(pre) == 0 {
		menu_draw_fitted_label(&h.font, r, palette_placeholder(h), tx, ty, f.width - 20, ch.inert_text, scale_x, scale_y, &clip, px = pm.font_px, face = pm.face)
	}
	x := tx
	if len(q) > 0 {
		x += font_draw_text_face(&h.font, r, q, x, ty, pm.font_px, pm.face, ch.text, scale_x, scale_y)
	}
	if len(pre) > 0 {
		w := font_draw_text_face(&h.font, r, pre, x, ty, pm.font_px, pm.face, ch.text, scale_x, scale_y)
		fill(r, {x, ty + pm.font_px + 2, w, 1}, ch.text, scale_x, scale_y)
		x += w
	}
	fill(r, {x + 1, f.y + 8, 1, f.height - 16}, ch.text, scale_x, scale_y)

	// Rows.
	if len(p.entries) == 0 {
		rr := dagda.Rect{f.x, f.y + f.height + pm.pad, f.width, pm.row_h}
		empty := p.surface == .Keymap ? "No matching shortcuts" : "No matching commands"
		menu_draw_fitted_label(&h.font, r, empty, rr.x + 10, optical_text_y(&h.font, rr, pm.font_px, pm.face, scale_y), rr.width - 20, ch.inert_text, scale_x, scale_y, &clip, px = pm.font_px, face = pm.face)
		return
	}
	for i in p.first_row ..< len(p.entries) {
		rr := palette_row_rect(h, i)
		if rr.width <= 0 {
			break
		}
		e := p.entries[i]
		ry := optical_text_y(&h.font, rr, pm.font_px, pm.face, scale_y)
		if e.kind == .Group {
			menu_draw_fitted_label(&h.font, r, e.label, rr.x + 6, ry, rr.width - 12, ch.shortcut, scale_x, scale_y, &clip, px = pm.font_px, face = pm.face)
			continue
		}
		lit := i == p.highlighted
		row_surface := false
		if lit {
			row_surface = chrome_surface_fill(h, .Highlight, .Palette_Row, 0, rr, scale_x, scale_y, clip) // #313
			if !row_surface {
				fill(r, rr, ch.highlight, scale_x, scale_y)
			}
		}
		text_col := e.enabled ? (lit ? ch.highlight_text : ch.text) : ch.inert_text
		key_col := lit ? ch.highlight_shortcut : ch.shortcut
		indent := p.surface == .Keymap ? f32(18) : f32(10)
		// Trailing: the binding, marked when it is a sequence or conflicts.
		right := rr.x + rr.width - 10
		if len(e.keys) > 0 || (e.conflict && p.surface == .Keymap) {
			keys := e.keys
			if len(keys) == 0 {
				keys = "—"
			}
			kw := font_measure_width_face(&h.font, keys, pm.font_px, pm.face)
			kx := right - kw
			_ = font_draw_text_face(&h.font, r, keys, kx, ry, pm.font_px, pm.face, key_col, scale_x, scale_y)
			if e.conflict && p.surface == .Keymap {
				fill(r, {kx - 12, rr.y + rr.height * 0.5 - 3, 6, 6}, ch.selected_mark, scale_x, scale_y)
				kx -= 12
			}
			right = kx - 16
		}
		label_w := max(right - (rr.x + indent), 0)
		if e.enabled && (row_surface || (!lit && panel_surface)) {
			chrome_note_text(h, lit ? .Highlight : .Popup, "palette.row", 0, e.label, lit ? rr : panel,
				chrome_text_rect(h, e.label, rr.x + indent, ry, label_w, pm.font_px, pm.face), pm.font_px, text_col)
		}
		menu_draw_fitted_label(&h.font, r, e.label, rr.x + indent, ry, label_w, text_col, scale_x, scale_y, &clip, px = pm.font_px, face = pm.face)
		// After the label, dimmed: the reason a row is disabled, or detail.
		extra := !e.enabled && len(e.reason) > 0 ? e.reason : e.detail
		if len(extra) > 0 {
			lw := min(font_measure_width_face(&h.font, e.label, pm.font_px, pm.face), label_w)
			ex := rr.x + indent + lw + 12
			if ex < right {
				menu_draw_fitted_label(&h.font, r, extra, ex, ry, right - ex, lit ? key_col : ch.inert_text, scale_x, scale_y, &clip, px = pm.font_px, face = pm.face)
			}
		}
	}
	if chrome_border_drawn(ch.popup_border) {
		sdl.SetRenderDrawColor(r, ch.popup_border.r, ch.popup_border.g, ch.popup_border.b, ch.popup_border.a)
		stroke_rect_snapped(r, panel_px)
	}
}

// palette_placeholder is the empty field's hint: the surface, or the
// current mode's name.
palette_placeholder :: proc(h: ^Host) -> string {
	p := &h.cmd_palette
	if p.surface == .Keymap {
		return "Search keyboard shortcuts"
	}
	if p.mode >= 0 && p.mode < len(h.app.command_palette.modes) {
		return h.app.command_palette.modes[p.mode].label
	}
	return "Type a command"
}

// Driver (#246):
//   {"op":"palette"} -> the open surface, query, mode, highlight and rows
//                       (Read).
//   {"op":"palette-set", ...} -> opens ("surface":"commands"|"keymap") or
//                       closes ("surface":"closed") a surface, sets the
//                       "query", moves the "highlight" to a row index, and
//                       with "run":true performs the highlighted row (or
//                       "run":N, row N), in that order (Mutate). The reply
//                       is the state afterwards, with "ran" naming what ran.
@(private = "package")
palette_register_ops :: proc(srv: ^driver.Server, h: ^Host) -> driver.Host_Op_Error {
	if err := driver.server_register_op(srv, {name = "palette", access = .Read, ctx = h, handle = palette_driver_op}); err != .None {
		return err
	}
	return driver.server_register_op(srv, {name = "palette-set", access = .Mutate, ctx = h, handle = palette_driver_op})
}

@(private = "package")
palette_driver_op :: proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (reply: string, applied: bool) {
	_ = frame
	h := (^Host)(ctx)
	if h == nil {
		return driver.reply_error("Host_Unavailable"), false
	}
	if req.op == "palette" {
		return palette_state_json(h, "", "", false), false
	}
	if !h.app.command_palette.enabled {
		return driver.reply_error("Palette_Disabled"), false
	}
	// A live composition owns the input, in an app field or in the search
	// field: the driver neither opens, edits nor runs through it.
	if menu_is_composing(h) || (palette_is_open(h) && h.cmd_palette.preedit_len > 0) {
		return driver.reply_error("Composing"), false
	}
	if v, has := req.obj["surface"]; has {
		s, is_str := v.(json.String)
		if !is_str {
			return driver.reply_error("Invalid_Surface"), false
		}
		switch s {
		case "commands", "keymap":
			_ = palette_open(h, s == "commands" ? .Commands : .Keymap)
		case "closed":
			_ = palette_close(h)
		case:
			return driver.reply_error("Invalid_Surface"), false
		}
	}
	if v, has := req.obj["query"]; has {
		s, is_str := v.(json.String)
		if !is_str {
			return driver.reply_error("Invalid_Query"), false
		}
		if !palette_is_open(h) {
			return driver.reply_error("Palette_Closed"), false
		}
		palette_set_query(h, s)
	}
	row_arg :: proc(v: json.Value) -> (int, bool) {
		#partial switch n in v {
		case json.Integer:
			return int(n), true
		case json.Float:
			if n == math.floor(n) {
				return int(n), true
			}
		}
		return 0, false
	}
	if v, has := req.obj["highlight"]; has {
		i, ok := row_arg(v)
		if !ok {
			return driver.reply_error("Invalid_Row"), false
		}
		if !palette_is_open(h) {
			return driver.reply_error("Palette_Closed"), false
		}
		if i < 0 || i >= len(h.cmd_palette.entries) {
			return driver.reply_error("No_Row"), false
		}
		if !palette_choosable(h.cmd_palette.entries[i]) {
			return driver.reply_error("Row_Disabled"), false
		}
		h.cmd_palette.highlighted = i
		palette_scroll_to_highlight(h)
		h.needs_redraw = true
		host_sync_driver_frame(h)
	}
	if v, has := req.obj["run"]; has {
		index := h.cmd_palette.highlighted
		if b, is_bool := v.(json.Boolean); is_bool {
			if !b {
				return palette_state_json(h, "", "", false), true
			}
		} else if i, ok := row_arg(v); ok {
			index = i
		} else {
			return driver.reply_error("Invalid_Row"), false
		}
		if !palette_is_open(h) {
			return driver.reply_error("Palette_Closed"), false
		}
		if index < 0 || index >= len(h.cmd_palette.entries) || h.cmd_palette.entries[index].kind == .Group {
			return driver.reply_error("No_Row"), false
		}
		e := h.cmd_palette.entries[index]
		if !e.enabled {
			return driver.reply_error("Row_Disabled"), false
		}
		// Copy what ran: the row's strings may borrow the mode's rows.
		name := strings.clone(e.name, context.temp_allocator)
		arg := strings.clone(e.arg, context.temp_allocator)
		_, _ = palette_run(h, index, .Driver)
		return palette_state_json(h, name, arg, true), true
	}
	return palette_state_json(h, "", "", false), true
}

@(private = "package")
palette_state_json :: proc(h: ^Host, ran_name, ran_arg: string, ran: bool) -> string {
	p := &h.cmd_palette
	b := strings.builder_make()
	strings.write_string(&b, "{\"ok\":true,\"enabled\":")
	strings.write_string(&b, h.app.command_palette.enabled ? "true" : "false")
	strings.write_string(&b, ",\"surface\":")
	switch p.surface {
	case .Closed:   strings.write_string(&b, "\"closed\"")
	case .Commands: strings.write_string(&b, "\"commands\"")
	case .Keymap:   strings.write_string(&b, "\"keymap\"")
	}
	if ran {
		strings.write_string(&b, ",\"ran\":{\"action\":")
		driver.write_json_string(&b, ran_name)
		if len(ran_arg) > 0 {
			strings.write_string(&b, ",\"arg\":")
			driver.write_json_string(&b, ran_arg)
		}
		strings.write_byte(&b, '}')
	}
	if p.surface == .Closed {
		strings.write_byte(&b, '}')
		return strings.to_string(b)
	}
	strings.write_string(&b, ",\"query\":")
	driver.write_json_string(&b, palette_query(h))
	strings.write_string(&b, ",\"preedit\":")
	driver.write_json_string(&b, string(p.preedit[:p.preedit_len]))
	strings.write_string(&b, ",\"mode\":")
	if p.mode >= 0 && p.mode < len(h.app.command_palette.modes) {
		driver.write_json_string(&b, h.app.command_palette.modes[p.mode].prefix)
	} else {
		strings.write_string(&b, "null")
	}
	strings.write_string(&b, ",\"highlight\":")
	if p.highlighted >= 0 {
		strings.write_int(&b, p.highlighted)
	} else {
		strings.write_string(&b, "null")
	}
	strings.write_string(&b, ",\"rows\":[")
	for e, i in p.entries {
		if i > 0 { strings.write_byte(&b, ',') }
		strings.write_string(&b, "{\"kind\":")
		switch e.kind {
		case .Action: strings.write_string(&b, "\"action\"")
		case .Mode:   strings.write_string(&b, "\"mode\"")
		case .Group:  strings.write_string(&b, "\"group\"")
		}
		strings.write_string(&b, ",\"label\":")
		driver.write_json_string(&b, e.label)
		if e.kind == .Group {
			strings.write_byte(&b, '}')
			continue
		}
		strings.write_string(&b, ",\"action\":")
		driver.write_json_string(&b, e.name)
		if len(e.arg) > 0 {
			strings.write_string(&b, ",\"arg\":")
			driver.write_json_string(&b, e.arg)
		}
		strings.write_string(&b, ",\"enabled\":")
		strings.write_string(&b, e.enabled ? "true" : "false")
		if len(e.reason) > 0 {
			strings.write_string(&b, ",\"reason\":")
			driver.write_json_string(&b, e.reason)
		}
		if len(e.detail) > 0 {
			strings.write_string(&b, ",\"detail\":")
			driver.write_json_string(&b, e.detail)
		}
		if e.kind == .Action {
			strings.write_string(&b, ",\"keys\":")
			if len(e.keys) > 0 {
				driver.write_json_string(&b, e.keys)
			} else {
				strings.write_string(&b, "null")
			}
			strings.write_string(&b, ",\"group\":")
			driver.write_json_string(&b, e.group)
			strings.write_string(&b, ",\"recent\":")
			strings.write_string(&b, e.recent ? "true" : "false")
			strings.write_string(&b, ",\"chord\":")
			strings.write_string(&b, e.chord ? "true" : "false")
			strings.write_string(&b, ",\"conflict\":")
			strings.write_string(&b, e.conflict ? "true" : "false")
		}
		strings.write_byte(&b, '}')
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b)
}
