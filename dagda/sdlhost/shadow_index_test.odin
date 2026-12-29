#+test
package sdlhost

import "core:testing"
import "dagda:dagda"

// host_shadow_of answers as dagda.shadow_of does over a long table: the
// first valid entry of an id wins, invalid entries are skipped, and a
// changed table is indexed again (#506).
@(test)
test_host_shadow_of_matches_linear_lookup :: proc(t: ^testing.T) {
	h: Host
	defer delete(h.shadow_index)
	table: [80]dagda.Element_Shadow
	for &e, i in table {
		e = {id = dagda.Object_Id(i / 2 + 1), shadow = {offset = {0, f32(i)}, blur = 2, color = {0, 0, 0, 100}}}
	}
	table[10].shadow.color.a = 0 // invalid: id 6 falls through to table[11]
	h.frame.shadows = table[:]
	for id in 0 ..= 45 {
		want, want_ok := dagda.shadow_of(h.frame, dagda.Object_Id(id))
		got, got_ok := host_shadow_of(&h, dagda.Object_Id(id))
		testing.expectf(t, want_ok == got_ok && want == got, "id %d: index %v %v, linear %v %v", id, got, got_ok, want, want_ok)
	}
	// The table is refreshed: the next lookup sees the change.
	table[0].id = 99
	h.shadow_gen += 1
	got, ok := host_shadow_of(&h, 99)
	testing.expect(t, ok && got.offset.y == 0)
}
