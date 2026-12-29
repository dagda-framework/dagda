package sdlhost

// Shaped text (issue #183). One cluster-aware layout of a single line of text
// is used for painting, measuring, caret placement, hit testing, selection,
// visual caret movement, line breaking and IME placement, so every path agrees.
//
// Pipeline: kb_text_shape (vendor:kb_text_shape) segments the line into
// direction and script runs, picks a font per run from the font stack (the
// style's face, then the primary face, then the fallbacks, in that priority)
// and shapes each run with OpenType rules (Arabic joining, marks, ligatures,
// kerning, Indic reordering). FreeType rasterizes the resulting glyph IDs from
// the same font files.
//
// The layout's unit is the grapheme cluster (UAX #29, core:unicode/utf8), the
// same boundary the editing model already uses for caret offsets. Each
// cluster records its logical byte range and its visual extent [x0, x1).
// Glyphs attach to the cluster holding their source code point; clusters that
// a ligature swallowed share the ligature's extent equally.
//
// Bidirectional text: kb_text_shape resolves a direction per run (it has no
// explicit embedding or isolate controls). Runs get embedding levels from
// that: left-to-right 0 (2 for numbers in a right-to-left context or
// paragraph), right-to-left 1. The paragraph direction is that of the first
// strong character. Runs are reordered visually per UAX #9 rule L2 for the
// line being shaped.

import "core:c"
import "core:math"
import "core:mem"
import "core:os"
import "core:slice"
import "core:unicode"
import "core:unicode/utf8"
import "dagda:dagda"
import kbts "vendor:kb_text_shape"
import sdl "vendor:sdl3"

// The line cache evicts once it holds SHAPE_CACHE_LINES layouts, but keeps
// the lines drawn in this frame and the previous one, so a screen with more
// distinct lines than that (a dense table, many labels in several weights)
// reuses them instead of reshaping every line every frame. Past
// SHAPE_CACHE_LINES_MAX it is cleared outright.
@(private = "package")
SHAPE_CACHE_LINES :: 512
@(private = "package")
SHAPE_CACHE_LINES_MAX :: 4 * SHAPE_CACHE_LINES

@(private = "package")
Shape_Face :: struct {
	kb:     kbts.font,
	data:   []u8,
	static_data: bool, // data is the bundled font's compiled-in bytes, not owned
	// Which FreeType face rasterizes it, resolved through the Font at draw
	// time (Font may be moved by value): the primary face, a styled face, or
	// font.fallbacks[fallback].
	styled:   Font_Style_Face, // .Regular means not a styled face (UI font)
	fallback: int,             // -1 unless a fallback
	family:   u8,              // > 0: Font.families[family - 1].faces[styled]
	upem:   f32,
	loaded: bool,
	// The raster face's active design coordinates, pushed with the font so
	// advances and GPOS match FreeType for named and axis-selected styles.
	variations:     [SHAPE_AXES_MAX]kbts.variation,
	variation_count: int,
}

@(private = "package")
SHAPE_AXES_MAX :: 64

@(private = "package")
Shaped_Glyph :: struct {
	face:    ^Shape_Face,
	id:      u16,
	x:       f32, // pen position plus GPOS offset, from the line's left edge
	y:       f32, // GPOS vertical offset, upward positive
	cluster: i32, // index into Shaped_Line.clusters
}

// Shaped_Cluster is one grapheme cluster in logical order: bytes
// [start, end) of the line and its visual extent [x0, x1).
Shaped_Cluster :: struct {
	start, end: int,
	x0, x1:     f32,
	rtl:        bool,
}

@(private = "package")
Shaped_Line :: struct {
	para:     string, // owned copy of the paragraph (cache key)
	text:     string, // this line: para[start:end]
	px:       u32,
	style:    Run_Face,
	glyphs:   []Shaped_Glyph,
	clusters: []Shaped_Cluster,
	width:    f32,
	rtl:      bool, // paragraph direction
	last_frame: u64, // font.atlas.frame of the last lookup (see shaper_evict_lines)
}

@(private = "package")
Shape_Key :: struct {
	text:       string, // the whole paragraph
	start, end: int,
	px:         u32,
	style:      Run_Face,
	dir:        dagda.Bidi_Direction,
}

@(private = "package")
Shaped_Glyph_Key :: struct {
	face:  ^Shape_Face,
	id:    u16,
	px:    u32,
	phase: u8,
	tone:  Glyph_Tone,
	lcd:   bool,
}

// Shaper is heap-allocated so Font can be copied (Host is moved by value in
// tests) without invalidating the kb_text_shape contexts and fonts.
@(private = "package")
Shaper :: struct {
	allocator: mem.Allocator,
	primary:   Shape_Face,
	styled:    [Font_Style_Face]Shape_Face,
	styled_tried: [Font_Style_Face]bool,
	fallbacks: [dynamic]^Shape_Face,
	contexts:  [Font_Style_Face]^kbts.shape_context, // own faces only
	full:      [Font_Style_Face]^kbts.shape_context, // plus fallbacks
	fallbacks_loaded: bool,
	// Per-run families (#219), parallel to Font.families and loaded the
	// first time a line uses one. Heap-allocated so glyphs can keep
	// ^Shape_Face pointers while the array grows.
	families:  [dynamic]^Shaper_Family,
	lines:     map[Shape_Key]^Shaped_Line,
	lines_scan_frame: u64, // frame of the last eviction scan, plus one (0: none yet)
	uncached:  ^Shaped_Line, // see shape_line_range
	// A justified space's layout stretched to its piece's width (#323, see
	// shaped_line_stretched); valid until the next stretched lookup.
	stretched:          Shaped_Line,
	stretched_clusters: [dynamic]Shaped_Cluster,
	no_glyph:  Cached_Glyph, // see shaped_glyph_store
	glyphs:    map[Shaped_Glyph_Key]Cached_Glyph,
	// Each glyph's horizontal outline extent [xMin, xMax] in em, for the
	// ink a run of text can paint (text_ink_overhang in paint_cull.odin).
	ink_x:     map[Ink_X_Key][2]f32,
	failed:    bool,
	emoji:     Emoji_Shaper,
}

@(private = "package")
Ink_X_Key :: struct {
	face: ^Shape_Face,
	id:   u16,
}

@(private = "package")
Shaper_Family :: struct {
	faces:    [Font_Style_Face]Shape_Face,
	contexts: [Font_Style_Face]^kbts.shape_context,
	full:     [Font_Style_Face]^kbts.shape_context,
	tried:    bool,
}

// kb_text_shape (vendored C) does not check every internal allocation (e.g.
// kbts_CreateShapeContext dereferences its allocation unchecked), so an
// allocator that fails inside it crashes in C. Its allocations normally use
// the shaper's allocator; tests that fail Odin-side allocations one by one
// point this at a non-failing tracking allocator instead.
@(private = "package", thread_local)
shape_kbts_allocator_override: ^mem.Allocator

@(private = "package")
shape_kbts_allocator :: proc(owner: ^mem.Allocator) -> ^mem.Allocator {
	return shape_kbts_allocator_override != nil ? shape_kbts_allocator_override : owner
}

