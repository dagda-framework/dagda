#+private
package sdlhost

import "core:c"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"

// Pure-Odin OpenType GSUB + GDEF + GPOS evaluator for single colour-emoji
// grapheme clusters (#362).
//
// Why this exists alongside vendor:kb_text_shape:
// 1. kb_text_shape unconditionally skips U+200D (ZWJ) in GSUB LookupType 5
//    (ContextSubst) and LookupType 6 (ChainContextSubst) before checking
//    whether the rule explicitly matches the ZWJ glyph, whereas HarfBuzz and
//    DirectWrite treat ZWJ as SKIP_MAYBE (match if the rule expects it, skip
//    otherwise). Fonts such as Segoe UI Emoji rely on contextual substitutions
//    matching explicit ZWJ glyphs for multi-person emoji sequences.
// 2. kb_text_shape ignores LangSys.RequiredFeatureIndex.
// 3. Multi-glyph stacked emoji compositions (zero-advance or GPOS-positioned
//    layers) need every shaped glyph and its GPOS offset/advance preserved
//    within the cluster.

EMOJI_OT_MAX_GLYPHS  :: 64
EMOJI_OT_MAX_DEPTH   :: 6
EMOJI_OT_MIN_OPS     :: 4096
EMOJI_OT_MAX_OPS_CAP :: 16384

Emoji_OT_Glyph :: struct {
	id:            u16,
	cp:            rune,
	cluster:       u32,
	from_gsub:     bool,
	gpos_touched:  bool,
	mark_zeroed:   bool,
	lig_id:        u16,
	lig_comp:      u8,
	attach_parent: i16, // -1 if unattached, otherwise parent glyph index in st.buf
	x_offset:      i32,
	y_offset:      i32,
	x_advance:     i32,
	y_advance:     i32,
}

Emoji_OT_Face :: struct {
	data:         []u8,
	gsub:         []u8,
	gdef:         []u8,
	gpos:         []u8,
	hmtx:         []u8,
	num_hmetrics: u16,
	gsub_lookups: []u16,
	gpos_lookups: []u16,
	script_tag:   u32,
	upem:         f32,
	loaded:       bool,
	failed:       bool,
}

Emoji_OT_State :: struct {
	buf:           [EMOJI_OT_MAX_GLYPHS]Emoji_OT_Glyph,
	count:         int,
	next_lig_id:   u16,
	substituted:   bool,
	ops_left:      int,
	ops_exhausted: bool,
}

ot_consume_op :: proc(st: ^Emoji_OT_State) -> bool {
	if st.ops_left <= 0 {
		st.ops_exhausted = true
		return false
	}
	st.ops_left -= 1
	return true
}

ot_hmtx_advance :: proc(ot: ^Emoji_OT_Face, gid: u16) -> i32 {
	if ot.num_hmetrics == 0 || len(ot.hmtx) < 4 { return 0 }
	idx := min(int(gid), int(ot.num_hmetrics) - 1)
	adv, ok := ot_u16(ot.hmtx, idx * 4)
	return ok ? i32(adv) : 0
}

emoji_ot_tag :: proc(a, b, c_, d: u8) -> u32 {
	return (u32(a) << 24) | (u32(b) << 16) | (u32(c_) << 8) | u32(d)
}

ot_u16 :: proc(b: []u8, off: int) -> (u16, bool) {
	if off < 0 || off + 2 > len(b) { return 0, false }
	return (u16(b[off]) << 8) | u16(b[off + 1]), true
}

ot_i16 :: proc(b: []u8, off: int) -> (i16, bool) {
	v, ok := ot_u16(b, off)
	return i16(v), ok
}

ot_u32 :: proc(b: []u8, off: int) -> (u32, bool) {
	if off < 0 || off + 4 > len(b) { return 0, false }
	return (u32(b[off]) << 24) | (u32(b[off + 1]) << 16) | (u32(b[off + 2]) << 8) | u32(b[off + 3]), true
}

emoji_ot_face_free :: proc(ot: ^Emoji_OT_Face, alloc: mem.Allocator) {
	delete(ot.data, alloc)
	delete(ot.gsub_lookups, alloc)
	delete(ot.gpos_lookups, alloc)
	ot^ = {}
}

emoji_ot_face_load :: proc(ot: ^Emoji_OT_Face, path: string, face_index: int, alloc: mem.Allocator) -> bool {
	if ot.loaded { return true }
	if ot.failed || len(path) == 0 { return false }
	data, err := os.read_entire_file(path, alloc)
	if err != nil || len(data) < 12 {
		delete(data, alloc)
		ot.failed = true
		return false
	}
	sfnt_off := 0
	magic, _ := ot_u32(data, 0)
	if magic == emoji_ot_tag('t', 't', 'c', 'f') {
		num_fonts, ok := ot_u32(data, 8)
		idx := face_index >= 0 ? (face_index & 0xffff) : 0
		if !ok || u32(idx) >= num_fonts {
			delete(data, alloc)
			ot.failed = true
			return false
		}
		off, ok2 := ot_u32(data, 12 + idx * 4)
		if !ok2 || int(off) + 12 > len(data) {
			delete(data, alloc)
			ot.failed = true
			return false
		}
		sfnt_off = int(off)
	}
	num_tables, ok_nt := ot_u16(data, sfnt_off + 4)
	if !ok_nt {
		delete(data, alloc)
		ot.failed = true
		return false
	}
	head: []u8
	hhea: []u8
	for i in 0 ..< int(num_tables) {
		rec := sfnt_off + 12 + i * 16
		tag, ok1 := ot_u32(data, rec)
		off, ok2 := ot_u32(data, rec + 8)
		length, ok3 := ot_u32(data, rec + 12)
		if !ok1 || !ok2 || !ok3 { break }
		if u64(off) + u64(length) > u64(len(data)) { continue }
		tbl := data[off : off + length]
		switch tag {
		case emoji_ot_tag('G', 'S', 'U', 'B'): ot.gsub = tbl
		case emoji_ot_tag('G', 'D', 'E', 'F'): ot.gdef = tbl
		case emoji_ot_tag('G', 'P', 'O', 'S'): ot.gpos = tbl
		case emoji_ot_tag('h', 'e', 'a', 'd'): head = tbl
		case emoji_ot_tag('h', 'h', 'e', 'a'): hhea = tbl
		case emoji_ot_tag('h', 'm', 't', 'x'): ot.hmtx = tbl
		}
	}
	upem_u16, ok_u := ot_u16(head, 18)
	ot.upem = ok_u && upem_u16 > 0 ? f32(upem_u16) : 1000
	nhm, ok_nhm := ot_u16(hhea, 34)
	ot.num_hmetrics = ok_nhm ? nhm : 0
	ot.data = data
	if len(ot.gsub) >= 10 {
		ot.gsub_lookups, ot.script_tag = ot_collect_lookups(ot.gsub, false, alloc)
	}
	if len(ot.gpos) >= 10 {
		ot.gpos_lookups, _ = ot_collect_lookups(ot.gpos, true, alloc)
	}
	ot.loaded = true
	return true
}

ot_select_lang_sys :: proc(tbl: []u8) -> (lang_off: int, flist: int, chosen_tag: u32, ok: bool) {
	script_list_off, ok1 := ot_u16(tbl, 4)
	feat_list_off, ok2 := ot_u16(tbl, 6)
	if !ok1 || !ok2 || script_list_off == 0 || feat_list_off == 0 { return -1, -1, 0, false }
	slist := int(script_list_off)
	scount, ok3 := ot_u16(tbl, slist)
	if !ok3 || scount == 0 { return -1, -1, 0, false }

	// Script priority: DFLT / dflt > latn > first script.
	chosen_script_off := -1
	chosen_rank := 99
	for i in 0 ..< int(scount) {
		rec := slist + 2 + i * 6
		tag, ok_t := ot_u32(tbl, rec)
		rel, ok_r := ot_u16(tbl, rec + 4)
		if !ok_t || !ok_r { break }
		rank := 3
		if tag == emoji_ot_tag('D', 'F', 'L', 'T') || tag == emoji_ot_tag('d', 'f', 'l', 't') {
			rank = 0
		} else if tag == emoji_ot_tag('l', 'a', 't', 'n') {
			rank = 1
		} else if i == 0 {
			rank = 2
		}
		if rank < chosen_rank {
			chosen_rank = rank
			chosen_script_off = slist + int(rel)
			chosen_tag = tag
			if rank == 0 { break }
		}
	}
	if chosen_script_off < 0 { return -1, -1, 0, false }

	def_lang_rel, ok_dl := ot_u16(tbl, chosen_script_off)
	if !ok_dl { return -1, -1, chosen_tag, false }
	lang_off = -1
	if def_lang_rel != 0 {
		lang_off = chosen_script_off + int(def_lang_rel)
	} else {
		lcount, ok_lc := ot_u16(tbl, chosen_script_off + 2)
		if ok_lc && lcount > 0 {
			rel, ok_r := ot_u16(tbl, chosen_script_off + 8)
			if ok_r { lang_off = chosen_script_off + int(rel) }
		}
	}
	if lang_off < 0 { return -1, -1, chosen_tag, false }
	return lang_off, int(feat_list_off), chosen_tag, true
}

