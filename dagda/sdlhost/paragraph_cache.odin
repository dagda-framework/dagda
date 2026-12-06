#+private
package sdlhost

import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import "dagda:dagda"

// Cache intrinsic grapheme advances. Paint, alignment, available width, and
// vertical placement are resolved against the current frame on every layout.
PARAGRAPH_CACHE_FIELDS :: 4
PARAGRAPH_CACHE_LINES :: 256
PARAGRAPH_CACHE_LINE_BYTES :: 512

Paragraph_Cluster :: struct {
	end:   u16, // relative UTF-8 offset in this hard-break line
	style: Font_Style_Face,
	px:    f32,
	width: f32,
	ascender: f32,
}

Cached_Paragraph :: struct {
	text:     string,
	clusters: []Paragraph_Cluster,
}

Cached_Paragraph_Field :: struct {
	id:    dagda.Object_Id,
	lines: [dynamic]Cached_Paragraph,
}

Paragraph_Cache :: struct {
	fields: [PARAGRAPH_CACHE_FIELDS]Cached_Paragraph_Field,
	disabled: bool, // fresh-layout reference in tests
}

paragraph_cache_trim :: proc(field: ^Cached_Paragraph_Field, count: int) {
	for len(field.lines) > count {
		line := pop(&field.lines)
		delete(line.text, field.lines.allocator)
		delete(line.clusters, field.lines.allocator)
	}
	if count == 0 {
		delete(field.lines)
		field^ = {}
	}
}

paragraph_cache_clear :: proc(cache: ^Paragraph_Cache) {
	for &field in cache.fields { paragraph_cache_trim(&field, 0) }
}

paragraph_cache_prune :: proc(cache: ^Paragraph_Cache, frame: dagda.Frame) {
	for &field in cache.fields {
		if len(field.lines) == 0 { continue }
		_, styled := dagda.styled_text_of(frame, field.id)
		el, present := dagda.find(frame, field.id)
		count := present && styled ? text_edit_line_count(el.text) : 0
		paragraph_cache_trim(&field, count)
	}
}

paragraph_cache_field :: proc(cache: ^Paragraph_Cache, id: dagda.Object_Id, allocator: mem.Allocator) -> ^Cached_Paragraph_Field {
	when ODIN_TEST { if cache.disabled { return nil } }
	if allocator.procedure == nil { return nil }
	free: ^Cached_Paragraph_Field
	for &field in cache.fields {
		if len(field.lines) > 0 && field.id == id { return &field }
		if len(field.lines) == 0 { free = &field }
	}
	if free != nil {
		free.id = id
		free.lines.allocator = allocator
	}
	return free
}

// If a paragraph exceeds the budget or allocation fails, use fresh layout.
// The owned text makes this comparison safe even if the app edits in place.
paragraph_cache_clusters :: proc(field: ^Cached_Paragraph_Field, index: int, text: string) -> []Paragraph_Cluster {
	if field == nil || index >= PARAGRAPH_CACHE_LINES { return nil }
	if index >= len(field.lines) {
		if len(text) == 0 || len(text) > PARAGRAPH_CACHE_LINE_BYTES { return nil }
		if index >= cap(field.lines) {
			capacity := min(PARAGRAPH_CACHE_LINES, max(index + 1, 8, 2 * cap(field.lines)))
			if err := reserve(&field.lines, capacity); err != nil || cap(field.lines) < capacity { return nil }
		}
		resize(&field.lines, index + 1)
	}
	p := &field.lines[index]
	if p.text == text { return p.clusters }
	allocator := field.lines.allocator
	delete(p.text, allocator)
	delete(p.clusters, allocator)
	p^ = {}
	if len(text) == 0 || len(text) > PARAGRAPH_CACHE_LINE_BYTES { return nil }
	owned, copy_err := strings.clone(text, allocator)
	if copy_err != nil || len(owned) != len(text) {
		delete(owned, allocator)
		return nil
	}
	// A zero px marks an unmeasured cluster.
	count, _, _ := utf8.grapheme_count(text)
	clusters, err := make([]Paragraph_Cluster, count, allocator)
	if err != nil || len(clusters) != count {
		delete(clusters, allocator)
		delete(owned, allocator)
		return nil
	}
	it := utf8.decode_grapheme_iterator_make(text)
	for &entry in clusters {
		cluster, g, _ := utf8.decode_grapheme_iterate(&it)
		entry.end = u16(g.byte_index + len(cluster))
	}
	p^ = {owned, clusters}
	return p.clusters
}