@(private = "package")
shape_face_load :: proc(sf: ^Shape_Face, path: string, face: FT_Face, alloc: ^mem.Allocator) -> bool {
	if face == nil || len(path) == 0 {
		return false
	}
	// The bundled font is parsed in place: every style shares its bytes.
	data, static_data := font_bundled_bytes(path)
	if !static_data {
		err: os.Error
		data, err = os.read_entire_file(path, alloc^)
		if err != nil || len(data) == 0 {
			delete(data, alloc^)
			return false
		}
	}
	fn, fd := kbts.AllocatorFromOdinAllocator(shape_kbts_allocator(alloc))
	// FreeType's face_index carries the collection face in its low 16 bits
	// and a variable font's named instance (1-based) in the high bits; kbts
	// takes the collection face, and the instance as axis coordinates.
	kb := kbts.FontFromMemory(data, i32(face.face_index & 0xffff), fn, fd)
	if !kbts.FontIsValid(&kb) {
		if !static_data { delete(data, alloc^) }
		return false
	}
	sf.variation_count = 0
	if face.face_index >> 16 > 0 || face.face_flags & FT_FACE_FLAG_VARIATION != 0 {
		axes: c.int
		kbts.GetVariationInfo(&kb, &axes, nil)
		coords: [SHAPE_AXES_MAX]FT_Fixed
		if axes > 0 && int(axes) <= len(coords) &&
		   FT_Get_Var_Design_Coordinates(face, FT_UInt(axes), raw_data(coords[:])) == 0 {
			for a in 0 ..< int(axes) {
				axis: kbts.variation_axis_info
				if kbts.GetVariationAxisInfo(&kb, c.int(a), &axis) {
					sf.variations[sf.variation_count] = {Tag = axis.Tag, Value = f32(coords[a]) / 65536}
					sf.variation_count += 1
				}
			}
		}
	}
	info: kbts.font_info2_1
	info.Size = size_of(kbts.font_info2_1)
	kbts.GetFontInfo2(&kb, &info)
	sf.kb, sf.data, sf.static_data, sf.loaded = kb, data, static_data, true
	sf.upem = info.UnitsPerEm > 0 ? f32(info.UnitsPerEm) : 1000
	return true
}

@(private = "package")
shape_face_free :: proc(sf: ^Shape_Face, alloc: mem.Allocator) {
	if sf.loaded {
		kbts.FreeFont(&sf.kb)
		if !sf.static_data { delete(sf.data, alloc) }
	}
	sf^ = {}
}

// shaper_get loads the shaping fonts on first use. A font that cannot be
// parsed is skipped; if even the primary fails, shaping is off and the
// per-code-point fallback paths remain in use.
@(private = "package")
shaper_get :: proc(font: ^Font) -> ^Shaper {
	if font == nil || !font.loaded {
		return nil
	}
	if font.shaper != nil {
		return font.shaper.failed ? nil : font.shaper
	}
	owner := font.allocator
	if owner.procedure == nil {
		owner = context.allocator
	}
	s, err := new(Shaper, owner)
	if err != nil || s == nil {
		return nil
	}
	s.allocator = owner
	font.shaper = s
	context.allocator = owner
	s.primary.fallback = -1
	if !shape_face_load(&s.primary, font.font_path, font.face, &s.allocator) {
		s.failed = true
		return nil
	}
	s.fallbacks.allocator = owner
	s.lines.allocator = owner
	s.glyphs.allocator = owner
	return s
}

// shaper_ensure_styled loads a non-Regular UI style's shaping face on first
// use (#185), avoiding re-reading large variable fonts like SFNS.ttf four
// times at startup when only Regular text is drawn.
@(private = "file")
shaper_ensure_styled :: proc(font: ^Font, s: ^Shaper, style: Font_Style_Face) {
	if style == .Regular || s.styled_tried[style] {
		return
	}
	s.styled_tried[style] = true
	font_ensure_styled_faces(font, style)
	if font.styled_faces[style].face != nil {
		if shape_face_load(&s.styled[style], font.styled_faces[style].path, font.styled_faces[style].face, &s.allocator) {
			s.styled[style].styled, s.styled[style].fallback = style, -1
		}
	}
}

// shaper_load_fallbacks parses the fallback fonts the first time a line
// needs one (they can be large, e.g. CJK collections).
@(private = "file")
shaper_load_fallbacks :: proc(font: ^Font, s: ^Shaper) {
	if s.fallbacks_loaded {
		return
	}
	s.fallbacks_loaded = true
	font_ensure_fallbacks(font)
	owner := s.allocator
	context.allocator = owner
	for fb, fi in font.fallbacks {
		if font_is_color(fb.face) { continue } // opened separately for emoji clusters
		sf, err := new(Shape_Face, owner)
		if err != nil || sf == nil {
			continue
		}
		if !shape_face_load(sf, fb.path, fb.face, &s.allocator) {
			free(sf, owner)
			continue
		}
		sf.fallback = fi
		if _, append_err := append(&s.fallbacks, sf); append_err != nil {
			shape_face_free(sf, owner)
			free(sf, owner)
		}
	}
}

// shaper_family returns the shaping faces of a run's family, loading them
// on first use, or nil for the UI font (or a family whose files failed).
@(private = "file")
shaper_family :: proc(font: ^Font, s: ^Shaper, family: u8) -> ^Shaper_Family {
	fam := font_family_faces(font, {family = family})
	if fam == nil {
		return nil
	}
	context.allocator = s.allocator
	if s.families.allocator.procedure == nil {
		s.families.allocator = s.allocator
	}
	for len(s.families) < int(family) {
		sf, err := new(Shaper_Family, s.allocator)
		if err != nil || sf == nil {
			return nil
		}
		if _, aerr := append(&s.families, sf); aerr != nil {
			free(sf, s.allocator)
			return nil
		}
	}
	sfam := s.families[family - 1]
	if !sfam.tried {
		sfam.tried = true
		for style in Font_Style_Face {
			ff := &fam.faces[style]
			if ff.face == nil {
				continue
			}
			if shape_face_load(&sfam.faces[style], ff.path, ff.face, &s.allocator) {
				sfam.faces[style].styled, sfam.faces[style].fallback, sfam.faces[style].family = style, -1, family
			}
		}
	}
	return sfam.faces[.Regular].loaded ? sfam : nil
}

@(private = "file")
shaper_context :: proc(font: ^Font, s: ^Shaper, face: Run_Face, with_fallbacks: bool) -> ^kbts.shape_context {
	style := face.style
	fam := face.family > 0 ? shaper_family(font, s, face.family) : nil
	slot: ^^kbts.shape_context
	if fam != nil {
		slot = with_fallbacks ? &fam.full[style] : &fam.contexts[style]
	} else {
		slot = with_fallbacks ? &s.full[style] : &s.contexts[style]
	}
	if slot^ != nil {
		return slot^
	}
	fn, fd := kbts.AllocatorFromOdinAllocator(shape_kbts_allocator(&s.allocator))
	ctx := kbts.CreateShapeContext(fn, fd)
	if ctx == nil {
		return nil
	}
	// The top of the stack is tried first: push the last fallback first and
	// the style's own face last.
	if with_fallbacks {
		#reverse for fb in s.fallbacks {
			shape_push_face(ctx, fb)
		}
	}
	shape_push_face(ctx, &s.primary)
	if style != .Regular {
		shaper_ensure_styled(font, s, style)
		if s.styled[style].loaded {
			shape_push_face(ctx, &s.styled[style])
		}
	}
	// A family's faces go above the UI font's: its regular face, then its
	// face for the style on top.
	if fam != nil {
		shape_push_face(ctx, &fam.faces[.Regular])
		if style != .Regular && fam.faces[style].loaded {
			shape_push_face(ctx, &fam.faces[style])
		}
	}
	slot^ = ctx
	return ctx
}

