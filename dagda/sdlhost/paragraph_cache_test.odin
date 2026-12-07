#+test
package sdlhost

import "base:runtime"
import "core:bytes"
import "core:c"
import "core:mem"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(private="file")
Paragraph_Frame_Sample :: struct {
	pixels: []byte,
	hits:   [5][32]int,
	area:   sdl.Rect,
	cursor: c.int,
	caret:  [3]f32,
}

@(private="file")
sample_paragraph_frame :: proc(t: ^testing.T, h: ^Host, surface: ^sdl.Surface) -> (s: Paragraph_Frame_Sample) {
	testing.expect(t, host_render(h))
	data := ([^]byte)(surface.pixels)[:int(surface.pitch) * int(surface.h)]
	s.pixels = bytes.clone(data)
	el, found := dagda.find(h.frame, 1)
	rich, styled := dagda.styled_text_of(h.frame, 1)
	testing.expect(t, styled && found)
	if h.text_edit.focused {
		testing.expect(t, sdl.GetTextInputArea(h.window, &s.area, &s.cursor))
		s.caret[0], s.caret[1], s.caret[2] = text_edit_caret_pos(&h.text_edit, &h.font, h.frame, el.bounds, el.text, true)
	}
	for &row, y in s.hits {
		for &offset, x in row {
			offset = text_edit_hit_test_offset(&h.font, h.frame, el.bounds, el.text,
				text_edit_scroll_x(&h.text_edit, 1), text_edit_scroll_y(&h.text_edit, 1),
				el.bounds.x + 10 * f32(x), el.bounds.y + 15 * f32(y), true, rich, true)
		}
	}
	return
}

@(test)
test_cached_paragraph_frames_match_fresh_layout :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO})) { return }
	defer sdl.Quit()
	window := sdl.CreateWindow("Paragraph cache parity", 480, 220, {.HIDDEN})
	if !testing.expect(t, window != nil) { return }
	defer sdl.DestroyWindow(window)

	for scale in ([?]c.int{1, 2}) {
		surface := sdl.CreateSurface(480 * scale, 220 * scale, .RGBA32)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		r := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, r != nil) { return }
		defer sdl.DestroyRenderer(r)

		f: ST_Fixture
		st_fixture_init(&f, true)
		// Keep the app storage address stable through a same-length edit.
		initial :: "Cafe\u0301 Big\n한글 Right"
		storage: [len(initial)]byte
		copy(storage[:], initial)
		f.text = string(storage[:])
		f.spans[2].end = len(f.text)
		h := Host{
			window = window, ime_window = window, renderer = r,
			app = {
				user_data = &f, canvas = st_fixture_canvas,
				styled_texts = f.styled_list[:],
				text_edit = {enabled = true},
				editable_text_targets = f.editable_ids[:],
				multiline_text_targets = f.multiline_ids[:],
			},
		}
		if !testing.expect(t, font_init(&h.font)) { return }
		defer {
			font_destroy(&h.font)
			delete(h.styled_texts)
			delete(h.styled_text_spans)
			delete(h.styled_text_aligns)
			delete(h.label_styles)
			text_edit_destroy(&h.text_edit)
			dagda.frame_destroy(&h.driver_frame)
			dagda.frame_destroy(&h.frame)
		}

		compare :: proc(t: ^testing.T, h: ^Host, s: ^sdl.Surface) {
			cached := sample_paragraph_frame(t, h, s)
			defer delete(cached.pixels)
			h.font.paragraph_cache.disabled = true
			fresh := sample_paragraph_frame(t, h, s)
			h.font.paragraph_cache.disabled = false
			defer delete(fresh.pixels)
			testing.expect(t, bytes.equal(cached.pixels, fresh.pixels))
			testing.expect_value(t, cached.hits, fresh.hits)
			testing.expect_value(t, cached.area, fresh.area)
			testing.expect_value(t, cached.cursor, fresh.cursor)
			testing.expect_value(t, cached.caret, fresh.caret)
		}

		if !testing.expect(t, host_rebuild_frame(&h)) { return }
		testing.expect(t, text_edit_focus_id(&h.text_edit, h.window, &h.font, h.frame, h.app.text_edit, 1, f.editable_ids[:], f.multiline_ids[:]))
		dagda.set_caret(&h.text_edit.session, f.text, len(f.text), false)
		dagda.set_caret(&h.text_edit.session, f.text, 3, true)
		compare(t, &h, surface) // backward multiline selection, combining mark, fallback
		storage[0] = 'W'
		f.spans[1] = {start = 1, end = 7, style = {color = dagda.Color{30, 220, 120, 255}, underline = true}}
		testing.expect(t, host_rebuild_frame(&h))
		compare(t, &h, surface) // overlapping paint-only span creates new run boundaries
		f.spans[0].style = {font_size = 31, italic = true}
		f.aligns[0].align = .Center
		testing.expect(t, host_rebuild_frame(&h))
		// Narrow the resolved field and change zoom while its intrinsic cache is warm.
		h.frame.elements[0].bounds.width -= 100
		h.frame.transform.scale *= 1.2
		compare(t, &h, surface)
		testing.expect_value(t, dagda.begin_composition(&h.text_edit.session, "日本", 1, 0), dagda.Edit_Error.None)
		compare(t, &h, surface) // preedit replaces a selection spanning a hard break
		_ = dagda.cancel_composition(&h.text_edit.session)
		compare(t, &h, surface)
		h.app.text_edit.enabled = false
		h.app.editable_text_targets = nil
		styles := [?]dagda.Label_Style_Entry{{id = 1, style = {font_size = 40, align = .Right, valign = .Middle}}}
		h.app.label_styles = styles[:]
		testing.expect(t, host_rebuild_frame(&h))
		compare(t, &h, surface) // read-only paint after editing, with label defaults

		f.text = "short"
		f.styled_list[0].paragraph_aligns = f.aligns[:1]
		testing.expect(t, host_rebuild_frame(&h))
		field := paragraph_cache_field(&h.font.paragraph_cache, 1, h.font.allocator)
		testing.expect_value(t, len(field.lines), 1)
		h.app.styled_texts = nil
		testing.expect(t, host_rebuild_frame(&h))
		for entry in h.font.paragraph_cache.fields { testing.expect_value(t, len(entry.lines), 0) }
	}
}

