package codeview

import "core:fmt"
import "core:mem"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

// Target owns the borrowed tables that sdlhost.App reads on every rebuild, so a
// Code_View (or multiple code views / blocks) can build alongside an app's own
// UI with zero steady-state per-frame heap allocations (#409).
//
// Table composition:
//   If the app sets any of its own tables on sdlhost.App (graphics,
//   label_styles, button_styles, styled_texts, text_families,
//   selectable_text_targets, wrap_text_targets, scroll_containers,
//   font_families) BEFORE calling target_attach(&target, &app), Target saves
//   those slice descriptors, enlarges its backing tables to accommodate both
//   the app's entries and Code_View entries, composes font_families, and copies
//   the app's live entries into the combined tables on every target_end.
//
// Dynamic growth vs fixed attached tables:
//   - elements, spans, child_ids, and formatted text chunks grow automatically
//     even after target_attach (re-bound in target_end), so syntax highlighting
//     spans are NEVER silently dropped.
//   - Because sdlhost.run copies the slice headers of App.graphics,
//     App.label_styles, etc. once at startup, those 8 tables cannot relocate
//     after target_attach. Default capacities comfortably fit worst-case
//     160-row side-by-side diffs plus app chrome; if a caller still exhausts a
//     fixed table after target_attach, Target marks overflow = true, records
//     overflow_table, and logs a warning once in development builds.

DEFAULT_RESERVED_ID :: dagda.Object_Id(0xDA6D_AC0D_FFFF_FFFF)

// Id_Range reserves a contiguous range of dagda.Object_Id values
// [base, base + count) for a single Code_View's internal elements (gutter
// chrome, code.line elements, code.hunk banners, and per-line backgrounds).
Id_Range :: struct {
	base:  dagda.Object_Id,
	count: u64,
}

id_ranges_overlap :: proc(a, b: Id_Range) -> bool {
	if a.count == 0 || b.count == 0 {
		return false
	}
	a0 := u64(a.base)
	b0 := u64(b.base)
	a1 := a0 + min(a.count, max(u64) - a0)
	b1 := b0 + min(b.count, max(u64) - b0)
	return a0 < b1 && b0 < a1
}

id_range_contains :: proc(r: Id_Range, id: dagda.Object_Id) -> bool {
	if r.count == 0 {
		return false
	}
	v := u64(id)
	b := u64(r.base)
	return v >= b && (v - b) < r.count
}

Target_Capacity :: struct {
	elements:          int,
	graphics:          int,
	label_styles:      int,
	button_styles:     int,
	styled_texts:      int,
	text_families:     int,
	selectable:        int,
	wrap_targets:      int,
	scroll_containers: int,
	spans:             int,
	child_ids:         int,
	text_bytes:        int,
}

// Sized with headroom for worst-case MAX_VISIBLE_ROWS (160) in side-by-side
// diff mode (up to 640 label styles/text families, 320 styled/selectable/wrap
// entries, 324 graphics, 160+ gutter/hunk buttons) plus app controls.
DEFAULT_TARGET_CAPACITY :: Target_Capacity{
	elements          = 2048,
	graphics          = 1024,
	label_styles      = 1024,
	button_styles     = 512,
	styled_texts      = 512,
	text_families     = 1024,
	selectable        = 512,
	wrap_targets      = 512,
	scroll_containers = 32,
	spans             = 16384,
	child_ids         = 2048,
	text_bytes        = 65536,
}

@(private = "file")
Slice_Binding :: struct {
	entry_idx: int,
	start:     int,
	count:     int,
}

@(private = "file")
Emitted_View_Range :: struct {
	id:    dagda.Object_Id,
	range: Id_Range,
}

