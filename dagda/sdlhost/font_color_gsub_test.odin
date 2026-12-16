#+test
package sdlhost

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:testing"
import "core:time"

// Minimal in-memory COLRv0 + GSUB (+ optional GDEF/GPOS) TrueType builder for
// unit-testing OpenType colour emoji shaping mechanics locally without
// checking binary fonts into git (#362). The real-font proof comes from CI:
// Noto Color Emoji on Linux and Segoe UI Emoji on Windows (plus Apple Color
// Emoji on macOS).
//
// Glyph map:
//   0: .notdef
//   1: space (U+0020)
//   2: ZWJ (U+200D)
//   3: U+1F468 man
//   4: U+1F469 woman
//   5: U+1F467 girl
//   6: U+1F466 boy
//   7: U+1F44D thumbs up
//   8: U+1F3FD skin tone
//   9: U+1F600 grinning face
//  10: U+2764 heart
//  11: U+FE0F VS16
//  12: U+1F1EF RI J
//  13: U+1F1F5 RI P
//  14: combined family ligature (1 glyph, advance 1000)
//  15: thumbs up medium skin tone ligature
//  16: JP flag ligature
//  17: man.fam (advance 0, stacked layer)
//  18: woman.fam (advance 0, stacked layer)
//  19: girl.fam (advance 0, stacked layer)
//  20: boy.fam (advance 1000, stacked layer)
//  21: square contour glyph referenced by COLR layers

@(private = "file")
ttf_push_u16 :: proc(buf: ^[dynamic]u8, v: u16) {
	append(buf, u8(v >> 8), u8(v & 0xff))
}

@(private = "file")
ttf_push_i16 :: proc(buf: ^[dynamic]u8, v: i16) {
	ttf_push_u16(buf, u16(v))
}

@(private = "file")
ttf_push_u32 :: proc(buf: ^[dynamic]u8, v: u32) {
	append(buf, u8(v >> 24), u8((v >> 16) & 0xff), u8((v >> 8) & 0xff), u8(v & 0xff))
}

@(private = "file")
ttf_push_tag :: proc(buf: ^[dynamic]u8, tag: [4]u8) {
	append(buf, tag[0], tag[1], tag[2], tag[3])
}

@(private = "file")
ttf_cov_fmt1 :: proc(gids: []u16) -> []u8 {
	out := make([dynamic]u8)
	ttf_push_u16(&out, 1)
	ttf_push_u16(&out, u16(len(gids)))
	for g in gids { ttf_push_u16(&out, g) }
	return out[:]
}

@(private = "file")
ttf_classdef_fmt1 :: proc(start: u16, classes: []u16) -> []u8 {
	out := make([dynamic]u8)
	ttf_push_u16(&out, 1)
	ttf_push_u16(&out, start)
	ttf_push_u16(&out, u16(len(classes)))
	for c_ in classes { ttf_push_u16(&out, c_) }
	return out[:]
}

@(private = "file")
Lig_Entry :: struct {
	first: u16,
	rest:  []u16,
	lig:   u16,
}

// Assumes entries are grouped by ascending `first` (one entry per `first` suffices for tests).
@(private = "file")
ttf_lig_subtable :: proc(entries: []Lig_Entry) -> []u8 {
	firsts := make([dynamic]u16)
	defer delete(firsts)
	for e in entries { append(&firsts, e.first) }
	cov := ttf_cov_fmt1(firsts[:])
	defer delete(cov)

	hdr_len := 6 + 2 * len(entries)
	sets := make([dynamic]u8)
	defer delete(sets)
	set_offs := make([dynamic]u16)
	defer delete(set_offs)
	pos := hdr_len + len(cov)
	for e in entries {
		append(&set_offs, u16(pos))
		// LigatureSet with 1 Ligature at offset 4.
		ttf_push_u16(&sets, 1)
		ttf_push_u16(&sets, 4)
		ttf_push_u16(&sets, e.lig)
		ttf_push_u16(&sets, u16(1 + len(e.rest)))
		for c_ in e.rest { ttf_push_u16(&sets, c_) }
		pos += 4 + 4 + 2 * len(e.rest)
	}
	out := make([dynamic]u8)
	ttf_push_u16(&out, 1)
	ttf_push_u16(&out, u16(hdr_len))
	ttf_push_u16(&out, u16(len(entries)))
	for o in set_offs { ttf_push_u16(&out, o) }
	append(&out, ..cov)
	append(&out, ..sets[:])
	return out[:]
}

@(private = "file")
ttf_single_subst_fmt2 :: proc(from, to: []u16) -> []u8 {
	cov := ttf_cov_fmt1(from)
	defer delete(cov)
	out := make([dynamic]u8)
	ttf_push_u16(&out, 2)
	ttf_push_u16(&out, u16(6 + 2 * len(from)))
	ttf_push_u16(&out, u16(len(from)))
	for g in to { ttf_push_u16(&out, g) }
	append(&out, ..cov)
	return out[:]
}

@(private = "file")
Seq_Rec :: struct {
	seq_idx:    u16,
	lookup_idx: u16,
}

@(private = "file")
ttf_chain_ctx_fmt3 :: proc(back, input, look: [][]u16, recs: []Seq_Rec) -> []u8 {
	hdr_len := 2 + 2 + 2 * len(back) + 2 + 2 * len(input) + 2 + 2 * len(look) + 2 + 4 * len(recs)
	cov_blob := make([dynamic]u8)
	defer delete(cov_blob)
	pos := hdr_len
	add_covs :: proc(list: [][]u16, blob: ^[dynamic]u8, pos: ^int) -> []u16 {
		offs := make([dynamic]u16)
		for gids in list {
			append(&offs, u16(pos^))
			c_ := ttf_cov_fmt1(gids)
			append(blob, ..c_)
			pos^ += len(c_)
			delete(c_)
		}
		return offs[:]
	}
	bo := add_covs(back, &cov_blob, &pos); defer delete(bo)
	io := add_covs(input, &cov_blob, &pos); defer delete(io)
	lo := add_covs(look, &cov_blob, &pos); defer delete(lo)
	out := make([dynamic]u8)
	ttf_push_u16(&out, 3)
	ttf_push_u16(&out, u16(len(bo))); for o in bo { ttf_push_u16(&out, o) }
	ttf_push_u16(&out, u16(len(io))); for o in io { ttf_push_u16(&out, o) }
	ttf_push_u16(&out, u16(len(lo))); for o in lo { ttf_push_u16(&out, o) }
	ttf_push_u16(&out, u16(len(recs)))
	for r in recs { ttf_push_u16(&out, r.seq_idx); ttf_push_u16(&out, r.lookup_idx) }
	append(&out, ..cov_blob[:])
	return out[:]
}

@(private = "file")
ttf_chain_ctx_fmt1 :: proc(first: u16, rest: []u16, recs: []Seq_Rec) -> []u8 {
	f := [1]u16{first}
	cov := ttf_cov_fmt1(f[:])
	defer delete(cov)
	rule := make([dynamic]u8)
	defer delete(rule)
	ttf_push_u16(&rule, 0) // backtrack
	ttf_push_u16(&rule, u16(1 + len(rest)))
	for g in rest { ttf_push_u16(&rule, g) }
	ttf_push_u16(&rule, 0) // lookahead
	ttf_push_u16(&rule, u16(len(recs)))
	for r in recs { ttf_push_u16(&rule, r.seq_idx); ttf_push_u16(&rule, r.lookup_idx) }
	out := make([dynamic]u8)
	ttf_push_u16(&out, 1)
	ttf_push_u16(&out, 8) // cov offset
	ttf_push_u16(&out, 1) // ruleSetCount
	ttf_push_u16(&out, u16(8 + len(cov)))
	append(&out, ..cov)
	ttf_push_u16(&out, 1) // ruleCount
	ttf_push_u16(&out, 4) // ruleOffset
	append(&out, ..rule[:])
	return out[:]
}

@(private = "file")
ttf_chain_ctx_fmt2 :: proc(cov_gids: []u16, icdef: []u8, first_cls: u16, rest_cls: []u16, recs: []Seq_Rec) -> []u8 {
	cov := ttf_cov_fmt1(cov_gids)
	defer delete(cov)
	rule := make([dynamic]u8)
	defer delete(rule)
	ttf_push_u16(&rule, 0) // backtrack
	ttf_push_u16(&rule, u16(1 + len(rest_cls)))
	for c_ in rest_cls { ttf_push_u16(&rule, c_) }
	ttf_push_u16(&rule, 0) // lookahead
	ttf_push_u16(&rule, u16(len(recs)))
	for r in recs { ttf_push_u16(&rule, r.seq_idx); ttf_push_u16(&rule, r.lookup_idx) }

	cset_count := int(first_cls) + 1
	hdr := 12 + 2 * cset_count
	cov_off := hdr
	icdef_off := cov_off + len(cov)
	cset_off := icdef_off + len(icdef)
	out := make([dynamic]u8)
	ttf_push_u16(&out, 2)
	ttf_push_u16(&out, u16(cov_off))
	ttf_push_u16(&out, 0) // backtrackClassDef
	ttf_push_u16(&out, u16(icdef_off))
	ttf_push_u16(&out, 0) // lookaheadClassDef
	ttf_push_u16(&out, u16(cset_count))
	for i in 0 ..< cset_count {
		ttf_push_u16(&out, i == int(first_cls) ? u16(cset_off) : 0)
	}
	append(&out, ..cov)
	append(&out, ..icdef)
	ttf_push_u16(&out, 1) // ruleCount
	ttf_push_u16(&out, 4) // ruleOffset
	append(&out, ..rule[:])
	return out[:]
}

