#+test
package sdlhost

import "core:testing"
import "dagda:dagda"

// On a large frame the styled-text pass must look its targets up through the
// element index, not a scan of every element per entry: with thousands of
// wrapped labels the scan made each rebuild quadratic.
@(test)
test_styled_text_targets_use_element_index :: proc(t: ^testing.T) {
	h: Host
	h.viewport = {800, 600}
	h.frame.allocator = context.allocator
	els := make([]dagda.Resolved_Element, 40) // > HOST_TABLE_LINEAR_THRESHOLD
	for &el, i in els {
		b := dagda.Rect{10, f32(i * 10), 50, 8}
		el = {info = {id = dagda.Object_Id(i + 1), role = "x"}, kind = .Label, text = "x", bounds = b, canvas_bounds = b}
	}
	els[11].kind = .Rectangle // id 12 is no label, so it is skipped
	h.frame.elements = els
	wrap := [4]dagda.Object_Id{5, 999, 12, 30}
	h.app.wrap_text_targets = wrap[:]
	defer host_destroy_window_resources(&h)

	testing.expect(t, host_resolve_styled_texts(&h))
	testing.expect(t, h.frame_el_index_valid)
	testing.expect_value(t, len(h.styled_texts), 2)
	if len(h.styled_texts) == 2 {
		testing.expect_value(t, h.styled_texts[0].id, dagda.Object_Id(5))
		testing.expect_value(t, h.styled_texts[1].id, dagda.Object_Id(30))
	}
}
