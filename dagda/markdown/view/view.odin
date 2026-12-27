// Package mdview implements the native, selectable, inspectable, virtualized
// Dagda Markdown view on top of dagda/markdown, styled text, inline links,
// document-level read-only label selection, the variable-height virtual list,
// and the image loader (#408).
package mdview

import "core:fmt"
import "core:math"
import "core:mem"
import "dagda:dagda"
import md "dagda:dagda/markdown"
import "dagda:dagda/sdlhost"

SCROLLBAR_RESERVE :: f32(16)

// Copy_Mode chooses what Primary+C and right-click Copy place on the clipboard
// when text is selected inside the Markdown view.
Copy_Mode :: enum u8 {
	Plain_Text, // default: copies visible plain text
	Markdown,   // copies canonical Markdown source for the selected range
}

// Link_Event is returned by view_handle_link when a person clicks, activates
// via keyboard, or a driver invokes a link inside the Markdown document.
// Note: the parser preserves valid CommonMark link destinations verbatim
// (including non-HTTP schemes such as javascript:). Apps MUST allow-list
// schemes (e.g. https://, http://, mailto:) before opening ev.url.
Link_Event :: struct {
	action_id: dagda.Object_Id,
	owner_id:  dagda.Object_Id,
	url:       string,
	title:     string,
	text:      string,
}

// Image_Resolution maps a Markdown image src (from `![alt](src)`) to an
// Image_Source.id registered in sdlhost.App.images, with optional natural
// display dimensions in logical points (0 = default sizing).
Image_Resolution :: struct {
	image_id: u64,
	width:    f32,
	height:   f32,
}

Image_Resolver_Proc :: #type proc(user_data: rawptr, src: string) -> (res: Image_Resolution, ok: bool)

// =============================================================================
// HOOK FOR ISSUE #409 (Native Code View)
// =============================================================================
//
// Companion issue #409 implements a native syntax-highlighted code view.
// Until #409 lands, fenced code blocks render as plain monospace selectable
// labels inside a themed code surface. When #409 is ready, plug it in by
// setting `view.code_block_hook` with `measure` and `build` procs:
//
//   - `measure` computes the code block's total height at `width` logical pts
//     (called lazily by the variable-height virtual list).
//   - `build` emits the code block's elements into `v` within `rect` (in
//     scroll-container content coordinates) and registers their IDs as scroll
//     children via `view_emit_scroll_element`. Return true if rendered; return
//     false to fall back to the built-in plain monospace renderer.

Code_Block_Measure_Proc :: #type proc(
	user_data: rawptr,
	block_id: dagda.Object_Id,
	language: string,
	code: string,
	width: f32,
	theme: md.Theme,
) -> (height: f32, ok: bool)

Code_Block_Build_Proc :: #type proc(
	user_data: rawptr,
	v: ^View,
	block_id: dagda.Object_Id,
	language: string,
	code: string,
	rect: dagda.Rect,
	theme: md.Theme,
) -> bool

Code_Block_Hook :: struct {
	user_data: rawptr,
	measure:   Code_Block_Measure_Proc,
	build:     Code_Block_Build_Proc,
}

// Capacity sets initial pre-allocation hints for View's per-frame dynamic
// tables. Tables grow automatically as needed so content is never silently
// dropped, even for wide tables or large viewports.
Capacity :: struct {
	elements:      int,
	graphics:      int,
	label_styles:  int,
	styled_texts:  int,
	text_links:    int,
	inline_images: int,
	selectable:    int,
	wrap:          int,
	text_families: int,
	a11y:          int,
	scroll_kids:   int,
	text_bytes:    int,
}

DEFAULT_CAPACITY :: Capacity{
	elements      = 256,
	graphics      = 128,
	label_styles  = 128,
	styled_texts  = 64,
	text_links    = 64,
	inline_images = 32,
	selectable    = 128,
	wrap          = 128,
	text_families = 64,
	a11y          = 128,
	scroll_kids   = 256,
	text_bytes    = 2048,
}

// Virtual_Row maps one row in the variable-height virtual list to either a
// non-table Flat_Block (table_row == -1) or a single row of a GFM table
// (table_row >= 0), so even tables with thousands of rows virtualize smoothly.
Virtual_Row :: struct {
	block_idx: int,
	table_row: int,
	row_id:    dagda.Object_Id,
}

// View holds the parsed Markdown document, theme tokens, virtualization state,
// and dynamically grown borrowed host tables. Allocate on the heap (or keep
// alive until sdlhost.run returns), initialize with view_init, wire with
// view_attach, and release with view_destroy.
View :: struct {
	allocator:     mem.Allocator,
	doc_id:        dagda.Object_Id,
	scroll_id:     dagda.Object_Id,
	reserved_id:   dagda.Object_Id,

	theme:         md.Theme,
	palette:       dagda.Palette,
	copy_mode:     Copy_Mode,

	doc:           md.Document,
	model:         md.Doc_Model,
	// Retired documents/models kept alive until the next view_begin so live
	// frames borrowing strings/spans during App.handle never dangle.
	retired_docs:   [dynamic]md.Document,
	retired_models: [dynamic]md.Doc_Model,

	// Virtual list rows (non-table blocks 1:1, GFM table rows 1:1).
	virtual_rows: [dynamic]Virtual_Row,
	vrow_id_map:  map[dagda.Object_Id]int,
	block_id_map: map[dagda.Object_Id]int,

	// Plug-in hooks
	code_block_hook:     Code_Block_Hook, // #409 code view hook
	image_resolver:      Image_Resolver_Proc,
	image_resolver_data: rawptr,

	// Layout / invalidation tracking
	last_content_w: f32,
	layout_dirty:   bool,
	measure_calls:  int,
	last_vis_first: int,
	last_vis_count: int,
	canvas_size:    dagda.Size,

	// Dynamically grown per-frame borrowed host tables (published to sdlhost
	// via sdlhost.set_frame_tables in view_end; never drop content silently).
	elements:          [dynamic]dagda.Canvas_Element,
	graphics:          [dynamic]sdlhost.Graphic,
	label_styles:      [dynamic]dagda.Label_Style_Entry,
	styled_texts:      [dynamic]dagda.Styled_Text_Entry,
	text_links:        [dynamic]dagda.Text_Link,
	inline_images:     [dynamic]dagda.Inline_Image,
	selectable:        [dynamic]dagda.Object_Id,
	wrap:              [dynamic]dagda.Object_Id,
	text_families:     [dynamic]sdlhost.Text_Family_Entry,
	a11y:              [dynamic]sdlhost.Accessibility_Node,
	scroll_kids:       [dynamic]dagda.Object_Id,
	scroll_containers: [1]dagda.Scroll_Container,

	// Double-buffered per-frame owned scratch strings (ordered list markers,
	// image fallback labels, etc.), keeping previous frame's strings alive
	// until the next view_begin with no fixed byte cap.
	frame_strings: [2][dynamic]string,
	scratch_side:  int,

	// Per-frame active counts (kept in sync with the dynamic slices above).
	n_elements:      int,
	n_graphics:      int,
	n_label_styles:  int,
	n_styled_texts:  int,
	n_text_links:    int,
	n_inline_images: int,
	n_selectable:    int,
	n_wrap:          int,
	n_text_families: int,
	n_a11y:          int,
	n_scroll_kids:   int,
	overflow:        bool,
}