Target :: struct {
	allocator:   mem.Allocator,
	reserved_id: dagda.Object_Id,
	attached:    bool,

	// Growable per-frame storage (re-bound into Canvas / entries on target_end).
	elements:            [dynamic]dagda.Canvas_Element,
	spans:               [dynamic]dagda.Text_Style_Span,
	child_ids:           [dynamic]dagda.Object_Id,
	styled_span_binds:   [dynamic]Slice_Binding,
	scroll_child_binds:  [dynamic]Slice_Binding,

	// Host-borrowed App tables (growable before target_attach; fixed-address
	// after target_attach to uphold sdlhost.App's slice-borrowing contract).
	graphics:          [dynamic]sdlhost.Graphic,
	label_styles:      [dynamic]dagda.Label_Style_Entry,
	button_styles:     [dynamic]dagda.Button_Style_Entry,
	styled_texts:      [dynamic]dagda.Styled_Text_Entry,
	text_families:     [dynamic]dagda.Text_Family_Entry,
	selectable:        [dynamic]dagda.Object_Id,
	wrap_targets:      [dynamic]dagda.Object_Id,
	scroll_containers: [dynamic]dagda.Scroll_Container,

	// App's pre-existing borrowed tables saved by target_attach and composed
	// into Target's tables on every target_end.
	app_graphics:          []sdlhost.Graphic,
	app_label_styles:      []dagda.Label_Style_Entry,
	app_button_styles:     []dagda.Button_Style_Entry,
	app_styled_texts:      []dagda.Styled_Text_Entry,
	app_text_families:     []dagda.Text_Family_Entry,
	app_selectable:        []dagda.Object_Id,
	app_wrap_targets:      []dagda.Object_Id,
	app_scroll_containers: []dagda.Scroll_Container,

	// Double-buffered chunked frame text scratch (gutter numbers, badges) so
	// strings from the previous frame stay valid while the next frame builds,
	// and growing by adding a new chunk never relocates earlier strings.
	text_chunks:     [2][dynamic][]u8,
	text_chunk_size: int,
	text_side:       int,
	text_chunk_idx:  int,
	text_used:       int,

	// Composed font families owned by Target for App.font_families.
	font_families:   [dynamic]sdlhost.Font_Family,
	mono_family:     sdlhost.Font_Family,
	has_mono_family: bool,

	// Per-frame view ID range collision tracker.
	emitted_views:     [dynamic]Emitted_View_Range,
	id_collision:      bool,
	collision_logged:  bool,

	n_elements:          int,
	n_graphics:          int,
	n_label_styles:      int,
	n_button_styles:     int,
	n_styled_texts:      int,
	n_text_families:     int,
	n_selectable:        int,
	n_wrap_targets:      int,
	n_scroll_containers: int,
	n_spans:             int,
	n_child_ids:         int,

	overflow:          bool,
	overflow_count:    int,
	overflow_table:    string,
	overflow_logged:   bool,
	id_range_overflow: bool,
}

target_init :: proc(
	t: ^Target,
	cap := DEFAULT_TARGET_CAPACITY,
	reserved_id := DEFAULT_RESERVED_ID,
	allocator := context.allocator,
) -> bool {
	t^ = {
		allocator       = allocator,
		reserved_id     = reserved_id,
		text_chunk_size = max(cap.text_bytes, 4096),
	}

	ok := true
	alloc_dyn :: proc(ok: ^bool, $T: typeid, n: int, a: mem.Allocator) -> [dynamic]T {
		s, err := make([dynamic]T, max(n, 1), max(n, 1), a)
		if err != nil {
			ok^ = false
		}
		return s
	}
	alloc_res :: proc(ok: ^bool, $T: typeid, n: int, a: mem.Allocator) -> [dynamic]T {
		s, err := make([dynamic]T, 0, max(n, 1), a)
		if err != nil {
			ok^ = false
		}
		return s
	}

	t.elements = alloc_res(&ok, dagda.Canvas_Element, cap.elements, allocator)
	t.spans = alloc_res(&ok, dagda.Text_Style_Span, cap.spans, allocator)
	t.child_ids = alloc_res(&ok, dagda.Object_Id, cap.child_ids, allocator)
	t.styled_span_binds = alloc_res(&ok, Slice_Binding, cap.styled_texts, allocator)
	t.scroll_child_binds = alloc_res(&ok, Slice_Binding, cap.scroll_containers, allocator)

	t.graphics = alloc_dyn(&ok, sdlhost.Graphic, cap.graphics, allocator)
	t.label_styles = alloc_dyn(&ok, dagda.Label_Style_Entry, cap.label_styles, allocator)
	t.button_styles = alloc_dyn(&ok, dagda.Button_Style_Entry, cap.button_styles, allocator)
	t.styled_texts = alloc_dyn(&ok, dagda.Styled_Text_Entry, cap.styled_texts, allocator)
	t.text_families = alloc_dyn(&ok, dagda.Text_Family_Entry, cap.text_families, allocator)
	t.selectable = alloc_dyn(&ok, dagda.Object_Id, cap.selectable, allocator)
	t.wrap_targets = alloc_dyn(&ok, dagda.Object_Id, cap.wrap_targets, allocator)
	t.scroll_containers = alloc_dyn(&ok, dagda.Scroll_Container, cap.scroll_containers, allocator)

	t.text_chunks[0].allocator = allocator
	t.text_chunks[1].allocator = allocator
	t.font_families.allocator = allocator
	t.emitted_views.allocator = allocator

	for side in 0 ..< 2 {
		chunk, cerr := make([]u8, t.text_chunk_size, allocator)
		if cerr != nil {
			ok = false
		} else {
			append(&t.text_chunks[side], chunk)
		}
	}

	if !ok {
		target_destroy(t)
		return false
	}
	if mono, found := default_monospace_family(); found {
		t.mono_family = mono
		t.has_mono_family = true
	}
	target_pad(t)
	return true
}