// Collect sorted, deduplicated lookup indices for default emoji shaping
// features (plus LangSys.RequiredFeatureIndex) from a GSUB or GPOS table.
ot_collect_lookups :: proc(tbl: []u8, is_gpos: bool, alloc: mem.Allocator) -> ([]u16, u32) {
	lang_off, flist, chosen_tag, ok_ls := ot_select_lang_sys(tbl)
	if !ok_ls { return nil, chosen_tag }

	req_feat, ok_rf := ot_u16(tbl, lang_off + 2)
	feat_idx_count, ok_fc := ot_u16(tbl, lang_off + 4)
	if !ok_rf || !ok_fc { return nil, chosen_tag }

	total_feats, ok_tf := ot_u16(tbl, flist)
	if !ok_tf { return nil, chosen_tag }

	lookups, lerr := make([dynamic]u16, 0, 16, alloc)
	if lerr != nil { return nil, chosen_tag }

	add_feature_lookups :: proc(tbl: []u8, flist: int, total_feats: u16, fidx: u16, lookups: ^[dynamic]u16) -> bool {
		if fidx >= total_feats { return true }
		frel, ok_fr := ot_u16(tbl, flist + 2 + int(fidx) * 6 + 4)
		if !ok_fr { return true }
		foff := flist + int(frel)
		lcount, ok_lc := ot_u16(tbl, foff + 2)
		if !ok_lc { return true }
		for k in 0 ..< int(lcount) {
			li, ok_li := ot_u16(tbl, foff + 4 + k * 2)
			if !ok_li { break }
			if _, aerr := append(lookups, li); aerr != nil { return false }
		}
		return true
	}

	if req_feat != 0xffff {
		if !add_feature_lookups(tbl, flist, total_feats, req_feat, &lookups) {
			delete(lookups)
			return nil, chosen_tag
		}
	}
	for i in 0 ..< int(feat_idx_count) {
		fidx, ok_fi := ot_u16(tbl, lang_off + 6 + i * 2)
		if !ok_fi || fidx >= total_feats { continue }
		ftag, ok_ft := ot_u32(tbl, flist + 2 + int(fidx) * 6)
		if !ok_ft { continue }
		if ot_feature_enabled(ftag, is_gpos) {
			if !add_feature_lookups(tbl, flist, total_feats, fidx, &lookups) {
				delete(lookups)
				return nil, chosen_tag
			}
		}
	}
	if len(lookups) == 0 {
		delete(lookups)
		return nil, chosen_tag
	}
	slice.sort(lookups[:])
	w := 0
	for v in lookups {
		if w == 0 || lookups[w - 1] != v {
			lookups[w] = v
			w += 1
		}
	}
	out, oerr := make([]u16, w, alloc)
	if oerr != nil {
		delete(lookups)
		return nil, chosen_tag
	}
	copy(out, lookups[:w])
	delete(lookups)
	return out, chosen_tag
}

ot_feature_enabled :: proc(tag: u32, is_gpos: bool) -> bool {
	if !is_gpos {
		switch tag {
		case emoji_ot_tag('r', 'v', 'r', 'n'),
		     emoji_ot_tag('c', 'c', 'm', 'p'),
		     emoji_ot_tag('l', 'o', 'c', 'l'),
		     emoji_ot_tag('l', 't', 'r', 'a'),
		     emoji_ot_tag('l', 't', 'r', 'm'),
		     emoji_ot_tag('r', 'l', 'i', 'g'),
		     emoji_ot_tag('l', 'i', 'g', 'a'),
		     emoji_ot_tag('c', 'l', 'i', 'g'),
		     emoji_ot_tag('c', 'a', 'l', 't'),
		     emoji_ot_tag('r', 'c', 'l', 't'):
			return true
		}
		return false
	}
	switch tag {
	case emoji_ot_tag('d', 'i', 's', 't'),
	     emoji_ot_tag('k', 'e', 'r', 'n'),
	     emoji_ot_tag('m', 'a', 'r', 'k'),
	     emoji_ot_tag('m', 'k', 'm', 'k'),
	     emoji_ot_tag('a', 'b', 'v', 'm'),
	     emoji_ot_tag('b', 'l', 'w', 'm'),
	     emoji_ot_tag('c', 'u', 'r', 's'):
		return true
	}
	return false
}

// --- Coverage & ClassDef ---

ot_coverage :: proc(tbl: []u8, off: int, gid: u16) -> (int, bool) {
	fmt_id, ok := ot_u16(tbl, off)
	if !ok { return 0, false }
	if fmt_id == 1 {
		count, ok_c := ot_u16(tbl, off + 2)
		if !ok_c || count == 0 { return 0, false }
		lo, hi := 0, int(count) - 1
		for lo <= hi {
			mid := (lo + hi) >> 1
			g, ok_g := ot_u16(tbl, off + 4 + mid * 2)
			if !ok_g { return 0, false }
			if g == gid { return mid, true }
			if g < gid { lo = mid + 1 } else { hi = mid - 1 }
		}
		return 0, false
	}
	if fmt_id == 2 {
		count, ok_c := ot_u16(tbl, off + 2)
		if !ok_c || count == 0 { return 0, false }
		lo, hi := 0, int(count) - 1
		for lo <= hi {
			mid := (lo + hi) >> 1
			rec := off + 4 + mid * 6
			start, ok1 := ot_u16(tbl, rec)
			end, ok2 := ot_u16(tbl, rec + 2)
			start_cov, ok3 := ot_u16(tbl, rec + 4)
			if !ok1 || !ok2 || !ok3 { return 0, false }
			if gid < start {
				hi = mid - 1
			} else if gid > end {
				lo = mid + 1
			} else {
				return int(start_cov) + int(gid - start), true
			}
		}
		return 0, false
	}
	return 0, false
}

ot_class_def :: proc(tbl: []u8, off: int, gid: u16) -> u16 {
	fmt_id, ok := ot_u16(tbl, off)
	if !ok { return 0 }
	if fmt_id == 1 {
		start, ok1 := ot_u16(tbl, off + 2)
		count, ok2 := ot_u16(tbl, off + 4)
		if !ok1 || !ok2 { return 0 }
		if gid >= start && int(gid - start) < int(count) {
			cls, ok3 := ot_u16(tbl, off + 6 + int(gid - start) * 2)
			return ok3 ? cls : 0
		}
		return 0
	}
	if fmt_id == 2 {
		count, ok_c := ot_u16(tbl, off + 2)
		if !ok_c || count == 0 { return 0 }
		lo, hi := 0, int(count) - 1
		for lo <= hi {
			mid := (lo + hi) >> 1
			rec := off + 4 + mid * 6
			start, ok1 := ot_u16(tbl, rec)
			end, ok2 := ot_u16(tbl, rec + 2)
			cls, ok3 := ot_u16(tbl, rec + 4)
			if !ok1 || !ok2 || !ok3 { return 0 }
			if gid < start {
				hi = mid - 1
			} else if gid > end {
				lo = mid + 1
			} else {
				return cls
			}
		}
		return 0
	}
	return 0
}

// --- GDEF & LookupFlag filtering ---

ot_gdef_glyph_class :: proc(gdef: []u8, gid: u16) -> u16 {
	if len(gdef) < 12 { return 0 }
	off, ok := ot_u16(gdef, 4)
	if !ok || off == 0 { return 0 }
	return ot_class_def(gdef, int(off), gid)
}

ot_gdef_mark_attach_class :: proc(gdef: []u8, gid: u16) -> u16 {
	if len(gdef) < 12 { return 0 }
	off, ok := ot_u16(gdef, 10)
	if !ok || off == 0 { return 0 }
	return ot_class_def(gdef, int(off), gid)
}

ot_gdef_in_mark_set :: proc(gdef: []u8, set_idx: u16, gid: u16) -> bool {
	if len(gdef) < 14 { return false }
	major, ok_maj := ot_u16(gdef, 0)
	minor, ok_min := ot_u16(gdef, 2)
	if !ok_maj || !ok_min || (major == 1 && minor < 2) { return false }
	mgs_off, ok_m := ot_u16(gdef, 12)
	if !ok_m || mgs_off == 0 { return false }
	mgs := int(mgs_off)
	count, ok_c := ot_u16(gdef, mgs + 2)
	if !ok_c || set_idx >= count { return false }
	cov_rel, ok_cr := ot_u32(gdef, mgs + 4 + int(set_idx) * 4)
	if !ok_cr { return false }
	_, matched := ot_coverage(gdef, mgs + int(cov_rel), gid)
	return matched
}

OT_Lookup_Props :: struct {
	flag:             u16,
	mark_filter_set:  u16,
}

// Hard skip from LookupFlag / GDEF (HarfBuzz SKIP_YES).
ot_hard_skip :: proc(gdef: []u8, props: OT_Lookup_Props, g: Emoji_OT_Glyph) -> bool {
	if props.flag == 0 { return false }
	cls := ot_gdef_glyph_class(gdef, g.id)
	switch cls {
	case 1: // Base
		return (props.flag & 0x0002) != 0
	case 2: // Ligature
		return (props.flag & 0x0004) != 0
	case 3: // Mark
		if (props.flag & 0x0008) != 0 { return true }
		attach := (props.flag >> 8) & 0xff
		if attach != 0 && ot_gdef_mark_attach_class(gdef, g.id) != attach { return true }
		if (props.flag & 0x0010) != 0 && !ot_gdef_in_mark_set(gdef, props.mark_filter_set, g.id) { return true }
	}
	return false
}

// Soft skip (HarfBuzz SKIP_MAYBE): ZWJ (and VS16 when kept in buffer) matches
// if a GSUB rule explicitly asks for it, and is skipped otherwise.
ot_soft_skip_gsub :: proc(g: Emoji_OT_Glyph) -> bool {
	if g.from_gsub { return false }
	return g.cp == 0x200d || g.cp == 0xfe0f
}

ot_lookup_header :: proc(tbl: []u8, lookup_idx: u16) -> (lookup_off: int, ltype: u16, props: OT_Lookup_Props, sub_count: u16, ok: bool) {
	ll_off, ok_ll := ot_u16(tbl, 8)
	if !ok_ll || ll_off == 0 { return 0, 0, {}, 0, false }
	ll := int(ll_off)
	lcount, ok_lc := ot_u16(tbl, ll)
	if !ok_lc || lookup_idx >= lcount { return 0, 0, {}, 0, false }
	lrel, ok_lr := ot_u16(tbl, ll + 2 + int(lookup_idx) * 2)
	if !ok_lr { return 0, 0, {}, 0, false }
	loff := ll + int(lrel)
	lt, ok1 := ot_u16(tbl, loff)
	lf, ok2 := ot_u16(tbl, loff + 2)
	sc, ok3 := ot_u16(tbl, loff + 4)
	if !ok1 || !ok2 || !ok3 { return 0, 0, {}, 0, false }
	p := OT_Lookup_Props{flag = lf}
	if (lf & 0x0010) != 0 {
		mfs, ok_m := ot_u16(tbl, loff + 6 + int(sc) * 2)
		if !ok_m { return 0, 0, {}, 0, false }
		p.mark_filter_set = mfs
	}
	return loff, lt, p, sc, true
}

ot_unwrap_extension :: proc(tbl: []u8, base_type: u16, ext_type: u16, sub_off: int) -> (u16, int, bool) {
	lt := base_type
	off := sub_off
	for lt == ext_type {
		fmt_id, ok1 := ot_u16(tbl, off)
		inner_t, ok2 := ot_u16(tbl, off + 2)
		rel32, ok3 := ot_u32(tbl, off + 4)
		if !ok1 || !ok2 || !ok3 || fmt_id != 1 || inner_t == ext_type { return 0, 0, false }
		next := u64(off) + u64(rel32)
		if next >= u64(len(tbl)) { return 0, 0, false }
		lt = inner_t
		off = int(next)
	}
	return lt, off, true
}