// view_init pre-allocates growable borrowed tables and initializes theme tokens.
view_init :: proc(
	v: ^View,
	doc_id: dagda.Object_Id,
	scheme: md.Scheme = .Dark,
	scale: f32 = 1,
	high_contrast := false,
	capacity := DEFAULT_CAPACITY,
	reserved_id := md.DEFAULT_RESERVED_ID,
	allocator := context.allocator,
) -> bool {
	v^ = {}
	v.allocator = allocator
	v.doc_id = doc_id
	v.scroll_id = md.scroll_container_id(doc_id)
	v.reserved_id = reserved_id
	v.theme = md.theme_tokens(scheme, scale, high_contrast)
	v.palette = md.theme_palette(v.theme)

	v.retired_docs.allocator = allocator
	v.retired_models.allocator = allocator
	v.virtual_rows.allocator = allocator
	v.vrow_id_map.allocator = allocator
	v.block_id_map.allocator = allocator
	v.frame_strings[0].allocator = allocator
	v.frame_strings[1].allocator = allocator

	ok := true
	init_dyn :: proc(ok: ^bool, $T: typeid, cap_hint: int, a: mem.Allocator) -> [dynamic]T {
		d, err := make([dynamic]T, 0, max(cap_hint, 1), a)
		if err != nil {
			ok^ = false
		}
		return d
	}

	c := capacity
	v.elements = init_dyn(&ok, dagda.Canvas_Element, c.elements, allocator)
	v.graphics = init_dyn(&ok, sdlhost.Graphic, c.graphics, allocator)
	v.label_styles = init_dyn(&ok, dagda.Label_Style_Entry, c.label_styles, allocator)
	v.styled_texts = init_dyn(&ok, dagda.Styled_Text_Entry, c.styled_texts, allocator)
	v.text_links = init_dyn(&ok, dagda.Text_Link, c.text_links, allocator)
	v.inline_images = init_dyn(&ok, dagda.Inline_Image, c.inline_images, allocator)
	v.selectable = init_dyn(&ok, dagda.Object_Id, c.selectable, allocator)
	v.wrap = init_dyn(&ok, dagda.Object_Id, c.wrap, allocator)
	v.text_families = init_dyn(&ok, sdlhost.Text_Family_Entry, c.text_families, allocator)
	v.a11y = init_dyn(&ok, sdlhost.Accessibility_Node, c.a11y, allocator)
	v.scroll_kids = init_dyn(&ok, dagda.Object_Id, c.scroll_kids, allocator)

	if !ok {
		view_destroy(v)
		return false
	}
	return true
}

@(private = "file")
free_retired_storage :: proc(v: ^View) {
	for &m in v.retired_models {
		md.doc_model_destroy(&m)
	}
	clear(&v.retired_models)
	for &d in v.retired_docs {
		md.document_destroy(&d)
	}
	clear(&v.retired_docs)
}

@(private = "file")
free_frame_strings_side :: proc(v: ^View, side: int) {
	a := v.allocator
	if a.procedure == nil {
		a = context.allocator
	}
	for s in v.frame_strings[side] {
		delete(s, a)
	}
	clear(&v.frame_strings[side])
}

// view_destroy frees all memory owned by the Markdown view.
view_destroy :: proc(v: ^View) {
	if v == nil {
		return
	}
	free_retired_storage(v)
	delete(v.retired_models)
	delete(v.retired_docs)
	md.doc_model_destroy(&v.model)
	md.document_destroy(&v.doc)
	delete(v.virtual_rows)
	delete(v.vrow_id_map)
	delete(v.block_id_map)
	delete(v.elements)
	delete(v.graphics)
	delete(v.label_styles)
	delete(v.styled_texts)
	delete(v.text_links)
	delete(v.inline_images)
	delete(v.selectable)
	delete(v.wrap)
	delete(v.text_families)
	delete(v.a11y)
	delete(v.scroll_kids)
	free_frame_strings_side(v, 0)
	free_frame_strings_side(v, 1)
	delete(v.frame_strings[0])
	delete(v.frame_strings[1])
	v^ = {}
}

@(private = "file")
rebuild_model_from_doc :: proc(v: ^View) {
	// Keep the previous model alive until the next view_begin so the active
	// frame's borrowed strings/spans remain valid if called from App.handle.
	if v.model.allocator.procedure != nil || len(v.model.blocks) > 0 || len(v.model.owned_strings) > 0 {
		append(&v.retired_models, v.model)
		v.model = {}
	}
	v.model = md.build_model(&v.doc, v.doc_id, v.theme, v.allocator)
	clear(&v.block_id_map)
	clear(&v.virtual_rows)
	clear(&v.vrow_id_map)
	for blk, bi in v.model.blocks {
		v.block_id_map[blk.id] = bi
		if blk.kind == .Table && blk.table_row_count > 0 {
			for r in 0 ..< blk.table_row_count {
				rid := md.table_row_id(blk.id, u32(r))
				vidx := len(v.virtual_rows)
				append(&v.virtual_rows, Virtual_Row{
					block_idx = bi,
					table_row = r,
					row_id    = rid,
				})
				v.vrow_id_map[rid] = vidx
			}
		} else {
			vidx := len(v.virtual_rows)
			append(&v.virtual_rows, Virtual_Row{
				block_idx = bi,
				table_row = -1,
				row_id    = blk.id,
			})
			v.vrow_id_map[blk.id] = vidx
		}
	}
	v.layout_dirty = true
}

// view_set_markdown parses source and rebuilds the internal flat Doc_Model.
// The previous document and model stay alive until the next view_begin so the
// current frame's borrowed storage remains valid if called inside App.handle.
view_set_markdown :: proc(v: ^View, source: string, limits := md.DEFAULT_LIMITS) {
	if v.doc.allocator.procedure != nil || len(v.doc.blocks) > 0 || len(v.doc.source) > 0 {
		append(&v.retired_docs, v.doc)
		v.doc = {}
	}
	v.doc = md.parse(source, limits, v.allocator)
	rebuild_model_from_doc(v)
}

// view_set_theme updates the theme tokens and palette, re-styling the document.
// The previous model stays alive until the next view_begin.
view_set_theme :: proc(v: ^View, theme: md.Theme) {
	v.theme = theme
	v.palette = md.theme_palette(theme)
	rebuild_model_from_doc(v)
}

// view_set_scheme switches Light/Dark scheme, scale, and high-contrast flags.
// Safe to call from App.handle; the previous model stays alive until view_begin.
view_set_scheme :: proc(v: ^View, scheme: md.Scheme, scale: f32 = 1, high_contrast := false) {
	view_set_theme(v, md.theme_tokens(scheme, scale, high_contrast))
}

// view_set_copy_mode toggles between plain-text copy (default) and Markdown copy.
view_set_copy_mode :: proc(v: ^View, mode: Copy_Mode) {
	v.copy_mode = mode
}

// view_set_code_block_hook installs a custom fenced code block renderer (#409).
view_set_code_block_hook :: proc(v: ^View, hook: Code_Block_Hook) {
	v.code_block_hook = hook
	v.layout_dirty = true
}

// view_set_image_resolver installs the callback mapping Markdown image src URLs
// to registered sdlhost.App.images IDs.
view_set_image_resolver :: proc(v: ^View, resolver: Image_Resolver_Proc, user_data: rawptr = nil) {
	v.image_resolver = resolver
	v.image_resolver_data = user_data
	v.layout_dirty = true
}

// --- Document-level virtual selection source ---------------------------------