target_destroy :: proc(t: ^Target) {
	if t == nil {
		return
	}
	a := t.allocator
	if a.procedure == nil {
		a = context.allocator
	}
	delete(t.elements)
	delete(t.spans)
	delete(t.child_ids)
	delete(t.styled_span_binds)
	delete(t.scroll_child_binds)
	delete(t.graphics)
	delete(t.label_styles)
	delete(t.button_styles)
	delete(t.styled_texts)
	delete(t.text_families)
	delete(t.selectable)
	delete(t.wrap_targets)
	delete(t.scroll_containers)
	delete(t.font_families)
	delete(t.emitted_views)
	for side in 0 ..< 2 {
		for chunk in t.text_chunks[side] {
			delete(chunk, a)
		}
		delete(t.text_chunks[side])
	}
	t^ = {}
}

@(private = "file")
ensure_table_len :: proc(arr: ^[dynamic]$T, want: int) {
	if len(arr^) < want {
		resize(arr, want)
	}
}

@(private = "file")
note_overflow :: proc(t: ^Target, table: string) {
	t.overflow = true
	t.overflow_count += 1
	if len(t.overflow_table) == 0 {
		t.overflow_table = table
	}
	if !t.overflow_logged {
		t.overflow_logged = true
		when ODIN_OPTIMIZATION_MODE == .None || ODIN_DEBUG {
			fmt.eprintf(
				"dagda/codeview: Target.%s capacity exhausted after target_attach; pass a larger Target_Capacity to target_init\n",
				table,
			)
		}
	}
}

// target_attach binds Target's borrowed tables (and default monospace font
// family, when available) onto app before sdlhost.run. Any tables already
// populated on app before target_attach are preserved and composed with
// Target's entries on every target_end.
target_attach :: proc(t: ^Target, app: ^sdlhost.App) {
	if t == nil || app == nil {
		return
	}
	// Save app's own tables (avoid aliasing if target_attach is called twice).
	if len(app.graphics) > 0 && raw_data(app.graphics) != raw_data(t.graphics) {
		t.app_graphics = app.graphics
		ensure_table_len(&t.graphics, len(t.graphics) + len(t.app_graphics))
	}
	if len(app.label_styles) > 0 && raw_data(app.label_styles) != raw_data(t.label_styles) {
		t.app_label_styles = app.label_styles
		ensure_table_len(&t.label_styles, len(t.label_styles) + len(t.app_label_styles))
	}
	if len(app.button_styles) > 0 && raw_data(app.button_styles) != raw_data(t.button_styles) {
		t.app_button_styles = app.button_styles
		ensure_table_len(&t.button_styles, len(t.button_styles) + len(t.app_button_styles))
	}
	if len(app.styled_texts) > 0 && raw_data(app.styled_texts) != raw_data(t.styled_texts) {
		t.app_styled_texts = app.styled_texts
		ensure_table_len(&t.styled_texts, len(t.styled_texts) + len(t.app_styled_texts))
	}
	if len(app.text_families) > 0 && raw_data(app.text_families) != raw_data(t.text_families) {
		t.app_text_families = app.text_families
		ensure_table_len(&t.text_families, len(t.text_families) + len(t.app_text_families))
	}
	if len(app.selectable_text_targets) > 0 && raw_data(app.selectable_text_targets) != raw_data(t.selectable) {
		t.app_selectable = app.selectable_text_targets
		ensure_table_len(&t.selectable, len(t.selectable) + len(t.app_selectable))
	}
	if len(app.wrap_text_targets) > 0 && raw_data(app.wrap_text_targets) != raw_data(t.wrap_targets) {
		t.app_wrap_targets = app.wrap_text_targets
		ensure_table_len(&t.wrap_targets, len(t.wrap_targets) + len(t.app_wrap_targets))
	}
	if len(app.scroll_containers) > 0 && raw_data(app.scroll_containers) != raw_data(t.scroll_containers) {
		t.app_scroll_containers = app.scroll_containers
		ensure_table_len(&t.scroll_containers, len(t.scroll_containers) + len(t.app_scroll_containers))
	}

	// Compose font_families: keep every family the app registered plus the
	// default monospace family if not already registered under the same name.
	if len(app.font_families) == 0 || raw_data(app.font_families) != raw_data(t.font_families) {
		clear(&t.font_families)
		has_same_name := false
		for ff in app.font_families {
			append(&t.font_families, ff)
			if t.has_mono_family && ff.name == t.mono_family.name {
				has_same_name = true
			}
		}
		if t.has_mono_family && !has_same_name {
			append(&t.font_families, t.mono_family)
		}
		if len(t.font_families) > 0 {
			app.font_families = t.font_families[:]
		}
	}

	target_pad(t)
	t.attached = true

	app.graphics = t.graphics[:]
	app.label_styles = t.label_styles[:]
	app.button_styles = t.button_styles[:]
	app.styled_texts = t.styled_texts[:]
	app.text_families = t.text_families[:]
	app.selectable_text_targets = t.selectable[:]
	app.wrap_text_targets = t.wrap_targets[:]
	app.scroll_containers = t.scroll_containers[:]
}

