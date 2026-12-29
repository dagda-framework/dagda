package sdlhost

import "core:math"
import "core:mem"
import "core:os"
import "core:strings"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Spell checking in editable fields (#158, docs/spelling.md).
//
// Opt-in per field (App.spell_check.targets). The host checks each listed
// field's committed text with the platform's checker when there is one for
// the language (spell_platform_open: Enchant on Linux, NSSpellChecker on
// macOS, the Spell Checking API on Windows), otherwise with the bundled word
// list the app supplies (App.spell_check.fallback, usually spelldict.EN_US).
// Misspelled words get a wavy underline; a secondary click on one, or
// Shift+F10 or the Menu key with the caret in one, opens a menu of
// suggestions plus Ignore and Add to Dictionary.
//
// Correctness rules:
//   - Only committed text is checked. While the field composes (IME), its
//     underlines are hidden, the menu does not open, and a menu that is open
//     cannot replace anything.
//   - The word being typed is not underlined until the caret leaves it.
//   - Marks follow the text: they are recomputed whenever the field's text
//     changes, whoever changed it.
//   - A menu belongs to the text it was opened on. Any change to the field
//     closes it. Choosing any row (a suggestion, Ignore or Add to
//     Dictionary), by pointer, keyboard or driver, first pulls the app's live
//     state (a rebuild), then acts only when the field's text still equals
//     the text the menu was opened on and, for a versioned field
//     (App.text_version_of), its version is unchanged. Otherwise nothing is
//     written: no edit, no history, no dictionary change, no callback. A
//     replacement goes through App.on_text_before_commit (source .Spelling)
//     and App.text_edit.on_commit like any other edit.
//   - Failing to copy what a choice needs (out of memory) also does nothing.

Spell_Provider :: enum {
	Auto,     // the platform checker when it has the language, else the fallback
	Platform, // only the platform checker
	Bundled,  // only the fallback word list (deterministic; used by tests)
}

// Spell_Check opts editable fields into spell checking (App.spell_check).
// Slices and strings are borrowed for the run, like App.editable_text_targets.
Spell_Check :: struct {
	// Editable fields to check. A listed ID must also be an editable target.
	targets:         []dagda.Object_Id,
	// BCP 47 language ("en-US", the default when empty).
	language:        string,
	provider:        Spell_Provider,
	// The bundled checker's word list: spelldict.EN_US, or any list in the
	// same format (one word per line, most common first, plain or gzip).
	// Without it, a platform with no checker marks nothing.
	fallback:        []u8,
	// The app's own dictionary: words always accepted (case-insensitive).
	words:           []string,
	// Suggestions in the menu: 5 when zero, at most SPELL_MAX_SUGGESTIONS.
	max_suggestions: int,
	// Optional: told when the person chooses Add to Dictionary, after the
	// provider learned the word (see docs/spelling.md for where it is kept).
	on_add_word:     proc(user_data: rawptr, field_id: dagda.Object_Id, word: string),
}

SPELL_DEFAULT_LANGUAGE :: "en-US"
SPELL_DEFAULT_SUGGESTIONS :: 5
@(private = "package")
SPELL_CACHE_LIMIT :: 50_000

Spell_Menu_Row_Kind :: enum {
	Suggestion,
	No_Suggestions, // shown, never chosen
	Ignore,
	Add,
}

@(private = "package")
Spell_Menu_Row :: struct {
	kind: Spell_Menu_Row_Kind,
	text: string,           // a suggestion (owned by Spell_Menu.suggestions) or a static label
	id:   dagda.Object_Id,  // synthetic, valid for the current driver frame
}

@(private = "package")
Spell_Menu :: struct {
	field_id:    dagda.Object_Id,
	word:        dagda.Spell_Range,
	word_text:   string, // owned
	snapshot:    string, // owned: the field's committed text when the menu opened
	version:     u64,
	has_version: bool,
	suggestions: []string, // owned
	rows:        [dynamic]Spell_Menu_Row,
	anchor:      dagda.Rect, // the word, in window coordinates
	// Level 0 of a field's combined context menu (#276): the rows as menu
	// items, then the field's own items; labels backs rows' escaped '&'.
	items:       [dynamic]Menu_Item,
	labels:      [dynamic]u8,
}

@(private = "package")
Spell_Field :: struct {
	id:         dagda.Object_Id,
	text:       string, // owned: the text these marks belong to
	generation: u64,
	words:      [dynamic]dagda.Spell_Range,
	seen:       bool,
}

// Spell_Refusal says why the last chosen suggestion was not written.
Spell_Refusal :: enum {
	None,
	Field_Gone,    // the field left the frame, lost spell checking, or lost focus
	Composing,     // an IME composition is active in the field
	Text_Changed,  // the live text differs from the text the menu was opened on
	Version_Changed, // App.text_version_of reports another version
	App_Refused,   // on_text_before_commit or on_commit refused it
	Out_Of_Memory, // a copy the choice needs could not be made
	Rebuild_Failed, // the live state could not be pulled
}

@(private = "package")
Spell_State :: struct {
	resolved:     bool,
	checker:      dagda.Spell_Checker,
	has_checker:  bool,
	provider:     string,
	word_list:    ^dagda.Word_List, // heap: the checker keeps a pointer to it
	accepted:     map[string]struct{}, // lower-case: ignored or added this session
	cache:        map[string]bool,     // word -> correct
	generation:   u64,
	fields:       [dynamic]Spell_Field,
	entries:      [dynamic]dagda.Spelling_Entry,
	scratch:      [dynamic]dagda.Spell_Range,
	menu:         Spell_Menu,
	// The field the person last typed into: its word at the caret is not
	// underlined while the caret stays in it.
	typed:        bool,
	typed_field:  dagda.Object_Id,
	last_refusal: Spell_Refusal,
	replaced:     int, // suggestions written, for tests
}

// ---------------------------------------------------------------------------
// Provider

// spell_language_tag writes language into buf with sep between the parts
// ("en-US" -> "en_US"), NUL-terminated, and returns it without the NUL.
spell_language_tag :: proc(language: string, sep: u8, buf: []u8) -> string {
	lang := len(language) > 0 ? language : SPELL_DEFAULT_LANGUAGE
	if len(lang) + 1 > len(buf) {
		return ""
	}
	for i in 0 ..< len(lang) {
		c := lang[i]
		if c == '-' || c == '_' {
			c = sep
		} else if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')) {
			return ""
		}
		buf[i] = c
	}
	buf[len(lang)] = 0
	return string(buf[:len(lang)])
}