@(private = "file")
sel_src_index_of :: proc(ud: rawptr, id: dagda.Object_Id) -> (doc_index: int, text_len: int, ok: bool) {
	v := (^View)(ud)
	if v == nil {
		return -1, 0, false
	}
	if idx, found := md.find_selectable_item_by_id(&v.model, id); found {
		return idx, len(v.model.selectable_items[idx].text), true
	}
	return -1, 0, false
}

@(private = "file")
sel_src_count :: proc(ud: rawptr) -> int {
	v := (^View)(ud)
	if v == nil {
		return 0
	}
	return len(v.model.selectable_items)
}

@(private = "file")
sel_src_item_at :: proc(ud: rawptr, doc_index: int) -> (id: dagda.Object_Id, text: string, ok: bool) {
	v := (^View)(ud)
	if v == nil || doc_index < 0 || doc_index >= len(v.model.selectable_items) {
		return 0, "", false
	}
	it := v.model.selectable_items[doc_index]
	return it.id, it.text, true
}

// view_selection_source returns the sdlhost.Label_Selection_Source backed by
// v's full document reading order (independent of viewport materialization).
view_selection_source :: proc(v: ^View) -> sdlhost.Label_Selection_Source {
	return sdlhost.Label_Selection_Source{
		user_data = v,
		index_of  = sel_src_index_of,
		count     = sel_src_count,
		item_at   = sel_src_item_at,
	}
}

// view_attach points the host App at the View's palette, scroll container,
// dynamic frame tables, and document-level selection source. Call once before
// sdlhost.run.
view_attach :: proc(v: ^View, app: ^sdlhost.App) {
	app.graphics = v.graphics[:]
	app.label_styles = v.label_styles[:]
	app.styled_texts = v.styled_texts[:]
	app.text_links = v.text_links[:]
	app.inline_images = v.inline_images[:]
	app.selectable_text_targets = v.selectable[:]
	app.wrap_text_targets = v.wrap[:]
	app.text_families = v.text_families[:]
	app.accessibility_nodes = v.a11y[:]
	app.scroll_containers = v.scroll_containers[:]
	app.palette = &v.palette
	app.label_selection_source = view_selection_source(v)
}

// view_handle_link checks if an activation on `id` corresponds to a Markdown
// link and returns its URL, title, and visible text.
// Apps MUST allow-list URL schemes before opening ev.url (e.g. https://,
// http://, mailto:), as valid CommonMark destinations such as javascript:
// reach this handler verbatim.
view_handle_link :: proc(v: ^View, id: dagda.Object_Id, action: dagda.Action) -> (ev: Link_Event, ok: bool) {
	if v == nil || action != .Activate {
		return {}, false
	}
	if lk, found := md.find_link_by_action_id(&v.model, id); found {
		return Link_Event{
			action_id = lk.action_id,
			owner_id  = lk.owner_id,
			url       = lk.url,
			title     = lk.title,
			text      = lk.text,
		}, true
	}
	return {}, false
}

// view_format_copy implements sdlhost.Label_Copy_Handler logic for the Markdown
// view. When Copy_Mode.Markdown is active and the selection covers Markdown
// blocks or table cells, returns the canonical Markdown string (handled=true);
// otherwise returns handled=false so Dagda copies the default plain text.
view_format_copy :: proc(
	v: ^View,
	ranges: []sdlhost.Label_Selection_Range,
	plain_text: string,
	allocator := context.allocator,
) -> (override_text: string, handled: bool) {
	_ = plain_text
	if v == nil || v.copy_mode != .Markdown || len(ranges) == 0 {
		return "", false
	}
	slices := make([dynamic]md.Selection_Slice, 0, len(ranges), context.temp_allocator)
	defer delete(slices)
	for r in ranges {
		append(&slices, md.Selection_Slice{id = r.id, start = r.start, end = r.end})
	}
	return md.copy_selection_markdown(&v.model, slices[:], allocator)
}

// view_copy_selection_as_markdown copies the currently active label selection
// (covering both materialized and unmaterialized document blocks/cells) as
// Markdown onto the host clipboard on demand.
view_copy_selection_as_markdown :: proc(v: ^View) -> bool {
	if v == nil {
		return false
	}
	ranges := make([dynamic]sdlhost.Label_Selection_Range, 0, 16, context.temp_allocator)
	defer delete(ranges)
	if !sdlhost.current_label_selection(&ranges) {
		return false
	}
	slices := make([dynamic]md.Selection_Slice, 0, len(ranges), context.temp_allocator)
	defer delete(slices)
	for r in ranges {
		append(&slices, md.Selection_Slice{id = r.id, start = r.start, end = r.end})
	}
	md_text, ok := md.copy_selection_markdown(&v.model, slices[:])
	if !ok {
		return false
	}
	defer delete(md_text)
	return sdlhost.set_clipboard_text(md_text)
}

// view_select_all selects the entire Markdown document from its first
// selectable block/cell to its last, independent of which rows are materialized.
view_select_all :: proc(v: ^View) -> bool {
	if v == nil {
		return false
	}
	sel := md.doc_select_all(&v.model)
	if !sel.active {
		return false
	}
	return sdlhost.request_label_selection(sel.anchor.id, sel.anchor.offset, sel.focus.id, sel.focus.offset)
}

// view_select_all_visible is retained for source compatibility and selects the
// entire document (whole-document selection is now always active).
view_select_all_visible :: proc(v: ^View) -> bool {
	return view_select_all(v)
}

// view_full_plain_text returns the plain text of the entire document in reading
// order. Caller owns the returned string.
view_full_plain_text :: proc(v: ^View, allocator := context.allocator) -> (string, bool) {
	if v == nil {
		return "", false
	}
	return md.doc_selection_plain(&v.model, md.doc_select_all(&v.model), allocator)
}

// view_full_markdown returns the canonical Markdown of the entire document in
// reading order. Caller owns the returned string.
view_full_markdown :: proc(v: ^View, allocator := context.allocator) -> (string, bool) {
	if v == nil {
		return "", false
	}
	return md.doc_selection_markdown(&v.model, md.doc_select_all(&v.model), allocator)
}

// --- Per-frame table emitters (also usable by embedding apps & #409 hook) ----

view_begin :: proc(v: ^View, canvas_size: dagda.Size) {
	// Free any models/documents retired since the previous frame rebuild: the
	// old frame has already been destroyed before App.canvas runs.
	free_retired_storage(v)

	v.canvas_size = canvas_size
	clear(&v.elements)
	clear(&v.graphics)
	clear(&v.label_styles)
	clear(&v.styled_texts)
	clear(&v.text_links)
	clear(&v.inline_images)
	clear(&v.selectable)
	clear(&v.wrap)
	clear(&v.text_families)
	clear(&v.a11y)
	clear(&v.scroll_kids)
	v.n_elements = 0
	v.n_graphics = 0
	v.n_label_styles = 0
	v.n_styled_texts = 0
	v.n_text_links = 0
	v.n_inline_images = 0
	v.n_selectable = 0
	v.n_wrap = 0
	v.n_text_families = 0
	v.n_a11y = 0
	v.n_scroll_kids = 0
	v.overflow = false

	v.scratch_side = 1 - v.scratch_side
	free_frame_strings_side(v, v.scratch_side)
}