target_begin :: proc(t: ^Target) {
	clear(&t.elements)
	clear(&t.spans)
	clear(&t.child_ids)
	clear(&t.styled_span_binds)
	clear(&t.scroll_child_binds)
	clear(&t.emitted_views)

	t.n_elements = 0
	t.n_graphics = 0
	t.n_label_styles = 0
	t.n_button_styles = 0
	t.n_styled_texts = 0
	t.n_text_families = 0
	t.n_selectable = 0
	t.n_wrap_targets = 0
	t.n_scroll_containers = 0
	t.n_spans = 0
	t.n_child_ids = 0
	t.overflow = false
	t.overflow_table = ""
	t.id_collision = false
	t.id_range_overflow = false
	t.text_side = 1 - t.text_side
	t.text_chunk_idx = 0
	t.text_used = 0
}

target_pad :: proc(t: ^Target) {
	r := t.reserved_id
	for &g in t.graphics[t.n_graphics:] { g = {id = r} }
	for &e in t.label_styles[t.n_label_styles:] { e = {id = r} }
	for &e in t.button_styles[t.n_button_styles:] { e = {id = r} }
	for &e in t.styled_texts[t.n_styled_texts:] { e = {id = r} }
	for &e in t.text_families[t.n_text_families:] { e = {id = r} }
	for &e in t.selectable[t.n_selectable:] { e = r }
	for &e in t.wrap_targets[t.n_wrap_targets:] { e = r }
	for &e in t.scroll_containers[t.n_scroll_containers:] { e = {id = r} }
}

target_end :: proc(t: ^Target, size: dagda.Size) -> dagda.Canvas {
	// Re-bind dynamic span and child_id slices after all appends so any growth
	// during the frame never leaves stale slice pointers.
	for b in t.styled_span_binds {
		t.styled_texts[b.entry_idx].spans = t.spans[b.start:b.start + b.count]
	}
	for b in t.scroll_child_binds {
		t.scroll_containers[b.entry_idx].child_ids = t.child_ids[b.start:b.start + b.count]
	}

	// Compose any app-owned tables saved during target_attach.
	for g in t.app_graphics { _ = target_add_graphic(t, g) }
	for e in t.app_label_styles { _ = target_add_label_style(t, e.id, e.style) }
	for e in t.app_button_styles { _ = target_add_button_style(t, e.id, e.style) }
	for e in t.app_styled_texts { _ = target_add_styled_entry_raw(t, e) }
	for e in t.app_text_families { _ = target_add_text_family(t, e.id, e.family) }
	for id in t.app_selectable { _ = target_add_selectable(t, id) }
	for id in t.app_wrap_targets { _ = target_add_wrap(t, id) }
	for sc in t.app_scroll_containers { _ = target_add_scroll(t, sc) }

	target_pad(t)
	return dagda.Canvas{
		size     = size,
		elements = t.elements[:t.n_elements],
	}
}