// font_shaper_destroy frees shaping state. Font face changes call it through
// font_clear_metrics, since the face set and every shaped line depend on it.
@(private = "package")
font_shaper_destroy :: proc(font: ^Font) {
	s := font.shaper
	if s == nil {
		return
	}
	shaper_clear_lines(s)
	delete(s.lines)
	if s.uncached != nil {
		shaped_line_free(s, s.uncached)
	}
	delete(s.stretched_clusters)
	for _, &g in s.glyphs {
		delete(g.alpha, s.allocator)
		delete(g.rgba, s.allocator)
	}
	delete(s.glyphs)
	delete(s.ink_x)
	emoji_shaper_destroy(s)
	for ctx in s.contexts {
		if ctx != nil {
			kbts.DestroyShapeContext(ctx)
		}
	}
	for ctx in s.full {
		if ctx != nil {
			kbts.DestroyShapeContext(ctx)
		}
	}
	shape_face_free(&s.primary, s.allocator)
	for &sf in s.styled {
		shape_face_free(&sf, s.allocator)
	}
	for fam in s.families {
		for ctx in fam.contexts {
			if ctx != nil { kbts.DestroyShapeContext(ctx) }
		}
		for ctx in fam.full {
			if ctx != nil { kbts.DestroyShapeContext(ctx) }
		}
		for &sf in fam.faces {
			shape_face_free(&sf, s.allocator)
		}
		free(fam, s.allocator)
	}
	delete(s.families)
	for fb in s.fallbacks {
		shape_face_free(fb, s.allocator)
		free(fb, s.allocator)
	}
	delete(s.fallbacks)
	free(s, s.allocator)
	font.shaper = nil
}

@(private = "file")
shaper_clear_lines :: proc(s: ^Shaper) {
	for _, line in s.lines {
		shaped_line_free(s, line)
	}
	clear(&s.lines)
}

// shaper_evict_lines frees the cached lines not looked up in this frame or the
// previous one. It scans at most once per frame: when every line is in use
// the cache grows for the rest of the frame, up to SHAPE_CACHE_LINES_MAX.
@(private = "file")
shaper_evict_lines :: proc(s: ^Shaper, frame: u64) {
	if len(s.lines) >= SHAPE_CACHE_LINES_MAX {
		shaper_clear_lines(s)
		return
	}
	if s.lines_scan_frame == frame + 1 {
		return
	}
	s.lines_scan_frame = frame + 1
	stale, err := make([dynamic]Shape_Key, 0, len(s.lines), s.allocator)
	defer delete(stale)
	if err != nil {
		shaper_clear_lines(s)
		return
	}
	for key, line in s.lines {
		if line.last_frame + 1 < frame {
			append(&stale, key)
		}
	}
	for key in stale {
		line := s.lines[key]
		delete_key(&s.lines, key) // the key's text is line.para: free it after
		shaped_line_free(s, line)
	}
}

@(private = "package")
Raw_Glyph :: struct {
	face:     ^Shape_Face,
	id:       u16,
	cp:       int, // code point index in the line
	level:    u8,
	offset_x: f32,
	offset_y: f32,
	advance:  f32,
}

// shape_line returns the cached layout of a single line (no '\n') at an
// integer pixel size, as its own paragraph. The pointer stays valid until the
// next shape_line* call on the same font (an insertion can flush the cache);
// callers use it immediately and do not keep it.
@(private = "package")
shape_line :: proc(font: ^Font, text: string, px_height: f32, style: Run_Face) -> ^Shaped_Line {
	return shape_line_range(font, text, 0, len(text), px_height, style)
}

// shape_line_range lays out bytes [start, end) of paragraph para as one
// visual line: embedding levels are resolved over the whole paragraph (so a
// wrapped continuation keeps its paragraph's direction and context) and the
// line rules L1-L2 apply to this line. Offsets in the result are relative to
// start.
@(private = "package")
shape_line_range :: proc(font: ^Font, para: string, start, end: int, px_height: f32, style: Run_Face, dir := dagda.Bidi_Direction.Auto) -> ^Shaped_Line {
	s := shaper_get(font)
	if s == nil {
		return nil
	}
	a, b := clamp(start, 0, len(para)), clamp(end, 0, len(para))
	b = max(a, b)
	px := u32(max(math.round(px_height), 1))
	key := Shape_Key{text = para, start = a, end = b, px = px, style = style, dir = dir}
	if line, ok := s.lines[key]; ok {
		line.last_frame = font.atlas.frame
		return line
	}
	context.allocator = s.allocator
	if len(s.lines) >= SHAPE_CACHE_LINES {
		shaper_evict_lines(s, font.atlas.frame)
	}
	// A layout that could not be cached (the map insert failed) lives until
	// the next call.
	if s.uncached != nil {
		shaped_line_free(s, s.uncached)
		s.uncached = nil
	}
	line, line_err := new(Shaped_Line)
	if line_err != nil || line == nil {
		return nil
	}
	para_copy, ok := clone_string(para, s.allocator)
	if !ok {
		free(line)
		return nil
	}
	line.para = para_copy
	line.text = line.para[a:b]
	line.px, line.style = px, style
	line.last_frame = font.atlas.frame
	if !shape_line_build(font, s, line, a, f32(px), style, dir) {
		shaped_line_free(s, line)
		return nil
	}
	key.text = line.para
	if _, insert_err := map_insert(&s.lines, key, line); insert_err != nil || key not_in s.lines {
		s.uncached = line
	}
	return line
}

@(private = "file")
shaped_line_free :: proc(s: ^Shaper, line: ^Shaped_Line) {
	delete(line.para, s.allocator)
	delete(line.glyphs, s.allocator)
	delete(line.clusters, s.allocator)
	free(line, s.allocator)
}

@(private = "file")
clone_string :: proc(s: string, a: mem.Allocator) -> (string, bool) {
	if len(s) == 0 {
		return "", true
	}
	b, err := make([]u8, len(s), a)
	if err != nil || len(b) != len(s) {
		return "", false
	}
	copy(b, s)
	return string(b), true
}