view_end :: proc(v: ^View) -> dagda.Canvas {
	// Ensure scroll container child_ids reflects the final grown slice.
	v.scroll_containers[0].child_ids = v.scroll_kids[:]

	// Publish grown per-frame table slices to the active host (no-op outside
	// a builder, e.g. in standalone unit tests).
	sdlhost.set_frame_tables({
		graphics                = v.graphics[:],
		label_styles            = v.label_styles[:],
		styled_texts            = v.styled_texts[:],
		text_links              = v.text_links[:],
		inline_images           = v.inline_images[:],
		selectable_text_targets = v.selectable[:],
		wrap_text_targets       = v.wrap[:],
		text_families           = v.text_families[:],
		accessibility_nodes     = v.a11y[:],
		scroll_containers       = v.scroll_containers[:],
	})

	return dagda.Canvas{
		size     = v.canvas_size,
		elements = v.elements[:],
	}
}

view_scratch_printf :: proc(v: ^View, format: string, args: ..any) -> string {
	s := fmt.aprintf(format, ..args, allocator = v.allocator)
	append(&v.frame_strings[v.scratch_side], s)
	return s
}

view_emit_element :: proc(v: ^View, el: dagda.Canvas_Element) -> bool {
	_, err := append(&v.elements, el)
	if err != nil {
		v.overflow = true
		return false
	}
	v.n_elements = len(v.elements)
	return true
}

// view_emit_scroll_element emits an element inside the Markdown scroll container
// and records its ID in scroll_containers[0].child_ids. Used by built-in block
// renderers and by the #409 code block hook.
view_emit_scroll_element :: proc(v: ^View, el: dagda.Canvas_Element) -> bool {
	_, err1 := append(&v.elements, el)
	if err1 != nil {
		v.overflow = true
		return false
	}
	_, err2 := append(&v.scroll_kids, el.info.id)
	if err2 != nil {
		pop(&v.elements)
		v.overflow = true
		return false
	}
	v.n_elements = len(v.elements)
	v.n_scroll_kids = len(v.scroll_kids)
	return true
}

view_emit_graphic :: proc(v: ^View, g: sdlhost.Graphic) {
	if _, err := append(&v.graphics, g); err != nil {
		v.overflow = true
		return
	}
	v.n_graphics = len(v.graphics)
}

view_emit_label_style :: proc(v: ^View, entry: dagda.Label_Style_Entry) {
	if _, err := append(&v.label_styles, entry); err != nil {
		v.overflow = true
		return
	}
	v.n_label_styles = len(v.label_styles)
}

view_emit_styled_text :: proc(v: ^View, entry: dagda.Styled_Text_Entry) {
	if len(entry.spans) == 0 && len(entry.paragraph_aligns) == 0 {
		return
	}
	if _, err := append(&v.styled_texts, entry); err != nil {
		v.overflow = true
		return
	}
	v.n_styled_texts = len(v.styled_texts)
}

view_emit_text_link :: proc(v: ^View, lk: dagda.Text_Link) {
	if _, err := append(&v.text_links, lk); err != nil {
		v.overflow = true
		return
	}
	v.n_text_links = len(v.text_links)
}

view_emit_inline_image :: proc(v: ^View, im: dagda.Inline_Image) {
	if _, err := append(&v.inline_images, im); err != nil {
		v.overflow = true
		return
	}
	v.n_inline_images = len(v.inline_images)
}

view_emit_selectable :: proc(v: ^View, id: dagda.Object_Id) {
	if _, err := append(&v.selectable, id); err != nil {
		v.overflow = true
		return
	}
	v.n_selectable = len(v.selectable)
}

view_emit_wrap :: proc(v: ^View, id: dagda.Object_Id) {
	if _, err := append(&v.wrap, id); err != nil {
		v.overflow = true
		return
	}
	v.n_wrap = len(v.wrap)
}

view_emit_text_family :: proc(v: ^View, entry: sdlhost.Text_Family_Entry) {
	if len(entry.family) == 0 {
		return
	}
	if _, err := append(&v.text_families, entry); err != nil {
		v.overflow = true
		return
	}
	v.n_text_families = len(v.text_families)
}

view_emit_a11y :: proc(v: ^View, node: sdlhost.Accessibility_Node) {
	if _, err := append(&v.a11y, node); err != nil {
		v.overflow = true
		return
	}
	v.n_a11y = len(v.a11y)
}

// --- Variable-height virtual list callbacks & block measurement --------------

@(private = "file")
vlist_row_id_of :: proc(data: rawptr, row_index: int) -> (dagda.Object_Id, bool) {
	v := (^View)(data)
	if v == nil || row_index < 0 || row_index >= len(v.virtual_rows) {
		return 0, false
	}
	return v.virtual_rows[row_index].row_id, true
}

@(private = "file")
vlist_row_index_of :: proc(data: rawptr, id: dagda.Object_Id) -> (int, bool) {
	v := (^View)(data)
	if v == nil {
		return 0, false
	}
	idx, ok := v.vrow_id_map[id]
	return idx, ok
}

@(private = "file")
vlist_measure_row :: proc(data: rawptr, row_index: int, id: dagda.Object_Id) -> (f32, bool) {
	_ = id
	v := (^View)(data)
	if v == nil || row_index < 0 || row_index >= len(v.virtual_rows) {
		return 0, false
	}
	v.measure_calls += 1
	return measure_virtual_row(v, row_index, v.last_content_w), true
}

@(private = "file")
measure_styled_box :: proc(text: string, font_size: f32, spans: []dagda.Text_Style_Span, wrap_w: f32, font_family: string = "") -> (height: f32, lines: int) {
	styled := dagda.Styled_Text_Entry{spans = spans}
	if m, ok := sdlhost.measure_styled_text(text, font_size, styled, nil, wrap_w, font_family); ok {
		text_h := math.ceil(m.size.height)
		if m.line_count <= 1 {
			return text_h + 8, 1
		}
		return text_h + 24, m.line_count
	}
	// Deterministic fallback when called outside a host builder (e.g. headless unit tests).
	line_h := math.ceil(font_size * 1.35)
	hard_lines := 1
	for i in 0 ..< len(text) {
		if text[i] == '\n' {
			hard_lines += 1
		}
	}
	approx_chars := max(int(wrap_w / max(font_size * 0.55, 1)), 1)
	est_lines := max(hard_lines, (len(text) + approx_chars - 1) / approx_chars)
	if est_lines <= 1 {
		return line_h + 8, 1
	}
	return f32(est_lines) * line_h + 24, est_lines
}

@(private = "file")
block_content_geometry :: proc(t: md.Theme, blk: md.Flat_Block, total_avail_w: f32) -> (x, w: f32) {
	pad_x := md.theme_px(t, t.doc_pad_x)
	quote_x := f32(blk.quote_depth) * md.theme_px(t, t.quote_indent)
	list_x := f32(blk.list_depth) * md.theme_px(t, t.list_indent)
	x = pad_x + quote_x + list_x
	w = max(total_avail_w - quote_x - list_x, 64)
	return
}

@(private = "file")
block_vertical_gaps :: proc(t: md.Theme, blk: md.Flat_Block, block_index: int) -> (top, bottom: f32) {
	switch blk.kind {
	case .Heading:
		top = block_index > 0 ? md.theme_px(t, t.heading_gap_top) : 0
		bottom = md.theme_px(t, t.heading_gap_bottom)
	case .List_Item:
		top = 0
		bottom = blk.list_tight ? md.theme_px(t, t.list_gap) : md.theme_px(t, t.body_gap)
	case .Paragraph, .Code_Block, .Table, .Block_Image:
		top = 0
		bottom = md.theme_px(t, t.body_gap)
	case .Thematic_Break:
		top = 0
		bottom = md.theme_px(t, t.body_gap) * 0.5
	}
	return
}