@(test)
test_paragraph_cache_limits_allocation_and_face_changes :: proc(t: ^testing.T) {
	cache: Paragraph_Cache
	defer paragraph_cache_clear(&cache)
	for i in 0 ..< PARAGRAPH_CACHE_FIELDS {
		f := paragraph_cache_field(&cache, dagda.Object_Id(i), context.allocator)
		if !testing.expect(t, f != nil) { return }
		testing.expect_value(t, len(paragraph_cache_clusters(f, PARAGRAPH_CACHE_LINES - 1, "x")), 1)
		testing.expect(t, paragraph_cache_clusters(f, PARAGRAPH_CACHE_LINES, "x") == nil)
		long: [PARAGRAPH_CACHE_LINE_BYTES + 1]byte
		testing.expect(t, paragraph_cache_clusters(f, 0, string(long[:])) == nil)
	}
	testing.expect(t, paragraph_cache_field(&cache, 1000, context.allocator) == nil)
	no_mem: Paragraph_Cache
	f := paragraph_cache_field(&no_mem, 1, mem.nil_allocator())
	testing.expect(t, paragraph_cache_clusters(f, 0, "x") == nil)
	testing.expect_value(t, len(f.lines), 0)

	sync.mutex_guard(&sdl_test_mu)
	primary, fallback, found := find_primary_and_hangul_pair()
	if !testing.expect(t, found) { return }
	font, ref: Font
	if !testing.expect(t, font_init_with_paths(&font, primary)) { return }
	defer font_destroy(&font)
	if !testing.expect(t, font_init_with_paths(&ref, primary, []string{fallback})) { return }
	defer font_destroy(&ref)
	bounds := dagda.Rect{0, 0, 160, 80}
	styled := dagda.Styled_Text_Entry{id = 3}
	cold := styled_text_layout_build(&font, {}, bounds, "한글", styled, LABEL_TEXT_COLOR)
	defer styled_text_layout_destroy(&cold)
	// Invalidate the warm cache from an unrelated allocator scope. Persistent
	// glyph bitmaps, fallback paths and paragraph storage belong to the font.
	visiting: mem.Tracking_Allocator
	mem.tracking_allocator_init(&visiting, context.allocator)
	defer mem.tracking_allocator_destroy(&visiting)
	{
		context.allocator = mem.tracking_allocator(&visiting)
		_ = font_get_glyph(&font, 'A', cold.base_px)
		testing.expect(t, font_add_fallback_face(&font, fallback))
		_ = font_get_glyph(&font, '한', cold.base_px)
	}
	testing.expect_value(t, len(visiting.allocation_map), 0)
	for entry in font.paragraph_cache.fields { testing.expect_value(t, len(entry.lines), 0) }
	warm := styled_text_layout_build(&font, {}, bounds, "한글", styled, LABEL_TEXT_COLOR)
	defer styled_text_layout_destroy(&warm)
	fresh := styled_text_layout_build(&ref, {}, bounds, "한글", styled, LABEL_TEXT_COLOR)
	defer styled_text_layout_destroy(&fresh)
	testing.expect_value(t, warm.lines[0].width, fresh.lines[0].width)
	testing.expect(t, glyph_equal(font_get_glyph(&font, '한', warm.base_px), font_get_glyph(&ref, '한', fresh.base_px)))

	// Replace the primary with its fallback while its old styled siblings
	// and cached metrics are live. The replacement happens in another scope.
	{
		context.allocator = mem.tracking_allocator(&visiting)
		testing.expect(t, font_load_face(&font, font.fallbacks[0].path))
	}
	testing.expect_value(t, len(visiting.allocation_map), 0)
	font_destroy(&ref)
	if !testing.expect(t, font_init_with_paths(&ref, fallback)) { return }
	for face in Font_Style_Face {
		testing.expect(t, glyph_equal(font_get_glyph_face(&font, 'W', 30, {style = face}), font_get_glyph_face(&ref, 'W', 30, {style = face})))
	}
}