@(private = "file")
ttf_ext_subtable :: proc(inner_type: u16, inner: []u8) -> []u8 {
	out := make([dynamic]u8)
	ttf_push_u16(&out, 1)
	ttf_push_u16(&out, inner_type)
	ttf_push_u32(&out, 8)
	append(&out, ..inner)
	return out[:]
}

@(private = "file")
OT_Lookup_Spec :: struct {
	ltype: u16,
	flag:  u16,
	sub:   []u8,
}

@(private = "file")
ttf_make_gsub_or_gpos :: proc(script_tag, feat_tag: [4]u8, lookups: []OT_Lookup_Spec, feat_lookups: []u16, required_only := false) -> []u8 {
	slist := make([dynamic]u8); defer delete(slist)
	ttf_push_u16(&slist, 1)
	ttf_push_tag(&slist, script_tag)
	ttf_push_u16(&slist, 8) // script offset
	ttf_push_u16(&slist, 4) // defaultLangSysOffset
	ttf_push_u16(&slist, 0) // langSysCount
	ttf_push_u16(&slist, 0) // lookupOrder
	if required_only {
		ttf_push_u16(&slist, 0) // reqFeatureIndex = 0
		ttf_push_u16(&slist, 0) // featureIndexCount = 0
	} else {
		ttf_push_u16(&slist, 0xffff)
		ttf_push_u16(&slist, 1)
		ttf_push_u16(&slist, 0)
	}

	flist := make([dynamic]u8); defer delete(flist)
	ttf_push_u16(&flist, 1)
	ttf_push_tag(&flist, feat_tag)
	ttf_push_u16(&flist, 8)
	ttf_push_u16(&flist, 0) // featureParams
	ttf_push_u16(&flist, u16(len(feat_lookups)))
	for li in feat_lookups { ttf_push_u16(&flist, li) }

	ll_hdr := 2 + 2 * len(lookups)
	l_offs := make([dynamic]u16); defer delete(l_offs)
	l_blob := make([dynamic]u8); defer delete(l_blob)
	pos := ll_hdr
	for lk in lookups {
		append(&l_offs, u16(pos))
		ttf_push_u16(&l_blob, lk.ltype)
		ttf_push_u16(&l_blob, lk.flag)
		ttf_push_u16(&l_blob, 1) // subtableCount
		ttf_push_u16(&l_blob, 8) // subtableOffset
		append(&l_blob, ..lk.sub)
		pos += 8 + len(lk.sub)
	}
	llist := make([dynamic]u8); defer delete(llist)
	ttf_push_u16(&llist, u16(len(lookups)))
	for o in l_offs { ttf_push_u16(&llist, o) }
	append(&llist, ..l_blob[:])

	out := make([dynamic]u8)
	ttf_push_u32(&out, 0x00010000)
	s_off := 10
	f_off := s_off + len(slist)
	l_off := f_off + len(flist)
	ttf_push_u16(&out, u16(s_off))
	ttf_push_u16(&out, u16(f_off))
	ttf_push_u16(&out, u16(l_off))
	append(&out, ..slist[:])
	append(&out, ..flist[:])
	append(&out, ..llist[:])
	return out[:]
}

@(private = "package")
Adv_Override :: struct {
	gid: u16,
	adv: u16,
}

@(private = "package")
ttf_build_emoji_font :: proc(gsub: []u8, gdef: []u8 = nil, gpos: []u8 = nil, upem: u16 = 1000, adv_overrides: []Adv_Override = nil) -> []u8 {
	NUM_GLYPHS :: 22

	sq := make([dynamic]u8); defer delete(sq)
	ttf_push_i16(&sq, 1)
	ttf_push_i16(&sq, 50); ttf_push_i16(&sq, 50); ttf_push_i16(&sq, 950); ttf_push_i16(&sq, 950)
	ttf_push_u16(&sq, 3); ttf_push_u16(&sq, 0)
	append(&sq, 1, 1, 1, 1)
	ttf_push_i16(&sq, 50); ttf_push_i16(&sq, 0); ttf_push_i16(&sq, 900); ttf_push_i16(&sq, 0)
	ttf_push_i16(&sq, 50); ttf_push_i16(&sq, 900); ttf_push_i16(&sq, 0); ttf_push_i16(&sq, -900)
	for len(sq) % 4 != 0 { append(&sq, 0) }

	glyf := make([dynamic]u8); defer delete(glyf)
	loca := make([dynamic]u8); defer delete(loca)
	for gid in 0 ..< NUM_GLYPHS {
		ttf_push_u32(&loca, u32(len(glyf)))
		if gid != 1 && gid != 2 && gid != 11 { append(&glyf, ..sq[:]) }
	}
	ttf_push_u32(&loca, u32(len(glyf)))

	hmtx := make([dynamic]u8); defer delete(hmtx)
	max_adv := u16(1000)
	for gid in 0 ..< NUM_GLYPHS {
		adv := u16(1000)
		switch gid {
		case 1: adv = 500
		case 2, 11, 17, 18, 19: adv = 0
		}
		for ov in adv_overrides {
			if int(ov.gid) == gid { adv = ov.adv }
		}
		max_adv = max(max_adv, adv)
		ttf_push_u16(&hmtx, adv)
		ttf_push_i16(&hmtx, 0)
	}

	head := make([dynamic]u8); defer delete(head)
	ttf_push_u32(&head, 0x00010000); ttf_push_u32(&head, 0x00010000)
	ttf_push_u32(&head, 0); ttf_push_u32(&head, 0x5F0F3CF5)
	ttf_push_u16(&head, 0x000B); ttf_push_u16(&head, upem)
	for _ in 0 ..< 16 { append(&head, 0) }
	ttf_push_i16(&head, 0); ttf_push_i16(&head, 0); ttf_push_i16(&head, i16(upem)); ttf_push_i16(&head, i16(upem))
	ttf_push_u16(&head, 0); ttf_push_u16(&head, 8); ttf_push_i16(&head, 2); ttf_push_i16(&head, 1); ttf_push_i16(&head, 0)

	hhea := make([dynamic]u8); defer delete(hhea)
	ttf_push_u32(&hhea, 0x00010000); ttf_push_i16(&hhea, 850); ttf_push_i16(&hhea, -150); ttf_push_i16(&hhea, 0)
	ttf_push_u16(&hhea, max_adv); ttf_push_i16(&hhea, 0); ttf_push_i16(&hhea, 0); ttf_push_i16(&hhea, i16(max_adv))
	ttf_push_i16(&hhea, 1); ttf_push_i16(&hhea, 0); ttf_push_i16(&hhea, 0)
	for _ in 0 ..< 8 { append(&hhea, 0) }
	ttf_push_i16(&hhea, 0); ttf_push_u16(&hhea, NUM_GLYPHS)

	maxp := make([dynamic]u8); defer delete(maxp)
	ttf_push_u32(&maxp, 0x00010000); ttf_push_u16(&maxp, NUM_GLYPHS)
	ttf_push_u16(&maxp, 4); ttf_push_u16(&maxp, 1); ttf_push_u16(&maxp, 0); ttf_push_u16(&maxp, 0); ttf_push_u16(&maxp, 2)
	for _ in 0 ..< 8 { ttf_push_u16(&maxp, 0) }

	os2 := make([dynamic]u8); defer delete(os2)
	ttf_push_u16(&os2, 4); ttf_push_i16(&os2, 1000); ttf_push_u16(&os2, 400); ttf_push_u16(&os2, 5); ttf_push_u16(&os2, 0)
	ttf_push_i16(&os2, 650); ttf_push_i16(&os2, 600); ttf_push_i16(&os2, 0); ttf_push_i16(&os2, 75)
	ttf_push_i16(&os2, 650); ttf_push_i16(&os2, 600); ttf_push_i16(&os2, 0); ttf_push_i16(&os2, 350)
	ttf_push_i16(&os2, 50); ttf_push_i16(&os2, 300); ttf_push_i16(&os2, 0)
	for _ in 0 ..< 10 { append(&os2, 0) }
	for _ in 0 ..< 4 { ttf_push_u32(&os2, 0) }
	ttf_push_tag(&os2, {'T', 'E', 'S', 'T'})
	ttf_push_u16(&os2, 0x0040); ttf_push_u16(&os2, 0x0020); ttf_push_u16(&os2, 0xffff)
	ttf_push_i16(&os2, 850); ttf_push_i16(&os2, -150); ttf_push_i16(&os2, 0)
	ttf_push_u16(&os2, 850); ttf_push_u16(&os2, 150)
	ttf_push_u32(&os2, 1); ttf_push_u32(&os2, 0)
	ttf_push_i16(&os2, 500); ttf_push_i16(&os2, 700); ttf_push_u16(&os2, 0); ttf_push_u16(&os2, 0x20); ttf_push_u16(&os2, 1)

	post := make([dynamic]u8); defer delete(post)
	ttf_push_u32(&post, 0x00030000); ttf_push_u32(&post, 0); ttf_push_i16(&post, -100); ttf_push_i16(&post, 50)
	for _ in 0 ..< 5 { ttf_push_u32(&post, 0) }

	name := make([dynamic]u8); defer delete(name)
	str_bytes := [?]u8{0, 'T', 0, 'e', 0, 's', 0, 't', 0, 'E', 0, 'm', 0, 'o', 0, 'j', 0, 'i'}
	ttf_push_u16(&name, 0); ttf_push_u16(&name, 4); ttf_push_u16(&name, 6 + 4 * 12)
	for nid in ([?]u16{1, 2, 4, 6}) {
		ttf_push_u16(&name, 3); ttf_push_u16(&name, 1); ttf_push_u16(&name, 0x0409)
		ttf_push_u16(&name, nid); ttf_push_u16(&name, u16(len(str_bytes))); ttf_push_u16(&name, 0)
	}
	append(&name, ..str_bytes[:])

	Cmap_Pair :: struct { cp, gid: u32 }
	pairs := [?]Cmap_Pair{
		{0x0020, 1}, {0x200D, 2}, {0x2764, 10}, {0xFE0F, 11},
		{0x1F1EF, 12}, {0x1F1F5, 13}, {0x1F3FD, 8}, {0x1F44D, 7},
		{0x1F466, 6}, {0x1F467, 5}, {0x1F468, 3}, {0x1F469, 4}, {0x1F600, 9},
	}
	cmap := make([dynamic]u8); defer delete(cmap)
	ttf_push_u16(&cmap, 0); ttf_push_u16(&cmap, 1)
	ttf_push_u16(&cmap, 3); ttf_push_u16(&cmap, 10); ttf_push_u32(&cmap, 12)
	ttf_push_u16(&cmap, 12); ttf_push_u16(&cmap, 0)
	ttf_push_u32(&cmap, u32(16 + len(pairs) * 12)); ttf_push_u32(&cmap, 0); ttf_push_u32(&cmap, u32(len(pairs)))
	for p in pairs { ttf_push_u32(&cmap, p.cp); ttf_push_u32(&cmap, p.cp); ttf_push_u32(&cmap, p.gid) }

	colored := [?]u16{3, 4, 5, 6, 7, 8, 9, 10, 12, 13, 14, 15, 16, 17, 18, 19, 20}
	colr := make([dynamic]u8); defer delete(colr)
	ttf_push_u16(&colr, 0); ttf_push_u16(&colr, u16(len(colored)))
	ttf_push_u32(&colr, 14); ttf_push_u32(&colr, u32(14 + len(colored) * 6))
	ttf_push_u16(&colr, u16(len(colored)))
	for gid, i in colored { ttf_push_u16(&colr, gid); ttf_push_u16(&colr, u16(i)); ttf_push_u16(&colr, 1) }
	for _, i in colored { ttf_push_u16(&colr, 21); ttf_push_u16(&colr, u16(i % 4)) }

	cpal := make([dynamic]u8); defer delete(cpal)
	ttf_push_u16(&cpal, 0); ttf_push_u16(&cpal, 4); ttf_push_u16(&cpal, 1); ttf_push_u16(&cpal, 4)
	ttf_push_u32(&cpal, 14); ttf_push_u16(&cpal, 0)
	append(&cpal, 40, 200, 250, 255,  220, 100, 40, 255,  80, 220, 80, 255,  60, 60, 240, 255)

	Tbl :: struct { tag: [4]u8, data: []u8 }
	tbls := make([dynamic]Tbl); defer delete(tbls)
	append(&tbls,
		Tbl{{'C','O','L','R'}, colr[:]},
		Tbl{{'C','P','A','L'}, cpal[:]},
		Tbl{{'O','S','/','2'}, os2[:]},
		Tbl{{'c','m','a','p'}, cmap[:]},
		Tbl{{'g','l','y','f'}, glyf[:]},
		Tbl{{'h','e','a','d'}, head[:]},
		Tbl{{'h','h','e','a'}, hhea[:]},
		Tbl{{'h','m','t','x'}, hmtx[:]},
		Tbl{{'l','o','c','a'}, loca[:]},
		Tbl{{'m','a','x','p'}, maxp[:]},
		Tbl{{'n','a','m','e'}, name[:]},
		Tbl{{'p','o','s','t'}, post[:]},
	)
	if len(gsub) > 0 { append(&tbls, Tbl{{'G','S','U','B'}, gsub}) }
	if len(gdef) > 0 { append(&tbls, Tbl{{'G','D','E','F'}, gdef}) }
	if len(gpos) > 0 { append(&tbls, Tbl{{'G','P','O','S'}, gpos}) }
	slice.sort_by(tbls[:], proc(a, b: Tbl) -> bool {
		return emoji_ot_tag(a.tag[0], a.tag[1], a.tag[2], a.tag[3]) < emoji_ot_tag(b.tag[0], b.tag[1], b.tag[2], b.tag[3])
	})

	nt := len(tbls)
	sr, es := 1, 0
	for sr * 2 <= nt { sr *= 2; es += 1 }
	sr *= 16
	out := make([dynamic]u8)
	ttf_push_u32(&out, 0x00010000)
	ttf_push_u16(&out, u16(nt)); ttf_push_u16(&out, u16(sr)); ttf_push_u16(&out, u16(es)); ttf_push_u16(&out, u16(nt * 16 - sr))
	offset := u32(12 + nt * 16)
	body := make([dynamic]u8); defer delete(body)
	for tb in tbls {
		pad := (4 - len(tb.data) % 4) % 4
		ttf_push_tag(&out, tb.tag)
		ttf_push_u32(&out, 0) // checksum
		ttf_push_u32(&out, offset)
		ttf_push_u32(&out, u32(len(tb.data)))
		append(&body, ..tb.data)
		for _ in 0 ..< pad { append(&body, 0) }
		offset += u32(len(tb.data) + pad)
	}
	append(&out, ..body[:])
	return out[:]
}