@(private = "file")
shape_line_build :: proc(font: ^Font, s: ^Shaper, line: ^Shaped_Line, start: int, px: f32, style: Run_Face, dir: dagda.Bidi_Direction) -> bool {
	text := line.text
	// Grapheme clusters, and code point index -> cluster index.
	// Every allocation is checked: on failure the partial layout is released
	// (line.clusters / line.glyphs by the caller) and the text falls back to
	// unshaped measurement.
	clusters, cl_err := make([dynamic]Shaped_Cluster, 0, len(text))
	if cl_err != nil {
		return false
	}
	emoji: Emoji_Collect // keyed by the first code point of each resolved emoji cluster
	defer emoji_collect_destroy(&emoji)
	cp_cluster, cp_err := make([dynamic]i32, 0, len(text))
	defer delete(cp_cluster)
	if cp_err != nil {
		delete(clusters)
		return false
	}
	{
		it := utf8.decode_grapheme_iterator_make(text)
		for {
			cluster, g, ok := utf8.decode_grapheme_iterate(&it)
			if !ok {
				break
			}
			if !emoji_collect_cluster(font, s, cluster, g.rune_index, u32(px), &emoji) {
				delete(clusters)
				return false
			}
			if len(clusters) > 0 {
				clusters[len(clusters) - 1].end = g.byte_index
			}
			if _, err := append(&clusters, Shaped_Cluster{start = g.byte_index, end = len(text), x0 = -1, x1 = -1}); err != nil {
				delete(clusters)
				return false
			}
		}
		ci := -1
		for _, i in text {
			for ci + 1 < len(clusters) && clusters[ci + 1].start <= i {
				ci += 1
			}
			if _, err := append(&cp_cluster, i32(max(ci, 0))); err != nil {
				delete(clusters)
				return false
			}
		}
	}
	line.clusters = clusters[:]

	// UAX #9 over the whole paragraph, then L1 on this line's code points.
	n := utf8.rune_count_in_string(line.para)
	runes, r_err := make([]rune, n)
	defer delete(runes)
	orig, o_err := make([]dagda.Bidi_Class, n)
	defer delete(orig)
	classes, c_err := make([]dagda.Bidi_Class, n)
	defer delete(classes)
	levels, l_err := make([]u8, n)
	defer delete(levels)
	if r_err != nil || o_err != nil || c_err != nil || l_err != nil {
		return false
	}
	has_nbsp := false
	{
		k := 0
		for r in line.para {
			runes[k] = r
			if nonbreaking_space(r) { has_nbsp = true }
			k += 1
		}
	}
	para_level, resolved := dagda.bidi_resolve(runes, dir, orig, classes, levels)
	if !resolved {
		return false
	}
	cp_start := utf8.rune_count_in_string(line.para[:start])
	cp_end := cp_start + len(cp_cluster)
	dagda.bidi_line_levels(orig, levels, cp_start, cp_end, para_level)
	line.rtl = para_level % 2 == 1
	// Each cluster's direction is the level of its first code point (one
	// forward pass: code points are in cluster order).
	{
		prev := -1
		for ci, k in cp_cluster {
			if int(ci) != prev {
				clusters[ci].rtl = levels[cp_start + k] % 2 == 1
				prev = int(ci)
			}
		}
	}
	if len(text) == 0 {
		return true
	}

	// Substitute only the shaper input. Bidi resolution, wrapping and clusters
	// continue to use the original nonbreaking character and byte offsets.
	substituted := false
	if has_nbsp {
		for &r in runes[cp_start:cp_end] {
			if nonbreaking_space(r) {
				if _, id := font_find_glyph_face(font, r, u32(px), style); id == 0 {
					r = ' '
					substituted = true
				}
			}
		}
	}
	ctx := shaper_context(font, s, style, line_needs_fallback(font, runes[cp_start:cp_end], style, &emoji, cp_cluster[:]))
	if ctx == nil {
		return false
	}
	kbts.ShapeBegin(ctx, line.rtl ? .KBTS_DIRECTION_RTL : .KBTS_DIRECTION_LTR, .DONT_KNOW)
	// Letter spacing (#323) goes between letters, so optional ligatures,
	// which would join them into one glyph, are off (as in CSS).
	tracked := style.tracking != 0
	if tracked {
		kbts.ShapePushFeature(ctx, .liga, 0)
		kbts.ShapePushFeature(ctx, .clig, 0)
	}
	if substituted && len(emoji.by_cp) == 0 {
		for r in runes[cp_start:cp_end] { kbts.ShapeCodepoint(ctx, r) }
	} else if len(emoji.by_cp) == 0 {
		kbts.ShapeUtf8(ctx, text, .CODEPOINT_INDEX)
	} else {
		// Shape each resolved emoji as an inline object. Keep original code
		// point IDs so surrounding runs retain their bidi and caret geometry.
		emoji_ci := i32(-1)
		for r, k in runes[cp_start:cp_end] {
			if k in emoji.by_cp {
				emoji_ci = cp_cluster[k]
				kbts.ShapeCodepointWithUserId(ctx, 0xfffc, c.int(k))
			} else if cp_cluster[k] != emoji_ci {
				kbts.ShapeCodepointWithUserId(ctx, r, c.int(k))
			}
		}
	}
	if tracked {
		_ = kbts.ShapePopFeature(ctx, .clig)
		_ = kbts.ShapePopFeature(ctx, .liga)
	}
	kbts.ShapeEnd(ctx)

	// Glyphs in logical order: kb_text_shape returns runs in logical order
	// with each right-to-left run's glyphs reversed, so flip those back.
	// Explicit bidi controls (embeddings, overrides, isolates) and boundary
	// neutrals draw nothing.
	raw, raw_err := make([dynamic]Raw_Glyph, 0, len(cp_cluster))
	defer delete(raw)
	if raw_err != nil {
		return false
	}
	Run_Span :: struct {
		first, count, min_cp: int,
	}
	spans, sp_err := make([dynamic]Run_Span, 0, 8)
	defer delete(spans)
	if sp_err != nil {
		return false
	}
	alloc_failed := false
	for run in kbts.ShapeRun(ctx) {
		run := run
		face := shaper_face_of(s, run.Font)
		first := len(raw)
		min_cp := max(int)
		for g in kbts.GlyphIteratorNext(&run.Glyphs) {
			cp := int(g.UserIdOrCodepointIndex)
			if len(emoji.by_cp) > 0 {
				input: kbts.shape_codepoint
				if !kbts.ShapeGetShapeCodepoint(ctx, c.int(cp), &input) { continue }
				cp = int(input.UserId)
			}
			if cp < 0 || cp >= len(cp_cluster) {
				continue
			}
			cls := orig[cp_start + cp]
			if dagda.bidi_removed(cls) || cls == .LRI || cls == .RLI || cls == .FSI || cls == .PDI {
				continue
			}
			if span, ok := emoji.by_cp[cp]; ok {
				lvl := levels[cp_start + cp]
				// Preserve LTR back-to-front order across RTL run reversal + L2.
				flip := span.count > 1 && ((lvl % 2 == 1) != (run.Direction == .KBTS_DIRECTION_RTL))
				for idx in 0 ..< span.count {
					src := emoji.glyphs[span.first + (flip ? span.count - 1 - idx : idx)]
					src.cp, src.level = cp, lvl
					if _, err := append(&raw, src); err != nil {
						alloc_failed = true
					}
				}
				min_cp = min(min_cp, cp)
				continue
			}
			scale := face != nil ? px / face.upem : 0
			item := Raw_Glyph{
				face     = face,
				id       = g.Id,
				cp       = cp,
				level    = levels[cp_start + cp],
				offset_x = f32(g.OffsetX) * scale,
				offset_y = f32(g.OffsetY) * scale,
				advance  = f32(g.AdvanceX) * scale,
			}
			if _, err := append(&raw, item); err != nil {
				alloc_failed = true
			}
			min_cp = min(min_cp, cp)
		}
		if run.Direction == .KBTS_DIRECTION_RTL {
			slice.reverse(raw[first:])
		}
		if len(raw) > first {
			if _, err := append(&spans, Run_Span{first, len(raw) - first, min_cp}); err != nil {
				alloc_failed = true
			}
		}
	}
	if alloc_failed || kbts.ShapeError(ctx) != .NONE {
		return false
	}
	// Runs in logical order, then UAX #9 L2 at glyph granularity.
	slice.sort_by(spans[:], proc(p, q: Run_Span) -> bool { return p.min_cp < q.min_cp })
	logical, lg_err := make([]Raw_Glyph, len(raw))
	defer delete(logical)
	glyph_levels, gl_err := make([]u8, len(raw))
	defer delete(glyph_levels)
	order, or_err := make([]int, len(raw))
	defer delete(order)
	glyphs, g_err := make([]Shaped_Glyph, len(raw))
	if lg_err != nil || gl_err != nil || or_err != nil || g_err != nil {
		delete(glyphs)
		return false
	}
	{
		k := 0
		for sp in spans {
			copy(logical[k:], raw[sp.first:sp.first + sp.count])
			k += sp.count
		}
	}
	for g, k in logical {
		glyph_levels[k] = g.level
	}
	visual := dagda.bidi_visual_order(glyph_levels, order)

	line.glyphs = glyphs
	pen: f32 = 0
	for gi, vk in visual {
		g := logical[gi]
		ci := int(cp_cluster[g.cp])
		glyphs[vk] = Shaped_Glyph{face = g.face, id = g.id, x = pen + g.offset_x, y = g.offset_y, cluster = i32(ci)}
		cl := &clusters[ci]
		left, right := pen, pen + max(g.advance, 0)
		if cl.x0 < 0 {
			cl.x0, cl.x1 = left, right
		} else {
			cl.x0, cl.x1 = min(cl.x0, left), max(cl.x1, right)
		}
		pen += g.advance
		// Letter spacing (#323): after a cluster's last glyph in visual
		// order. The cluster's extent takes the gap, so hit-testing,
		// selection and wrapping see it; a negative value never makes the
		// cluster's advance negative.
		if style.tracking != 0 && (vk + 1 == len(visual) || int(cp_cluster[logical[visual[vk + 1]].cp]) != ci) {
			add := max(style.tracking, cl.x0 - pen)
			pen += add
			cl.x1 = max(cl.x0, pen)
		}
	}
	line.width = pen

	// Clusters holding only bidi controls draw nothing: give them a zero-width
	// extent at the trailing edge of the preceding cluster (or the line's
	// starting edge), so they never take part of a neighbour's width.
	for k in 0 ..< len(cp_cluster) {
		ci := int(cp_cluster[k])
		c := &clusters[ci]
		if c.x0 >= 0 || clusters[ci].start != byte_of_cp(text, k) {
			continue
		}
		cls := orig[cp_start + k]
		if !(dagda.bidi_removed(cls) || cls == .LRI || cls == .RLI || cls == .FSI || cls == .PDI) {
			continue
		}
		edge: f32 = line.rtl ? pen : 0
		if ci > 0 && clusters[ci - 1].x0 >= 0 {
			p := clusters[ci - 1]
			edge = p.rtl ? p.x0 : p.x1
		}
		c.x0, c.x1 = edge, edge
	}

	// Clusters a ligature swallowed (no glyph of their own) share the extent of
	// the preceding cluster that carries the ligature, split equally in the
	// run's direction. A leading orphan gets a zero-width extent at the line
	// edge of its paragraph direction.
	i := 0
	for i < len(clusters) {
		if clusters[i].x0 >= 0 {
			j := i + 1
			for j < len(clusters) && clusters[j].x0 < 0 {
				j += 1
			}
			if j - i > 1 {
				n := f32(j - i)
				x0, x1, rtl := clusters[i].x0, clusters[i].x1, clusters[i].rtl
				w := (x1 - x0) / n
				for k in i ..< j {
					step := f32(k - i)
					if rtl {
						clusters[k].x0, clusters[k].x1 = x1 - (step + 1) * w, x1 - step * w
					} else {
						clusters[k].x0, clusters[k].x1 = x0 + step * w, x0 + (step + 1) * w
					}
					clusters[k].rtl = rtl
				}
			}
			i = j
		} else {
			edge: f32 = line.rtl ? pen : 0
			clusters[i].x0, clusters[i].x1 = edge, edge
			i += 1
		}
	}
	return true
}

