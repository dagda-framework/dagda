// UAX #9 conformance for dagda/bidi.odin. A separate package so that core
// dagda stays free of core:os (it must build for js_wasm32).
package bidi_conformance

import "core:log"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import "dagda:dagda"

// UAX #9 conformance. The committed sample (testdata/bidi_sample.txt) always
// runs; set DAGDA_UCD_DIR to a directory holding the Unicode 17.0.0
// BidiCharacterTest.txt and BidiTest.txt to run the complete files (CI
// downloads them with pinned checksums).

@(private = "file")
Bidi_Tally :: struct {
	cases, failed: int,
}

@(private = "file")
bidi_check :: proc(t: ^testing.T, runes: []rune, orig_in: []dagda.Bidi_Class, dir: dagda.Bidi_Direction, want_para: int, want_levels: []int, want_order: []int, tally: ^Bidi_Tally, label: string) {
	n := len(orig_in)
	orig := make([]dagda.Bidi_Class, n)
	defer delete(orig)
	classes := make([]dagda.Bidi_Class, n)
	defer delete(classes)
	levels := make([]u8, n)
	defer delete(levels)
	copy(orig, orig_in)
	copy(classes, orig_in)
	para, resolved := dagda.bidi_resolve_classes(runes, dir, orig, classes, levels)
	testing.expect(t, resolved)
	dagda.bidi_line_levels(orig, levels, 0, n, para)
	skip := make([]bool, n)
	defer delete(skip)
	kept := 0
	for c, i in orig {
		skip[i] = dagda.bidi_removed(c)
		if !skip[i] { kept += 1 }
	}
	order := make([]int, kept)
	defer delete(order)
	got_order := dagda.bidi_visual_order(levels, order, skip)
	ok := want_para < 0 || int(para) == want_para
	for w, i in want_levels {
		if w >= 0 && int(levels[i]) != w {
			ok = false
		}
	}
	if want_order != nil {
		if len(got_order) != len(want_order) {
			ok = false
		} else {
			for w, i in want_order {
				if got_order[i] != w { ok = false }
			}
		}
	}
	tally.cases += 1
	if !ok {
		tally.failed += 1
		if tally.failed <= 10 {
			testing.expectf(t, false, "%s: dir %v para %d/%d levels %v want %v order %v want %v", label, dir, para, want_para, levels, want_levels, got_order, want_order)
		}
	}
}

@(private = "file")
parse_ints :: proc(s: string, allow_x: bool) -> []int {
	fields := strings.fields(s)
	defer delete(fields)
	out := make([]int, len(fields))
	for f, i in fields {
		if allow_x && f == "x" {
			out[i] = -1
		} else {
			v, _ := strconv.parse_int(f)
			out[i] = v
		}
	}
	return out
}

@(private = "file")
run_character_test :: proc(t: ^testing.T, data: string) -> Bidi_Tally {
	tally: Bidi_Tally
	rest := data
	for line in strings.split_lines_iterator(&rest) {
		ln := strings.trim_space(line)
		if len(ln) == 0 || ln[0] == '#' {
			continue
		}
		f := strings.split(ln, ";")
		defer delete(f)
		if len(f) < 5 {
			continue
		}
		cps := strings.fields(f[0])
		runes := make([]rune, len(cps))
		orig := make([]dagda.Bidi_Class, len(cps))
		for c, i in cps {
			v, _ := strconv.parse_int(c, 16)
			runes[i] = rune(v)
			orig[i] = dagda.bidi_class(runes[i])
		}
		d, _ := strconv.parse_int(f[1])
		dirs := [3]dagda.Bidi_Direction{.LTR, .RTL, .Auto}
		dir := dirs[clamp(d, 0, 2)]
		para, _ := strconv.parse_int(f[2])
		lv := parse_ints(f[3], true)
		ord := parse_ints(f[4], false)
		bidi_check(t, runes, orig, dir, para, lv, ord, &tally, ln)
		delete(cps)
		delete(runes)
		delete(orig)
		delete(lv)
		delete(ord)
	}
	return tally
}