// target_register_view_range records a Code_View's root ID and internal ID
// range for the current frame and checks for overlaps against other emitted
// views (and self-containment of view_id inside r). Returns false and logs an
// error in every build if a collision or invalid range is detected; callers
// must refuse to emit elements for a rejected view so duplicate IDs are never
// emitted.
target_register_view_range :: proc(t: ^Target, view_id: dagda.Object_Id, r: Id_Range) -> bool {
	if t == nil {
		return true
	}
	collision := r.count < MIN_ID_RANGE_SIZE || id_range_contains(r, view_id)
	if !collision {
		for prev in t.emitted_views {
			if prev.id == view_id ||
			   id_ranges_overlap(prev.range, r) ||
			   id_range_contains(prev.range, view_id) ||
			   id_range_contains(r, prev.id) {
				collision = true
				break
			}
		}
	}
	if collision {
		t.id_collision = true
		if !t.collision_logged {
			t.collision_logged = true
			fmt.eprintf(
				"dagda/codeview: refusing to emit Code_View id=%d with invalid or colliding Id_Range [%d, +%d); assign disjoint Options.id_range values\n",
				u64(view_id), u64(r.base), r.count,
			)
		}
		return false
	}
	append(&t.emitted_views, Emitted_View_Range{id = view_id, range = r})
	return true
}

// --- Target append helpers ---------------------------------------------------

target_add_element :: proc(t: ^Target, el: dagda.Canvas_Element) -> bool {
	append(&t.elements, el)
	t.n_elements = len(t.elements)
	return true
}

target_append_elements :: proc(t: ^Target, els: []dagda.Canvas_Element) {
	if len(els) == 0 {
		return
	}
	append(&t.elements, ..els)
	t.n_elements = len(t.elements)
}

@(private = "file")
grow_or_overflow :: proc(t: ^Target, arr: ^[dynamic]$T, count: int, table: string) -> bool {
	if count < len(arr^) {
		return true
	}
	if t.attached {
		note_overflow(t, table)
		return false
	}
	new_len := max(len(arr^) * 2, count + 1)
	resize(arr, new_len)
	return true
}

target_add_graphic :: proc(t: ^Target, g: sdlhost.Graphic) -> bool {
	if !grow_or_overflow(t, &t.graphics, t.n_graphics, "graphics") {
		return false
	}
	t.graphics[t.n_graphics] = g
	t.n_graphics += 1
	return true
}

target_add_rect :: proc(
	t: ^Target,
	id: dagda.Object_Id,
	role: string,
	bounds: dagda.Rect,
	fill: dagda.Color,
	stroke: dagda.Color = {},
	stroke_width: f32 = 0,
	corner_radius: f32 = 0,
) -> bool {
	if !target_add_element(t, {info = {id = id, role = role}, kind = .Rectangle, bounds = bounds}) {
		return false
	}
	return target_add_graphic(t, {
		id            = id,
		fill          = fill,
		stroke        = stroke,
		stroke_width  = stroke_width,
		corner_radius = corner_radius,
	})
}

target_add_label_style :: proc(t: ^Target, id: dagda.Object_Id, style: dagda.Label_Style) -> bool {
	if !grow_or_overflow(t, &t.label_styles, t.n_label_styles, "label_styles") {
		return false
	}
	t.label_styles[t.n_label_styles] = {id = id, style = style}
	t.n_label_styles += 1
	return true
}

target_add_button_style :: proc(t: ^Target, id: dagda.Object_Id, style: dagda.Button_Style) -> bool {
	if !grow_or_overflow(t, &t.button_styles, t.n_button_styles, "button_styles") {
		return false
	}
	t.button_styles[t.n_button_styles] = {id = id, style = style}
	t.n_button_styles += 1
	return true
}

target_add_text_family :: proc(t: ^Target, id: dagda.Object_Id, family: string) -> bool {
	if len(family) == 0 {
		return true
	}
	if !grow_or_overflow(t, &t.text_families, t.n_text_families, "text_families") {
		return false
	}
	t.text_families[t.n_text_families] = {id = id, family = family}
	t.n_text_families += 1
	return true
}

target_add_selectable :: proc(t: ^Target, id: dagda.Object_Id) -> bool {
	if !grow_or_overflow(t, &t.selectable, t.n_selectable, "selectable") {
		return false
	}
	t.selectable[t.n_selectable] = id
	t.n_selectable += 1
	return true
}

target_add_wrap :: proc(t: ^Target, id: dagda.Object_Id) -> bool {
	if !grow_or_overflow(t, &t.wrap_targets, t.n_wrap_targets, "wrap_targets") {
		return false
	}
	t.wrap_targets[t.n_wrap_targets] = id
	t.n_wrap_targets += 1
	return true
}