// --- GSUB execution ---

emoji_ot_shape_cluster :: proc(ot: ^Emoji_OT_Face, face: FT_Face, cluster: string) -> (Emoji_OT_State, bool) {
	st: Emoji_OT_State
	if !ot.loaded || len(ot.gsub) == 0 || len(ot.gsub_lookups) == 0 { return st, false }

	// Build initial glyph sequence from the cluster's code points.
	// If a rune is followed by U+FE0F and the face has a cmap format-14 UVS
	// glyph distinct from the base cmap glyph, use the UVS glyph directly.
	// Otherwise keep U+FE0F (when mapped in cmap) so GSUB rules that include
	// VS16 can match it, while SKIP_MAYBE lets rules without VS16 skip it.
	runes: [EMOJI_OT_MAX_GLYPHS]rune
	rcount := 0
	for r in cluster {
		if rcount >= EMOJI_OT_MAX_GLYPHS { return st, false }
		runes[rcount] = r
		rcount += 1
	}
	if rcount == 0 { return st, false }
	i := 0
	for i < rcount {
		r := runes[i]
		gid := FT_Get_Char_Index(face, c.ulong(r))
		if i + 1 < rcount && runes[i + 1] == 0xfe0f {
			uvs := FT_Face_GetCharVariantIndex(face, c.ulong(r), 0xfe0f)
			if uvs != 0 && uvs != gid {
				st.buf[st.count] = {id = u16(uvs), cp = r, cluster = u32(i), attach_parent = -1}
				st.count += 1
				i += 2
				continue
			}
		}
		if gid != 0 {
			st.buf[st.count] = {id = u16(gid), cp = r, cluster = u32(i), attach_parent = -1}
			st.count += 1
		}
		i += 1
	}
	if st.count == 0 { return st, false }
	st.ops_left = clamp(st.count * 1024, EMOJI_OT_MIN_OPS, EMOJI_OT_MAX_OPS_CAP)

	for li in ot.gsub_lookups {
		if st.ops_exhausted { return st, false }
		ot_apply_gsub_lookup(ot, &st, li)
	}
	if st.ops_exhausted { return st, false }

	// Strip unconsumed default-ignorables (ZWJ / VS16 not generated by GSUB).
	w := 0
	for k in 0 ..< st.count {
		g := st.buf[k]
		if !g.from_gsub && (g.cp == 0x200d || g.cp == 0xfe0f) { continue }
		st.buf[w] = g
		w += 1
	}
	st.count = w

	// Initialize advances from hmtx in font units (mirroring HarfBuzz's
	// hb_ot_position_default), run GPOS lookups, zero GDEF class-3 (mark)
	// advances, and finally propagate attachment anchor chains.
	for k in 0 ..< st.count {
		st.buf[k].x_advance = ot_hmtx_advance(ot, st.buf[k].id)
		st.buf[k].y_advance = 0
		st.buf[k].x_offset = 0
		st.buf[k].y_offset = 0
		st.buf[k].attach_parent = -1
		st.buf[k].gpos_touched = false
		st.buf[k].mark_zeroed = false
	}

	if st.count > 0 && len(ot.gpos) > 0 && len(ot.gpos_lookups) > 0 {
		for li in ot.gpos_lookups {
			if st.ops_exhausted { return st, false }
			ot_apply_gpos_lookup(ot, &st, li)
		}
	}
	if st.ops_exhausted { return st, false }

	// Zero the advance of GDEF class-3 (mark) glyphs after GPOS, matching
	// HarfBuzz's HB_OT_SHAPE_ZERO_WIDTH_MARKS_BY_GDEF_LATE.
	if len(ot.gdef) >= 12 {
		for k in 0 ..< st.count {
			if ot_gdef_glyph_class(ot.gdef, st.buf[k].id) == 3 {
				st.buf[k].x_advance = 0
				st.buf[k].y_advance = 0
				st.buf[k].mark_zeroed = true
			}
		}
	}

	// Propagate MarkToBase / MarkToLig / MarkToMark attachment offsets using
	// final post-GPOS (and mark-zeroed) advances, matching HarfBuzz's
	// propagate_attachment_offsets.
	for k in 0 ..< st.count {
		p := int(st.buf[k].attach_parent)
		if p < 0 || p >= k { continue }
		sum_adv_x: i32 = 0
		for m in p ..< k {
			sum_adv_x += st.buf[m].x_advance
		}
		st.buf[k].x_offset += st.buf[p].x_offset - sum_adv_x
		st.buf[k].y_offset += st.buf[p].y_offset
	}
	return st, st.substituted && st.count > 0
}

ot_apply_gsub_lookup :: proc(ot: ^Emoji_OT_Face, st: ^Emoji_OT_State, lookup_idx: u16) {
	_, ltype, props, _, ok := ot_lookup_header(ot.gsub, lookup_idx)
	if !ok { return }
	// LookupType 8 (ReverseChainSingleSubst) runs right-to-left.
	if ltype == 8 {
		for pos := st.count - 1; pos >= 0; pos -= 1 {
			if st.ops_exhausted { return }
			if ot_hard_skip(ot.gdef, props, st.buf[pos]) { continue }
			_, _, _ = ot_gsub_at(ot, st, lookup_idx, pos, st.count, 0)
		}
		return
	}
	pos := 0
	for pos < st.count {
		if st.ops_exhausted { return }
		if ot_hard_skip(ot.gdef, props, st.buf[pos]) {
			pos += 1
			continue
		}
		matched, next_pos, delta := ot_gsub_at(ot, st, lookup_idx, pos, st.count, 0)
		if st.ops_exhausted { return }
		if matched {
			// When a deletion (e.g. MultipleSubst with 0 glyphs) removes the
			// glyph at `pos`, revisit `pos` so the glyph that shifted in is
			// not skipped.
			if delta < 0 && next_pos == pos {
				pos = next_pos
			} else {
				pos = max(pos + 1, next_pos)
			}
		} else {
			pos += 1
		}
	}
}

// Applies lookup_idx at buffer index `pos` within active slice `[0, limit)`.
// Returns (matched, next_pos_after_match, net_length_delta).
ot_gsub_at :: proc(ot: ^Emoji_OT_Face, st: ^Emoji_OT_State, lookup_idx: u16, pos: int, limit: int, depth: int) -> (bool, int, int) {
	if !ot_consume_op(st) { return false, pos + 1, 0 }
	if depth >= EMOJI_OT_MAX_DEPTH || pos < 0 || pos >= st.count || pos >= limit { return false, pos + 1, 0 }
	loff, base_type, props, sub_count, ok := ot_lookup_header(ot.gsub, lookup_idx)
	if !ok { return false, pos + 1, 0 }
	if ot_hard_skip(ot.gdef, props, st.buf[pos]) { return false, pos + 1, 0 }

	for si in 0 ..< int(sub_count) {
		if si > 0 && !ot_consume_op(st) { return false, pos + 1, 0 }
		srel, ok_sr := ot_u16(ot.gsub, loff + 6 + si * 2)
		if !ok_sr { continue }
		ltype, sub, ok_ext := ot_unwrap_extension(ot.gsub, base_type, 7, loff + int(srel))
		if !ok_ext { continue }
		switch ltype {
		case 1: // SingleSubst
			if ot_gsub_single(ot.gsub, sub, st, pos) {
				st.substituted = true
				return true, pos + 1, 0
			}
		case 2: // MultipleSubst
			if matched, next_pos, delta := ot_gsub_multiple(ot.gsub, sub, st, pos); matched {
				st.substituted = true
				return true, next_pos, delta
			}
		case 3: // AlternateSubst (pick first alternate)
			if ot_gsub_alternate(ot.gsub, sub, st, pos) {
				st.substituted = true
				return true, pos + 1, 0
			}
		case 4: // LigatureSubst
			if matched, next_pos, delta := ot_gsub_ligature(ot, props, sub, st, pos, limit); matched {
				st.substituted = true
				return true, next_pos, delta
			}
		case 5: // ContextSubst
			if matched, next_pos, delta := ot_gsub_context(ot, props, sub, st, pos, limit, depth); matched {
				return true, next_pos, delta
			}
		case 6: // ChainContextSubst
			if matched, next_pos, delta := ot_gsub_chain_context(ot, props, sub, st, pos, limit, depth); matched {
				return true, next_pos, delta
			}
		case 8: // ReverseChainSingleSubst
			if ot_gsub_reverse_chain(ot, props, sub, st, pos) {
				st.substituted = true
				return true, pos + 1, 0
			}
		}
		if st.ops_exhausted { return false, pos + 1, 0 }
	}
	return false, pos + 1, 0
}

ot_gsub_single :: proc(tbl: []u8, sub: int, st: ^Emoji_OT_State, pos: int) -> bool {
	fmt_id, ok1 := ot_u16(tbl, sub)
	cov_rel, ok2 := ot_u16(tbl, sub + 2)
	if !ok1 || !ok2 { return false }
	cov_idx, matched := ot_coverage(tbl, sub + int(cov_rel), st.buf[pos].id)
	if !matched { return false }
	new_id: u16
	if fmt_id == 1 {
		delta, ok3 := ot_i16(tbl, sub + 4)
		if !ok3 { return false }
		new_id = u16(int(st.buf[pos].id) + int(delta))
	} else if fmt_id == 2 {
		count, ok3 := ot_u16(tbl, sub + 4)
		if !ok3 || cov_idx >= int(count) { return false }
		gid, ok4 := ot_u16(tbl, sub + 6 + cov_idx * 2)
		if !ok4 { return false }
		new_id = gid
	} else {
		return false
	}
	st.buf[pos].id = new_id
	st.buf[pos].from_gsub = true
	return true
}