// spell_resolve_provider picks the checker once, the first time a frame has a
// spell-checked field. DAGDA_SPELL_PROVIDER (auto, platform, bundled)
// overrides App.spell_check.provider, so tests can force the deterministic
// bundled list.
@(private = "package")
spell_resolve_provider :: proc(h: ^Host) {
	st := &h.spell
	if st.resolved {
		return
	}
	st.resolved = true
	st.provider = "none"
	choice := h.app.spell_check.provider
	switch os.get_env("DAGDA_SPELL_PROVIDER", context.temp_allocator) {
	case "auto":
		choice = .Auto
	case "platform":
		choice = .Platform
	case "bundled":
		choice = .Bundled
	}
	if choice != .Bundled {
		if c, ok := spell_platform_open(h.app.spell_check.language); ok {
			st.checker, st.has_checker = c, true
			st.provider = c.name
			return
		}
	}
	if choice != .Platform && len(h.app.spell_check.fallback) > 0 {
		wl := new(dagda.Word_List)
		if wl != nil && dagda.word_list_init(wl, h.app.spell_check.fallback) {
			st.word_list = wl
			st.checker, st.has_checker = dagda.word_list_spell_checker(wl), true
			st.provider = st.checker.name
		} else if wl != nil {
			free(wl)
		}
	}
}

// spell_provider_name is the provider spell checking uses in this window.
spell_provider_name :: proc(h: ^Host) -> string {
	return h.spell.resolved ? h.spell.provider : ""
}

@(private = "package")
spell_destroy :: proc(h: ^Host) {
	st := &h.spell
	spell_menu_clear(&st.menu)
	delete(st.menu.rows)
	delete(st.menu.items)
	delete(st.menu.labels)
	for &f in st.fields {
		delete(f.text)
		delete(f.words)
	}
	delete(st.fields)
	delete(st.entries)
	delete(st.scratch)
	spell_cache_clear(st)
	delete(st.cache)
	for k in st.accepted {
		delete(k)
	}
	delete(st.accepted)
	if st.has_checker && st.checker.destroy != nil {
		st.checker.destroy(st.checker.ctx)
	}
	if st.word_list != nil {
		dagda.word_list_destroy(st.word_list)
		free(st.word_list)
	}
	st^ = {}
}

@(private = "package")
spell_cache_clear :: proc(st: ^Spell_State) {
	for k in st.cache {
		delete(k)
	}
	clear(&st.cache)
}

@(private = "package")
spell_is_target :: proc(h: ^Host, id: dagda.Object_Id) -> bool {
	if host_is_masked_field(h, id) {
		return false
	}
	for t in h.app.spell_check.targets {
		if t == id {
			return text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, id)
		}
	}
	return false
}

// spell_word_ok reports whether the host should leave word unmarked: the
// app's dictionary, the words accepted this session, and then the provider
// (cached). Without a provider nothing is marked.
@(private = "package")
spell_word_ok :: proc(h: ^Host, word: string) -> bool {
	st := &h.spell
	if !st.has_checker {
		return true
	}
	for w in h.app.spell_check.words {
		if strings.equal_fold(w, word) {
			return true
		}
	}
	lower_buf: [dagda.SPELL_MAX_WORD_BYTES * 2]u8
	if lower, ok := dagda.spell_normalize(word, lower_buf[:], true); ok && lower in st.accepted {
		return true
	}
	if v, hit := st.cache[word]; hit {
		return v
	}
	v := st.checker.check(st.checker.ctx, word)
	if len(st.cache) >= SPELL_CACHE_LIMIT {
		spell_cache_clear(st)
	}
	if key, err := strings.clone(word); err == nil {
		if _, merr := map_insert(&st.cache, key, v); merr != nil {
			delete(key)
		}
	}
	return v
}

// ---------------------------------------------------------------------------
// Marks

// host_resolve_spelling recomputes the marks of every spell-checked field in
// the new frame whose text (or the session's accepted words) changed, and
// publishes them as frame.spelling. Returns false when memory runs out.
@(private = "package")
host_resolve_spelling :: proc(h: ^Host) -> bool {
	st := &h.spell
	h.frame.spelling = nil
	clear(&st.entries)
	if len(h.app.spell_check.targets) == 0 {
		for &f in st.fields {
			delete(f.text)
			delete(f.words)
		}
		clear(&st.fields)
		return true
	}
	for &f in st.fields {
		f.seen = false
	}
	for id in h.app.spell_check.targets {
		if !spell_is_target(h, id) {
			continue
		}
		el, found := host_find_element(h, id)
		if !found {
			continue
		}
		spell_resolve_provider(h)
		f: ^Spell_Field
		for &existing in st.fields {
			if existing.id == id {
				f = &existing
				break
			}
		}
		if f == nil {
			if _, err := append(&st.fields, Spell_Field{id = id, generation = max(u64)}); err != nil {
				return false
			}
			f = &st.fields[len(st.fields) - 1]
		}
		if f.seen {
			continue // listed twice
		}
		f.seen = true
		if f.generation == st.generation && f.text == el.text {
			continue
		}
		clear(&f.words)
		clear(&st.scratch)
		if !dagda.spell_words(el.text, &st.scratch) {
			return false
		}
		for w in st.scratch {
			if !spell_word_ok(h, el.text[w.start:w.end]) {
				if _, err := append(&f.words, w); err != nil {
					return false
				}
			}
		}
		delete(f.text)
		text, err := strings.clone(el.text)
		if err != nil {
			f.text = ""
			f.generation = max(u64)
			return false
		}
		f.text = text
		f.generation = st.generation
	}
	// Forget fields that left the frame.
	for i := len(st.fields) - 1; i >= 0; i -= 1 {
		if !st.fields[i].seen {
			delete(st.fields[i].text)
			delete(st.fields[i].words)
			unordered_remove(&st.fields, i)
		}
	}
	if err := reserve(&st.entries, len(st.fields)); err != nil {
		return false
	}
	for f in st.fields {
		append(&st.entries, dagda.Spelling_Entry{id = f.id, provider = st.provider, words = f.words[:]})
	}
	h.frame.spelling = st.entries[:]
	return true
}

