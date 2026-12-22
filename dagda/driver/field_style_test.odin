#+test
package driver

import "core:strings"
import "core:testing"
import "dagda:dagda"

@(test)
test_inspect_field_style_and_masked :: proc(t: ^testing.T) {
	els := [?]dagda.Element{
		{info = {id = 1, role = "field.plain"}, kind = .Label, text = "default"},
		{info = {id = 2, role = "field.small"}, kind = .Label, text = "compact"},
		{info = {id = 3, role = "field.secret"}, kind = .Label, text = "hunter2"},
	}
	frame, ok := dagda.resolve({elements = els[:]}, {400, 200})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)

	// Unstyled frame emits no field_style key.
	r0, _ := dispatch(frame, nil, nil, `{"op":"inspect","role":"field.plain"}`)
	defer delete(r0)
	testing.expect(t, !strings.contains(r0, `"field_style"`))

	styles := [?]dagda.Field_Style{
		{id = 2, font_size = 14},
		{id = 3, font_size = 32},
	}
	masked := [?]dagda.Masked_Field{
		{id = 3, revealed = false},
	}
	frame.field_styles = styles[:]
	frame.masked_fields = masked[:]

	r1, _ := dispatch(frame, nil, nil, `{"op":"inspect","role":"field.plain"}`)
	defer delete(r1)
	testing.expect(t, !strings.contains(r1, `"field_style"`))

	r2, _ := dispatch(frame, nil, nil, `{"op":"inspect","role":"field.small"}`)
	defer delete(r2)
	testing.expect(t, strings.contains(r2, `"field_style":{"font_size":14}`))

	r3, _ := dispatch(frame, nil, nil, `{"op":"inspect","role":"field.secret"}`)
	defer delete(r3)
	testing.expect(t, strings.contains(r3, `"field_style":{"font_size":32}`))
	testing.expect(t, strings.contains(r3, `"masked":true`))
	testing.expect(t, !strings.contains(r3, "hunter2"))

	// Corner radius and box mode serialize only explicit keys (#397).
	styles_ext := [?]dagda.Field_Style{
		{id = 1, corner_radius = 12},
		{id = 2, font_size = 14, corner_radius = 8, box = .None},
		{id = 3, box = .Box},
	}
	frame.field_styles = styles_ext[:]

	r4, _ := dispatch(frame, nil, nil, `{"op":"inspect","role":"field.plain"}`)
	defer delete(r4)
	testing.expect(t, strings.contains(r4, `"field_style":{"corner_radius":12}`))

	r5, _ := dispatch(frame, nil, nil, `{"op":"inspect","role":"field.small"}`)
	defer delete(r5)
	testing.expect(t, strings.contains(r5, `"field_style":{"font_size":14,"corner_radius":8,"box":"none"}`))

	r6, _ := dispatch(frame, nil, nil, `{"op":"inspect","role":"field.secret"}`)
	defer delete(r6)
	testing.expect(t, strings.contains(r6, `"field_style":{"box":"box"}`))

	// Continuous corner style serializes explicitly while Circular stays omitted (#441).
	styles_cs := [?]dagda.Field_Style{
		{id = 1, corner_radius = 10, corner_style = .Continuous},
		{id = 2, corner_style = .Continuous},
		{id = 3, corner_radius = 10, corner_style = .Circular},
	}
	frame.field_styles = styles_cs[:]

	r7, _ := dispatch(frame, nil, nil, `{"op":"inspect","role":"field.plain"}`)
	defer delete(r7)
	testing.expect(t, strings.contains(r7, `"field_style":{"corner_radius":10,"corner_style":"continuous"}`))

	r8, _ := dispatch(frame, nil, nil, `{"op":"inspect","role":"field.small"}`)
	defer delete(r8)
	testing.expect(t, strings.contains(r8, `"field_style":{"corner_style":"continuous"}`))

	r9, _ := dispatch(frame, nil, nil, `{"op":"inspect","role":"field.secret"}`)
	defer delete(r9)
	testing.expect(t, strings.contains(r9, `"field_style":{"corner_radius":10}`))
	testing.expect(t, !strings.contains(r9, `"corner_style"`))
}