ot_gsub_multiple :: proc(tbl: []u8, sub: int, st: ^Emoji_OT_State, pos: int) -> (bool, int, int) {
	fmt_id, ok1 := ot_u16(tbl, sub)
	cov_rel, ok2 := ot_u16(tbl, sub + 2)
	seq_count, ok3 := ot_u16(tbl, sub + 4)
	if !ok1 || !ok2 || !ok3 || fmt_id != 1 { return false, pos + 1, 0 }
	cov_idx, matched := ot_coverage(tbl, sub + int(cov_rel), st.buf[pos].id)
	if !matched || cov_idx >= int(seq_count) { return false, pos + 1, 0 }
	seq_rel, ok4 := ot_u16(tbl, sub + 6 + cov_idx * 2)
	if !ok4 { return false, pos + 1, 0 }
	seq_off := sub + int(seq_rel)
	gcount, ok5 := ot_u16(tbl, seq_off)
	if !ok5 { return false, pos + 1, 0 }
	n := int(gcount)
	delta := n - 1
	if st.count + delta > EMOJI_OT_MAX_GLYPHS || st.count + delta < 0 { return false, pos + 1, 0 }
	// Read and validate all replacement glyph IDs before mutating the buffer.
	repl: [EMOJI_OT_MAX_GLYPHS]u16
	for j in 0 ..< n {
		gid, ok_g := ot_u16(tbl, seq_off + 2 + j * 2)
		if !ok_g { return false, pos + 1, 0 }
		repl[j] = gid
	}
	orig := st.buf[pos]
	// Shift tail after pos.
	if delta > 0 {
		for k := st.count - 1; k > pos; k -= 1 {
			st.buf[k + delta] = st.buf[k]
		}
	} else if delta < 0 {
		for k := pos + 1; k < st.count; k += 1 {
			st.buf[k + delta] = st.buf[k]
		}
	}
	for j in 0 ..< n {
		g := orig
		g.id = repl[j]
		g.from_gsub = true
		st.buf[pos + j] = g
	}
	st.count += delta
	return true, pos + n, delta
}

ot_gsub_alternate :: proc(tbl: []u8, sub: int, st: ^Emoji_OT_State, pos: int) -> bool {
	fmt_id, ok1 := ot_u16(tbl, sub)
	cov_rel, ok2 := ot_u16(tbl, sub + 2)
	set_count, ok3 := ot_u16(tbl, sub + 4)
	if !ok1 || !ok2 || !ok3 || fmt_id != 1 { return false }
	cov_idx, matched := ot_coverage(tbl, sub + int(cov_rel), st.buf[pos].id)
	if !matched || cov_idx >= int(set_count) { return false }
	set_rel, ok4 := ot_u16(tbl, sub + 6 + cov_idx * 2)
	if !ok4 { return false }
	set_off := sub + int(set_rel)
	gcount, ok5 := ot_u16(tbl, set_off)
	if !ok5 || gcount == 0 { return false }
	gid, ok6 := ot_u16(tbl, set_off + 2)
	if !ok6 { return false }
	st.buf[pos].id = gid
	st.buf[pos].from_gsub = true
	return true
}

ot_gsub_ligature :: proc(ot: ^Emoji_OT_Face, props: OT_Lookup_Props, sub: int, st: ^Emoji_OT_State, pos: int, limit: int) -> (bool, int, int) {
	tbl := ot.gsub
	fmt_id, ok1 := ot_u16(tbl, sub)
	cov_rel, ok2 := ot_u16(tbl, sub + 2)
	set_count, ok3 := ot_u16(tbl, sub + 4)
	if !ok1 || !ok2 || !ok3 || fmt_id != 1 { return false, pos + 1, 0 }
	cov_idx, matched := ot_coverage(tbl, sub + int(cov_rel), st.buf[pos].id)
	if !matched || cov_idx >= int(set_count) { return false, pos + 1, 0 }
	set_rel, ok4 := ot_u16(tbl, sub + 6 + cov_idx * 2)
	if !ok4 { return false, pos + 1, 0 }
	set_off := sub + int(set_rel)
	lig_count, ok5 := ot_u16(tbl, set_off)
	if !ok5 { return false, pos + 1, 0 }

	end_lim := min(limit, st.count)
	for li in 0 ..< int(lig_count) {
		if !ot_consume_op(st) { return false, pos + 1, 0 }
		lrel, ok_lr := ot_u16(tbl, set_off + 2 + li * 2)
		if !ok_lr { continue }
		loff := set_off + int(lrel)
		lig_gid, ok_lg := ot_u16(tbl, loff)
		comp_count, ok_cc := ot_u16(tbl, loff + 2)
		if !ok_lg || !ok_cc || comp_count == 0 || int(comp_count) > EMOJI_OT_MAX_GLYPHS { continue }

		matched_idx: [EMOJI_OT_MAX_GLYPHS]int
		matched_idx[0] = pos
		m := 1
		cur := pos + 1
		for m < int(comp_count) && cur < end_lim {
			if ot_hard_skip(ot.gdef, props, st.buf[cur]) {
				cur += 1
				continue
			}
			want, ok_w := ot_u16(tbl, loff + 4 + (m - 1) * 2)
			if !ok_w { break }
			if st.buf[cur].id == want {
				matched_idx[m] = cur
				m += 1
				cur += 1
			} else if ot_soft_skip_gsub(st.buf[cur]) {
				cur += 1
			} else {
				break
			}
		}
		if m != int(comp_count) { continue }

		// Matched all components! Replace pos with lig_gid and delete matched
		// components 1..m-1, preserving any skipped marks in between.
		st.next_lig_id += 1
		lig_id := st.next_lig_id
		st.buf[pos].id = lig_gid
		st.buf[pos].from_gsub = true
		st.buf[pos].lig_id = lig_id
		st.buf[pos].lig_comp = 0

		// Mark skipped intervening glyphs with their ligature component index.
		comp_i := u8(1)
		del_ptr := 1
		w := pos + 1
		last_consumed := matched_idx[m - 1]
		for k := pos + 1; k < st.count; k += 1 {
			if del_ptr < m && k == matched_idx[del_ptr] {
				del_ptr += 1
				comp_i += 1
				continue
			}
			if k < last_consumed {
				st.buf[k].lig_id = lig_id
				st.buf[k].lig_comp = comp_i
			}
			st.buf[w] = st.buf[k]
			w += 1
		}
		removed := m - 1
		st.count -= removed
		return true, pos + 1, -removed
	}
	return false, pos + 1, 0
}

// Match helpers for Context (5) and ChainContext (6) with HarfBuzz-compatible
// SKIP_MAYBE on ZWJ / VS16.

OT_Matcher_Kind :: enum {
	Glyph_Ids,
	Classes,
	Coverages,
}

OT_Matcher :: struct {
	kind:          OT_Matcher_Kind,
	tbl:           []u8,
	array_off:     int, // u16 array of glyph IDs, class IDs, or coverage offsets
	cov_base:      int, // base offset for coverage offsets
	class_def_off: int, // ClassDef offset for .Classes
	count:         int,
}

ot_matcher_test :: proc(m: OT_Matcher, idx: int, gid: u16) -> bool {
	val, ok := ot_u16(m.tbl, m.array_off + idx * 2)
	if !ok { return false }
	switch m.kind {
	case .Glyph_Ids:
		return gid == val
	case .Classes:
		return ot_class_def(m.tbl, m.class_def_off, gid) == val
	case .Coverages:
		_, ok_cov := ot_coverage(m.tbl, m.cov_base + int(val), gid)
		return ok_cov
	}
	return false
}

// Match `m.count` items scanning forward from `start` within `[0, limit)`.
// When `positions` is non-empty, records the exact buffer index of each
// matched glyph in `positions[0 ..< m.count]`.
// Returns (matched, end_pos_one_past_last_matched).
ot_match_forward :: proc(
	ot: ^Emoji_OT_Face,
	props: OT_Lookup_Props,
	st: ^Emoji_OT_State,
	start: int,
	limit: int,
	m: OT_Matcher,
	positions: []int = nil,
	soft_skip := true,
) -> (bool, int) {
	if m.count == 0 { return true, start }
	cur := start
	end_lim := min(limit, st.count)
	matched := 0
	last_end := start
	for matched < m.count && cur < end_lim {
		if !ot_consume_op(st) { return false, start }
		if ot_hard_skip(ot.gdef, props, st.buf[cur]) {
			cur += 1
			continue
		}
		if ot_matcher_test(m, matched, st.buf[cur].id) {
			if matched < len(positions) {
				positions[matched] = cur
			}
			matched += 1
			last_end = cur + 1
			cur += 1
		} else if soft_skip && ot_soft_skip_gsub(st.buf[cur]) {
			cur += 1
		} else {
			return false, start
		}
	}
	return matched == m.count, last_end
}

// Match `m.count` items scanning backward from `start` (inclusive down to 0).
// OpenType backtrack sequences are ordered closest-to-input first (index 0 = pos-1).
ot_match_backward :: proc(
	ot: ^Emoji_OT_Face,
	props: OT_Lookup_Props,
	st: ^Emoji_OT_State,
	start: int,
	m: OT_Matcher,
	soft_skip := true,
) -> bool {
	if m.count == 0 { return true }
	cur := start
	matched := 0
	for matched < m.count && cur >= 0 {
		if !ot_consume_op(st) { return false }
		if ot_hard_skip(ot.gdef, props, st.buf[cur]) {
			cur -= 1
			continue
		}
		if ot_matcher_test(m, matched, st.buf[cur].id) {
			matched += 1
			cur -= 1
		} else if soft_skip && ot_soft_skip_gsub(st.buf[cur]) {
			cur -= 1
		} else {
			return false
		}
	}
	return matched == m.count
}

