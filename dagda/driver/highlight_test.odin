#+test
package driver

import "core:strings"
import "core:testing"
import "dagda:dagda"

// #291: inspect reports a styled label's resolved highlights.
@(test)
test_inspect_text_highlights :: proc(t: ^testing.T) {
	text := "find needle, then needle"
	elems := [2]dagda.Canvas_Element{
		{info = {1, "doc.body"}, kind = .Label, text = text, bounds = {10, 10, 300, 40}},
		{info = {2, "doc.plain"}, kind = .Label, text = "plain", bounds = {10, 60, 80, 24}},
	}
	frame, ok := dagda.resolve_canvas({size = {640, 360}, elements = elems[:]}, {640, 360})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)

	yellow := dagda.Color{255, 220, 0, 255}
	orange := dagda.Color{255, 150, 0, 255}
	spans := [?]dagda.Text_Style_Span{
		{start = 5, end = 11, style = {background = yellow}},
		{start = 18, end = 24, style = {background = yellow}},
		{start = 18, end = 24, style = {background = orange, color = dagda.Color{0, 0, 0, 255}}},
		{start = 0, end = 4, style = {bold = true}},
	}
	plain_spans := [?]dagda.Text_Style_Span{{start = 0, end = 5, style = {bold = true}}}
	styled := [?]dagda.Styled_Text_Entry{{id = 1, spans = spans[:]}, {id = 2, spans = plain_spans[:]}}
	frame.styled_texts = styled[:]

	reply, _ := dispatch(frame, nil, nil, `{"op":"inspect"}`)
	defer delete(reply)
	testing.expectf(t, strings.contains(reply,
		`"highlights":[{"start":5,"end":11,"text":"needle","background":{"r":255,"g":220,"b":0,"a":255}},` +
		`{"start":18,"end":24,"text":"needle","background":{"r":255,"g":150,"b":0,"a":255},"color":{"r":0,"g":0,"b":0,"a":255}}]`), "reply: %s", reply)
	// Styled text without a background has no "highlights" key.
	testing.expect_value(t, strings.count(reply, `"highlights"`), 1)
	// Neither background_radius nor background_padding appears when unset.
	testing.expect(t, !strings.contains(reply, `"background_radius"`))
	testing.expect(t, !strings.contains(reply, `"background_padding"`))
}

// #460: inspect reports background_radius and background_padding on highlights
// when set, and omits them when unset.
@(test)
test_inspect_text_highlights_radius_and_padding :: proc(t: ^testing.T) {
	text := "ping @alice and #design"
	elems := [1]dagda.Canvas_Element{
		{info = {1, "msg.body"}, kind = .Label, text = text, bounds = {10, 10, 300, 40}},
	}
	frame, ok := dagda.resolve_canvas({size = {640, 360}, elements = elems[:]}, {640, 360})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)

	chip_bg := dagda.Color{32, 66, 52, 255}
	tag_bg := dagda.Color{54, 42, 78, 255}
	spans := [?]dagda.Text_Style_Span{
		{start = 5, end = 11, style = {background = chip_bg, background_radius = 4, background_padding = 3}},
		{start = 16, end = 23, style = {background = tag_bg, background_radius = 6}},
	}
	styled := [?]dagda.Styled_Text_Entry{{id = 1, spans = spans[:]}}
	frame.styled_texts = styled[:]

	reply, _ := dispatch(frame, nil, nil, `{"op":"inspect"}`)
	defer delete(reply)
	testing.expectf(t, strings.contains(reply,
		`"highlights":[{"start":5,"end":11,"text":"@alice","background":{"r":32,"g":66,"b":52,"a":255},"background_radius":4,"background_padding":3},` +
		`{"start":16,"end":23,"text":"#design","background":{"r":54,"g":42,"b":78,"a":255},"background_radius":6}]`), "reply: %s", reply)
}