@(private = "file")
resolve_block_image_size :: proc(v: ^View, blk: md.Flat_Block, max_w: f32) -> (disp_w, disp_h: f32, img_id: u64, resolved: bool) {
	t := v.theme
	max_h := md.theme_px(t, t.image_max_height)
	if v.image_resolver != nil {
		if res, ok := v.image_resolver(v.image_resolver_data, blk.image_src); ok {
			nw := res.width > 0 ? res.width : min(max_w, 240 * t.scale)
			nh := res.height > 0 ? res.height : 120 * t.scale
			scale := f32(1)
			if nw > max_w && nw > 0 {
				scale = min(scale, max_w / nw)
			}
			if nh * scale > max_h && nh > 0 {
				scale = min(scale, max_h / nh)
			}
			return max(math.floor(nw * scale), 16), max(math.floor(nh * scale), 16), res.image_id, true
		}
	}
	// Fallback placeholder dimensions.
	return min(max_w, 240 * t.scale), 40 * t.scale, 0, false
}

@(private = "file")
measure_table_row_height :: proc(v: ^View, tbl: md.Flat_Block, row: md.Flat_Table_Row, col_w: f32) -> f32 {
	_ = tbl
	t := v.theme
	font_size := md.theme_px(t, t.body_size)
	cell_wrap_w := max(col_w - 2 * sdlhost.LABEL_INSET, 24)
	max_h := math.ceil(font_size * 1.35) + 8
	for ci in 0 ..< row.cell_count {
		cell := v.model.table_cells[row.cell_start + ci]
		ch, _ := measure_styled_box(cell.text, font_size, md.cell_spans(&v.model, cell), cell_wrap_w)
		if ch > max_h {
			max_h = ch
		}
	}
	return max_h
}

@(private = "file")
measure_virtual_row :: proc(v: ^View, vrow_index: int, total_avail_w: f32) -> f32 {
	vr := v.virtual_rows[vrow_index]
	if vr.table_row < 0 {
		return measure_flat_block(v, vr.block_idx, total_avail_w)
	}
	t := v.theme
	blk := v.model.blocks[vr.block_idx]
	if blk.table_cols <= 0 || vr.table_row >= blk.table_row_count {
		return 24
	}
	_, content_w := block_content_geometry(t, blk, total_avail_w)
	col_w := content_w / f32(blk.table_cols)
	row := v.model.table_rows[blk.table_row_start + vr.table_row]
	h := measure_table_row_height(v, blk, row, col_w)
	if vr.table_row == 0 {
		h += 1 // top table border
	}
	if vr.table_row == blk.table_row_count - 1 {
		_, gap_bot := block_vertical_gaps(t, blk, vr.block_idx)
		h += 1 + gap_bot // bottom table border + block gap
	}
	return max(h, 8)
}

// measure_flat_block computes the total height (content + gaps) of block
// block_index at total_avail_w logical points.
measure_flat_block :: proc(v: ^View, block_index: int, total_avail_w: f32) -> f32 {
	t := v.theme
	blk := v.model.blocks[block_index]
	_, content_w := block_content_geometry(t, blk, total_avail_w)
	gap_top, gap_bot := block_vertical_gaps(t, blk, block_index)

	inner_h: f32 = 24
	switch blk.kind {
	case .Heading:
		lvl := clamp(int(blk.heading_level) - 1, 0, 5)
		fs := md.theme_px(t, t.heading_sizes[lvl])
		h, _ := measure_styled_box(blk.text, fs, md.block_spans(&v.model, blk), content_w)
		inner_h = h
		if blk.heading_level <= 2 {
			inner_h += md.theme_px(t, 6)
		}

	case .Paragraph, .List_Item:
		fs := md.theme_px(t, t.body_size)
		h, _ := measure_styled_box(blk.text, fs, md.block_spans(&v.model, blk), content_w)
		inner_h = h

	case .Code_Block:
		// HOOK (#409): let the plug-in code view measure fenced code blocks when installed.
		if blk.code_fenced && v.code_block_hook.measure != nil {
			if ch, ok := v.code_block_hook.measure(v.code_block_hook.user_data, blk.id, blk.code_lang, blk.text, content_w, t); ok && ch > 0 {
				return gap_top + ch + gap_bot
			}
		}
		pad := md.theme_px(t, t.code_pad)
		lang_h: f32 = (blk.code_fenced && len(blk.code_lang) > 0) ? md.theme_px(t, 20) : 0
		code_fs := md.theme_px(t, t.code_font_size)
		code_wrap_w := max(content_w - 2 * pad, 60)
		ch, _ := measure_styled_box(blk.text, code_fs, nil, code_wrap_w, t.code_font_family)
		inner_h = pad * 0.5 + lang_h + ch + pad * 0.5

	case .Thematic_Break:
		inner_h = md.theme_px(t, t.rule_height)

	case .Block_Image:
		_, disp_h, _, _ := resolve_block_image_size(v, blk, content_w)
		inner_h = disp_h + 8

	case .Table:
		if blk.table_cols > 0 {
			col_w := content_w / f32(blk.table_cols)
			sum_h: f32 = 2
			for r in 0 ..< blk.table_row_count {
				row := v.model.table_rows[blk.table_row_start + r]
				sum_h += measure_table_row_height(v, blk, row, col_w)
			}
			inner_h = sum_h
		}
	}

	return max(gap_top + inner_h + gap_bot, 8)
}

// --- Document builder (virtualized via variable-height virtual list) ---------

@(private = "file")
table_align_to_label :: proc(a: md.Table_Align) -> dagda.Label_H_Align {
	switch a {
	case .Center: return .Center
	case .Right:  return .Right
	case .Left, .None: return .Left
	}
	return .Left
}

// view_build_document lays out and emits only the visible + overscan Markdown
// blocks and GFM table rows inside `viewport` using Dagda's variable-height
// virtual list.
view_build_document :: proc(v: ^View, viewport: dagda.Rect, overscan: int = 2) {
	t := v.theme
	pad_x := md.theme_px(t, t.doc_pad_x)
	avail_w := max(viewport.width - SCROLLBAR_RESERVE - 2 * pad_x, 80)

	if v.layout_dirty || math.abs(avail_w - v.last_content_w) > 0.5 {
		v.last_content_w = avail_w
		v.layout_dirty = false
		sdlhost.scroll_invalidate_all(v.scroll_id)
	}

	est_h := md.theme_px(t, t.estimated_block_height)
	spec := dagda.Virtual_List_Spec{
		row_count            = len(v.virtual_rows),
		row_id_of            = vlist_row_id_of,
		row_index_of         = vlist_row_index_of,
		row_lookup_data      = v,
		estimated_row_height = est_h,
		measure_row          = vlist_measure_row,
		measure_data         = v,
	}

	vis := sdlhost.scroll_virtual_rows(v.scroll_id, viewport.height, spec, overscan = overscan)
	v.last_vis_first = vis.first
	v.last_vis_count = vis.count

	pad_y := md.theme_px(t, t.doc_pad_y)
	i := 0
	for i < vis.count {
		vrow_idx := vis.first + i
		if vrow_idx < 0 || vrow_idx >= len(v.virtual_rows) {
			i += 1
			continue
		}
		vr := v.virtual_rows[vrow_idx]
		if vr.table_row < 0 {
			row_y, row_h := sdlhost.scroll_row_metrics(v.scroll_id, vrow_idx, est_h)
			emit_flat_block(v, vr.block_idx, pad_y + row_y, row_h, avail_w)
			i += 1
			continue
		}

		// Group consecutive visible rows of the same GFM table so the table's
		// outer container and column dividers span the materialized slice cleanly.
		run_start := i
		tbl_blk_idx := vr.block_idx
		for i + 1 < vis.count {
			nxt_vrow := vis.first + i + 1
			if nxt_vrow < 0 || nxt_vrow >= len(v.virtual_rows) {
				break
			}
			nvr := v.virtual_rows[nxt_vrow]
			if nvr.block_idx != tbl_blk_idx || nvr.table_row < 0 {
				break
			}
			i += 1
		}
		emit_table_rows_slice(v, tbl_blk_idx, vis.first + run_start, vis.first + i, pad_y, avail_w, est_h)
		i += 1
	}

	total_h := max(vis.total_height + 2 * pad_y, viewport.height)
	v.scroll_containers[0] = {
		id           = v.scroll_id,
		role         = "md.scroll",
		viewport     = viewport,
		content_size = {viewport.width, total_h},
		child_ids    = v.scroll_kids[:],
		virtual_list = spec,
	}
}