ot_apply_sequence_records :: proc(
	ot: ^Emoji_OT_Face,
	is_gpos: bool,
	st: ^Emoji_OT_State,
	start_pos: int,
	match_end: int,
	match_pos: ^[EMOJI_OT_MAX_GLYPHS]int,
	match_count: int,
	rec_off: int,
	rec_count: int,
	depth: int,
) -> (int, int) {
	tbl := is_gpos ? ot.gpos : ot.gsub
	cur_end := match_end
	cur_count := min(match_count, EMOJI_OT_MAX_GLYPHS)
	total_delta := 0
	for r in 0 ..< rec_count {
		if !ot_consume_op(st) { break }
		seq_idx, ok1 := ot_u16(tbl, rec_off + r * 4)
		sub_li, ok2 := ot_u16(tbl, rec_off + r * 4 + 2)
		if !ok1 || !ok2 { continue }
		idx := int(seq_idx)
		if idx >= cur_count { continue }
		target := match_pos[idx]
		if target < 0 || target >= cur_end || target >= st.count { continue }

		if is_gpos {
			_, _ = ot_gpos_at(ot, st, sub_li, target, cur_end, depth + 1)
			if st.ops_exhausted { break }
			continue
		}

		matched, next_pos, d := ot_gsub_at(ot, st, sub_li, target, cur_end, depth + 1)
		if st.ops_exhausted { break }
		if !matched || d == 0 { continue }

		cur_end += d
		total_delta += d

		// Shift recorded match positions by the nested lookup's delta
		// (mirroring HarfBuzz's OT::apply_lookup).
		if d > 0 {
			new_count := min(cur_count + d, EMOJI_OT_MAX_GLYPHS)
			for k := new_count - 1; k >= idx + 1 + d; k -= 1 {
				match_pos[k] = match_pos[k - d] + d
			}
			for j in 0 ..< d {
				if idx + 1 + j < new_count {
					match_pos[idx + 1 + j] = target + 1 + j
				}
			}
			cur_count = new_count
		} else {
			// LigatureSubst keeps target (next_pos > target) and removes -d
			// entries after idx; MultipleSubst deletion removes target itself
			// (next_pos == target) starting at idx.
			del := -d
			base := next_pos == target ? idx : idx + 1
			for k := base; k + del < cur_count; k += 1 {
				match_pos[k] = match_pos[k + del] + d
			}
			cur_count = max(base, cur_count - del)
		}
	}
	if total_delta < 0 && cur_end <= start_pos {
		return start_pos, total_delta
	}
	return max(start_pos + 1, cur_end), total_delta
}

ot_apply_context :: proc(ot: ^Emoji_OT_Face, is_gpos: bool, props: OT_Lookup_Props, sub: int, st: ^Emoji_OT_State, pos: int, limit: int, depth: int) -> (bool, int, int) {
	tbl := is_gpos ? ot.gpos : ot.gsub
	soft := !is_gpos
	fmt_id, ok1 := ot_u16(tbl, sub)
	if !ok1 { return false, pos + 1, 0 }
	switch fmt_id {
	case 1:
		cov_rel, ok2 := ot_u16(tbl, sub + 2)
		rset_count, ok3 := ot_u16(tbl, sub + 4)
		if !ok2 || !ok3 { return false, pos + 1, 0 }
		cov_idx, ok_cov := ot_coverage(tbl, sub + int(cov_rel), st.buf[pos].id)
		if !ok_cov || cov_idx >= int(rset_count) { return false, pos + 1, 0 }
		rset_rel, ok4 := ot_u16(tbl, sub + 6 + cov_idx * 2)
		if !ok4 || rset_rel == 0 { return false, pos + 1, 0 }
		rset := sub + int(rset_rel)
		rcount, ok5 := ot_u16(tbl, rset)
		if !ok5 { return false, pos + 1, 0 }
		for ri in 0 ..< int(rcount) {
			if !ot_consume_op(st) { return false, pos + 1, 0 }
			rrel, ok_r := ot_u16(tbl, rset + 2 + ri * 2)
			if !ok_r { continue }
			roff := rset + int(rrel)
			gcount, ok_g := ot_u16(tbl, roff)
			scount, ok_s := ot_u16(tbl, roff + 2)
			if !ok_g || !ok_s || gcount == 0 || int(gcount) > EMOJI_OT_MAX_GLYPHS { continue }
			match_pos: [EMOJI_OT_MAX_GLYPHS]int
			match_pos[0] = pos
			m := OT_Matcher{kind = .Glyph_Ids, tbl = tbl, array_off = roff + 4, count = int(gcount) - 1}
			if ok_m, mend := ot_match_forward(ot, props, st, pos + 1, limit, m, match_pos[1:], soft); ok_m {
				rec_off := roff + 4 + (int(gcount) - 1) * 2
				next_pos, delta := ot_apply_sequence_records(ot, is_gpos, st, pos, mend, &match_pos, int(gcount), rec_off, int(scount), depth)
				return true, next_pos, delta
			}
			if st.ops_exhausted { return false, pos + 1, 0 }
		}
	case 2:
		cov_rel, ok2 := ot_u16(tbl, sub + 2)
		cdef_rel, ok3 := ot_u16(tbl, sub + 4)
		cset_count, ok4 := ot_u16(tbl, sub + 6)
		if !ok2 || !ok3 || !ok4 { return false, pos + 1, 0 }
		if _, ok_cov := ot_coverage(tbl, sub + int(cov_rel), st.buf[pos].id); !ok_cov { return false, pos + 1, 0 }
		cdef := sub + int(cdef_rel)
		cls := ot_class_def(tbl, cdef, st.buf[pos].id)
		if int(cls) >= int(cset_count) { return false, pos + 1, 0 }
		cset_rel, ok5 := ot_u16(tbl, sub + 8 + int(cls) * 2)
		if !ok5 || cset_rel == 0 { return false, pos + 1, 0 }
		cset := sub + int(cset_rel)
		rcount, ok6 := ot_u16(tbl, cset)
		if !ok6 { return false, pos + 1, 0 }
		for ri in 0 ..< int(rcount) {
			if !ot_consume_op(st) { return false, pos + 1, 0 }
			rrel, ok_r := ot_u16(tbl, cset + 2 + ri * 2)
			if !ok_r { continue }
			roff := cset + int(rrel)
			gcount, ok_g := ot_u16(tbl, roff)
			scount, ok_s := ot_u16(tbl, roff + 2)
			if !ok_g || !ok_s || gcount == 0 || int(gcount) > EMOJI_OT_MAX_GLYPHS { continue }
			match_pos: [EMOJI_OT_MAX_GLYPHS]int
			match_pos[0] = pos
			m := OT_Matcher{kind = .Classes, tbl = tbl, array_off = roff + 4, class_def_off = cdef, count = int(gcount) - 1}
			if ok_m, mend := ot_match_forward(ot, props, st, pos + 1, limit, m, match_pos[1:], soft); ok_m {
				rec_off := roff + 4 + (int(gcount) - 1) * 2
				next_pos, delta := ot_apply_sequence_records(ot, is_gpos, st, pos, mend, &match_pos, int(gcount), rec_off, int(scount), depth)
				return true, next_pos, delta
			}
			if st.ops_exhausted { return false, pos + 1, 0 }
		}
	case 3:
		gcount, ok2 := ot_u16(tbl, sub + 2)
		scount, ok3 := ot_u16(tbl, sub + 4)
		if !ok2 || !ok3 || gcount == 0 || int(gcount) > EMOJI_OT_MAX_GLYPHS { return false, pos + 1, 0 }
		cov0_rel, ok4 := ot_u16(tbl, sub + 6)
		if !ok4 { return false, pos + 1, 0 }
		if _, ok_cov := ot_coverage(tbl, sub + int(cov0_rel), st.buf[pos].id); !ok_cov { return false, pos + 1, 0 }
		match_pos: [EMOJI_OT_MAX_GLYPHS]int
		match_pos[0] = pos
		m := OT_Matcher{kind = .Coverages, tbl = tbl, array_off = sub + 8, cov_base = sub, count = int(gcount) - 1}
		if ok_m, mend := ot_match_forward(ot, props, st, pos + 1, limit, m, match_pos[1:], soft); ok_m {
			rec_off := sub + 6 + int(gcount) * 2
			next_pos, delta := ot_apply_sequence_records(ot, is_gpos, st, pos, mend, &match_pos, int(gcount), rec_off, int(scount), depth)
			return true, next_pos, delta
		}
	}
	return false, pos + 1, 0
}