// spell_marks is the field's misspelled words as the person should see them
// now: none while it composes, and without the word being typed.
@(private = "package")
spell_marks :: proc(h: ^Host, id: dagda.Object_Id) -> (marks: []dagda.Spell_Range, typing_start: int) {
	typing_start = -1
	e, ok := dagda.spelling_of(h.frame, id)
	if !ok || len(e.words) == 0 {
		return nil, -1
	}
	focused := h.text_edit.focused && h.text_edit.active_id == id
	if focused && dagda.is_composing(&h.text_edit.session) {
		return nil, -1
	}
	if focused && h.spell.typed && h.spell.typed_field == id && !dagda.has_selection(&h.text_edit.session) {
		caret := h.text_edit.session.caret
		for w in e.words {
			if w.start <= caret && caret <= w.end {
				typing_start = w.start
				break
			}
		}
	}
	return e.words, typing_start
}

// spell_note_typed records that the person just edited the focused field, so
// the word at the caret waits until they leave it.
@(private = "package")
spell_note_typed :: proc(h: ^Host) {
	if h.text_edit.focused && spell_is_target(h, h.text_edit.active_id) {
		h.spell.typed = true
		h.spell.typed_field = h.text_edit.active_id
	}
}

// spell_note_caret clears the typing hold once the caret has left the word.
@(private = "package")
spell_note_caret :: proc(h: ^Host) {
	st := &h.spell
	if !st.typed {
		return
	}
	if !h.text_edit.focused || h.text_edit.active_id != st.typed_field {
		st.typed = false
		return
	}
	el, ok := dagda.find(h.frame, st.typed_field)
	if !ok {
		st.typed = false
		return
	}
	caret := h.text_edit.session.caret
	if w, in_word := dagda.spell_word_at(el.text, caret); !in_word || caret < w.start || caret > w.end || dagda.has_selection(&h.text_edit.session) {
		st.typed = false
	}
}

SPELL_UNDERLINE_COLOR :: sdl.Color{232, 72, 85, 255}

// spell_draw_line underlines the misspelled words that fall in
// committed[line_start:line_end], drawn from x at baseline with px.
@(private = "package")
spell_draw_line :: proc(h: ^Host, line: string, line_start: int, marks: []dagda.Spell_Range, typing_start: int, x, baseline, px: f32, scale_x, scale_y: f32) {
	if len(marks) == 0 {
		return
	}
	spans := make([dynamic]Shaped_Span, 0, 4)
	defer delete(spans)
	line_end := line_start + len(line)
	for m in marks {
		if m.start == typing_start || m.end <= line_start || m.start >= line_end {
			continue
		}
		clear(&spans)
		text_spans(&h.font, line, px, {}, m.start - line_start, m.end - line_start, &spans)
		for sp in spans {
			spell_draw_wave(h, x + sp.x0, x + sp.x1, baseline + max(math.round(px * 0.14), 2), px, scale_x, scale_y)
		}
	}
}

// spell_draw_wave draws the misspelling underline: a zigzag from x0 to x1.
@(private = "package")
spell_draw_wave :: proc(h: ^Host, x0, x1, y, px: f32, scale_x, scale_y: f32) {
	if h == nil || h.renderer == nil || x1 - x0 < 1 {
		return
	}
	r := h.renderer
	amp := max(px * 0.07, 1.25)
	step := max(px * 0.18, 2.5)
	pts: [256]sdl.FPoint
	n := 0
	up := false
	for x := x0; n < len(pts); x += step {
		cx := min(x, x1)
		pts[n] = {cx * scale_x, (y + (up ? -amp : amp)) * scale_y}
		n += 1
		up = !up
		if cx >= x1 {
			break
		}
	}
	sdl.SetRenderDrawColor(r, SPELL_UNDERLINE_COLOR.r, SPELL_UNDERLINE_COLOR.g, SPELL_UNDERLINE_COLOR.b, SPELL_UNDERLINE_COLOR.a)
	if n >= 2 {
		_ = host_render_lines(h, pts[:n])
	}
}

// ---------------------------------------------------------------------------
// Menu

@(private = "package")
spell_menu_is_open :: proc(h: ^Host) -> bool {
	return h.popup.kind == .Spelling
}

@(private = "package")
spell_menu_clear :: proc(m: ^Spell_Menu) {
	delete(m.word_text)
	delete(m.snapshot)
	dagda.spell_suggestions_destroy(m.suggestions)
	clear(&m.rows)
	clear(&m.items)
	clear(&m.labels)
	rows, items, labels := m.rows, m.items, m.labels
	m^ = {}
	m.rows, m.items, m.labels = rows, items, labels
}

@(private = "package")
spell_row_choosable :: proc(row: Spell_Menu_Row) -> bool {
	return row.kind != .No_Suggestions
}