@(private = "file")
emit_links_and_images_for :: proc(v: ^View, owner_id: dagda.Object_Id, links: []md.Link_Ref, imgs: []md.Inline_Image_Ref) {
	t := v.theme
	for lk in links {
		view_emit_text_link(v, {
			id          = owner_id,
			start       = lk.start,
			end         = lk.end,
			action_id   = lk.action_id,
			role        = lk.role, // "md.link"
			kind        = .Link,
			style       = {color = t.link_color, underline = true},
			hover_style = {color = t.link_hover_color, underline = true},
		})
	}
	// Every inline image is declared, resolved or not: one the resolver
	// cannot supply gets image_id 0, so the host draws its missing-image
	// mark (not the font's empty box for U+FFFC) and drivers read its alt.
	for im in imgs {
		image_id: u64
		if v.image_resolver != nil {
			if res, ok := v.image_resolver(v.image_resolver_data, im.src); ok {
				image_id = res.image_id
			}
		}
		view_emit_inline_image(v, {
			id       = owner_id,
			start    = im.start,
			end      = im.end,
			image_id = image_id,
			width    = 0, // auto-size to line ascender preserving aspect ratio
			height   = 0,
			alt      = im.alt,
		})
	}
}

@(private = "file")
emit_blockquote_backdrop :: proc(v: ^View, blk: md.Flat_Block, inner_y, inner_h, avail_w: f32) {
	if blk.quote_depth <= 0 {
		return
	}
	t := v.theme
	pad_x := md.theme_px(t, t.doc_pad_x)
	q_indent := md.theme_px(t, t.quote_indent)
	q_bar_w := md.theme_px(t, t.quote_bar_width)
	bg_id := md.block_part_id(blk.id, .Background, 0)
	if view_emit_scroll_element(v, {
		info   = {id = bg_id, role = md.ROLE_BLOCKQUOTE},
		kind   = .Rectangle,
		bounds = {pad_x, inner_y, avail_w, inner_h},
	}) {
		view_emit_graphic(v, {id = bg_id, fill = t.quote_bg})
	}
	for q in 0 ..< blk.quote_depth {
		bar_id := md.block_part_id(blk.id, .Quote_Bar, u32(q))
		bar_x := pad_x + f32(q) * q_indent + 3
		if view_emit_scroll_element(v, {
			info   = {id = bar_id, role = md.ROLE_BLOCKQUOTE},
			kind   = .Rectangle,
			bounds = {bar_x, inner_y + 2, q_bar_w, max(inner_h - 4, 2)},
		}) {
			view_emit_graphic(v, {id = bar_id, fill = t.quote_bar, corner_radius = q_bar_w * 0.5})
		}
	}
}

// emit_table_rows_slice renders only the materialized virtual rows
// [vrow_first ..= vrow_last] of a GFM table with collision-free grid IDs.
@(private = "file")
emit_table_rows_slice :: proc(v: ^View, block_idx, vrow_first, vrow_last: int, pad_y, avail_w, est_h: f32) {
	t := v.theme
	blk := v.model.blocks[block_idx]
	if blk.table_cols <= 0 || blk.table_row_count <= 0 {
		return
	}
	content_x, content_w := block_content_geometry(t, blk, avail_w)
	_, gap_bot := block_vertical_gaps(t, blk, block_idx)
	col_w := content_w / f32(blk.table_cols)

	first_y, _ := sdlhost.scroll_row_metrics(v.scroll_id, vrow_first, est_h)
	last_y, last_h := sdlhost.scroll_row_metrics(v.scroll_id, vrow_last, est_h)
	last_tr := v.virtual_rows[vrow_last].table_row
	last_trim := (last_tr == blk.table_row_count - 1) ? gap_bot : f32(0)

	tbl_top := pad_y + first_y
	tbl_bot := pad_y + last_y + max(last_h - last_trim, 4)
	tbl_h := max(tbl_bot - tbl_top, 4)

	emit_blockquote_backdrop(v, blk, tbl_top, tbl_h, avail_w)

	tbl_rect := dagda.Rect{x = content_x, y = tbl_top, width = content_w, height = tbl_h}
	if view_emit_scroll_element(v, {
		info   = {id = blk.id, role = md.ROLE_TABLE},
		kind   = .Rectangle,
		bounds = tbl_rect,
	}) {
		view_emit_graphic(v, {
			id            = blk.id,
			fill          = t.table_bg,
			stroke        = t.table_border,
			stroke_width  = 1,
			corner_radius = md.theme_px(t, 4),
		})
	}

	fs := md.theme_px(t, t.body_size)
	for vi in vrow_first ..= vrow_last {
		vr := v.virtual_rows[vi]
		r := vr.table_row
		if r < 0 || r >= blk.table_row_count {
			continue
		}
		row := v.model.table_rows[blk.table_row_start + r]
		ry_raw, rh_raw := sdlhost.scroll_row_metrics(v.scroll_id, vi, est_h)
		top_inset: f32 = r == 0 ? 1 : 0
		bot_inset: f32 = r == blk.table_row_count - 1 ? (1 + gap_bot) : 0
		cur_y := pad_y + ry_raw + top_inset
		rh := max(rh_raw - top_inset - bot_inset, 4)

		// Row background for header or alternating body rows.
		if row.is_header || (r % 2 == 0) {
			rbg_id := md.block_part_id(blk.id, .Table_Row_Bg, u32(r))
			if view_emit_scroll_element(v, {
				info   = {id = rbg_id, role = "md.table.row"},
				kind   = .Rectangle,
				bounds = {content_x + 1, cur_y, max(content_w - 2, 1), rh},
			}) {
				view_emit_graphic(v, {id = rbg_id, fill = row.is_header ? t.table_header_bg : t.table_alt_row_bg})
			}
		}

		// Emit selectable cell labels in reading order.
		for ci in 0 ..< row.cell_count {
			cell := v.model.table_cells[row.cell_start + ci]
			cx := content_x + f32(ci) * col_w
			c_rect := dagda.Rect{x = cx, y = cur_y, width = col_w, height = rh}
			if view_emit_scroll_element(v, {
				info   = {id = cell.id, role = cell.is_header ? md.ROLE_TABLE_HEADER : md.ROLE_TABLE_CELL},
				kind   = .Label,
				text   = cell.text,
				bounds = c_rect,
			}) {
				view_emit_label_style(v, {
					id = cell.id,
					style = {
						box       = .None,
						align     = table_align_to_label(cell.align),
						valign    = .Top,
						font_size = fs,
						color     = cell.is_header ? t.table_header_text : t.table_cell_text,
					},
				})
				view_emit_styled_text(v, {id = cell.id, spans = md.cell_spans(&v.model, cell)})
				view_emit_selectable(v, cell.id)
				view_emit_wrap(v, cell.id)
				emit_links_and_images_for(v, cell.id, md.cell_links(&v.model, cell), md.cell_inline_images(&v.model, cell))
			}
		}

		// Horizontal divider between rows (collision-free Table_H_Grid part tag).
		if r + 1 < blk.table_row_count {
			hdiv_id := md.table_h_grid_id(blk.id, u32(r))
			if view_emit_scroll_element(v, {
				info   = {id = hdiv_id, role = "md.table.grid"},
				kind   = .Rectangle,
				bounds = {content_x + 1, math.floor(cur_y + rh), max(content_w - 2, 1), 1},
			}) {
				view_emit_graphic(v, {id = hdiv_id, fill = t.table_border})
			}
		}
	}

	// Vertical column dividers spanning the materialized slice (collision-free Table_V_Grid).
	for c in 1 ..< blk.table_cols {
		vdiv_id := md.table_v_grid_id(blk.id, u32(c))
		vx := math.floor(content_x + f32(c) * col_w)
		if view_emit_scroll_element(v, {
			info   = {id = vdiv_id, role = "md.table.grid"},
			kind   = .Rectangle,
			bounds = {vx, tbl_top + 1, 1, max(tbl_h - 2, 1)},
		}) {
			view_emit_graphic(v, {id = vdiv_id, fill = t.table_border})
		}
	}
}

