#+test
package driver

import "core:strings"
import "core:testing"
import "dagda:dagda"

@(test)
test_driver_inspect_and_tree_never_leak_masked_text :: proc(t: ^testing.T) {
	secret := "Tr0ub4dor&3é🔒" // 13 graphemes
	elems := [2]dagda.Element{
		{info = {1, "form.user"}, kind = .Label, text = "alice"},
		{info = {2, "form.pass"}, kind = .Label, text = secret},
	}
	frame, ok := dagda.resolve({elements = elems[:]}, {400, 200})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)

	masked := [1]dagda.Masked_Field{{id = 2, revealed = false}}
	frame.masked_fields = masked[:]
	// Even if spelling, highlights, or tooltips exist on the masked field, none may leak secret.
	spell_words := [1]dagda.Spell_Range{{start = 0, end = len(secret)}}
	spelling := [1]dagda.Spelling_Entry{{id = 2, provider = "test", words = spell_words[:]}}
	frame.spelling = spelling[:]
	hl_spans := [1]dagda.Text_Style_Span{{start = 0, end = len(secret), style = {background = dagda.Color{255, 255, 0, 255}}}}
	styled := [1]dagda.Styled_Text_Entry{{id = 2, spans = hl_spans[:]}}
	frame.styled_texts = styled[:]
	tooltips := [1]dagda.Tooltip_Entry{{id = 2, text = "Password field"}}
	frame.tooltips = tooltips[:]

	// Inspect (hidden)
	rep, _ := dispatch(frame, nil, nil, `{"op":"inspect"}`)
	defer delete(rep)
	testing.expect(t, !strings.contains(rep, secret), "inspect leaked secret")
	testing.expect(t, !strings.contains(rep, "Tr0ub4dor"), "inspect leaked secret prefix")
	testing.expect(t, strings.contains(rep, `"role":"form.user","kind":"label","text":"alice"`))
	testing.expect(t, strings.contains(rep, `"role":"form.pass","kind":"label","text":""`))
	testing.expect(t, strings.contains(rep, `"masked":true,"text_length":13,"revealed":false`))
	testing.expect(t, !strings.contains(rep, `"spelling"`), "masked field must omit spelling")
	testing.expect(t, !strings.contains(rep, `"highlights"`), "masked field must omit highlights")
	testing.expect(t, strings.contains(rep, `"accessible_name":"Password field"`))

	// Tree (hidden)
	info := View_Info{window = {400, 200}, pixel_width = 400, pixel_height = 200, frame_serial = 1}
	b: strings.Builder
	strings.builder_init(&b)
	defer strings.builder_destroy(&b)
	write_tree(&b, frame, info)
	tree_json := strings.to_string(b)
	testing.expect(t, !strings.contains(tree_json, secret), "tree leaked secret")
	testing.expect(t, strings.contains(tree_json, `"masked":true,"text_length":13,"revealed":false`))

	// Even when revealed = true, driver inspect and tree must STILL never expose plain text.
	masked[0].revealed = true
	rep_rev, _ := dispatch(frame, nil, nil, `{"op":"inspect","role":"form.pass"}`)
	defer delete(rep_rev)
	testing.expect(t, !strings.contains(rep_rev, secret), "revealed inspect leaked secret")
	testing.expect(t, strings.contains(rep_rev, `"text":""`))
	testing.expect(t, strings.contains(rep_rev, `"masked":true,"text_length":13,"revealed":true`))
}