// spell_offset_at returns the byte offset of the field's text under p, using
// the same layout and scroll as painting.
@(private = "package")
spell_offset_at :: proc(h: ^Host, el: dagda.Resolved_Element, p: dagda.Point) -> int {
	id := el.info.id
	focused := h.text_edit.focused && h.text_edit.active_id == id
	multiline := text_edit_is_multiline(h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets, id)
	zoomed := frame_element_zoomed(h.frame, id)
	rich, has_rich := dagda.styled_text_of(h.frame, id)
	sx, sy: f32
	if has_rich {
		layout := styled_text_layout_build(&h.font, h.frame, el.bounds, el.text, rich, LABEL_TEXT_COLOR)
		sx, sy = styled_layout_clamped_scroll(&layout, &h.text_edit, id)
		styled_text_layout_destroy(&layout)
	} else {
		sx, sy = text_edit_clamped_scroll_2d(&h.text_edit, &h.font, h.frame, id, el.bounds, el.text, focused, multiline)
	}
	return text_edit_hit_test_offset(&h.font, h.frame, el.bounds, el.text, sx, sy, p.x, p.y, multiline, rich, has_rich, zoomed, nil, false, id)
}

// spell_misspelled_at is the misspelled word of field id that contains
// offset (or ends at it).
@(private = "package")
spell_misspelled_at :: proc(h: ^Host, id: dagda.Object_Id, offset: int) -> (dagda.Spell_Range, bool) {
	e, ok := dagda.spelling_of(h.frame, id)
	if !ok {
		return {}, false
	}
	for w in e.words {
		if w.start <= offset && offset <= w.end {
			return w, true
		}
	}
	return {}, false
}

// spell_menu_open opens the menu for word of the focused field id: the
// provider's suggestions, then Ignore and Add to Dictionary. The snapshot
// and version taken here are what a later choice is checked against.
@(private = "package")
spell_menu_open :: proc(h: ^Host, id: dagda.Object_Id, word: dagda.Spell_Range, anchor: dagda.Rect) -> bool {
	if !spell_menu_fill(h, id, word, anchor) {
		return false
	}
	h.popup = {kind = .Spelling, owner_id = id, highlighted = -1}
	spell_menu_assign_ids(h)
	spell_menu_set_highlight(h, spell_menu_step(h, -1, +1))
	overlay_fade_open(h, &h.overlay_motion.dropdown)
	h.needs_redraw = true
	host_sync_driver_frame(h)
	return true
}

// spell_menu_fill closes any open menu or popup and makes the rows for word
// of field id, for the spelling popup or a field's combined context menu.
@(private = "package")
spell_menu_fill :: proc(h: ^Host, id: dagda.Object_Id, word: dagda.Spell_Range, anchor: dagda.Rect) -> bool {
	el, found := dagda.find(h.frame, id)
	if !found || word.end > len(el.text) || !h.spell.has_checker {
		return false
	}
	_ = menu_close(h)
	_ = control_popup_close(h)
	st := &h.spell
	m := &st.menu
	spell_menu_clear(m)
	m.field_id = id
	m.word = word
	m.anchor = anchor
	// Fail closed: a menu without its snapshot could not be revalidated.
	ok := word.start < word.end
	werr, serr: mem.Allocator_Error
	m.word_text, werr = strings.clone(el.text[word.start:word.end])
	m.snapshot, serr = strings.clone(el.text)
	if werr != nil || serr != nil || len(m.word_text) != word.end - word.start || len(m.snapshot) != len(el.text) {
		ok = false
	}
	if h.app.text_version_of != nil {
		m.version, m.has_version = h.app.text_version_of(h.app.user_data, id)
	}
	count := h.app.spell_check.max_suggestions
	if count <= 0 {
		count = SPELL_DEFAULT_SUGGESTIONS
	}
	count = min(count, dagda.SPELL_MAX_SUGGESTIONS)
	if ok && st.checker.suggest != nil {
		m.suggestions = st.checker.suggest(st.checker.ctx, m.word_text, count, context.allocator)
	}
	row :: proc(m: ^Spell_Menu, ok: ^bool, r: Spell_Menu_Row) {
		if _, err := append(&m.rows, r); err != nil {
			ok^ = false
		}
	}
	for s in m.suggestions {
		row(m, &ok, {kind = .Suggestion, text = s})
	}
	if len(m.suggestions) == 0 {
		row(m, &ok, {kind = .No_Suggestions, text = "No suggestions"})
	}
	row(m, &ok, {kind = .Ignore, text = "Ignore"})
	row(m, &ok, {kind = .Add, text = "Add to Dictionary"})
	if !ok {
		spell_menu_clear(m)
		return false
	}
	return true
}

// spell_menu_assign_ids gives each row an ID no element, menu item, option
// or swatch uses, below the range menu bar titles take, so the IDs normally
// last as long as the menu (host_sync_driver_frame moves one that something
// new takes).
@(private = "package")
spell_menu_assign_ids :: proc(h: ^Host) {
	next := max(u64) - 2 - u64(len(h.app.menus))
	for i in 0 ..< len(h.spell.menu.rows) {
		for next > 0 && (spell_menu_row_id_taken(h, i, dagda.Object_Id(next)) ||
		   menu_id_used_host(h, h.frame.elements, dagda.Object_Id(next), h.dropdown_options[:], h.color_swatches[:])) {
			next -= 1
		}
		spell_menu_set_row_id(h, i, dagda.Object_Id(next))
		next -= 1
	}
}

@(private = "file")
spell_menu_row_id_taken :: proc(h: ^Host, upto: int, id: dagda.Object_Id) -> bool {
	for row in h.spell.menu.rows[:upto] {
		if row.id == id {
			return true
		}
	}
	return false
}

// spell_menu_set_row_id renames row i, in the combined menu's items and its
// highlight too.
@(private = "package")
spell_menu_set_row_id :: proc(h: ^Host, i: int, id: dagda.Object_Id) {
	m := &h.spell.menu
	if i < 0 || i >= len(m.rows) {
		return
	}
	m.rows[i].id = id
	if field_menu_combined(h) && i < len(m.items) {
		m.items[i].info.id = id
		if h.menu.has_highlighted && h.menu.highlighted == i {
			h.menu.highlighted_id = id
		}
	}
}

@(private = "package")
spell_menu_close :: proc(h: ^Host) {
	if h.popup.kind == .Spelling {
		_ = control_popup_close(h)
	} else if field_menu_combined(h) {
		_ = menu_close(h)
	}
}