@(private = "file")
emit_flat_block :: proc(v: ^View, block_idx: int, y, row_h, avail_w: f32) {
	t := v.theme
	blk := v.model.blocks[block_idx]
	content_x, content_w := block_content_geometry(t, blk, avail_w)
	gap_top, gap_bot := block_vertical_gaps(t, blk, block_idx)

	inner_y := y + gap_top
	inner_h := max(row_h - gap_top - gap_bot, 4)

	emit_blockquote_backdrop(v, blk, inner_y, inner_h, avail_w)

	switch blk.kind {
	case .Heading:
		lvl := clamp(int(blk.heading_level) - 1, 0, 5)
		fs := md.theme_px(t, t.heading_sizes[lvl])
		col := blk.heading_level == 6 ? t.heading_muted_color : t.heading_color
		rule_space: f32 = blk.heading_level <= 2 ? md.theme_px(t, 6) : 0
		lbl_h := max(inner_h - rule_space, 8)
		lbl_rect := dagda.Rect{
			x      = content_x - sdlhost.LABEL_INSET,
			y      = inner_y,
			width  = content_w + 2 * sdlhost.LABEL_INSET,
			height = lbl_h,
		}
		if view_emit_scroll_element(v, {
			info   = {id = blk.id, role = md.ROLE_HEADING},
			kind   = .Label,
			text   = blk.text,
			bounds = lbl_rect,
		}) {
			view_emit_label_style(v, {
				id    = blk.id,
				style = {box = .None, align = .Left, valign = .Top, font_size = fs, color = col},
			})
			view_emit_styled_text(v, {id = blk.id, spans = md.block_spans(&v.model, blk)})
			view_emit_selectable(v, blk.id)
			view_emit_wrap(v, blk.id)
			emit_links_and_images_for(v, blk.id, md.block_links(&v.model, blk), md.block_inline_images(&v.model, blk))
			view_emit_a11y(v, {id = blk.id, role = .Heading, level = int(blk.heading_level)})
		}
		if blk.heading_level <= 2 {
			rule_id := md.block_part_id(blk.id, .Rule, 0)
			if view_emit_scroll_element(v, {
				info   = {id = rule_id, role = "md.heading.rule"},
				kind   = .Rectangle,
				bounds = {content_x, inner_y + lbl_h + 2, content_w, 1},
			}) {
				view_emit_graphic(v, {id = rule_id, fill = t.heading_rule})
			}
		}

	case .Paragraph:
		fs := md.theme_px(t, t.body_size)
		col := blk.quote_depth > 0 ? t.quote_text : t.text
		lbl_rect := dagda.Rect{
			x      = content_x - sdlhost.LABEL_INSET,
			y      = inner_y,
			width  = content_w + 2 * sdlhost.LABEL_INSET,
			height = inner_h,
		}
		if view_emit_scroll_element(v, {
			info   = {id = blk.id, role = md.ROLE_PARAGRAPH},
			kind   = .Label,
			text   = blk.text,
			bounds = lbl_rect,
		}) {
			view_emit_label_style(v, {
				id    = blk.id,
				style = {box = .None, align = .Left, valign = .Top, font_size = fs, color = col},
			})
			view_emit_styled_text(v, {id = blk.id, spans = md.block_spans(&v.model, blk)})
			view_emit_selectable(v, blk.id)
			view_emit_wrap(v, blk.id)
			emit_links_and_images_for(v, blk.id, md.block_links(&v.model, blk), md.block_inline_images(&v.model, blk))
		}

	case .List_Item:
		fs := md.theme_px(t, t.body_size)
		col := blk.quote_depth > 0 ? t.quote_text : t.text
		l_indent := md.theme_px(t, t.list_indent)
		first_line_mid_y := inner_y + 4 + math.ceil(fs * 1.35) * 0.5
		if inner_h > math.ceil(fs * 1.35) + 16 {
			first_line_mid_y = inner_y + 12 + math.ceil(fs * 1.35) * 0.5
		}

		// Emit bullet, ordinal number, or task checkbox marker.
		if blk.task_state != .None {
			box_sz := md.theme_px(t, 13)
			bx := content_x - l_indent + (l_indent - box_sz) * 0.4
			by := math.floor(first_line_mid_y - box_sz * 0.5)
			box_id := md.block_part_id(blk.id, .Task_Box, 0)
			checked := blk.task_state == .Checked
			if view_emit_scroll_element(v, {
				info   = {id = box_id, role = "md.task_checkbox"},
				kind   = .Rectangle,
				bounds = {bx, by, box_sz, box_sz},
			}) {
				view_emit_graphic(v, {
					id            = box_id,
					fill          = checked ? t.task_checked_bg : t.task_box_bg,
					stroke        = checked ? t.task_checked_border : t.task_box_border,
					stroke_width  = checked ? 1 : 1.5,
					corner_radius = md.theme_px(t, 3),
				})
			}
			if checked {
				ck1_id := md.block_part_id(blk.id, .Task_Check, 0)
				if view_emit_scroll_element(v, {
					info   = {id = ck1_id, role = "md.task_check"},
					kind   = .Line,
					bounds = {bx, by, box_sz, box_sz},
				}) {
					view_emit_graphic(v, {
						id           = ck1_id,
						stroke       = t.task_check_mark,
						stroke_width = md.theme_px(t, 1.8),
						start        = {0.22, 0.52},
						end          = {0.44, 0.74},
					})
				}
				ck2_id := md.block_part_id(blk.id, .Task_Check, 1)
				if view_emit_scroll_element(v, {
					info   = {id = ck2_id, role = "md.task_check"},
					kind   = .Line,
					bounds = {bx, by, box_sz, box_sz},
				}) {
					view_emit_graphic(v, {
						id           = ck2_id,
						stroke       = t.task_check_mark,
						stroke_width = md.theme_px(t, 1.8),
						start        = {0.42, 0.74},
						end          = {0.80, 0.28},
					})
				}
			}
		} else if blk.list_ordered {
			m_id := md.block_part_id(blk.id, .List_Marker, 0)
			delim := blk.list_delimiter == ')' ? ')' : '.'
			m_txt := view_scratch_printf(v, "%d%c", blk.list_number, delim)
			m_h := math.ceil(fs * 1.35)
			m_y := inner_y + (inner_h > m_h + 16 ? f32(12) : f32(4)) - 1
			if view_emit_scroll_element(v, {
				info   = {id = m_id, role = "md.list_marker"},
				kind   = .Label,
				text   = m_txt,
				bounds = {content_x - l_indent - 6, math.floor(m_y), l_indent + 1, m_h},
			}) {
				view_emit_label_style(v, {
					id    = m_id,
					style = {box = .None, align = .Right, valign = .Middle, inset = 2, font_size = fs, color = t.list_marker_color},
				})
			}
		} else {
			m_id := md.block_part_id(blk.id, .List_Marker, 0)
			dot := md.theme_px(t, 5)
			dx := content_x - l_indent * 0.55 - dot * 0.5
			dy := math.floor(first_line_mid_y - dot * 0.5)
			kind := blk.list_depth >= 3 ? dagda.Element_Kind.Rectangle : dagda.Element_Kind.Ellipse
			if view_emit_scroll_element(v, {
				info   = {id = m_id, role = "md.list_marker"},
				kind   = kind,
				bounds = {dx, dy, dot, dot},
			}) {
				if blk.list_depth == 2 {
					view_emit_graphic(v, {id = m_id, stroke = t.list_marker_color, stroke_width = 1.2})
				} else {
					view_emit_graphic(v, {id = m_id, fill = t.list_marker_color})
				}
			}
		}

		lbl_rect := dagda.Rect{
			x      = content_x - sdlhost.LABEL_INSET,
			y      = inner_y,
			width  = content_w + 2 * sdlhost.LABEL_INSET,
			height = inner_h,
		}
		if view_emit_scroll_element(v, {
			info   = {id = blk.id, role = md.ROLE_LIST_ITEM},
			kind   = .Label,
			text   = blk.text,
			bounds = lbl_rect,
		}) {
			view_emit_label_style(v, {
				id    = blk.id,
				style = {box = .None, align = .Left, valign = .Top, font_size = fs, color = col},
			})
			view_emit_styled_text(v, {id = blk.id, spans = md.block_spans(&v.model, blk)})
			view_emit_selectable(v, blk.id)
			view_emit_wrap(v, blk.id)
			emit_links_and_images_for(v, blk.id, md.block_links(&v.model, blk), md.block_inline_images(&v.model, blk))
		}

	case .Code_Block:
		code_rect := dagda.Rect{x = content_x, y = inner_y, width = content_w, height = inner_h}
		// HOOK (#409): Delegate fenced code blocks to the companion code view
		// when plugged in via view_set_code_block_hook.
		if blk.code_fenced && v.code_block_hook.build != nil {
			if v.code_block_hook.build(v.code_block_hook.user_data, v, blk.id, blk.code_lang, blk.text, code_rect, t) {
				return
			}
		}

		// Built-in plain monospace fallback renderer.
		bg_id := md.block_part_id(blk.id, .Background, 1)
		if view_emit_scroll_element(v, {
			info   = {id = bg_id, role = "md.code.bg"},
			kind   = .Rectangle,
			bounds = code_rect,
		}) {
			view_emit_graphic(v, {
				id            = bg_id,
				fill          = t.code_bg,
				stroke        = t.code_border,
				stroke_width  = 1,
				corner_radius = md.theme_px(t, t.code_radius),
			})
		}

		pad := md.theme_px(t, t.code_pad)
		lang_h: f32 = 0
		if blk.code_fenced && len(blk.code_lang) > 0 {
			lang_h = md.theme_px(t, 20)
			lang_id := md.block_part_id(blk.id, .Code_Lang, 0)
			if view_emit_scroll_element(v, {
				info   = {id = lang_id, role = md.ROLE_CODE_LANG},
				kind   = .Label,
				text   = blk.code_lang,
				bounds = {content_x + pad - 4, inner_y + pad * 0.4, max(content_w - 2 * pad + 8, 40), lang_h},
			}) {
				view_emit_label_style(v, {
					id    = lang_id,
					style = {box = .None, align = .Left, valign = .Middle, inset = 4, font_size = md.theme_px(t, 11.5), color = t.code_lang_color},
				})
			}
		}

		code_fs := md.theme_px(t, t.code_font_size)
		code_wrap_w := max(content_w - 2 * pad, 60)
		code_lbl_rect := dagda.Rect{
			x      = content_x + pad - sdlhost.LABEL_INSET,
			y      = inner_y + pad * 0.5 + lang_h,
			width  = code_wrap_w + 2 * sdlhost.LABEL_INSET,
			height = max(inner_h - pad - lang_h, 16),
		}
		if view_emit_scroll_element(v, {
			info   = {id = blk.id, role = md.ROLE_CODE},
			kind   = .Label,
			text   = blk.text,
			bounds = code_lbl_rect,
		}) {
			view_emit_label_style(v, {
				id    = blk.id,
				style = {box = .None, align = .Left, valign = .Top, font_size = code_fs, color = t.code_text},
			})
			view_emit_text_family(v, {id = blk.id, family = t.code_font_family})
			view_emit_selectable(v, blk.id)
			view_emit_wrap(v, blk.id)
		}

	case .Thematic_Break:
		thick := md.theme_px(t, t.rule_thickness)
		ry := math.floor(inner_y + inner_h * 0.5)
		if view_emit_scroll_element(v, {
			info   = {id = blk.id, role = md.ROLE_THEMATIC_BREAK},
			kind   = .Rectangle,
			bounds = {content_x, ry, content_w, max(thick, 1)},
		}) {
			view_emit_graphic(v, {id = blk.id, fill = t.rule_color})
		}

	case .Block_Image:
		disp_w, disp_h, img_id, ok := resolve_block_image_size(v, blk, content_w)
		img_rect := dagda.Rect{x = content_x, y = inner_y + 4, width = disp_w, height = disp_h}
		if ok {
			if view_emit_scroll_element(v, {
				info   = {id = blk.id, role = md.ROLE_IMAGE},
				kind   = .Image,
				bounds = img_rect,
			}) {
				view_emit_graphic(v, {id = blk.id, image_id = img_id, image_fit = .Fit})
				if len(blk.image_alt) > 0 {
					view_emit_a11y(v, {id = blk.id, name = blk.image_alt})
				}
			}
		} else {
			bg_id := md.block_part_id(blk.id, .Image_Fallback, 0)
			if view_emit_scroll_element(v, {
				info   = {id = bg_id, role = "md.image.placeholder"},
				kind   = .Rectangle,
				bounds = img_rect,
			}) {
				view_emit_graphic(v, {id = bg_id, fill = t.image_placeholder, stroke = t.image_border, stroke_width = 1, corner_radius = 4})
			}
			alt_lbl := len(blk.image_alt) > 0 ? view_scratch_printf(v, "[Image: %s]", blk.image_alt) : "[Image]"
			if view_emit_scroll_element(v, {
				info   = {id = blk.id, role = md.ROLE_IMAGE},
				kind   = .Label,
				text   = alt_lbl,
				bounds = img_rect,
			}) {
				view_emit_label_style(v, {
					id    = blk.id,
					style = {box = .None, align = .Center, valign = .Middle, font_size = md.theme_px(t, 13), color = t.text_muted},
				})
			}
		}

	case .Table:
		// Table rows are emitted via emit_table_rows_slice in view_build_document.
	}
}