ot_apply_chain_context :: proc(ot: ^Emoji_OT_Face, is_gpos: bool, props: OT_Lookup_Props, sub: int, st: ^Emoji_OT_State, pos: int, limit: int, depth: int) -> (bool, int, int) {
	tbl := is_gpos ? ot.gpos : ot.gsub
	soft := !is_gpos
	fmt_id, ok1 := ot_u16(tbl, sub)
	if !ok1 { return false, pos + 1, 0 }
	switch fmt_id {
	case 1:
		cov_rel, ok2 := ot_u16(tbl, sub + 2)
		rset_count, ok3 := ot_u16(tbl, sub + 4)
		if !ok2 || !ok3 { return false, pos + 1, 0 }
		cov_idx, ok_cov := ot_coverage(tbl, sub + int(cov_rel), st.buf[pos].id)
		if !ok_cov || cov_idx >= int(rset_count) { return false, pos + 1, 0 }
		rset_rel, ok4 := ot_u16(tbl, sub + 6 + cov_idx * 2)
		if !ok4 || rset_rel == 0 { return false, pos + 1, 0 }
		rset := sub + int(rset_rel)
		rcount, ok5 := ot_u16(tbl, rset)
		if !ok5 { return false, pos + 1, 0 }
		for ri in 0 ..< int(rcount) {
			if !ot_consume_op(st) { return false, pos + 1, 0 }
			rrel, ok_r := ot_u16(tbl, rset + 2 + ri * 2)
			if !ok_r { continue }
			p := rset + int(rrel)
			bcount, ok_b := ot_u16(tbl, p); if !ok_b { continue }
			back_off := p + 2
			p = back_off + int(bcount) * 2
			icount, ok_i := ot_u16(tbl, p); if !ok_i || icount == 0 || int(icount) > EMOJI_OT_MAX_GLYPHS { continue }
			in_off := p + 2
			p = in_off + (int(icount) - 1) * 2
			lcount, ok_l := ot_u16(tbl, p); if !ok_l { continue }
			look_off := p + 2
			p = look_off + int(lcount) * 2
			scount, ok_s := ot_u16(tbl, p); if !ok_s { continue }
			rec_off := p + 2

			bm := OT_Matcher{kind = .Glyph_Ids, tbl = tbl, array_off = back_off, count = int(bcount)}
			if !ot_match_backward(ot, props, st, pos - 1, bm, soft) {
				if st.ops_exhausted { return false, pos + 1, 0 }
				continue
			}
			match_pos: [EMOJI_OT_MAX_GLYPHS]int
			match_pos[0] = pos
			im := OT_Matcher{kind = .Glyph_Ids, tbl = tbl, array_off = in_off, count = int(icount) - 1}
			ok_in, mend := ot_match_forward(ot, props, st, pos + 1, limit, im, match_pos[1:], soft)
			if !ok_in {
				if st.ops_exhausted { return false, pos + 1, 0 }
				continue
			}
			lm := OT_Matcher{kind = .Glyph_Ids, tbl = tbl, array_off = look_off, count = int(lcount)}
			if ok_lk, _ := ot_match_forward(ot, props, st, mend, st.count, lm, nil, soft); !ok_lk {
				if st.ops_exhausted { return false, pos + 1, 0 }
				continue
			}

			next_pos, delta := ot_apply_sequence_records(ot, is_gpos, st, pos, mend, &match_pos, int(icount), rec_off, int(scount), depth)
			return true, next_pos, delta
		}
	case 2:
		cov_rel, ok2 := ot_u16(tbl, sub + 2)
		bcdef_rel, ok3 := ot_u16(tbl, sub + 4)
		icdef_rel, ok4 := ot_u16(tbl, sub + 6)
		lcdef_rel, ok5 := ot_u16(tbl, sub + 8)
		cset_count, ok6 := ot_u16(tbl, sub + 10)
		if !ok2 || !ok3 || !ok4 || !ok5 || !ok6 { return false, pos + 1, 0 }
		if _, ok_cov := ot_coverage(tbl, sub + int(cov_rel), st.buf[pos].id); !ok_cov { return false, pos + 1, 0 }
		icdef := sub + int(icdef_rel)
		cls := ot_class_def(tbl, icdef, st.buf[pos].id)
		if int(cls) >= int(cset_count) { return false, pos + 1, 0 }
		cset_rel, ok7 := ot_u16(tbl, sub + 12 + int(cls) * 2)
		if !ok7 || cset_rel == 0 { return false, pos + 1, 0 }
		cset := sub + int(cset_rel)
		rcount, ok8 := ot_u16(tbl, cset)
		if !ok8 { return false, pos + 1, 0 }
		bcdef := bcdef_rel != 0 ? sub + int(bcdef_rel) : -1
		lcdef := lcdef_rel != 0 ? sub + int(lcdef_rel) : -1
		for ri in 0 ..< int(rcount) {
			if !ot_consume_op(st) { return false, pos + 1, 0 }
			rrel, ok_r := ot_u16(tbl, cset + 2 + ri * 2)
			if !ok_r { continue }
			p := cset + int(rrel)
			bcount, ok_b := ot_u16(tbl, p); if !ok_b { continue }
			back_off := p + 2
			p = back_off + int(bcount) * 2
			icount, ok_i := ot_u16(tbl, p); if !ok_i || icount == 0 || int(icount) > EMOJI_OT_MAX_GLYPHS { continue }
			in_off := p + 2
			p = in_off + (int(icount) - 1) * 2
			lcount, ok_l := ot_u16(tbl, p); if !ok_l { continue }
			look_off := p + 2
			p = look_off + int(lcount) * 2
			scount, ok_s := ot_u16(tbl, p); if !ok_s { continue }
			rec_off := p + 2

			if bcount > 0 && bcdef < 0 { continue }
			bm := OT_Matcher{kind = .Classes, tbl = tbl, array_off = back_off, class_def_off = bcdef, count = int(bcount)}
			if !ot_match_backward(ot, props, st, pos - 1, bm, soft) {
				if st.ops_exhausted { return false, pos + 1, 0 }
				continue
			}
			match_pos: [EMOJI_OT_MAX_GLYPHS]int
			match_pos[0] = pos
			im := OT_Matcher{kind = .Classes, tbl = tbl, array_off = in_off, class_def_off = icdef, count = int(icount) - 1}
			ok_in, mend := ot_match_forward(ot, props, st, pos + 1, limit, im, match_pos[1:], soft)
			if !ok_in {
				if st.ops_exhausted { return false, pos + 1, 0 }
				continue
			}
			if lcount > 0 && lcdef < 0 { continue }
			lm := OT_Matcher{kind = .Classes, tbl = tbl, array_off = look_off, class_def_off = lcdef, count = int(lcount)}
			if ok_lk, _ := ot_match_forward(ot, props, st, mend, st.count, lm, nil, soft); !ok_lk {
				if st.ops_exhausted { return false, pos + 1, 0 }
				continue
			}

			next_pos, delta := ot_apply_sequence_records(ot, is_gpos, st, pos, mend, &match_pos, int(icount), rec_off, int(scount), depth)
			return true, next_pos, delta
		}
	case 3:
		p := sub + 2
		bcount, ok_b := ot_u16(tbl, p); if !ok_b { return false, pos + 1, 0 }
		back_off := p + 2
		p = back_off + int(bcount) * 2
		icount, ok_i := ot_u16(tbl, p); if !ok_i || icount == 0 || int(icount) > EMOJI_OT_MAX_GLYPHS { return false, pos + 1, 0 }
		in_off := p + 2
		p = in_off + int(icount) * 2
		lcount, ok_l := ot_u16(tbl, p); if !ok_l { return false, pos + 1, 0 }
		look_off := p + 2
		p = look_off + int(lcount) * 2
		scount, ok_s := ot_u16(tbl, p); if !ok_s { return false, pos + 1, 0 }
		rec_off := p + 2

		cov0_rel, ok_c0 := ot_u16(tbl, in_off)
		if !ok_c0 { return false, pos + 1, 0 }
		if _, ok_cov := ot_coverage(tbl, sub + int(cov0_rel), st.buf[pos].id); !ok_cov { return false, pos + 1, 0 }

		bm := OT_Matcher{kind = .Coverages, tbl = tbl, array_off = back_off, cov_base = sub, count = int(bcount)}
		if !ot_match_backward(ot, props, st, pos - 1, bm, soft) { return false, pos + 1, 0 }
		match_pos: [EMOJI_OT_MAX_GLYPHS]int
		match_pos[0] = pos
		im := OT_Matcher{kind = .Coverages, tbl = tbl, array_off = in_off + 2, cov_base = sub, count = int(icount) - 1}
		ok_in, mend := ot_match_forward(ot, props, st, pos + 1, limit, im, match_pos[1:], soft)
		if !ok_in { return false, pos + 1, 0 }
		lm := OT_Matcher{kind = .Coverages, tbl = tbl, array_off = look_off, cov_base = sub, count = int(lcount)}
		if ok_lk, _ := ot_match_forward(ot, props, st, mend, st.count, lm, nil, soft); !ok_lk { return false, pos + 1, 0 }

		next_pos, delta := ot_apply_sequence_records(ot, is_gpos, st, pos, mend, &match_pos, int(icount), rec_off, int(scount), depth)
		return true, next_pos, delta
	}
	return false, pos + 1, 0
}

ot_gsub_context :: proc(ot: ^Emoji_OT_Face, props: OT_Lookup_Props, sub: int, st: ^Emoji_OT_State, pos: int, limit: int, depth: int) -> (bool, int, int) {
	return ot_apply_context(ot, false, props, sub, st, pos, limit, depth)
}

ot_gsub_chain_context :: proc(ot: ^Emoji_OT_Face, props: OT_Lookup_Props, sub: int, st: ^Emoji_OT_State, pos: int, limit: int, depth: int) -> (bool, int, int) {
	return ot_apply_chain_context(ot, false, props, sub, st, pos, limit, depth)
}

ot_gsub_reverse_chain :: proc(ot: ^Emoji_OT_Face, props: OT_Lookup_Props, sub: int, st: ^Emoji_OT_State, pos: int) -> bool {
	tbl := ot.gsub
	fmt_id, ok1 := ot_u16(tbl, sub)
	cov_rel, ok2 := ot_u16(tbl, sub + 2)
	if !ok1 || !ok2 || fmt_id != 1 { return false }
	cov_idx, ok_cov := ot_coverage(tbl, sub + int(cov_rel), st.buf[pos].id)
	if !ok_cov { return false }
	p := sub + 4
	bcount, ok_b := ot_u16(tbl, p); if !ok_b { return false }
	back_off := p + 2
	p = back_off + int(bcount) * 2
	lcount, ok_l := ot_u16(tbl, p); if !ok_l { return false }
	look_off := p + 2
	p = look_off + int(lcount) * 2
	gcount, ok_g := ot_u16(tbl, p); if !ok_g || cov_idx >= int(gcount) { return false }
	subst_off := p + 2

	bm := OT_Matcher{kind = .Coverages, tbl = tbl, array_off = back_off, cov_base = sub, count = int(bcount)}
	if !ot_match_backward(ot, props, st, pos - 1, bm) { return false }
	lm := OT_Matcher{kind = .Coverages, tbl = tbl, array_off = look_off, cov_base = sub, count = int(lcount)}
	if ok_lk, _ := ot_match_forward(ot, props, st, pos + 1, st.count, lm); !ok_lk { return false }

	new_id, ok_n := ot_u16(tbl, subst_off + cov_idx * 2)
	if !ok_n { return false }
	st.buf[pos].id = new_id
	st.buf[pos].from_gsub = true
	return true
}

// --- GPOS execution (for multi-glyph stacked/positioned emoji clusters) ---

ot_value_record_size :: proc(vf: u16) -> int {
	n := 0
	for bit in u16(0) ..< 8 {
		if (vf & (1 << bit)) != 0 { n += 2 }
	}
	return n
}

ot_apply_value_record :: proc(tbl: []u8, off: int, vf: u16, g: ^Emoji_OT_Glyph) {
	p := off
	if (vf & 0x0001) != 0 {
		if v, ok := ot_i16(tbl, p); ok { g.x_offset += i32(v); g.gpos_touched = true }
		p += 2
	}
	if (vf & 0x0002) != 0 {
		if v, ok := ot_i16(tbl, p); ok { g.y_offset += i32(v); g.gpos_touched = true }
		p += 2
	}
	if (vf & 0x0004) != 0 {
		if v, ok := ot_i16(tbl, p); ok { g.x_advance += i32(v); g.gpos_touched = true }
		p += 2
	}
	if (vf & 0x0008) != 0 {
		if v, ok := ot_i16(tbl, p); ok { g.y_advance += i32(v); g.gpos_touched = true }
		p += 2
	}
}

ot_apply_gpos_lookup :: proc(ot: ^Emoji_OT_Face, st: ^Emoji_OT_State, lookup_idx: u16) {
	_, _, props, _, ok := ot_lookup_header(ot.gpos, lookup_idx)
	if !ok { return }
	pos := 0
	for pos < st.count {
		if st.ops_exhausted { return }
		if ot_hard_skip(ot.gdef, props, st.buf[pos]) {
			pos += 1
			continue
		}
		_, next_pos := ot_gpos_at(ot, st, lookup_idx, pos, st.count, 0)
		if st.ops_exhausted { return }
		pos = max(pos + 1, next_pos)
	}
}