@(private = "file")
spell_menu_set_highlight :: proc(h: ^Host, index: int) {
	rows := h.spell.menu.rows[:]
	if index >= 0 && index < len(rows) && spell_row_choosable(rows[index]) {
		h.popup.highlighted = index
		h.popup.has_highlighted = true
	} else {
		h.popup.highlighted = -1
		h.popup.has_highlighted = false
	}
	h.needs_redraw = true
}

// spell_menu_step moves the highlight by delta choosable rows, without wrap.
@(private = "file")
spell_menu_step :: proc(h: ^Host, index: int, delta: int) -> int {
	rows := h.spell.menu.rows[:]
	n := len(rows)
	if n == 0 {
		return -1
	}
	if index < 0 || index >= n {
		i := delta > 0 ? 0 : n - 1
		for ; i >= 0 && i < n; i += delta > 0 ? 1 : -1 {
			if spell_row_choosable(rows[i]) {
				return i
			}
		}
		return -1
	}
	step := delta > 0 ? 1 : -1
	best := index
	for i := index + step; i >= 0 && i < n; i += step {
		if spell_row_choosable(rows[i]) {
			best = i
			break
		}
	}
	return best
}

SPELL_MENU_SEPARATOR_H :: f32(9)

// spell_menu_rect places the menu below the word (above when there is more
// room there), inside the window.
@(private = "package")
spell_menu_rect :: proc(h: ^Host) -> dagda.Rect {
	if h.popup.kind != .Spelling {
		return {}
	}
	m := &h.spell.menu
	lm := popup_list_metrics(h)
	w := chrome_metric(MENU_POPUP_MIN_W, lm.font_px / CONTROL_POPUP_FONT_PX)
	for row in m.rows {
		w = max(w, math.ceil(font_measure_width_face(&h.font, row.text, lm.font_px, lm.face)) + 2 * lm.pad_x + 8)
	}
	// The menu never scrolls: it is always as tall as all its rows, so every
	// row it publishes can be clicked. Below the word when it fits, else
	// above it, else as low as the window allows.
	vp_w := h.viewport.width > 0 ? h.viewport.width : 960
	vp_h := h.viewport.height > 0 ? h.viewport.height : 540
	a := m.anchor
	ht := f32(len(m.rows)) * lm.row_h + 2 * lm.pad_y + lm.sep_h
	w = min(w, vp_w)
	x := clamp(a.x, 0, max(vp_w - w, 0))
	y := a.y + a.height + CONTROL_POPUP_GAP
	if y + ht > vp_h {
		if above := a.y - CONTROL_POPUP_GAP - ht; above >= 0 {
			y = above
		} else {
			y = max(vp_h - ht, 0)
		}
	}
	return {x = x, y = y, width = w, height = ht}
}

// spell_menu_row_rect: suggestions first, a separator, then Ignore and Add.
@(private = "package")
spell_menu_row_rect :: proc(h: ^Host, popup: dagda.Rect, index: int) -> dagda.Rect {
	rows := h.spell.menu.rows[:]
	if index < 0 || index >= len(rows) || popup.width <= 0 {
		return {}
	}
	lm := popup_list_metrics(h)
	y := popup.y + lm.pad_y + f32(index) * lm.row_h
	if rows[index].kind == .Ignore || rows[index].kind == .Add {
		y += lm.sep_h
	}
	return {x = popup.x + 2, y = y, width = max(popup.width - 4, 0), height = lm.row_h}
}

@(private = "file")
spell_menu_hit_row :: proc(h: ^Host, p: dagda.Point) -> (in_popup: bool, index: int) {
	popup := spell_menu_rect(h)
	if !dagda.contains(popup, p) {
		return false, -1
	}
	for _, i in h.spell.menu.rows {
		if dagda.contains(spell_menu_row_rect(h, popup, i), p) {
			return true, i
		}
	}
	return true, -1
}

// spell_word_anchor is where the menu hangs from: the caret's line (the caret
// is in the word by then), at the pointer's x for a click, so the menu opens
// below the line and never covers the word it corrects.
@(private = "file")
spell_word_anchor :: proc(h: ^Host, el: dagda.Resolved_Element, at: dagda.Point, has_at: bool) -> dagda.Rect {
	cx, cy, px := text_edit_caret_pos(&h.text_edit, &h.font, h.frame, el.bounds, el.text,
		text_edit_is_multiline(h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets, el.info.id))
	if has_at {
		cx = at.x
	}
	return {x = cx, y = cy - 3, width = 1, height = px + 6}
}

// spell_try_open_at_point opens the menu for a secondary click on a
// misspelled word: the field takes text focus with the caret at the click
// (a selection that contains the click is kept), then the menu opens.
@(private = "package")
spell_try_open_at_point :: proc(h: ^Host, p: dagda.Point) -> bool {
	if len(h.app.spell_check.targets) == 0 || menu_is_open(&h.menu) || control_popup_is_open(h) {
		return false
	}
	id, hit := dagda.hit_test(h.frame, p)
	if !hit || !spell_is_target(h, id) {
		return false
	}
	if h.text_edit.focused && h.text_edit.active_id == id && dagda.is_composing(&h.text_edit.session) {
		return false
	}
	el, _ := dagda.find(h.frame, id)
	offset := spell_offset_at(h, el, p)
	word, found := spell_misspelled_at(h, id, offset)
	if !found {
		return false
	}
	if !(h.text_edit.focused && h.text_edit.active_id == id) {
		control_focus_on_press(h, id, true, p)
		if !(h.text_edit.focused && h.text_edit.active_id == id) {
			return false
		}
	}
	sel_s, sel_e := dagda.selection_bounds(&h.text_edit.session)
	if !(sel_s < sel_e && sel_s <= offset && offset <= sel_e) {
		dagda.set_caret(&h.text_edit.session, el.text, dagda.clamp_grapheme_boundary(el.text, offset))
		h.text_edit.has_preferred_x = false
	}
	h.spell.typed = false
	return spell_menu_open(h, id, word, spell_word_anchor(h, el, p, true))
}