@(private = "package")
with_synthetic_emoji_font :: proc(t: ^testing.T, name: string, bytes: []u8, check: proc(t: ^testing.T, font: ^Font)) {
	dir, derr := os.make_directory_temp("", "dagda-emoji-gsub-*", context.allocator)
	if !testing.expect(t, derr == nil) { return }
	defer { _ = os.remove_all(dir); delete(dir) }
	path, perr := filepath.join({dir, name}, context.allocator)
	if !testing.expect(t, perr == nil) { return }
	defer delete(path)
	if !testing.expect(t, os.write_entire_file(path, bytes) == nil) { return }
	font: Font
	fallbacks := [?]string{path}
	if !testing.expect(t, font_init_with_paths(&font, #directory + "/../../tests/fonts/dejavu/DejaVuSans.ttf", fallbacks[:])) { return }
	defer font_destroy(&font)
	check(t, &font)
}

// LookupType 6 (ChainContextSubst format 1, 2, 3) explicitly matching U+200D
// (ZWJ) and invoking a LookupType 4 ligature. kb_text_shape skips U+200D in
// LookupType 5/6 and leaves four separate glyphs; our GSUB shaper collapses
// 👨‍👩‍👧‍👦 to the single combined colour glyph (gid 14) at every size (#362).
@(test)
test_color_emoji_gsub_chain_context_zwj_formats :: proc(t: ^testing.T) {
	fam_rest := [?]u16{2, 4, 2, 5, 2, 6}
	thumb_rest := [?]u16{8}
	lig_sub := ttf_lig_subtable({
		{first = 3, rest = fam_rest[:], lig = 14},
		{first = 7, rest = thumb_rest[:], lig = 15},
	})
	defer delete(lig_sub)
	recs := [?]Seq_Rec{{seq_idx = 0, lookup_idx = 1}}

	// Format 3 (coverage-based)
	{
		c3 := [?]u16{3}; c2 := [?]u16{2}; c4 := [?]u16{4}; c5 := [?]u16{5}; c6 := [?]u16{6}
		inp := [?][]u16{c3[:], c2[:], c4[:], c2[:], c5[:], c2[:], c6[:]}
		ctx3 := ttf_chain_ctx_fmt3(nil, inp[:], nil, recs[:]); defer delete(ctx3)
		ext_ctx := ttf_ext_subtable(6, ctx3); defer delete(ext_ctx)
		ext_lig := ttf_ext_subtable(4, lig_sub); defer delete(ext_lig)
		gsub := ttf_make_gsub_or_gpos({'D','F','L','T'}, {'c','c','m','p'}, {
			{ltype = 7, flag = 0, sub = ext_ctx},
			{ltype = 7, flag = 0, sub = ext_lig},
		}, {0})
		defer delete(gsub)
		ttf := ttf_build_emoji_font(gsub); defer delete(ttf)
		with_synthetic_emoji_font(t, "ctx6_fmt3.ttf", ttf, proc(t: ^testing.T, font: ^Font) {
			for size in ([?]f32{16, 24, 32, 48, 64}) {
				line := shape_line(font, "👨‍👩‍👧‍👦", size, {})
				if !testing.expect(t, line != nil) { return }
				testing.expect_value(t, len(line.clusters), 1)
				if testing.expectf(t, len(line.glyphs) == 1, "fmt3 at %vpx: %d glyphs", size, len(line.glyphs)) {
					testing.expect_value(t, line.glyphs[0].id, u16(14))
					g := shaped_glyph_get(font, font.shaper, line.glyphs[0].face, line.glyphs[0].id, line.px)
					testing.expect(t, len(g.rgba) > 0 && g.advance_x > 0)
				}
			}
		})
	}

	// Format 1 (glyph-ID-based)
	{
		ctx1 := ttf_chain_ctx_fmt1(3, fam_rest[:], recs[:]); defer delete(ctx1)
		gsub := ttf_make_gsub_or_gpos({'D','F','L','T'}, {'c','c','m','p'}, {
			{ltype = 6, flag = 0, sub = ctx1},
			{ltype = 4, flag = 0, sub = lig_sub},
		}, {0})
		defer delete(gsub)
		ttf := ttf_build_emoji_font(gsub); defer delete(ttf)
		with_synthetic_emoji_font(t, "ctx6_fmt1.ttf", ttf, proc(t: ^testing.T, font: ^Font) {
			line := shape_line(font, "👨‍👩‍👧‍👦", 24, {})
			if !testing.expect(t, line != nil) { return }
			testing.expect_value(t, len(line.clusters), 1)
			if testing.expect_value(t, len(line.glyphs), 1) {
				testing.expect_value(t, line.glyphs[0].id, u16(14))
			}
		})
	}

	// Format 2 (class-based, matching ZWJ class explicitly)
	{
		// Classes for gids 2..6: gid2->1(ZWJ), gid3->2, gid4->3, gid5->4, gid6->5
		icdef := ttf_classdef_fmt1(2, {1, 2, 3, 4, 5}); defer delete(icdef)
		cov := [?]u16{3}
		rest_cls := [?]u16{1, 3, 1, 4, 1, 5}
		ctx2 := ttf_chain_ctx_fmt2(cov[:], icdef, 2, rest_cls[:], recs[:]); defer delete(ctx2)
		gsub := ttf_make_gsub_or_gpos({'l','a','t','n'}, {'r','l','i','g'}, {
			{ltype = 6, flag = 0, sub = ctx2},
			{ltype = 4, flag = 0, sub = lig_sub},
		}, {0})
		defer delete(gsub)
		ttf := ttf_build_emoji_font(gsub); defer delete(ttf)
		with_synthetic_emoji_font(t, "ctx6_fmt2.ttf", ttf, proc(t: ^testing.T, font: ^Font) {
			line := shape_line(font, "👨‍👩‍👧‍👦", 24, {})
			if !testing.expect(t, line != nil) { return }
			testing.expect_value(t, len(line.clusters), 1)
			if testing.expect_value(t, len(line.glyphs), 1) {
				testing.expect_value(t, line.glyphs[0].id, u16(14))
			}
		})
	}
}

// LangSys.RequiredFeatureIndex (with FeatureIndexCount == 0) is honoured.
@(test)
test_color_emoji_gsub_required_feature :: proc(t: ^testing.T) {
	fam_rest := [?]u16{2, 4, 2, 5, 2, 6}
	lig_sub := ttf_lig_subtable({{first = 3, rest = fam_rest[:], lig = 14}})
	defer delete(lig_sub)
	gsub := ttf_make_gsub_or_gpos({'D','F','L','T'}, {'c','c','m','p'}, {
		{ltype = 4, flag = 0, sub = lig_sub},
	}, {0}, required_only = true)
	defer delete(gsub)
	ttf := ttf_build_emoji_font(gsub); defer delete(ttf)
	with_synthetic_emoji_font(t, "req_feat.ttf", ttf, proc(t: ^testing.T, font: ^Font) {
		line := shape_line(font, "👨‍👩‍👧‍👦", 24, {})
		if !testing.expect(t, line != nil) { return }
		testing.expect_value(t, len(line.clusters), 1)
		if testing.expect_value(t, len(line.glyphs), 1) {
			testing.expect_value(t, line.glyphs[0].id, u16(14))
		}
	})
}

// Multi-glyph stacked family composition (a modular pattern where
// ChainContextSubst substitutes each person into a layered family glyph with
// partial/zero advances plus GPOS positioning) keeps all four shaped glyphs in
// ONE grapheme cluster with ~1em total width instead of falling back to four
// standalone full-width people.
@(test)
test_color_emoji_gsub_stacked_layers_and_gpos :: proc(t: ^testing.T) {
	zwj := [?]u16{2}
	lig_m := ttf_lig_subtable({{first = 3, rest = zwj[:], lig = 17}}); defer delete(lig_m)
	lig_w := ttf_lig_subtable({{first = 4, rest = zwj[:], lig = 18}}); defer delete(lig_w)
	lig_g := ttf_lig_subtable({{first = 5, rest = zwj[:], lig = 19}}); defer delete(lig_g)
	sing_b := ttf_single_subst_fmt2({6}, {20}); defer delete(sing_b)
	c3 := [?]u16{3}; c2 := [?]u16{2}; c4 := [?]u16{4}; c5 := [?]u16{5}; c6 := [?]u16{6}
	inp := [?][]u16{c3[:], c2[:], c4[:], c2[:], c5[:], c2[:], c6[:]}
	recs := [?]Seq_Rec{{0, 1}, {1, 2}, {2, 3}, {3, 4}}
	ctx := ttf_chain_ctx_fmt3(nil, inp[:], nil, recs[:]); defer delete(ctx)
	gsub := ttf_make_gsub_or_gpos({'D','F','L','T'}, {'c','c','m','p'}, {
		{ltype = 6, flag = 0, sub = ctx},
		{ltype = 4, flag = 0, sub = lig_m},
		{ltype = 4, flag = 0, sub = lig_w},
		{ltype = 4, flag = 0, sub = lig_g},
		{ltype = 1, flag = 0, sub = sing_b},
	}, {0})
	defer delete(gsub)

	// GPOS SinglePos format 1: shift gid 18 by x_offset=+100, y_offset=+50.
	cov18 := ttf_cov_fmt1({18}); defer delete(cov18)
	spos := make([dynamic]u8); defer delete(spos)
	ttf_push_u16(&spos, 1)      // format 1
	ttf_push_u16(&spos, 10)     // coverage offset
	ttf_push_u16(&spos, 0x0003) // XPlacement | YPlacement
	ttf_push_i16(&spos, 100)
	ttf_push_i16(&spos, 50)
	append(&spos, ..cov18)
	gpos := ttf_make_gsub_or_gpos({'D','F','L','T'}, {'d','i','s','t'}, {
		{ltype = 1, flag = 0, sub = spos[:]},
	}, {0})
	defer delete(gpos)

	ttf := ttf_build_emoji_font(gsub, nil, gpos); defer delete(ttf)
	with_synthetic_emoji_font(t, "stacked_gpos.ttf", ttf, proc(t: ^testing.T, font: ^Font) {
		single := shape_line(font, "😀", 24, {})
		if !testing.expect(t, single != nil) { return }
		line := shape_line(font, "A👨‍👩‍👧‍👦B", 24, {})
		if !testing.expect(t, line != nil) { return }
		testing.expect_value(t, len(line.clusters), 3)
		// Total glyphs: 'A' + 4 stacked family layers + 'B' = 6.
		if !testing.expect_value(t, len(line.glyphs), 6) { return }
		testing.expect_value(t, line.glyphs[1].id, u16(17))
		testing.expect_value(t, line.glyphs[2].id, u16(18))
		testing.expect_value(t, line.glyphs[3].id, u16(19))
		testing.expect_value(t, line.glyphs[4].id, u16(20))
		// All four layers share cluster 1 and span only ~1 single emoji width.
		for k in 1 ..= 4 { testing.expect_value(t, line.glyphs[k].cluster, i32(1)) }
		fam_w := line.clusters[1].x1 - line.clusters[1].x0
		testing.expectf(t, fam_w > 0 && fam_w <= single.width + 1, "expected ~1em stacked width, got %v vs single %v", fam_w, single.width)
		// GPOS shifted gid 18 by +100/1000 * 24 = +2.4px in x, +50/1000 * 24 = +1.2px in y.
		dx := line.glyphs[2].x - line.glyphs[1].x
		testing.expectf(t, dx > 2.0 && dx < 2.8, "expected GPOS dx ~2.4, got %v", dx)
		testing.expectf(t, line.glyphs[2].y > 1.0 && line.glyphs[2].y < 1.4, "expected GPOS y ~1.2, got %v", line.glyphs[2].y)
	})
}

// GDEF IgnoreMarks respects hard skip (matching HarfBuzz), while a truncated
// or malformed GSUB table degrades cleanly without crashing.
@(test)
test_color_emoji_gsub_gdef_and_malformed :: proc(t: ^testing.T) {
	fam_rest := [?]u16{2, 4, 2, 5, 2, 6}
	lig_sub := ttf_lig_subtable({{first = 3, rest = fam_rest[:], lig = 14}})
	defer delete(lig_sub)
	// GDEF marks gid 2 (ZWJ) as Mark (class 3); LookupFlag 0x0008 = IgnoreMarks.
	gdef := make([dynamic]u8); defer delete(gdef)
	ttf_push_u16(&gdef, 1); ttf_push_u16(&gdef, 0); ttf_push_u16(&gdef, 12)
	ttf_push_u16(&gdef, 0); ttf_push_u16(&gdef, 0); ttf_push_u16(&gdef, 0)
	ttf_push_u16(&gdef, 1); ttf_push_u16(&gdef, 2); ttf_push_u16(&gdef, 1); ttf_push_u16(&gdef, 3)

	gsub := ttf_make_gsub_or_gpos({'D','F','L','T'}, {'c','c','m','p'}, {
		{ltype = 4, flag = 0x0008, sub = lig_sub},
	}, {0})
	defer delete(gsub)
	ttf := ttf_build_emoji_font(gsub, gdef[:]); defer delete(ttf)
	with_synthetic_emoji_font(t, "gdef_ignmarks.ttf", ttf, proc(t: ^testing.T, font: ^Font) {
		line := shape_line(font, "👨‍👩‍👧‍👦", 24, {})
		if !testing.expect(t, line != nil) { return }
		testing.expect_value(t, len(line.clusters), 1)
		// Hard-skipped ZWJ prevented the ligature; fallback keeps the 4 colour people.
		testing.expect_value(t, len(line.glyphs), 4)
	})

	// Truncated GSUB table must not crash and must still render fallback glyphs.
	bad_gsub := [?]u8{0x00, 0x01, 0x00, 0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff}
	ttf_bad := ttf_build_emoji_font(bad_gsub[:]); defer delete(ttf_bad)
	with_synthetic_emoji_font(t, "bad_gsub.ttf", ttf_bad, proc(t: ^testing.T, font: ^Font) {
		line := shape_line(font, "👨‍👩‍👧‍👦", 24, {})
		if !testing.expect(t, line != nil) { return }
		testing.expect_value(t, len(line.clusters), 1)
		testing.expect_value(t, len(line.glyphs), 4)
	})
}

// Sanity check that our diagnostic dump proc runs cleanly on a synthetic face.
@(test)
test_color_emoji_gsub_diag_smoke :: proc(t: ^testing.T) {
	fam_rest := [?]u16{2, 4, 2, 5, 2, 6}
	lig_sub := ttf_lig_subtable({{first = 3, rest = fam_rest[:], lig = 14}})
	defer delete(lig_sub)
	gsub := ttf_make_gsub_or_gpos({'D','F','L','T'}, {'c','c','m','p'}, {
		{ltype = 4, flag = 0, sub = lig_sub},
	}, {0})
	defer delete(gsub)
	ttf := ttf_build_emoji_font(gsub); defer delete(ttf)
	with_synthetic_emoji_font(t, "diag.ttf", ttf, proc(t: ^testing.T, font: ^Font) {
		line := shape_line(font, "👨‍👩‍👧‍👦", 24, {})
		if !testing.expect(t, line != nil && len(line.glyphs) == 1) { return }
		testing.expect(t, font.shaper != nil && font.shaper.emoji.ot.loaded)
		fb := font.fallbacks[0]
		emoji_ot_diag_dump(&font.shaper.emoji.ot, fb.face, fb.path, "👨‍👩‍👧‍👦")
		_ = fmt.tprintf("ok %d", line.glyphs[0].id)
	})
}

// LookupType 6 rule that omits ZWJ (testing SKIP_MAYBE soft skip), and a
// multi-glyph stacked emoji inside an RTL Arabic line preserving back-to-front
// draw order across bidi reordering.
@(test)
test_color_emoji_gsub_soft_skip_and_rtl_stack :: proc(t: ^testing.T) {
	// 1. ChainContextSubst format 3 without ZWJ in input coverages -> invokes ligature
	fam_rest := [?]u16{2, 4, 2, 5, 2, 6}
	lig_sub := ttf_lig_subtable({{first = 3, rest = fam_rest[:], lig = 14}})
	defer delete(lig_sub)
	c3 := [?]u16{3}; c4 := [?]u16{4}; c5 := [?]u16{5}; c6 := [?]u16{6}
	inp_no_zwj := [?][]u16{c3[:], c4[:], c5[:], c6[:]}
	recs := [?]Seq_Rec{{seq_idx = 0, lookup_idx = 1}}
	ctx_no_zwj := ttf_chain_ctx_fmt3(nil, inp_no_zwj[:], nil, recs[:]); defer delete(ctx_no_zwj)
	gsub1 := ttf_make_gsub_or_gpos({'D','F','L','T'}, {'c','c','m','p'}, {
		{ltype = 6, flag = 0, sub = ctx_no_zwj},
		{ltype = 4, flag = 0, sub = lig_sub},
	}, {0})
	defer delete(gsub1)
	ttf1 := ttf_build_emoji_font(gsub1); defer delete(ttf1)
	with_synthetic_emoji_font(t, "no_zwj_ctx.ttf", ttf1, proc(t: ^testing.T, font: ^Font) {
		line := shape_line(font, "👨‍👩‍👧‍👦", 24, {})
		if !testing.expect(t, line != nil) { return }
		if testing.expect_value(t, len(line.glyphs), 1) {
			testing.expect_value(t, line.glyphs[0].id, u16(14))
		}
	})

	// 2. Stacked 4-layer emoji inside an RTL paragraph keeps order [17, 18, 19, 20].
	zwj := [?]u16{2}
	lig_m := ttf_lig_subtable({{first = 3, rest = zwj[:], lig = 17}}); defer delete(lig_m)
	lig_w := ttf_lig_subtable({{first = 4, rest = zwj[:], lig = 18}}); defer delete(lig_w)
	lig_g := ttf_lig_subtable({{first = 5, rest = zwj[:], lig = 19}}); defer delete(lig_g)
	sing_b := ttf_single_subst_fmt2({6}, {20}); defer delete(sing_b)
	c2 := [?]u16{2}
	inp_zwj := [?][]u16{c3[:], c2[:], c4[:], c2[:], c5[:], c2[:], c6[:]}
	srecs := [?]Seq_Rec{{0, 1}, {1, 2}, {2, 3}, {3, 4}}
	ctx_s := ttf_chain_ctx_fmt3(nil, inp_zwj[:], nil, srecs[:]); defer delete(ctx_s)
	gsub2 := ttf_make_gsub_or_gpos({'D','F','L','T'}, {'c','c','m','p'}, {
		{ltype = 6, flag = 0, sub = ctx_s},
		{ltype = 4, flag = 0, sub = lig_m},
		{ltype = 4, flag = 0, sub = lig_w},
		{ltype = 4, flag = 0, sub = lig_g},
		{ltype = 1, flag = 0, sub = sing_b},
	}, {0})
	defer delete(gsub2)
	ttf2 := ttf_build_emoji_font(gsub2); defer delete(ttf2)
	with_synthetic_emoji_font(t, "rtl_stack.ttf", ttf2, proc(t: ^testing.T, font: ^Font) {
		line := shape_line(font, "א 👨‍👩‍👧‍👦 ב", 24, {})
		if !testing.expect(t, line != nil) { return }
		testing.expect(t, line.rtl)
		ids: [4]u16
		found := 0
		for sg in line.glyphs {
			if sg.face == &font.shaper.emoji.face && found < 4 {
				ids[found] = sg.id
				found += 1
			}
		}
		if testing.expect_value(t, found, 4) {
			testing.expect_value(t, ids, [4]u16{17, 18, 19, 20})
		}
	})
}

// A malformed self-referencing ChainContextSubst lookup whose sequence records
// all point back at itself must hit the operation budget quickly (well under
// a second) and fall back cleanly to the unshaped components (#362).
@(test)
test_color_emoji_gsub_self_referencing_budget :: proc(t: ^testing.T) {
	c3 := [?]u16{3}
	inp := [?][]u16{c3[:]}
	// 8 records all pointing back at lookup 0 would do 8^depth work without
	// an operation budget.
	recs := [?]Seq_Rec{{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}}
	ctx := ttf_chain_ctx_fmt3(nil, inp[:], nil, recs[:]); defer delete(ctx)
	gsub := ttf_make_gsub_or_gpos({'D','F','L','T'}, {'c','c','m','p'}, {
		{ltype = 6, flag = 0, sub = ctx},
	}, {0})
	defer delete(gsub)
	ttf := ttf_build_emoji_font(gsub); defer delete(ttf)
	with_synthetic_emoji_font(t, "self_ref_budget.ttf", ttf, proc(t: ^testing.T, font: ^Font) {
		start := time.tick_now()
		line := shape_line(font, "👨‍👩‍👧‍👦", 24, {})
		elapsed := time.tick_since(start)
		testing.expectf(t, elapsed < 500 * time.Millisecond, "self-referencing GSUB took %v", elapsed)
		if !testing.expect(t, line != nil) { return }
		testing.expect_value(t, len(line.clusters), 1)
		// Exhausting the budget falls back to the 4 unshaped people [3, 4, 5, 6].
		if testing.expect_value(t, len(line.glyphs), 4) {
			testing.expect_value(t, line.glyphs[0].id, u16(3))
			testing.expect_value(t, line.glyphs[1].id, u16(4))
			testing.expect_value(t, line.glyphs[2].id, u16(5))
			testing.expect_value(t, line.glyphs[3].id, u16(6))
		}
		// Directly confirm ops_exhausted is set on Emoji_OT_State.
		if testing.expect(t, font.shaper != nil && font.shaper.emoji.ot.loaded) {
			st, ok := emoji_ot_shape_cluster(&font.shaper.emoji.ot, font.fallbacks[0].face, "👨‍👩‍👧‍👦")
			testing.expect(t, !ok)
			testing.expect(t, st.ops_exhausted)
		}
	})
}

// Sequence indices in Context / ChainContext must target the exact matched
// glyph positions recorded during matching (shifted by nested deltas), even
// when an unmatched soft-skippable VS16 remains in the buffer between matched
// ZWJ glyphs (#362).
@(test)
test_color_emoji_gsub_seq_index_with_vs16 :: proc(t: ^testing.T) {
	// Buffer for man + ZWJ + heart + VS16 + ZWJ + woman:
	//   [0: man(3), 1: ZWJ(2), 2: heart(10), 3: VS16(11), 4: ZWJ(2), 5: woman(4)]
	// Rule matches [man(3), ZWJ(2), heart(10), ZWJ(2), woman(4)] (5 glyphs),
	// skipping VS16 at index 3.
	couple := "\U0001F468\u200D\u2764\uFE0F\u200D\U0001F469"
	c3 := [?]u16{3}; c2 := [?]u16{2}; c10 := [?]u16{10}; c4 := [?]u16{4}
	inp := [?][]u16{c3[:], c2[:], c10[:], c2[:], c4[:]}

	// Case 1: direct record at seq_idx = 4 must hit woman(4) at buf[5], not
	// ZWJ(2) at buf[4].
	{
		sing_w := ttf_single_subst_fmt2({4}, {19}); defer delete(sing_w)
		recs := [?]Seq_Rec{{seq_idx = 4, lookup_idx = 1}}
		ctx := ttf_chain_ctx_fmt3(nil, inp[:], nil, recs[:]); defer delete(ctx)
		gsub := ttf_make_gsub_or_gpos({'D','F','L','T'}, {'c','c','m','p'}, {
			{ltype = 6, flag = 0, sub = ctx},
			{ltype = 1, flag = 0, sub = sing_w},
		}, {0})
		defer delete(gsub)
		ttf := ttf_build_emoji_font(gsub); defer delete(ttf)
		with_synthetic_emoji_font(t, "vs16_seq4.ttf", ttf, proc(t: ^testing.T, font: ^Font) {
			line := shape_line(font, "\U0001F468\u200D\u2764\uFE0F\u200D\U0001F469", 24, {})
			if !testing.expect(t, line != nil) { return }
			testing.expect_value(t, len(line.clusters), 1)
			if testing.expect_value(t, len(line.glyphs), 3) {
				testing.expect_value(t, line.glyphs[0].id, u16(3))
				testing.expect_value(t, line.glyphs[1].id, u16(10))
				testing.expect_value(t, line.glyphs[2].id, u16(19))
			}
		})
	}

	// Case 2: chained ligatures + seq_idx = 2 after nested delta shifts.
	//   rec 0: seq_idx=0 lig(man+ZWJ -> 17), delta=-1
	//   rec 1: seq_idx=1 lig(heart+ZWJ -> 18, skipping VS16), delta=-1
	//   rec 2: seq_idx=2 single(woman -> 19), delta=0 -> must hit woman, not VS16!
	{
		zwj := [?]u16{2}
		lig_m := ttf_lig_subtable({{first = 3, rest = zwj[:], lig = 17}}); defer delete(lig_m)
		lig_h := ttf_lig_subtable({{first = 10, rest = zwj[:], lig = 18}}); defer delete(lig_h)
		sing_w := ttf_single_subst_fmt2({4}, {19}); defer delete(sing_w)
		recs := [?]Seq_Rec{{0, 1}, {1, 2}, {2, 3}}
		ctx := ttf_chain_ctx_fmt3(nil, inp[:], nil, recs[:]); defer delete(ctx)
		gsub := ttf_make_gsub_or_gpos({'D','F','L','T'}, {'c','c','m','p'}, {
			{ltype = 6, flag = 0, sub = ctx},
			{ltype = 4, flag = 0, sub = lig_m},
			{ltype = 4, flag = 0, sub = lig_h},
			{ltype = 1, flag = 0, sub = sing_w},
		}, {0})
		defer delete(gsub)
		ttf := ttf_build_emoji_font(gsub); defer delete(ttf)
		with_synthetic_emoji_font(t, "vs16_seq2_chained.ttf", ttf, proc(t: ^testing.T, font: ^Font) {
			line := shape_line(font, "\U0001F468\u200D\u2764\uFE0F\u200D\U0001F469", 24, {})
			if !testing.expect(t, line != nil) { return }
			testing.expect_value(t, len(line.clusters), 1)
			if testing.expect_value(t, len(line.glyphs), 3) {
				testing.expect_value(t, line.glyphs[0].id, u16(17))
				testing.expect_value(t, line.glyphs[1].id, u16(18))
				testing.expect_value(t, line.glyphs[2].id, u16(19))
			}
		})
	}
	_ = couple
}

@(private = "file")
ttf_multiple_subst_fmt1 :: proc(from: []u16, seqs: [][]u16) -> []u8 {
	cov := ttf_cov_fmt1(from); defer delete(cov)
	hdr_len := 6 + 2 * len(from)
	cov_off := hdr_len
	pos := cov_off + len(cov)
	seq_offs := make([dynamic]u16); defer delete(seq_offs)
	seq_blob := make([dynamic]u8); defer delete(seq_blob)
	for seq in seqs {
		append(&seq_offs, u16(pos))
		ttf_push_u16(&seq_blob, u16(len(seq)))
		for g in seq { ttf_push_u16(&seq_blob, g) }
		pos += 2 + 2 * len(seq)
	}
	out := make([dynamic]u8)
	ttf_push_u16(&out, 1) // format 1
	ttf_push_u16(&out, u16(cov_off))
	ttf_push_u16(&out, u16(len(seqs)))
	for o in seq_offs { ttf_push_u16(&out, o) }
	append(&out, ..cov)
	append(&out, ..seq_blob[:])
	return out[:]
}

// MultipleSubst must validate all replacement glyph IDs before shifting the
// buffer (leaving the buffer uncorrupted on a truncated table), and a
// 0-glyph deletion must not skip the glyph that moves into `pos` (#362).
@(test)
test_color_emoji_gsub_multiple_malformed_and_delete :: proc(t: ^testing.T) {
	// 1. Truncated MultipleSubst claiming 3 replacement glyphs with only 1 present.
	{
		cov := ttf_cov_fmt1({3}); defer delete(cov)
		sub := make([dynamic]u8); defer delete(sub)
		ttf_push_u16(&sub, 1)  // format 1
		ttf_push_u16(&sub, 8)  // coverage offset
		ttf_push_u16(&sub, 1)  // sequenceCount
		ttf_push_u16(&sub, u16(8 + len(cov))) // sequence[0] offset
		append(&sub, ..cov)
		ttf_push_u16(&sub, 3)  // claims glyphCount = 3
		ttf_push_u16(&sub, 17) // only 1 glyph ID present -> truncated!

		st := Emoji_OT_State{count = 3, ops_left = 100}
		st.buf[0] = {id = 3, cp = 0x1F468}
		st.buf[1] = {id = 4, cp = 0x1F469}
		st.buf[2] = {id = 5, cp = 0x1F467}
		matched, next_pos, delta := ot_gsub_multiple(sub[:], 0, &st, 0)
		testing.expect(t, !matched)
		testing.expect_value(t, next_pos, 1)
		testing.expect_value(t, delta, 0)
		testing.expect_value(t, st.count, 3)
		testing.expect_value(t, st.buf[0].id, u16(3))
		testing.expect_value(t, st.buf[1].id, u16(4))
		testing.expect_value(t, st.buf[2].id, u16(5))
	}

	// 2. MultipleSubst deletion (n == 0) must visit the glyph that shifts into pos.
	//    Single lookup maps: ZWJ(2)->[], man(3)->[], woman(4)->[18].
	//    On 👨‍👩‍👧‍👦 ([3, 2, 4, 2, 5, 2, 6]): deletes 3, then visits 2 (deletes it),
	//    then visits 4 (replaces with 18), then deletes 2, keeps 5, deletes 2, keeps 6.
	{
		empty: []u16 = nil
		rep_w := [?]u16{18}
		mult := ttf_multiple_subst_fmt1({2, 3, 4}, {empty, empty, rep_w[:]}); defer delete(mult)
		gsub := ttf_make_gsub_or_gpos({'D','F','L','T'}, {'c','c','m','p'}, {
			{ltype = 2, flag = 0, sub = mult},
		}, {0})
		defer delete(gsub)
		ttf := ttf_build_emoji_font(gsub); defer delete(ttf)
		with_synthetic_emoji_font(t, "mult_delete.ttf", ttf, proc(t: ^testing.T, font: ^Font) {
			line := shape_line(font, "👨‍👩‍👧‍👦", 24, {})
			if !testing.expect(t, line != nil) { return }
			testing.expect_value(t, len(line.clusters), 1)
			if testing.expect_value(t, len(line.glyphs), 3) {
				testing.expect_value(t, line.glyphs[0].id, u16(18))
				testing.expect_value(t, line.glyphs[1].id, u16(5))
				testing.expect_value(t, line.glyphs[2].id, u16(6))
			}
		})
	}
}

// GPOS MarkToBase (Type 4), MarkToMark (Type 6), and ChainContextPos (Type 8)
// position stacked multi-glyph clusters accurately (#362).
@(test)
test_color_emoji_gpos_mark_and_chain_context :: proc(t: ^testing.T) {
	zwj := [?]u16{2}
	lig_m := ttf_lig_subtable({{first = 3, rest = zwj[:], lig = 17}}); defer delete(lig_m)
	lig_w := ttf_lig_subtable({{first = 4, rest = zwj[:], lig = 18}}); defer delete(lig_w)
	lig_g := ttf_lig_subtable({{first = 5, rest = zwj[:], lig = 19}}); defer delete(lig_g)
	sing_b := ttf_single_subst_fmt2({6}, {20}); defer delete(sing_b)
	c3 := [?]u16{3}; c2 := [?]u16{2}; c4 := [?]u16{4}; c5 := [?]u16{5}; c6 := [?]u16{6}
	inp := [?][]u16{c3[:], c2[:], c4[:], c2[:], c5[:], c2[:], c6[:]}
	recs := [?]Seq_Rec{{0, 1}, {1, 2}, {2, 3}, {3, 4}}
	ctx := ttf_chain_ctx_fmt3(nil, inp[:], nil, recs[:]); defer delete(ctx)
	gsub := ttf_make_gsub_or_gpos({'D','F','L','T'}, {'c','c','m','p'}, {
		{ltype = 6, flag = 0, sub = ctx},
		{ltype = 4, flag = 0, sub = lig_m},
		{ltype = 4, flag = 0, sub = lig_w},
		{ltype = 4, flag = 0, sub = lig_g},
		{ltype = 1, flag = 0, sub = sing_b},
	}, {0})
	defer delete(gsub)

	// GDEF: 17 = Base (1), 18 = Mark (3), 19 = Mark (3), 20 = Base (1).
	gdef := make([dynamic]u8); defer delete(gdef)
	ttf_push_u16(&gdef, 1); ttf_push_u16(&gdef, 0); ttf_push_u16(&gdef, 12)
	ttf_push_u16(&gdef, 0); ttf_push_u16(&gdef, 0); ttf_push_u16(&gdef, 0)
	ttf_push_u16(&gdef, 1); ttf_push_u16(&gdef, 17); ttf_push_u16(&gdef, 4)
	ttf_push_u16(&gdef, 1); ttf_push_u16(&gdef, 3); ttf_push_u16(&gdef, 3); ttf_push_u16(&gdef, 1)

	// GPOS Lookup 0: MarkToBase (Type 4) attaches 18 onto 17:
	//   base anchor=(200, 100), mark anchor=(50, 20) -> off=(+150, +80) (17 has hmtx adv=0).
	make_mark_attach :: proc(mark_gid, target_gid: u16, tx, ty, mx, my: i16) -> []u8 {
		mcov := ttf_cov_fmt1({mark_gid}); defer delete(mcov)
		tcov := ttf_cov_fmt1({target_gid}); defer delete(tcov)
		mcov_off := 12
		tcov_off := mcov_off + len(mcov)
		marr_off := tcov_off + len(tcov)
		tarr_off := marr_off + 6 + 6 // MarkArray (2 + 4) + Anchor (6)
		out := make([dynamic]u8)
		ttf_push_u16(&out, 1) // format 1
		ttf_push_u16(&out, u16(mcov_off))
		ttf_push_u16(&out, u16(tcov_off))
		ttf_push_u16(&out, 1) // markClassCount = 1
		ttf_push_u16(&out, u16(marr_off))
		ttf_push_u16(&out, u16(tarr_off))
		append(&out, ..mcov)
		append(&out, ..tcov)
		// MarkArray: count=1, record=(class=0, anchorOff=6), Anchor fmt 1
		ttf_push_u16(&out, 1); ttf_push_u16(&out, 0); ttf_push_u16(&out, 6)
		ttf_push_u16(&out, 1); ttf_push_i16(&out, mx); ttf_push_i16(&out, my)
		// BaseArray / Mark2Array: count=1, anchorOff=4, Anchor fmt 1
		ttf_push_u16(&out, 1); ttf_push_u16(&out, 4)
		ttf_push_u16(&out, 1); ttf_push_i16(&out, tx); ttf_push_i16(&out, ty)
		return out[:]
	}
	m2b := make_mark_attach(18, 17, 200, 100, 50, 20); defer delete(m2b)
	// GPOS Lookup 1: MarkToMark (Type 6) attaches 19 onto 18:
	//   mark2 anchor=(100, 0), mark1 anchor=(0, 50) -> off=(150+100, 80-50) = (+250, +30).
	m2m := make_mark_attach(19, 18, 100, 0, 0, 50); defer delete(m2m)

	// GPOS Lookup 2: ChainContextPos (Type 8 fmt 3) matching [17, 18, 19, 20]
	//   calling Lookup 3 (SinglePos shifting 20 by x_offset=-100, x_advance=+200).
	cov20 := ttf_cov_fmt1({20}); defer delete(cov20)
	spos20 := make([dynamic]u8); defer delete(spos20)
	ttf_push_u16(&spos20, 1)      // format 1
	ttf_push_u16(&spos20, 10)     // coverage offset
	ttf_push_u16(&spos20, 0x0005) // XPlacement | XAdvance
	ttf_push_i16(&spos20, -100)
	ttf_push_i16(&spos20, 200)
	append(&spos20, ..cov20)

	g17 := [?]u16{17}; g18 := [?]u16{18}; g19 := [?]u16{19}; g20 := [?]u16{20}
	p_inp := [?][]u16{g17[:], g18[:], g19[:], g20[:]}
	p_recs := [?]Seq_Rec{{seq_idx = 3, lookup_idx = 3}}
	p_ctx := ttf_chain_ctx_fmt3(nil, p_inp[:], nil, p_recs[:]); defer delete(p_ctx)

	gpos := ttf_make_gsub_or_gpos({'D','F','L','T'}, {'m','a','r','k'}, {
		{ltype = 4, flag = 0, sub = m2b},
		{ltype = 6, flag = 0, sub = m2m},
		{ltype = 8, flag = 0, sub = p_ctx},
		{ltype = 1, flag = 0, sub = spos20[:]},
	}, {0, 1, 2})
	defer delete(gpos)

	ttf := ttf_build_emoji_font(gsub, gdef[:], gpos); defer delete(ttf)
	with_synthetic_emoji_font(t, "gpos_mark_ctx.ttf", ttf, proc(t: ^testing.T, font: ^Font) {
		line := shape_line(font, "👨‍👩‍👧‍👦", 25, {})
		if !testing.expect(t, line != nil) { return }
		if !testing.expect_value(t, len(line.glyphs), 4) { return }
		// scale = 25 / 1000 = 0.025
		// gid 18: (+150, +80) -> (+3.75, +2.0)
		// gid 19: (+250, +30) -> (+6.25, +0.75)
		// gid 20: (-100, 0), adv = 1000 + 200 = 1200 -> x=-2.5, width=30.0
		testing.expectf(t, line.glyphs[1].x > 3.6 && line.glyphs[1].x < 3.9, "m2b x=%v", line.glyphs[1].x)
		testing.expectf(t, line.glyphs[1].y > 1.9 && line.glyphs[1].y < 2.1, "m2b y=%v", line.glyphs[1].y)
		testing.expectf(t, line.glyphs[2].x > 6.1 && line.glyphs[2].x < 6.4, "m2m x=%v", line.glyphs[2].x)
		testing.expectf(t, line.glyphs[2].y > 0.65 && line.glyphs[2].y < 0.85, "m2m y=%v", line.glyphs[2].y)
		testing.expectf(t, line.glyphs[3].x < -2.3 && line.glyphs[3].x > -2.7, "ctxpos x=%v", line.glyphs[3].x)
		testing.expectf(t, line.width > 29.5 && line.width < 30.5, "ctxpos width=%v", line.width)
	})
}

// Non-zero-advance intervening bases between a mark and its attachment target
// must not drift from FreeType advance rounding, GDEF class-3 mark advances
// must be zeroed after GPOS (as HarfBuzz does), and attachment chains must
// propagate after all GPOS lookups complete (#362).
@(test)
test_color_emoji_gpos_intervening_bases_and_mark_zero_advance :: proc(t: ^testing.T) {
	make_mark_attach :: proc(mark_gid, target_gid: u16, tx, ty, mx, my: i16) -> []u8 {
		mcov := ttf_cov_fmt1({mark_gid}); defer delete(mcov)
		tcov := ttf_cov_fmt1({target_gid}); defer delete(tcov)
		mcov_off := 12
		tcov_off := mcov_off + len(mcov)
		marr_off := tcov_off + len(tcov)
		tarr_off := marr_off + 6 + 6
		out := make([dynamic]u8)
		ttf_push_u16(&out, 1)
		ttf_push_u16(&out, u16(mcov_off))
		ttf_push_u16(&out, u16(tcov_off))
		ttf_push_u16(&out, 1)
		ttf_push_u16(&out, u16(marr_off))
		ttf_push_u16(&out, u16(tarr_off))
		append(&out, ..mcov)
		append(&out, ..tcov)
		ttf_push_u16(&out, 1); ttf_push_u16(&out, 0); ttf_push_u16(&out, 6)
		ttf_push_u16(&out, 1); ttf_push_i16(&out, mx); ttf_push_i16(&out, my)
		ttf_push_u16(&out, 1); ttf_push_u16(&out, 4)
		ttf_push_u16(&out, 1); ttf_push_i16(&out, tx); ttf_push_i16(&out, ty)
		return out[:]
	}

	zwj := [?]u16{2}
	lig_m := ttf_lig_subtable({{first = 3, rest = zwj[:], lig = 17}}); defer delete(lig_m)
	lig_w := ttf_lig_subtable({{first = 4, rest = zwj[:], lig = 18}}); defer delete(lig_w)
	lig_g := ttf_lig_subtable({{first = 5, rest = zwj[:], lig = 19}}); defer delete(lig_g)
	sing_b := ttf_single_subst_fmt2({6}, {20}); defer delete(sing_b)
	c3 := [?]u16{3}; c2 := [?]u16{2}; c4 := [?]u16{4}; c5 := [?]u16{5}; c6 := [?]u16{6}
	inp := [?][]u16{c3[:], c2[:], c4[:], c2[:], c5[:], c2[:], c6[:]}
	recs := [?]Seq_Rec{{0, 1}, {1, 2}, {2, 3}, {3, 4}}
	ctx := ttf_chain_ctx_fmt3(nil, inp[:], nil, recs[:]); defer delete(ctx)
	gsub := ttf_make_gsub_or_gpos({'D','F','L','T'}, {'c','c','m','p'}, {
		{ltype = 6, flag = 0, sub = ctx},
		{ltype = 4, flag = 0, sub = lig_m},
		{ltype = 4, flag = 0, sub = lig_w},
		{ltype = 4, flag = 0, sub = lig_g},
		{ltype = 1, flag = 0, sub = sing_b},
	}, {0})
	defer delete(gsub)

	// Case 1: Two non-zero-advance bases (18 and 19, adv=950 each at UPEM=2048 ->
	// 7.421875px at 16px, which FreeType rounds to 7.0px) lie between mark 20
	// and its target mark 17 (LookupFlag=0x0002 IgnoreBaseGlyphs). Both marks
	// also carry non-zero hmtx advances (500 and 600) that must be zeroed after
	// GPOS.
	{
		// GDEF: 17=Mark(3), 18=Base(1), 19=Base(1), 20=Mark(3)
		gdef := make([dynamic]u8); defer delete(gdef)
		ttf_push_u16(&gdef, 1); ttf_push_u16(&gdef, 0); ttf_push_u16(&gdef, 12)
		ttf_push_u16(&gdef, 0); ttf_push_u16(&gdef, 0); ttf_push_u16(&gdef, 0)
		ttf_push_u16(&gdef, 1); ttf_push_u16(&gdef, 17); ttf_push_u16(&gdef, 4)
		ttf_push_u16(&gdef, 3); ttf_push_u16(&gdef, 1); ttf_push_u16(&gdef, 1); ttf_push_u16(&gdef, 3)

		// MarkToMark attaches 20 onto 17 across intervening bases 18 and 19:
		// anchor delta = (300 - 100, 64 - 0) = (+200, +64).
		m2m := make_mark_attach(20, 17, 300, 64, 100, 0); defer delete(m2m)
		gpos := ttf_make_gsub_or_gpos({'D','F','L','T'}, {'m','k','m','k'}, {
			{ltype = 6, flag = 0x0002, sub = m2m}, // IgnoreBaseGlyphs
		}, {0})
		defer delete(gpos)

		advs := [?]Adv_Override{{17, 500}, {18, 950}, {19, 950}, {20, 600}}
		ttf := ttf_build_emoji_font(gsub, gdef[:], gpos, upem = 2048, adv_overrides = advs[:])
		defer delete(ttf)

		with_synthetic_emoji_font(t, "gpos_intervening_bases.ttf", ttf, proc(t: ^testing.T, font: ^Font) {
			line := shape_line(font, "👨‍👩‍👧‍👦", 16, {})
			if !testing.expect(t, line != nil) { return }
			if !testing.expect_value(t, len(line.glyphs), 4) { return }

			scale := f32(16) / f32(2048)
			// Mark 17 and mark 20 advances zeroed -> total width is only 950 + 950 = 1900 units.
			want_w := f32(1900) * scale
			testing.expectf(t, abs(line.width - want_w) < 0.01, "expected width %v (marks zeroed), got %v", want_w, line.width)
			// Mark 20 must land at exactly +200 font units from mark 17 (1.5625px),
			// NOT drifted by ~0.84px from FreeType's rounded 7.0px advances.
			want_x := f32(200) * scale
			want_y := f32(64) * scale
			testing.expectf(t, abs(line.glyphs[3].x - (line.glyphs[0].x + want_x)) < 0.01,
				"intervening-base mark x=%v, expected %v", line.glyphs[3].x, line.glyphs[0].x + want_x)
			testing.expectf(t, abs(line.glyphs[3].y - want_y) < 0.01,
				"intervening-base mark y=%v, expected %v", line.glyphs[3].y, want_y)

			// Verify font-unit output directly matches HarfBuzz semantics.
			st, ok := emoji_ot_shape_cluster(&font.shaper.emoji.ot, font.fallbacks[0].face, "👨‍👩‍👧‍👦")
			if testing.expect(t, ok && st.count == 4) {
				testing.expect_value(t, st.buf[0].x_advance, i32(0))     // mark 17 zeroed
				testing.expect_value(t, st.buf[1].x_advance, i32(950))   // base 18
				testing.expect_value(t, st.buf[2].x_advance, i32(950))   // base 19
				testing.expect_value(t, st.buf[3].x_advance, i32(0))     // mark 20 zeroed
				testing.expect_value(t, st.buf[3].x_offset, i32(200 - 1900))
				testing.expect_value(t, st.buf[3].y_offset, i32(64))
			}
		})
	}

	// Case 2: Deferred attachment propagation when a later GPOS SinglePos adjusts
	// the base's offset and advance AFTER MarkToBase/MarkToMark, plus non-zero
	// hmtx advances on class-3 marks zeroed before chain propagation.
	{
		// GDEF: 17=Base(1), 18=Base(1), 19=Mark(3), 20=Mark(3)
		gdef := make([dynamic]u8); defer delete(gdef)
		ttf_push_u16(&gdef, 1); ttf_push_u16(&gdef, 0); ttf_push_u16(&gdef, 12)
		ttf_push_u16(&gdef, 0); ttf_push_u16(&gdef, 0); ttf_push_u16(&gdef, 0)
		ttf_push_u16(&gdef, 1); ttf_push_u16(&gdef, 17); ttf_push_u16(&gdef, 4)
		ttf_push_u16(&gdef, 1); ttf_push_u16(&gdef, 1); ttf_push_u16(&gdef, 3); ttf_push_u16(&gdef, 3)

		// Lookup 0: MarkToBase attaches 19 onto 18: delta = (+200, +32).
		m2b := make_mark_attach(19, 18, 300, 32, 100, 0); defer delete(m2b)
		// Lookup 1: MarkToMark attaches 20 onto 19: delta = (+50, +16).
		m2m := make_mark_attach(20, 19, 80, 16, 30, 0); defer delete(m2m)
		// Lookup 2 (runs AFTER mark/mkmk): SinglePos shifts 18 by x_offset=+120, x_advance=+123.
		cov18 := ttf_cov_fmt1({18}); defer delete(cov18)
		spos18 := make([dynamic]u8); defer delete(spos18)
		ttf_push_u16(&spos18, 1); ttf_push_u16(&spos18, 10); ttf_push_u16(&spos18, 0x0005)
		ttf_push_i16(&spos18, 120); ttf_push_i16(&spos18, 123)
		append(&spos18, ..cov18)

		gpos := ttf_make_gsub_or_gpos({'D','F','L','T'}, {'m','a','r','k'}, {
			{ltype = 4, flag = 0, sub = m2b},
			{ltype = 6, flag = 0, sub = m2m},
			{ltype = 1, flag = 0, sub = spos18[:]},
		}, {0, 1, 2})
		defer delete(gpos)

		advs := [?]Adv_Override{{17, 950}, {18, 950}, {19, 500}, {20, 600}}
		ttf := ttf_build_emoji_font(gsub, gdef[:], gpos, upem = 2048, adv_overrides = advs[:])
		defer delete(ttf)

		with_synthetic_emoji_font(t, "gpos_deferred_prop.ttf", ttf, proc(t: ^testing.T, font: ^Font) {
			line := shape_line(font, "👨‍👩‍👧‍👦", 16, {})
			if !testing.expect(t, line != nil) { return }
			if !testing.expect_value(t, len(line.glyphs), 4) { return }

			scale := f32(16) / f32(2048)
			// Total advance = 950 + (950 + 123) + 0 + 0 = 2023.
			want_w := f32(2023) * scale
			testing.expectf(t, abs(line.width - want_w) < 0.01, "expected width %v, got %v", want_w, line.width)
			// Base 18 drawn at (950 + 120) * scale; mark 19 at base18.x + 200 * scale; mark 20 at mark19.x + 50 * scale.
			testing.expectf(t, abs(line.glyphs[2].x - (line.glyphs[1].x + f32(200) * scale)) < 0.01,
				"mark19 x=%v, expected %v", line.glyphs[2].x, line.glyphs[1].x + f32(200) * scale)
			testing.expectf(t, abs(line.glyphs[3].x - (line.glyphs[2].x + f32(50) * scale)) < 0.01,
				"mark20 x=%v, expected %v", line.glyphs[3].x, line.glyphs[2].x + f32(50) * scale)

			st, ok := emoji_ot_shape_cluster(&font.shaper.emoji.ot, font.fallbacks[0].face, "👨‍👩‍👧‍👦")
			if testing.expect(t, ok && st.count == 4) {
				testing.expect_value(t, st.buf[1].x_advance, i32(1073))
				testing.expect_value(t, st.buf[2].x_advance, i32(0))
				testing.expect_value(t, st.buf[3].x_advance, i32(0))
				// Mark 19 offset = 200 + 120 - 1073 = -753.
				testing.expect_value(t, st.buf[2].x_offset, i32(-753))
				// Mark 20 offset = 50 + (-753) - 0 = -703.
				testing.expect_value(t, st.buf[3].x_offset, i32(-703))
			}
		})
	}
}