@(private = "file")
Paragraph_Test_Fault :: struct {
	backing: runtime.Allocator,
	refuse_size: int,
	failures: int,
}

@(private = "file")
paragraph_refuse_size :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	fault := (^Paragraph_Test_Fault)(data)
	if size == fault.refuse_size && (mode == .Alloc || mode == .Alloc_Non_Zeroed) {
		fault.failures += 1
		return nil, nil
	}
	return fault.backing.procedure(fault.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
test_paragraph_cache_retries_after_partial_allocation :: proc(t: ^testing.T) {
	for size in ([?]int{3, 3 * size_of(Paragraph_Cluster)}) {
		fault := Paragraph_Test_Fault{backing = context.allocator, refuse_size = size}
		cache: Paragraph_Cache
		defer paragraph_cache_clear(&cache)
		field := paragraph_cache_field(&cache, 1, {paragraph_refuse_size, &fault})
		testing.expect(t, paragraph_cache_clusters(field, 0, "abc") == nil)
		testing.expect_value(t, fault.failures, 1)
		fault.refuse_size = -1
		testing.expect_value(t, field.lines[0].text, "")
		testing.expect_value(t, len(paragraph_cache_clusters(field, 0, "abc")), 3)
	}
}

@(test)
test_font_path_allocation_failures_allow_retry :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	path, _, found := find_primary_and_hangul_pair()
	if !testing.expect(t, found) { return }
	for size in ([?]int{len(path) + 1, len(path)}) {
		fault := Paragraph_Test_Fault{backing = context.allocator, refuse_size = size}
		visiting := runtime.Allocator{paragraph_refuse_size, &fault}
		primary: Font
		{
			context.allocator = visiting
			testing.expect(t, !font_init_with_paths(&primary, path))
		}
		testing.expect(t, primary.allocator.procedure == nil)
		testing.expect_value(t, fault.failures, 1)
		if !testing.expect(t, font_init_with_paths(&primary, path)) { return }
		font_destroy(&primary)

		styled := Font{allocator = visiting}
		if !testing.expect(t, FT_Init_FreeType(&styled.lib) == 0) { return }
		defer font_destroy(&styled)
		{
			context.allocator = visiting
			testing.expect(t, !font_try_load_styled_face(&styled, .Italic, path))
		}
		testing.expect_value(t, fault.failures, 2)
		testing.expect(t, styled.styled_faces[.Italic].face == nil)
		fault.refuse_size = -1
		testing.expect(t, font_try_load_styled_face(&styled, .Italic, path))
		testing.expect_value(t, styled.styled_faces[.Italic].path, path)
	}
}