// spell_try_open_at_caret opens the menu from the keyboard (Shift+F10 or the
// Menu key) when the caret, or the start of the selection, is in a
// misspelled word of the focused field.
@(private = "package")
spell_try_open_at_caret :: proc(h: ^Host) -> bool {
	if len(h.app.spell_check.targets) == 0 || !h.text_edit.focused || menu_is_open(&h.menu) || control_popup_is_open(h) {
		return false
	}
	id := h.text_edit.active_id
	if !spell_is_target(h, id) || dagda.is_composing(&h.text_edit.session) {
		return false
	}
	el, found := dagda.find(h.frame, id)
	if !found {
		return false
	}
	sel_s, _ := dagda.selection_bounds(&h.text_edit.session)
	word, ok := spell_misspelled_at(h, id, sel_s)
	if !ok {
		return false
	}
	h.spell.typed = false
	return spell_menu_open(h, id, word, spell_word_anchor(h, el, {}, false))
}

// spell_choose performs row index of the open menu, for the pointer, the
// keyboard and the driver alike. Origin is visible to the app through
// current_action_origin(). The menu closes first; then the choice is
// revalidated against the live field (spell_revalidate) and does nothing at
// all when that fails.
@(private = "package")
spell_choose :: proc(h: ^Host, index: int, origin: Action_Origin) -> (needs_rebuild: bool, accepted: bool) {
	st := &h.spell
	m := &st.menu
	if !spell_menu_active(h) || index < 0 || index >= len(m.rows) || !spell_row_choosable(m.rows[index]) {
		return false, false
	}
	row := m.rows[index]
	if row.kind == .No_Suggestions {
		return false, false
	}
	st.last_refusal = .None
	// Take what the choice needs from the menu before closing it: the
	// snapshot and word move out (no copy); a suggestion's text is copied,
	// and a copy that fails writes nothing.
	pending := Spell_Pending{
		field       = m.field_id,
		word        = m.word,
		has_version = m.has_version,
		version     = m.version,
		snapshot    = m.snapshot,
		word_text   = m.word_text,
	}
	m.snapshot, m.word_text = "", ""
	defer delete(pending.snapshot)
	defer delete(pending.word_text)
	// Every allocation the choice needs happens here, before any side
	// effect (the rebuild included).
	replacement, key: string
	clone_ok := len(pending.snapshot) > 0 && len(pending.word_text) > 0
	if clone_ok && row.kind == .Suggestion {
		err: mem.Allocator_Error
		replacement, err = strings.clone(row.text)
		clone_ok = err == nil && len(replacement) == len(row.text)
	} else if clone_ok {
		key, clone_ok = spell_accept_key(h, pending.word_text)
	}
	defer delete(replacement)
	defer delete(key)
	spell_menu_close(h)
	if !clone_ok {
		return spell_refuse(h, .Out_Of_Memory)
	}

	el, why := spell_revalidate(h, pending)
	if why == .Rebuild_Failed {
		st.last_refusal = why
		return false, false
	}
	if why != .None {
		return spell_refuse(h, why)
	}
	switch row.kind {
	case .No_Suggestions:
	case .Ignore, .Add:
		if !spell_accept(h, &key) {
			return spell_refuse(h, .Out_Of_Memory)
		}
		if row.kind == .Add {
			if st.has_checker && st.checker.learn != nil {
				_ = st.checker.learn(st.checker.ctx, pending.word_text)
			}
			if h.app.spell_check.on_add_word != nil {
				prev := dispatch_action_origin
				dispatch_action_origin = origin
				h.app.spell_check.on_add_word(h.app.user_data, pending.field, pending.word_text)
				dispatch_action_origin = prev
			}
		}
		return true, true
	case .Suggestion:
		return spell_replace(h, el, pending, replacement, origin)
	}
	return false, false
}

// Spell_Pending is a choice taken out of the closing menu: where it applies
// and what the field held when the menu opened. Owns snapshot and word_text.
@(private = "file")
Spell_Pending :: struct {
	field:       dagda.Object_Id,
	word:        dagda.Spell_Range,
	has_version: bool,
	version:     u64,
	snapshot:    string,
	word_text:   string,
}

@(private = "file")
spell_refuse :: proc(h: ^Host, why: Spell_Refusal) -> (needs_rebuild: bool, accepted: bool) {
	h.spell.last_refusal = why
	h.needs_redraw = true
	return true, false
}

// spell_revalidate pulls the app's live state (a rebuild, whatever the
// origin: a driver's frame may predate an external edit just as a click's
// may) and checks the choice still applies to it.
@(private = "file")
spell_revalidate :: proc(h: ^Host, p: Spell_Pending) -> (el: dagda.Resolved_Element, why: Spell_Refusal) {
	if !host_rebuild_frame(h) {
		return {}, .Rebuild_Failed
	}
	found: bool
	el, found = dagda.find(h.frame, p.field)
	if !found || !spell_is_target(h, p.field) || !h.text_edit.focused || h.text_edit.active_id != p.field {
		return {}, .Field_Gone
	}
	if dagda.is_composing(&h.text_edit.session) {
		return {}, .Composing
	}
	if h.app.text_version_of != nil {
		live, live_ok := h.app.text_version_of(h.app.user_data, p.field)
		if live_ok != p.has_version || (live_ok && live != p.version) {
			return {}, .Version_Changed
		}
	}
	if el.text != p.snapshot || p.word.end > len(el.text) || el.text[p.word.start:p.word.end] != p.word_text {
		return {}, .Text_Changed
	}
	return el, .None
}

// spell_accept_key is the copy spell_accept stores for word: its lower-case
// form, or "" when that is already accepted. ok is false when it cannot be
// made.
@(private = "file")
spell_accept_key :: proc(h: ^Host, word: string) -> (key: string, ok: bool) {
	buf: [dagda.SPELL_MAX_WORD_BYTES * 2]u8
	lower, norm_ok := dagda.spell_normalize(word, buf[:], true)
	if !norm_ok {
		return "", false
	}
	if lower in h.spell.accepted {
		return "", true
	}
	err: mem.Allocator_Error
	key, err = strings.clone(lower)
	if err != nil || len(key) != len(lower) {
		delete(key)
		return "", false
	}
	return key, true
}