@(private = "file")
target_add_styled_entry_raw :: proc(t: ^Target, entry: dagda.Styled_Text_Entry) -> bool {
	if !grow_or_overflow(t, &t.styled_texts, t.n_styled_texts, "styled_texts") {
		return false
	}
	t.styled_texts[t.n_styled_texts] = entry
	t.n_styled_texts += 1
	return true
}

target_add_styled_spans :: proc(t: ^Target, id: dagda.Object_Id, spans: []dagda.Text_Style_Span) -> bool {
	if len(spans) == 0 {
		return true
	}
	if !grow_or_overflow(t, &t.styled_texts, t.n_styled_texts, "styled_texts") {
		return false
	}
	start := len(t.spans)
	append(&t.spans, ..spans)
	t.n_spans = len(t.spans)
	entry_idx := t.n_styled_texts
	t.styled_texts[entry_idx] = {id = id, spans = t.spans[start:t.n_spans]}
	append(&t.styled_span_binds, Slice_Binding{entry_idx = entry_idx, start = start, count = len(spans)})
	t.n_styled_texts += 1
	return true
}

target_add_scroll :: proc(t: ^Target, sc: dagda.Scroll_Container) -> bool {
	if !grow_or_overflow(t, &t.scroll_containers, t.n_scroll_containers, "scroll_containers") {
		return false
	}
	t.scroll_containers[t.n_scroll_containers] = sc
	t.n_scroll_containers += 1
	return true
}

target_add_scroll_with_children :: proc(t: ^Target, sc: dagda.Scroll_Container, child_ids: []dagda.Object_Id) -> bool {
	if !grow_or_overflow(t, &t.scroll_containers, t.n_scroll_containers, "scroll_containers") {
		return false
	}
	entry_idx := t.n_scroll_containers
	entry := sc
	if len(child_ids) > 0 {
		start := len(t.child_ids)
		append(&t.child_ids, ..child_ids)
		t.n_child_ids = len(t.child_ids)
		entry.child_ids = t.child_ids[start:t.n_child_ids]
		append(&t.scroll_child_binds, Slice_Binding{entry_idx = entry_idx, start = start, count = len(child_ids)})
	} else {
		entry.child_ids = nil
	}
	t.scroll_containers[entry_idx] = entry
	t.n_scroll_containers += 1
	return true
}

target_alloc_child_slice :: proc(t: ^Target, ids: []dagda.Object_Id) -> []dagda.Object_Id {
	if len(ids) == 0 {
		return nil
	}
	start := len(t.child_ids)
	append(&t.child_ids, ..ids)
	t.n_child_ids = len(t.child_ids)
	return t.child_ids[start:t.n_child_ids]
}

target_fmt_text :: proc(t: ^Target, format: string, args: ..any) -> string {
	tmp_buf: [256]u8
	formatted := fmt.bprintf(tmp_buf[:], format, ..args)
	need := len(formatted)
	if need == 0 {
		return ""
	}
	chunks := &t.text_chunks[t.text_side]
	if t.text_chunk_idx >= len(chunks^) || t.text_used + need > len(chunks^[t.text_chunk_idx]) {
		// Advance to next existing chunk or allocate a fresh chunk so
		// previously returned slices in earlier chunks never move.
		t.text_chunk_idx += 1
		t.text_used = 0
		for t.text_chunk_idx < len(chunks^) && need > len(chunks^[t.text_chunk_idx]) {
			t.text_chunk_idx += 1
		}
		if t.text_chunk_idx >= len(chunks^) {
			sz := max(t.text_chunk_size, need)
			new_chunk := make([]u8, sz, t.allocator)
			append(chunks, new_chunk)
			t.text_chunk_idx = len(chunks^) - 1
		}
	}
	dst := chunks^[t.text_chunk_idx][t.text_used : t.text_used + need]
	copy(dst, formatted)
	t.text_used += need
	return string(dst)
}

// part_id derives a deterministic 64-bit sub-element ID from owner and part
// using SplitMix64 (retained for static emit_block sub-elements).
part_id :: proc(owner: dagda.Object_Id, part: u64) -> dagda.Object_Id {
	z := u64(owner) + 0x9E37_79B9_7F4A_7C15 * (part + 1)
	z = (z ~ (z >> 30)) * 0xBF58_476D_1CE4_E5B9
	z = (z ~ (z >> 27)) * 0x94D0_49BB_1331_11EB
	return dagda.Object_Id(z ~ (z >> 31))
}