// line_needs_fallback reports whether a code point is missing from the
// style's own faces, loading the fallback fonts if so.
@(private = "file")
line_needs_fallback :: proc(font: ^Font, runes: []rune, face: Run_Face, emoji: ^Emoji_Collect, cp_cluster: []i32) -> bool {
	style := face.style
	font_ensure_styled_faces(font, style)
	sf := style != .Regular ? font.styled_faces[style].face : nil
	ff, _ := font_family_style_face(font, face)
	fam := font_family_faces(font, face)
	emoji_ci := i32(-1)
	for r, k in runes {
		if len(emoji.by_cp) > 0 {
			if k in emoji.by_cp { emoji_ci = cp_cluster[k] }
			if cp_cluster[k] == emoji_ci { continue }
		}
		if ff != nil && FT_Get_Char_Index(ff.face, c.ulong(r)) != 0 {
			continue
		}
		if fam != nil && FT_Get_Char_Index(fam.faces[.Regular].face, c.ulong(r)) != 0 {
			continue
		}
		if r < 0x80 && r >= 0x20 {
			if sf != nil || FT_Get_Char_Index(font.face, c.ulong(r)) != 0 {
				continue
			}
		}
		if sf != nil && FT_Get_Char_Index(sf, c.ulong(r)) != 0 {
			continue
		}
		if FT_Get_Char_Index(font.face, c.ulong(r)) != 0 {
			continue
		}
		if unicode.is_control(r) || r == 0x200D || r == 0x200C || (r >= 0xFE00 && r <= 0xFE0F) || !fallback_wanted(r) {
			continue
		}
		shaper_load_fallbacks(font, font.shaper)
		return len(font.shaper.fallbacks) > 0
	}
	return false
}

@(private = "file")
shaper_face_of :: proc(s: ^Shaper, f: ^kbts.font) -> ^Shape_Face {
	if f == &s.primary.kb {
		return &s.primary
	}
	for &sf in s.styled {
		if sf.loaded && f == &sf.kb {
			return &sf
		}
	}
	for fam in s.families {
		for &sf in fam.faces {
			if sf.loaded && f == &sf.kb {
				return &sf
			}
		}
	}
	for fb in s.fallbacks {
		if f == &fb.kb {
			return fb
		}
	}
	return &s.primary
}

// --- Geometry over one shaped line --------------------------------------