// spell_accept stops marking the word for the rest of the session, taking
// ownership of key^ (from spell_accept_key) on success.
@(private = "file")
spell_accept :: proc(h: ^Host, key: ^string) -> bool {
	st := &h.spell
	if len(key^) > 0 {
		if st.accepted == nil {
			st.accepted = make(map[string]struct{})
		}
		if _, err := map_insert(&st.accepted, key^, struct{}{}); err != nil {
			return false
		}
		key^ = ""
	}
	st.generation += 1 // every field is checked again on the next rebuild
	return true
}

// spell_replace writes replacement over the word of a revalidated choice.
@(private = "file")
spell_replace :: proc(h: ^Host, el: dagda.Resolved_Element, p: Spell_Pending, replacement: string, origin: Action_Origin) -> (needs_rebuild: bool, accepted: bool) {
	st := &h.spell
	field, word := p.field, p.word
	te := &h.text_edit
	edit := dagda.replace_range(&te.session, el.text, word.start, word.end, replacement)
	proposal := Text_Edit_Proposal{
		field_id       = field,
		source         = .Spelling,
		current_text   = el.text,
		range_start    = word.start,
		range_end      = word.end,
		anchor         = te.session.anchor,
		caret          = te.session.caret,
		inserted_text  = replacement,
		proposed_text  = edit.changed ? edit.text : el.text,
		proposed_caret = edit.caret,
	}
	res: Text_Edit_Result
	prev := dispatch_action_origin
	dispatch_action_origin = origin
	text_edit_commit_proposal(te, h.app.text_edit, h.app.user_data, el.text, &edit, proposal, h.app.on_text_before_commit, false, &res)
	dispatch_action_origin = prev
	if !res.needs_rebuild {
		return spell_refuse(h, .App_Refused)
	}
	host_clear_pending_text_cmd_edit(h)
	if res.has_pending_edit {
		h.pending_text_cmd_edit = res.pending_edit
		h.has_pending_text_cmd_edit = true
	}
	st.typed = false
	st.replaced += 1
	return true, true
}

// spell_menu_reconcile runs after each rebuild: the menu closes when its
// field leaves the frame, loses spell checking or focus, starts composing,
// or its text changes in any way (the suggestions belong to the old text).
@(private = "package")
spell_menu_reconcile :: proc(h: ^Host) {
	if h.popup.kind != .Spelling {
		return
	}
	m := &h.spell.menu
	el, found := dagda.find(h.frame, m.field_id)
	if !found || !spell_is_target(h, m.field_id) || !h.text_edit.focused || h.text_edit.active_id != m.field_id ||
	   dagda.is_composing(&h.text_edit.session) || el.text != m.snapshot {
		swallow := h.popup.swallow_up
		spell_menu_close(h)
		h.popup.swallow_up = swallow
		return
	}
	if h.app.text_version_of != nil {
		v, ok := h.app.text_version_of(h.app.user_data, m.field_id)
		if ok != m.has_version || (ok && v != m.version) {
			swallow := h.popup.swallow_up
			spell_menu_close(h)
			h.popup.swallow_up = swallow
		}
	}
}

// spell_handle_key_event: with the menu open, Up/Down move, Home/End go to
// the first/last row, Enter or Space chooses, Escape, Tab, Shift+F10 and the
// Menu key close it, and other keys are swallowed. Closed, Shift+F10 or the
// Menu key opens it when the caret is in a misspelled word. An active
// composition takes precedence over all of these.
@(private = "package")
spell_handle_key_event :: proc(h: ^Host, ev: ^sdl.Event) -> (consumed: bool, needs_rebuild: bool) {
	if ev.type == .WINDOW_FOCUS_LOST {
		spell_menu_close(h)
		return false, false
	}
	if ev.type != .KEY_DOWN && ev.type != .KEY_UP {
		return false, false
	}
	if menu_is_composing(h) {
		return false, false
	}
	key := ev.key.key
	mod := ev.key.mod
	shift := (mod & sdl.KMOD_SHIFT) != {}
	others := (mod & (sdl.KMOD_ALT | sdl.KMOD_CTRL | sdl.KMOD_GUI)) != {}
	menu_key := (key == sdl.K_F10 && shift && !others) || (key == sdl.K_APPLICATION && !others)
	if h.popup.kind != .Spelling {
		if ev.type == .KEY_DOWN && !ev.key.repeat && menu_key && spell_try_open_at_caret(h) {
			return true, false
		}
		return false, false
	}
	if ev.type != .KEY_DOWN {
		return true, false
	}
	switch {
	case key == sdl.K_ESCAPE || key == sdl.K_TAB || menu_key:
		spell_menu_close(h)
		return true, false
	case key == sdl.K_UP || key == sdl.K_DOWN:
		spell_menu_set_highlight(h, spell_menu_step(h, h.popup.highlighted, key == sdl.K_DOWN ? 1 : -1))
		return true, false
	case key == sdl.K_HOME || key == sdl.K_END:
		spell_menu_set_highlight(h, spell_menu_step(h, -1, key == sdl.K_HOME ? 1 : -1))
		return true, false
	case key == sdl.K_RETURN || key == sdl.K_KP_ENTER || key == sdl.K_SPACE:
		if ev.key.repeat || !h.popup.has_highlighted {
			return true, false
		}
		rebuild, _ := spell_choose(h, h.popup.highlighted, .Local)
		return true, rebuild
	}
	return true, false
}