ot_gpos_at :: proc(ot: ^Emoji_OT_Face, st: ^Emoji_OT_State, lookup_idx: u16, pos: int, limit: int, depth: int) -> (bool, int) {
	if !ot_consume_op(st) { return false, pos + 1 }
	if depth >= EMOJI_OT_MAX_DEPTH || pos < 0 || pos >= st.count || pos >= limit { return false, pos + 1 }
	loff, base_type, props, sub_count, ok := ot_lookup_header(ot.gpos, lookup_idx)
	if !ok { return false, pos + 1 }
	if ot_hard_skip(ot.gdef, props, st.buf[pos]) { return false, pos + 1 }

	for si in 0 ..< int(sub_count) {
		if si > 0 && !ot_consume_op(st) { return false, pos + 1 }
		srel, ok_sr := ot_u16(ot.gpos, loff + 6 + si * 2)
		if !ok_sr { continue }
		ltype, sub, ok_ext := ot_unwrap_extension(ot.gpos, base_type, 9, loff + int(srel))
		if !ok_ext { continue }
		switch ltype {
		case 1: // SinglePos
			if ot_gpos_single(ot.gpos, sub, st, pos) { return true, pos + 1 }
		case 2: // PairPos
			if matched, next_pos := ot_gpos_pair(ot, props, sub, st, pos, limit); matched { return true, next_pos }
		case 4: // MarkToBasePos
			if ot_gpos_mark_base(ot, sub, st, pos) { return true, pos + 1 }
		case 5: // MarkToLigPos
			if ot_gpos_mark_lig(ot, sub, st, pos) { return true, pos + 1 }
		case 6: // MarkToMarkPos
			if ot_gpos_mark_mark(ot, props, sub, st, pos) { return true, pos + 1 }
		case 7: // ContextPos
			if matched, next_pos, _ := ot_apply_context(ot, true, props, sub, st, pos, limit, depth); matched {
				return true, next_pos
			}
		case 8: // ChainContextPos
			if matched, next_pos, _ := ot_apply_chain_context(ot, true, props, sub, st, pos, limit, depth); matched {
				return true, next_pos
			}
		}
		if st.ops_exhausted { return false, pos + 1 }
	}
	return false, pos + 1
}

ot_anchor :: proc(tbl: []u8, off: int) -> (i32, i32, bool) {
	fmt_id, ok1 := ot_u16(tbl, off)
	x, ok2 := ot_i16(tbl, off + 2)
	y, ok3 := ot_i16(tbl, off + 4)
	if !ok1 || !ok2 || !ok3 || fmt_id < 1 || fmt_id > 3 { return 0, 0, false }
	return i32(x), i32(y), true
}

ot_gpos_attach_anchor :: proc(st: ^Emoji_OT_State, base_pos: int, mark_pos: int, bx, by, mx, my: i32) {
	st.buf[mark_pos].x_offset = bx - mx
	st.buf[mark_pos].y_offset = by - my
	st.buf[mark_pos].attach_parent = i16(base_pos)
	st.buf[mark_pos].gpos_touched = true
}

ot_gpos_mark_base :: proc(ot: ^Emoji_OT_Face, sub: int, st: ^Emoji_OT_State, pos: int) -> bool {
	tbl := ot.gpos
	fmt_id, ok1 := ot_u16(tbl, sub)
	mcov_rel, ok2 := ot_u16(tbl, sub + 2)
	bcov_rel, ok3 := ot_u16(tbl, sub + 4)
	cls_cnt, ok4 := ot_u16(tbl, sub + 6)
	marr_rel, ok5 := ot_u16(tbl, sub + 8)
	barr_rel, ok6 := ot_u16(tbl, sub + 10)
	if !ok1 || !ok2 || !ok3 || !ok4 || !ok5 || !ok6 || fmt_id != 1 || cls_cnt == 0 { return false }
	mark_idx, ok_m := ot_coverage(tbl, sub + int(mcov_rel), st.buf[pos].id)
	if !ok_m { return false }

	// Find nearest preceding non-mark glyph.
	bpos := pos - 1
	for bpos >= 0 && ot_gdef_glyph_class(ot.gdef, st.buf[bpos].id) == 3 {
		bpos -= 1
	}
	if bpos < 0 { return false }
	base_idx, ok_b := ot_coverage(tbl, sub + int(bcov_rel), st.buf[bpos].id)
	if !ok_b { return false }

	marr := sub + int(marr_rel)
	mcount, ok_mc := ot_u16(tbl, marr)
	if !ok_mc || mark_idx >= int(mcount) { return false }
	mcls, ok_cl := ot_u16(tbl, marr + 2 + mark_idx * 4)
	manc_rel, ok_ma := ot_u16(tbl, marr + 2 + mark_idx * 4 + 2)
	if !ok_cl || !ok_ma || mcls >= cls_cnt || manc_rel == 0 { return false }

	barr := sub + int(barr_rel)
	bcount, ok_bc := ot_u16(tbl, barr)
	if !ok_bc || base_idx >= int(bcount) { return false }
	banc_rel, ok_ba := ot_u16(tbl, barr + 2 + (base_idx * int(cls_cnt) + int(mcls)) * 2)
	if !ok_ba || banc_rel == 0 { return false }

	mx, my, ok_mxy := ot_anchor(tbl, marr + int(manc_rel))
	bx, by, ok_bxy := ot_anchor(tbl, barr + int(banc_rel))
	if !ok_mxy || !ok_bxy { return false }
	ot_gpos_attach_anchor(st, bpos, pos, bx, by, mx, my)
	return true
}

ot_gpos_mark_lig :: proc(ot: ^Emoji_OT_Face, sub: int, st: ^Emoji_OT_State, pos: int) -> bool {
	tbl := ot.gpos
	fmt_id, ok1 := ot_u16(tbl, sub)
	mcov_rel, ok2 := ot_u16(tbl, sub + 2)
	lcov_rel, ok3 := ot_u16(tbl, sub + 4)
	cls_cnt, ok4 := ot_u16(tbl, sub + 6)
	marr_rel, ok5 := ot_u16(tbl, sub + 8)
	larr_rel, ok6 := ot_u16(tbl, sub + 10)
	if !ok1 || !ok2 || !ok3 || !ok4 || !ok5 || !ok6 || fmt_id != 1 || cls_cnt == 0 { return false }
	mark_idx, ok_m := ot_coverage(tbl, sub + int(mcov_rel), st.buf[pos].id)
	if !ok_m { return false }

	lpos := pos - 1
	for lpos >= 0 && ot_gdef_glyph_class(ot.gdef, st.buf[lpos].id) == 3 {
		lpos -= 1
	}
	if lpos < 0 { return false }
	lig_idx, ok_l := ot_coverage(tbl, sub + int(lcov_rel), st.buf[lpos].id)
	if !ok_l { return false }

	marr := sub + int(marr_rel)
	mcount, ok_mc := ot_u16(tbl, marr)
	if !ok_mc || mark_idx >= int(mcount) { return false }
	mcls, ok_cl := ot_u16(tbl, marr + 2 + mark_idx * 4)
	manc_rel, ok_ma := ot_u16(tbl, marr + 2 + mark_idx * 4 + 2)
	if !ok_cl || !ok_ma || mcls >= cls_cnt || manc_rel == 0 { return false }

	larr := sub + int(larr_rel)
	lcount, ok_lc := ot_u16(tbl, larr)
	if !ok_lc || lig_idx >= int(lcount) { return false }
	att_rel, ok_ar := ot_u16(tbl, larr + 2 + lig_idx * 2)
	if !ok_ar || att_rel == 0 { return false }
	att := larr + int(att_rel)
	comp_cnt, ok_cc := ot_u16(tbl, att)
	if !ok_cc || comp_cnt == 0 { return false }

	comp := int(comp_cnt) - 1
	if st.buf[pos].lig_id != 0 && st.buf[pos].lig_id == st.buf[lpos].lig_id && st.buf[pos].lig_comp > 0 {
		comp = min(int(st.buf[pos].lig_comp) - 1, int(comp_cnt) - 1)
	}
	lanc_rel, ok_la := ot_u16(tbl, att + 2 + (comp * int(cls_cnt) + int(mcls)) * 2)
	if !ok_la || lanc_rel == 0 { return false }

	mx, my, ok_mxy := ot_anchor(tbl, marr + int(manc_rel))
	lx, ly, ok_lxy := ot_anchor(tbl, att + int(lanc_rel))
	if !ok_mxy || !ok_lxy { return false }
	ot_gpos_attach_anchor(st, lpos, pos, lx, ly, mx, my)
	return true
}

ot_gpos_mark_mark :: proc(ot: ^Emoji_OT_Face, props: OT_Lookup_Props, sub: int, st: ^Emoji_OT_State, pos: int) -> bool {
	tbl := ot.gpos
	fmt_id, ok1 := ot_u16(tbl, sub)
	m1cov_rel, ok2 := ot_u16(tbl, sub + 2)
	m2cov_rel, ok3 := ot_u16(tbl, sub + 4)
	cls_cnt, ok4 := ot_u16(tbl, sub + 6)
	m1arr_rel, ok5 := ot_u16(tbl, sub + 8)
	m2arr_rel, ok6 := ot_u16(tbl, sub + 10)
	if !ok1 || !ok2 || !ok3 || !ok4 || !ok5 || !ok6 || fmt_id != 1 || cls_cnt == 0 { return false }
	m1_idx, ok_m1 := ot_coverage(tbl, sub + int(m1cov_rel), st.buf[pos].id)
	if !ok_m1 { return false }

	m2pos := pos - 1
	for m2pos >= 0 && ot_hard_skip(ot.gdef, props, st.buf[m2pos]) {
		m2pos -= 1
	}
	if m2pos < 0 { return false }
	m2_idx, ok_m2 := ot_coverage(tbl, sub + int(m2cov_rel), st.buf[m2pos].id)
	if !ok_m2 { return false }

	m1arr := sub + int(m1arr_rel)
	m1count, ok_m1c := ot_u16(tbl, m1arr)
	if !ok_m1c || m1_idx >= int(m1count) { return false }
	mcls, ok_cl := ot_u16(tbl, m1arr + 2 + m1_idx * 4)
	m1anc_rel, ok_m1a := ot_u16(tbl, m1arr + 2 + m1_idx * 4 + 2)
	if !ok_cl || !ok_m1a || mcls >= cls_cnt || m1anc_rel == 0 { return false }

	m2arr := sub + int(m2arr_rel)
	m2count, ok_m2c := ot_u16(tbl, m2arr)
	if !ok_m2c || m2_idx >= int(m2count) { return false }
	m2anc_rel, ok_m2a := ot_u16(tbl, m2arr + 2 + (m2_idx * int(cls_cnt) + int(mcls)) * 2)
	if !ok_m2a || m2anc_rel == 0 { return false }

	m1x, m1y, ok_1xy := ot_anchor(tbl, m1arr + int(m1anc_rel))
	m2x, m2y, ok_2xy := ot_anchor(tbl, m2arr + int(m2anc_rel))
	if !ok_1xy || !ok_2xy { return false }
	ot_gpos_attach_anchor(st, m2pos, pos, m2x, m2y, m1x, m1y)
	return true
}