// shaped_cluster_at returns the index of the cluster starting at byte
// offset, or -1.
@(private = "file")
shaped_cluster_starting :: proc(line: ^Shaped_Line, offset: int) -> int {
	lo, hi := 0, len(line.clusters)
	for lo < hi {
		mid := (lo + hi) / 2
		if line.clusters[mid].start < offset {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo < len(line.clusters) && line.clusters[lo].start == offset {
		return lo
	}
	return -1
}

// shaped_cluster_containing returns the cluster holding byte offset (the
// last one when offset == len(text)).
@(private = "file")
shaped_cluster_containing :: proc(line: ^Shaped_Line, offset: int) -> int {
	for c, i in line.clusters {
		if offset < c.end {
			return i
		}
	}
	return len(line.clusters) - 1
}

// Caret_Affinity says which neighbour a caret offset is attached to. At a
// direction boundary one logical offset has two visual positions: after the
// preceding cluster (.Backward) or before the following one (.Forward).
// .Auto picks the neighbour whose direction matches the paragraph.
Caret_Affinity :: enum u8 {
	Auto,
	Backward,
	Forward,
}

// shaped_caret_x is the caret x for a logical offset (snapped to the
// start of the cluster containing it) with the given affinity.
@(private = "package")
shaped_caret_x :: proc(line: ^Shaped_Line, offset: int, affinity := Caret_Affinity.Auto) -> f32 {
	n := len(line.clusters)
	if n == 0 {
		return 0
	}
	before_x :: proc(c: Shaped_Cluster) -> f32 { return c.rtl ? c.x1 : c.x0 } // leading edge
	after_x :: proc(c: Shaped_Cluster) -> f32 { return c.rtl ? c.x0 : c.x1 }  // trailing edge
	if offset <= 0 {
		return before_x(line.clusters[0])
	}
	if offset >= len(line.text) {
		return after_x(line.clusters[n - 1])
	}
	next := shaped_cluster_starting(line, offset)
	if next < 0 {
		return before_x(line.clusters[shaped_cluster_containing(line, offset)])
	}
	prev, after := line.clusters[next - 1], line.clusters[next]
	switch affinity {
	case .Backward:
		return after_x(prev)
	case .Forward:
		return before_x(after)
	case .Auto:
	}
	if prev.rtl != line.rtl && after.rtl == line.rtl {
		return before_x(after)
	}
	return after_x(prev)
}

// shaped_hit_test returns the caret offset and affinity nearest to x. Inside a
// cluster the half nearer x decides, and the caret attaches to that cluster;
// past either end of the line, the caret at that visual edge is returned.
@(private = "package")
shaped_hit_test :: proc(line: ^Shaped_Line, x: f32) -> (offset: int, affinity: Caret_Affinity) {
	if len(line.clusters) == 0 {
		return 0, .Auto
	}
	at_left :: proc(c: Shaped_Cluster) -> (int, Caret_Affinity) {
		return c.rtl ? c.end : c.start, c.rtl ? .Backward : .Forward
	}
	at_right :: proc(c: Shaped_Cluster) -> (int, Caret_Affinity) {
		return c.rtl ? c.start : c.end, c.rtl ? .Forward : .Backward
	}
	left_i, right_i := -1, -1
	for c, i in line.clusters {
		if left_i < 0 || c.x0 < line.clusters[left_i].x0 {
			left_i = i
		}
		if right_i < 0 || c.x1 > line.clusters[right_i].x1 {
			right_i = i
		}
		if x >= c.x0 && x < c.x1 {
			if x < (c.x0 + c.x1) * 0.5 {
				return at_left(c)
			}
			return at_right(c)
		}
	}
	if x < line.clusters[left_i].x0 {
		return at_left(line.clusters[left_i])
	}
	return at_right(line.clusters[right_i])
}

Shaped_Span :: struct {
	x0, x1: f32,
}

// shaped_line_stretched returns line laid out over width instead of its
// shaped width (#323): every cluster's extent is scaled by width/line.width,
// so a justified space piece hit-tests, selects and places the caret across
// all of its widened advance. Glyphs keep their positions (a space draws
// nothing). The result lives in the shaper and is valid until the next
// call; without memory, or for an empty line, line itself is returned.
@(private = "package")
shaped_line_stretched :: proc(font: ^Font, line: ^Shaped_Line, width: f32) -> ^Shaped_Line {
	s := font.shaper
	if s == nil || line == nil || line.width <= 0 || len(line.clusters) == 0 {
		return line
	}
	clear(&s.stretched_clusters)
	if s.stretched_clusters.allocator.procedure == nil {
		s.stretched_clusters.allocator = s.allocator
	}
	if err := reserve(&s.stretched_clusters, len(line.clusters)); err != nil || cap(s.stretched_clusters) < len(line.clusters) {
		return line
	}
	k := width / line.width
	for c in line.clusters {
		sc := c
		sc.x0, sc.x1 = c.x0 * k, c.x1 * k
		append(&s.stretched_clusters, sc)
	}
	s.stretched = line^
	s.stretched.clusters = s.stretched_clusters[:]
	s.stretched.width = width
	return &s.stretched
}

// shaped_selection_spans appends the visual spans covering bytes [a, b):
// one span per contiguous visual stretch (several in mixed-direction text).
@(private = "package")
shaped_selection_spans :: proc(line: ^Shaped_Line, a, b: int, out: ^[dynamic]Shaped_Span) {
	if a >= b {
		return
	}
	first := len(out)
	for c in line.clusters {
		if c.start >= a && c.end <= b && c.x1 > c.x0 {
			append(out, Shaped_Span{c.x0, c.x1})
		}
	}
	spans := out[first:]
	slice.sort_by(spans, proc(p, q: Shaped_Span) -> bool { return p.x0 < q.x0 })
	w := first
	for i in first ..< len(out) {
		sp := out[i]
		if w > first && sp.x0 <= out[w - 1].x1 + 0.01 {
			out[w - 1].x1 = max(out[w - 1].x1, sp.x1)
		} else {
			out[w] = sp
			w += 1
		}
	}
	resize(out, w)
}

// shaped_visual_move returns the caret one cluster to the visual left
// (dir < 0) or right (dir > 0) of (offset, affinity), or the same caret at
// that edge. In left-to-right text this is the previous / next grapheme
// boundary.
@(private = "package")
shaped_visual_move :: proc(line: ^Shaped_Line, offset: int, affinity: Caret_Affinity, dir: int) -> (int, Caret_Affinity) {
	n := len(line.clusters)
	if n == 0 {
		return offset, affinity
	}
	cl := line.clusters
	// Visual caret stops: the left edge of the leftmost cluster, then the
	// right edge of every cluster, left to right. Without memory for them
	// the caret stays put (the caller's logical fallback does not apply).
	Stop :: struct {
		offset: int,
		aff:    Caret_Affinity,
		x:      f32,
	}
	order, o_err := make([]Shaped_Cluster, n)
	defer delete(order)
	stops, s_err := make([]Stop, n + 1)
	defer delete(stops)
	if o_err != nil || s_err != nil {
		return offset, affinity
	}
	copy(order, cl)
	slice.stable_sort_by(order, proc(a, b: Shaped_Cluster) -> bool { return a.x0 < b.x0 })
	c0 := order[0]
	stops[0] = {c0.rtl ? c0.end : c0.start, c0.rtl ? .Backward : .Forward, c0.x0}
	for k in 0 ..< n {
		c := order[k]
		stops[k + 1] = {c.rtl ? c.start : c.end, c.rtl ? .Forward : .Backward, c.x1}
	}
	cx := shaped_caret_x(line, offset, affinity)
	cur := -1
	best := max(f32)
	for st, k in stops {
		if st.offset == offset {
			d := abs(st.x - cx)
			if d < best {
				best, cur = d, k
			}
		}
	}
	if cur < 0 {
		return offset, affinity
	}
	k := cur
	for {
		k += dir < 0 ? -1 : 1
		if k < 0 || k > n {
			return offset, affinity
		}
		// Skip stops at the same place (same offset and x).
		if stops[k].offset != offset || abs(stops[k].x - cx) > 0.01 {
			return stops[k].offset, stops[k].aff
		}
	}
}

// Break_Cluster is one grapheme cluster offered to break_clusters: its byte
// offset in the paragraph, its advance, and whether it is whitespace (which
// may hang past the line end instead of forcing a break).
@(private = "package")
Break_Cluster :: struct {
	start: int,
	width: f32,
	space: bool,
}

// text_break_opportunities appends the byte offsets in (0, len(text)) where
// kb_text_shape reports a soft line-break opportunity (UAX #14), in order.
@(private = "package")
text_break_opportunities :: proc(text: string, out: ^[dynamic]int) -> (ok: bool) {
	ok = true
	if len(text) == 0 {
		return
	}
	state: kbts.break_state
	kbts.BreakBegin(&state, .DONT_KNOW, .NORMAL, {})
	collect :: proc(state: ^kbts.break_state, n: int, out: ^[dynamic]int, ok: ^bool) {
		for brk in kbts.Break(state) {
			if .LINE_SOFT in brk.Flags && int(brk.Position) > 0 && int(brk.Position) < n {
				if _, err := append(out, int(brk.Position)); err != nil {
					ok^ = false
				}
			}
		}
	}
	for r, idx in text {
		size := utf8.rune_size(r)
		kbts.BreakAddCodepoint(&state, r, c.int(size), b32(idx + size == len(text)))
		collect(&state, len(text), out, &ok)
	}
	kbts.BreakEnd(&state)
	collect(&state, len(text), out, &ok)
	return
}

// break_clusters is the greedy line filler shared by shaped_break_lines and
// soft-wrapped styled text: clusters (in logical order, with their shaped
// advances) are packed into lines no wider than max_width, breaking only at
// an opportunity that falls on a cluster start. A word wider than max_width
// is broken at the cluster that overflows, never inside a cluster (so a
// ligature or combining sequence stays whole); trailing whitespace hangs.
// Appends the byte offset where each new line starts (excluding the first).
@(private = "package")
break_clusters :: proc(clusters: []Break_Cluster, opportunities: []int, max_width: f32, out: ^[dynamic]int) -> (ok: bool) {
	return break_clusters_limited(clusters, opportunities, max_width, max_width, out)
}

// break_clusters_limited packs with first_max for the first line and
// rest_max for every later line (a paragraph's first-line indent makes
// its first available width differ from the wrapped lines').
break_clusters_limited :: proc(clusters: []Break_Cluster, opportunities: []int, first_max, rest_max: f32, out: ^[dynamic]int) -> (ok: bool) {
	if len(clusters) == 0 {
		return true
	}
	max_width := first_max
	defer { _ = max_width }
	line_start := clusters[0].start
	width: f32 = 0
	last_ok := -1
	oi := 0
	for cl, ci in clusters {
		for oi < len(opportunities) && opportunities[oi] <= cl.start {
			if opportunities[oi] == cl.start {
				last_ok = cl.start
			}
			oi += 1
		}
		if width + cl.width > max_width && cl.start > line_start && !cl.space {
			brk := last_ok > line_start ? last_ok : cl.start
			if _, err := append(out, brk); err != nil {
				return false
			}
			max_width = rest_max
			line_start = brk
			width = 0
			for c2 in clusters[:ci] {
				if c2.start >= brk {
					width += c2.width
				}
			}
			last_ok = -1
		}
		width += cl.width
	}
	return true
}

// shaped_break_lines splits the line into pieces no wider than max_width,
// breaking only where kb_text_shape reports a soft line-break opportunity
// (UAX #14), and always on a cluster boundary; a cluster or word wider than
// max_width is placed alone rather than split. Returns the byte offsets
// where each new line starts (excluding 0).
@(private = "package")
shaped_break_lines :: proc(line: ^Shaped_Line, max_width: f32, out: ^[dynamic]int) -> (ok: bool) {
	if len(line.text) == 0 {
		return true
	}
	opportunities, op_err := make([dynamic]int, 0, 16)
	defer delete(opportunities)
	if op_err != nil {
		return false
	}
	ok = text_break_opportunities(line.text, &opportunities)
	clusters, cl_err := make([]Break_Cluster, len(line.clusters))
	defer delete(clusters)
	if cl_err != nil {
		return false
	}
	for c, i in line.clusters {
		clusters[i] = {
			start = c.start,
			width = c.x1 - c.x0,
			space = unicode.is_space(utf8.rune_at_pos(line.text[c.start:], 0)),
		}
	}
	return break_clusters(clusters, opportunities[:], max_width, out) && ok
}

// --- Rasterizing and drawing ---------------------------------------------

@(private = "package")
shaped_face_ft :: proc(font: ^Font, face: ^Shape_Face) -> (ft: FT_Face, src: ^Fallback_Face) {
	if face == nil {
		return nil, nil
	}
	if face.fallback >= 0 && face.fallback < len(font.fallbacks) {
		src = &font.fallbacks[face.fallback]
		return src.face, src
	}
	if fam := font_family_faces(font, {family = face.family}); face.family > 0 && fam != nil {
		src = &fam.faces[face.styled]
		return src.face, src
	}
	if face.styled != .Regular {
		src = &font.styled_faces[face.styled]
		return src.face, src
	}
	return font.face, nil
}

@(private = "package")
shaped_glyph_get :: proc(font: ^Font, s: ^Shaper, face: ^Shape_Face, id: u16, px: u32, phase: u8 = 0, tone: Glyph_Tone = .Raw, lcd := false) -> ^Cached_Glyph {
	ft, src := shaped_face_ft(font, face)
	p, tn := phase, tone
	is_color := font_is_color(ft)
	if is_color {
		p = 0
		tn = .Raw
	}
	key := Shaped_Glyph_Key{face = face, id = id, px = px, phase = p, tone = tn, lcd = lcd && !is_color}
	if g, ok := &s.glyphs[key]; ok {
		g.last_frame = font.atlas.frame
		return g
	}
	context.allocator = s.allocator
	if src != nil {
		if ft != nil && src.current_px != px {
			_ = FT_Set_Pixel_Sizes(ft, 0, px)
			src.current_px = px
		}
	} else {
		font_set_size(font, px)
	}
	font.atlas.trace_rasters += 1
	g, _ := font_raster_glyph_ex(ft, u32(id), px, font.legacy_text, p, tn, key.lcd)
	g.last_frame = font.atlas.frame
	return shaped_glyph_store(s, key, g)
}

// shaped_glyph_store caches g; if the map cannot grow, g is released and an
// empty glyph (drawn as nothing) is returned instead of a dangling entry.
@(private = "file")
shaped_glyph_store :: proc(s: ^Shaper, key: Shaped_Glyph_Key, g: Cached_Glyph) -> ^Cached_Glyph {
	ptr, err := map_insert(&s.glyphs, key, g)
	if err != nil || ptr == nil {
		delete(g.alpha, s.allocator)
		delete(g.rgba, s.allocator)
		s.no_glyph = {}
		return &s.no_glyph
	}
	return ptr
}

// shaped_draw paints a shaped line with its left edge at x and its baseline
// at baseline (logical units, scaled by scale_x/scale_y to pixels). Returns
// the line width.
@(private = "package")
shaped_draw :: proc(
	font: ^Font,
	renderer: ^sdl.Renderer,
	line: ^Shaped_Line,
	x, baseline: f32,
	color: sdl.Color,
	scale_x: f32 = 1.0,
	scale_y: f32 = 1.0,
	ranges: []Color_Range = nil,
	device_baseline := false,
) -> f32 {
	s := font.shaper
	if s == nil || line == nil {
		return 0
	}
	batch := atlas_batch_begin(font, renderer)
	raster_px := max(1, u32(math.round(f32(line.px) * scale_y)))
	lcd := lcd_text_enabled(font, scale_x, scale_y)
	for sg in line.glyphs {
		if sg.face == nil {
			continue
		}
		col := color
		if len(ranges) > 0 && int(sg.cluster) < len(line.clusters) {
			start := line.clusters[sg.cluster].start
			for rg in ranges {
				if start >= rg.start && start < rg.end {
					col = rg.color
				}
			}
		}
		ft, _ := shaped_face_ft(font, sg.face)
		is_color := font_is_color(ft)
		phys_x, phase := smooth_text_subpixel_position(x + sg.x, scale_x, scale_y, raster_px, font.legacy_text, !is_color)
		tone := is_color ? Glyph_Tone.Raw : smooth_text_tone(col, font.legacy_text)
		g := shaped_glyph_get(font, s, sg.face, sg.id, raster_px, phase, tone, lcd && !is_color)
		atlas_batch_glyph_at(&batch, g, phys_x, baseline - sg.y, scale_x, scale_y, col, device_baseline)
	}
	if !atlas_batch_draw(&batch) && lcd {
		font.atlas.lcd_unavailable = true
		return shaped_draw(font, renderer, line, x, baseline, color, scale_x, scale_y, ranges, device_baseline)
	}
	return line.width
}

// --- Text helpers used by every painting and editing path ------------------
// Each shapes the whole line once and reads geometry from that layout. With
// no shaper (no font parsed), they fall back to per-code-point measurement.

// splice_preedit returns the painted line while composing: the committed
// line with bytes [start, end) replaced by the preedit. When owned is true
// the caller deletes it; when the copy cannot be allocated it returns the
// committed line unchanged (owned = false) and callers paint without the
// preedit rather than index a missing buffer.
@(private = "package")
splice_preedit :: proc(line: string, start, end: int, preedit: string) -> (display: string, owned: bool) {
	s, e := clamp(start, 0, len(line)), clamp(end, 0, len(line))
	e = max(e, s)
	n := s + len(preedit) + len(line) - e
	if n == 0 {
		return "", false
	}
	b, err := make([]u8, n)
	if err != nil || len(b) != n {
		return line, false
	}
	copy(b, line[:s])
	copy(b[s:], preedit)
	copy(b[s + len(preedit):], line[e:])
	return string(b), true
}

// text_caret_x is the caret x for a logical byte offset in text.
@(private = "package")
text_caret_x :: proc(font: ^Font, text: string, px: f32, style: Run_Face, offset: int, affinity := Caret_Affinity.Auto) -> f32 {
	o := clamp(offset, 0, len(text))
	if line := shape_line(font, text, px, style); line != nil {
		return shaped_caret_x(line, o, affinity)
	}
	return font_measure_width_face(font, text[:o], px, style)
}

// text_spans appends the visual spans of bytes [a, b) of text.
@(private = "package")
text_spans :: proc(font: ^Font, text: string, px: f32, style: Run_Face, a, b: int, out: ^[dynamic]Shaped_Span) {
	lo, hi := clamp(a, 0, len(text)), clamp(b, 0, len(text))
	if lo >= hi {
		return
	}
	if line := shape_line(font, text, px, style); line != nil {
		shaped_selection_spans(line, lo, hi, out)
		return
	}
	x0 := font_measure_width_face(font, text[:lo], px, style)
	_, _ = append(out, Shaped_Span{x0, x0 + font_measure_width_face(font, text[lo:hi], px, style)})
}

// text_visual_move moves offset one cluster visually left (dir < 0) or
// right (dir > 0); without shaping this is the logical grapheme step.
@(private = "package")
text_visual_move :: proc(font: ^Font, text: string, px: f32, style: Run_Face, offset: int, affinity: Caret_Affinity, dir: int) -> (int, Caret_Affinity) {
	if line := shape_line(font, text, px, style); line != nil {
		return shaped_visual_move(line, clamp(offset, 0, len(text)), affinity, dir)
	}
	if dir < 0 {
		return dagda.prev_grapheme_boundary(text, offset), .Auto
	}
	return dagda.next_grapheme_boundary(text, offset), .Auto
}

// text_hit_test returns the caret (offset, affinity) nearest line_x.
@(private = "package")
text_hit_test :: proc(font: ^Font, text: string, px: f32, style: Run_Face, line_x: f32) -> (int, Caret_Affinity) {
	if line := shape_line(font, text, px, style); line != nil {
		return shaped_hit_test(line, line_x)
	}
	return font_hit_test_caret(font, text, px, line_x), .Auto
}

Color_Range :: struct {
	start, end: int,
	color:      sdl.Color,
}

// text_draw_colored paints text once at (x, baseline) in base, with the
// clusters whose bytes start inside a range painted in that range's color
// (later ranges win). Shaping is not split at range edges, so Arabic joins
// and ligatures survive a selection or preedit boundary.
@(private = "package")
text_draw_colored :: proc(
	font: ^Font, r: ^sdl.Renderer, text: string, x, baseline, px: f32,
	style: Run_Face, base: sdl.Color, ranges: []Color_Range,
	scale_x: f32 = 1.0, scale_y: f32 = 1.0, device_baseline := false,
) -> f32 {
	if !font.loaded || len(text) == 0 {
		return 0
	}
	if line := shape_line(font, text, px, style); line != nil {
		return shaped_draw(font, r, line, x, baseline, base, scale_x, scale_y, ranges, device_baseline)
	}
	// Unshaped fallback: draw segment by segment (ranges sorted, disjoint).
	pen := x
	at := 0
	for rg in ranges {
		s, e := clamp(rg.start, at, len(text)), clamp(rg.end, 0, len(text))
		if s >= e {
			continue
		}
		pen += font_draw_text_baseline_face(font, r, text[at:s], pen, baseline, px, style, base, scale_x, scale_y, device_baseline)
		pen += font_draw_text_baseline_face(font, r, text[s:e], pen, baseline, px, style, rg.color, scale_x, scale_y, device_baseline)
		at = e
	}
	pen += font_draw_text_baseline_face(font, r, text[at:], pen, baseline, px, style, base, scale_x, scale_y, device_baseline)
	return pen - x
}

@(private = "file")
byte_of_cp :: proc(text: string, k: int) -> int {
	n := 0
	for _, i in text {
		if n == k {
			return i
		}
		n += 1
	}
	return len(text)
}

// shape_push_face pushes sf onto a shaping context, with its named
// instance's axis coordinates when it has them.
@(private = "package")
shape_push_face :: proc(ctx: ^kbts.shape_context, sf: ^Shape_Face) {
	if sf.variation_count > 0 {
		_ = kbts.ShapePushFont2(ctx, &sf.kb, raw_data(sf.variations[:]), c.int(sf.variation_count), nil)
	} else {
		_ = kbts.ShapePushFont(ctx, &sf.kb)
	}
}