// spell_handle_mouse_event: open, the menu owns the pointer (hover
// highlights, a press on a row chooses it, a press elsewhere closes it).
// Closed, a secondary press on a misspelled word opens it.
@(private = "package")
spell_handle_mouse_event :: proc(h: ^Host, ev: ^sdl.Event) -> (consumed: bool, needs_rebuild: bool) {
	#partial switch ev.type {
	case .MOUSE_MOTION:
		if h.popup.kind != .Spelling {
			return false, false
		}
		in_popup, index := spell_menu_hit_row(h, {ev.motion.x, ev.motion.y})
		if in_popup && index >= 0 && index != h.popup.highlighted && spell_row_choosable(h.spell.menu.rows[index]) {
			spell_menu_set_highlight(h, index)
		}
		return true, false
	case .MOUSE_WHEEL:
		return h.popup.kind == .Spelling, false
	case .MOUSE_BUTTON_DOWN:
		p := dagda.Point{ev.button.x, ev.button.y}
		if h.popup.kind == .Spelling {
			in_popup, index := spell_menu_hit_row(h, p)
			rebuild := false
			if in_popup {
				if ev.button.button == sdl.BUTTON_LEFT && index >= 0 {
					rebuild, _ = spell_choose(h, index, .Local)
				}
			} else {
				spell_menu_close(h)
			}
			h.popup.swallow_up = true
			return true, rebuild
		}
		if ev.button.button == sdl.BUTTON_RIGHT && spell_try_open_at_point(h, p) {
			h.popup.swallow_up = true
			return true, false
		}
		return false, false
	case .MOUSE_BUTTON_UP:
		if h.popup.swallow_up {
			h.popup.swallow_up = false
			return true, false
		}
		return h.popup.kind == .Spelling, false
	}
	return false, false
}

// spell_text_event_allowed: typing is swallowed while the menu is open; IME
// events still reach the composing field.
@(private = "package")
spell_text_event_allowed :: proc(h: ^Host, ev: ^sdl.Event) -> bool {
	if h.popup.kind != .Spelling {
		return true
	}
	return ev.type == .TEXT_EDITING || menu_is_composing(h)
}

// spell_driver_choose is the driver path: invoking a row's .Activate while
// the menu is open does what choosing it does, with origin .Driver.
@(private = "package")
spell_driver_choose :: proc(h: ^Host, id: dagda.Object_Id) -> (handled: bool, accepted: bool) {
	if !spell_menu_active(h) {
		return false, false
	}
	for row, i in h.spell.menu.rows {
		if row.id == id {
			if !spell_row_choosable(row) {
				return true, false
			}
			_, acc := spell_choose(h, i, .Driver)
			return true, acc
		}
	}
	return false, false
}

SPELL_ROW_ROLES := [Spell_Menu_Row_Kind]string{
	.Suggestion     = "spelling.suggestion",
	.No_Suggestions = "spelling.none",
	.Ignore         = "spelling.ignore",
	.Add            = "spelling.add",
}

// spell_menu_draw paints the open menu over the window.
@(private = "package")
spell_menu_draw :: proc(h: ^Host, scale_x, scale_y: f32) {
	if h.popup.kind != .Spelling {
		return
	}
	popup := spell_menu_rect(h)
	if popup.width <= 0 || popup.height <= 0 {
		return
	}
	r := h.renderer
	win_clip := menu_window_clip_px(h, scale_x, scale_y)
	popup_px := scale_frect({popup.x, popup.y, popup.width, popup.height}, scale_x, scale_y)
	px0 := max(i32(math.floor(popup_px.x)), win_clip.x)
	py0 := max(i32(math.floor(popup_px.y)), win_clip.y)
	px1 := min(i32(math.ceil(popup_px.x + popup_px.w)), win_clip.x + win_clip.w)
	py1 := min(i32(math.ceil(popup_px.y + popup_px.h)), win_clip.y + win_clip.h)
	clip := sdl.Rect{x = px0, y = py0, w = max(px1 - px0, 0), h = max(py1 - py0, 0)}
	popup_shadow_draw(h, popup, win_clip, scale_x, scale_y, .Spelling) // #310
	sdl.SetRenderClipRect(r, &clip)
	defer host_reset_clip(h)

	sdl.SetRenderDrawColor(r, MENU_POPUP_BG.r, MENU_POPUP_BG.g, MENU_POPUP_BG.b, MENU_POPUP_BG.a)
	fill_rect_snapped(r, popup_px)
	sep_drawn := false
	lm := popup_list_metrics(h)
	for row, i in h.spell.menu.rows {
		rr := spell_menu_row_rect(h, popup, i)
		if (row.kind == .Ignore || row.kind == .Add) && !sep_drawn {
			sep := scale_frect({popup.x + 8, rr.y - lm.sep_h * 0.5, popup.width - 16, 1}, scale_x, scale_y)
			sdl.SetRenderDrawColor(r, MENU_POPUP_BORDER.r, MENU_POPUP_BORDER.g, MENU_POPUP_BORDER.b, MENU_POPUP_BORDER.a)
			fill_rect_snapped(r, sep)
			sep_drawn = true
		}
		choosable := spell_row_choosable(row)
		if choosable && h.popup.has_highlighted && h.popup.highlighted == i {
			row_px := scale_frect({rr.x, rr.y, rr.width, rr.height}, scale_x, scale_y)
			sdl.SetRenderDrawColor(r, MENU_ITEM_HIGHLIGHT_BG.r, MENU_ITEM_HIGHLIGHT_BG.g, MENU_ITEM_HIGHLIGHT_BG.b, MENU_ITEM_HIGHLIGHT_BG.a)
			fill_rect_snapped(r, row_px)
		}
		tx := rr.x + lm.pad_x
		ty := optical_text_y(&h.font, rr, lm.font_px, lm.face, scale_y)
		color := choosable ? MENU_ITEM_ENABLED_TEXT : MENU_ITEM_DISABLED_TEXT
		menu_draw_fitted_label(&h.font, r, row.text, tx, ty, max(rr.x + rr.width - lm.pad_x - tx, 0), color, scale_x, scale_y, &clip, px = lm.font_px, face = lm.face)
	}
	sdl.SetRenderDrawColor(r, MENU_POPUP_BORDER.r, MENU_POPUP_BORDER.g, MENU_POPUP_BORDER.b, MENU_POPUP_BORDER.a)
	stroke_rect_snapped(r, popup_px)
}