@(private = "file")
class_by_name :: proc(s: string) -> (dagda.Bidi_Class, bool) {
	for c in dagda.Bidi_Class {
		buf: [8]u8
		name := strings.to_upper(strings.trim_space(s), context.temp_allocator)
		_ = buf
		if name == strings.to_upper(fmt_class(c), context.temp_allocator) {
			return c, true
		}
	}
	return .L, false
}

@(private = "file")
fmt_class :: proc(c: dagda.Bidi_Class) -> string {
	names := [dagda.Bidi_Class]string{
		.L = "L", .R = "R", .AL = "AL", .EN = "EN", .ES = "ES", .ET = "ET", .AN = "AN", .CS = "CS", .NSM = "NSM",
		.BN = "BN", .B = "B", .S = "S", .WS = "WS", .ON = "ON", .LRE = "LRE", .LRO = "LRO", .RLE = "RLE",
		.RLO = "RLO", .PDF = "PDF", .LRI = "LRI", .RLI = "RLI", .FSI = "FSI", .PDI = "PDI",
	}
	return names[c]
}

@(private = "file")
run_class_test :: proc(t: ^testing.T, data: string) -> Bidi_Tally {
	tally: Bidi_Tally
	levels: []int
	order: []int
	defer delete(levels)
	defer delete(order)
	rest := data
	for line in strings.split_lines_iterator(&rest) {
		ln := strings.trim_space(line)
		if len(ln) == 0 || ln[0] == '#' {
			continue
		}
		if strings.has_prefix(ln, "@Levels:") {
			delete(levels)
			levels = parse_ints(ln[len("@Levels:"):], true)
			continue
		}
		if strings.has_prefix(ln, "@Reorder:") {
			delete(order)
			order = parse_ints(ln[len("@Reorder:"):], false)
			continue
		}
		if ln[0] == '@' {
			continue
		}
		semi := strings.index_byte(ln, ';')
		if semi < 0 {
			continue
		}
		names := strings.fields(ln[:semi])
		classes := make([]dagda.Bidi_Class, len(names))
		for nm, i in names {
			classes[i], _ = class_by_name(nm)
		}
		bits, _ := strconv.parse_int(strings.trim_space(ln[semi + 1:]))
		for dir, bit in ([3]dagda.Bidi_Direction{.Auto, .LTR, .RTL}) {
			if bits & (1 << uint(bit)) != 0 {
				bidi_check(t, nil, classes, dir, -1, levels, order, &tally, ln)
			}
		}
		delete(names)
		delete(classes)
		free_all(context.temp_allocator)
	}
	return tally
}

@(test)
test_bidi_conformance_sample :: proc(t: ^testing.T) {
	data, err := os.read_entire_file("tests/bidi-conformance/bidi_sample.txt", context.allocator)
	if !testing.expect(t, err == nil, "dagda/testdata/bidi_sample.txt (run tests from the repository root)") {
		return
	}
	defer delete(data)
	tally := run_character_test(t, string(data))
	testing.expect(t, tally.cases > 100)
	testing.expectf(t, tally.failed == 0, "%d of %d sample cases failed", tally.failed, tally.cases)
}

@(test)
test_bidi_conformance_full :: proc(t: ^testing.T) {
	dir := os.get_env("DAGDA_UCD_DIR", context.temp_allocator)
	if dir == "" {
		return
	}
	for name in ([2]string{"BidiCharacterTest.txt", "BidiTest.txt"}) {
		path := strings.concatenate({dir, "/", name}, context.temp_allocator)
		data, err := os.read_entire_file(path, context.allocator)
		if !testing.expectf(t, err == nil, "read %s", path) {
			continue
		}
		tally := name == "BidiTest.txt" ? run_class_test(t, string(data)) : run_character_test(t, string(data))
		delete(data)
		testing.expectf(t, tally.failed == 0, "%s: %d of %d cases failed", name, tally.failed, tally.cases)
		log.infof("%s: %d cases, %d failed", name, tally.cases, tally.failed)
	}
}