ot_gpos_single :: proc(tbl: []u8, sub: int, st: ^Emoji_OT_State, pos: int) -> bool {
	fmt_id, ok1 := ot_u16(tbl, sub)
	cov_rel, ok2 := ot_u16(tbl, sub + 2)
	vf, ok3 := ot_u16(tbl, sub + 4)
	if !ok1 || !ok2 || !ok3 { return false }
	cov_idx, ok_cov := ot_coverage(tbl, sub + int(cov_rel), st.buf[pos].id)
	if !ok_cov { return false }
	if fmt_id == 1 {
		ot_apply_value_record(tbl, sub + 6, vf, &st.buf[pos])
		return true
	}
	if fmt_id == 2 {
		vcount, ok4 := ot_u16(tbl, sub + 6)
		if !ok4 || cov_idx >= int(vcount) { return false }
		vsize := ot_value_record_size(vf)
		ot_apply_value_record(tbl, sub + 8 + cov_idx * vsize, vf, &st.buf[pos])
		return true
	}
	return false
}

ot_gpos_pair :: proc(ot: ^Emoji_OT_Face, props: OT_Lookup_Props, sub: int, st: ^Emoji_OT_State, pos: int, limit: int) -> (bool, int) {
	tbl := ot.gpos
	fmt_id, ok1 := ot_u16(tbl, sub)
	cov_rel, ok2 := ot_u16(tbl, sub + 2)
	vf1, ok3 := ot_u16(tbl, sub + 4)
	vf2, ok4 := ot_u16(tbl, sub + 6)
	if !ok1 || !ok2 || !ok3 || !ok4 { return false, pos + 1 }
	cov_idx, ok_cov := ot_coverage(tbl, sub + int(cov_rel), st.buf[pos].id)
	if !ok_cov { return false, pos + 1 }
	// Find next non-skipped glyph.
	end_lim := min(limit, st.count)
	next := pos + 1
	for next < end_lim && ot_hard_skip(ot.gdef, props, st.buf[next]) {
		next += 1
	}
	if next >= end_lim { return false, pos + 1 }
	vs1 := ot_value_record_size(vf1)
	vs2 := ot_value_record_size(vf2)
	if fmt_id == 1 {
		ps_count, ok5 := ot_u16(tbl, sub + 8)
		if !ok5 || cov_idx >= int(ps_count) { return false, pos + 1 }
		ps_rel, ok6 := ot_u16(tbl, sub + 10 + cov_idx * 2)
		if !ok6 { return false, pos + 1 }
		ps_off := sub + int(ps_rel)
		pv_count, ok7 := ot_u16(tbl, ps_off)
		if !ok7 { return false, pos + 1 }
		rec_size := 2 + vs1 + vs2
		for i in 0 ..< int(pv_count) {
			if !ot_consume_op(st) { return false, pos + 1 }
			rec := ps_off + 2 + i * rec_size
			g2, ok_g := ot_u16(tbl, rec)
			if !ok_g { break }
			if g2 == st.buf[next].id {
				ot_apply_value_record(tbl, rec + 2, vf1, &st.buf[pos])
				ot_apply_value_record(tbl, rec + 2 + vs1, vf2, &st.buf[next])
				return true, vf2 != 0 ? next + 1 : next
			}
		}
		return false, pos + 1
	}
	if fmt_id == 2 {
		cd1_rel, ok5 := ot_u16(tbl, sub + 8)
		cd2_rel, ok6 := ot_u16(tbl, sub + 10)
		c1_cnt, ok7 := ot_u16(tbl, sub + 12)
		c2_cnt, ok8 := ot_u16(tbl, sub + 14)
		if !ok5 || !ok6 || !ok7 || !ok8 { return false, pos + 1 }
		c1 := ot_class_def(tbl, sub + int(cd1_rel), st.buf[pos].id)
		c2 := ot_class_def(tbl, sub + int(cd2_rel), st.buf[next].id)
		if c1 >= c1_cnt || c2 >= c2_cnt { return false, pos + 1 }
		rec_size := vs1 + vs2
		rec := sub + 16 + (int(c1) * int(c2_cnt) + int(c2)) * rec_size
		ot_apply_value_record(tbl, rec, vf1, &st.buf[pos])
		ot_apply_value_record(tbl, rec + vs1, vf2, &st.buf[next])
		return true, vf2 != 0 ? next + 1 : next
	}
	return false, pos + 1
}

ot_diag_dump_table :: proc(label: string, tbl: []u8, lookups: []u16, is_gpos: bool) {
	if len(tbl) < 10 { return }
	if lang_off, flist, stag, ok_ls := ot_select_lang_sys(tbl); ok_ls {
		req_feat, ok_rf := ot_u16(tbl, lang_off + 2)
		feat_idx_count, ok_fc := ot_u16(tbl, lang_off + 4)
		total_feats, ok_tf := ot_u16(tbl, flist)
		if ok_rf && ok_fc && ok_tf {
			fmt.printf("[emoji-diag] %s features (script=%c%c%c%c):", label,
				u8((stag >> 24) & 0xff), u8((stag >> 16) & 0xff),
				u8((stag >> 8) & 0xff), u8(stag & 0xff))
			print_feat :: proc(tbl: []u8, flist: int, total_feats: u16, fidx: u16, suffix: string) {
				if fidx >= total_feats { return }
				ftag, ok_ft := ot_u32(tbl, flist + 2 + int(fidx) * 6)
				frel, ok_fr := ot_u16(tbl, flist + 2 + int(fidx) * 6 + 4)
				if !ok_ft || !ok_fr { return }
				lcount, _ := ot_u16(tbl, flist + int(frel) + 2)
				fmt.printf(" %c%c%c%c%s(%d)",
					u8((ftag >> 24) & 0xff), u8((ftag >> 16) & 0xff),
					u8((ftag >> 8) & 0xff), u8(ftag & 0xff),
					suffix, lcount)
			}
			if req_feat != 0xffff {
				print_feat(tbl, flist, total_feats, req_feat, "!")
			}
			for i in 0 ..< int(feat_idx_count) {
				fidx, ok_fi := ot_u16(tbl, lang_off + 6 + i * 2)
				if !ok_fi || fidx >= total_feats { continue }
				ftag, ok_ft := ot_u32(tbl, flist + 2 + int(fidx) * 6)
				if !ok_ft { continue }
				print_feat(tbl, flist, total_feats, fidx, ot_feature_enabled(ftag, is_gpos) ? "*" : "")
			}
			fmt.println()
		}
	}
	ext_type: u16 = is_gpos ? 9 : 7
	type_counts: [10]int
	for li in lookups {
		loff, bt, _, sc, ok := ot_lookup_header(tbl, li)
		if !ok { continue }
		lt := bt
		if bt == ext_type && sc > 0 {
			if srel, ok_sr := ot_u16(tbl, loff + 6); ok_sr {
				if inner, _, ok_e := ot_unwrap_extension(tbl, bt, ext_type, loff + int(srel)); ok_e {
					lt = inner
				}
			}
		}
		if int(lt) < len(type_counts) { type_counts[lt] += 1 }
	}
	if !is_gpos {
		fmt.printf("[emoji-diag] enabled GSUB lookup types: T1=%d T2=%d T3=%d T4=%d T5=%d T6=%d T8=%d\n",
			type_counts[1], type_counts[2], type_counts[3], type_counts[4],
			type_counts[5], type_counts[6], type_counts[8])
	} else {
		fmt.printf("[emoji-diag] enabled GPOS lookup types: T1=%d T2=%d T3=%d T4=%d T5=%d T6=%d T7=%d T8=%d\n",
			type_counts[1], type_counts[2], type_counts[3], type_counts[4],
			type_counts[5], type_counts[6], type_counts[7], type_counts[8])
	}
}

// Diagnostic dump for investigating colour-emoji GSUB/GPOS shaping on CI runners
// (Noto Color Emoji on Linux, Segoe UI Emoji on Windows). Triggered on test
// failure or when DAGDA_EMOJI_DIAG=1.
emoji_ot_diag_dump :: proc(ot: ^Emoji_OT_Face, face: FT_Face, path: string, cluster: string) {
	fmt.printf("[emoji-diag] face=%q upem=%v gsub=%dB gdef=%dB gpos=%dB script=%c%c%c%c gsub_lookups=%d gpos_lookups=%d\n",
		path, ot.upem, len(ot.gsub), len(ot.gdef), len(ot.gpos),
		u8((ot.script_tag >> 24) & 0xff), u8((ot.script_tag >> 16) & 0xff),
		u8((ot.script_tag >> 8) & 0xff), u8(ot.script_tag & 0xff),
		len(ot.gsub_lookups), len(ot.gpos_lookups))
	ot_diag_dump_table("GSUB", ot.gsub, ot.gsub_lookups, false)
	ot_diag_dump_table("GPOS", ot.gpos, ot.gpos_lookups, true)
	fmt.print("[emoji-diag] input codepoints -> cmap GIDs:")
	for r in cluster {
		gid := FT_Get_Char_Index(face, c.ulong(r))
		fmt.printf(" U+%X->%d", u32(r), gid)
	}
	fmt.println()
	st, ok := emoji_ot_shape_cluster(ot, face, cluster)
	fmt.printf("[emoji-diag] ot_shape ok=%v substituted=%v ops_exhausted=%v count=%d:", ok, st.substituted, st.ops_exhausted, st.count)
	for i in 0 ..< st.count {
		g := st.buf[i]
		fmt.printf(" [gid=%d cl=%d gsub=%v off=(%d,%d) adv=%d]", g.id, g.cluster, g.from_gsub, g.x_offset, g.y_offset, g.x_advance)
	}
	fmt.println()
}
