#+test
package sdlhost

import "core:encoding/json"
import "core:strings"
import "core:testing"

// #314: audit.json lists the registered skins, the active one and each
// role's text contrast, only for an app that reports a registered skin.
@(test)
test_audit_writes_skin_report :: proc(t: ^testing.T) {
	h := new(Host)
	defer free(h)
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	audit_write_skin(h, &b)
	testing.expect_value(t, strings.to_string(b), "")

	empty: Skin_Report
	h.app.skin_report = &empty
	audit_write_skin(h, &b)
	testing.expect_value(t, strings.to_string(b), "")

	names := []string{"default", "murky"}
	pairs := []Skin_Contrast{
		{role = "surface", text_token = "text", text = {0, 0, 0, 255}, base = {255, 255, 255, 255}},
		{role = "surface", text_token = "text_muted", text = {180, 180, 180, 255}, base = {255, 255, 255, 255}},
		// A translucent text colour is measured as painted over the base.
		{role = "control", text_token = "text", text = {0, 0, 0, 0}, base = {200, 10, 10, 128}},
	}
	r := Skin_Report{active = "murky", names = names, contrast = pairs}
	h.app.skin_report = &r
	audit_write_skin(h, &b)
	out := strings.to_string(b)
	testing.expect(t, strings.has_prefix(out, `,"skin":{"active":"murky","registered":["default","murky"],"contrast":[`), out)
	doc, err := json.parse_string(strings.concatenate({"{", out[1:], "}"}, context.temp_allocator), allocator = context.temp_allocator)
	testing.expect(t, err == nil, "skin report is JSON")
	c := doc.(json.Object)["skin"].(json.Object)["contrast"].(json.Array)
	testing.expect_value(t, len(c), 3)
	first := c[0].(json.Object)
	testing.expect_value(t, first["contrast"].(json.Float), 21.0)
	testing.expect_value(t, first["required"].(json.Float), 4.5)
	testing.expect_value(t, first["text"].(json.String), "#000000")
	muted := c[1].(json.Object)
	testing.expect(t, muted["contrast"].(json.Float) < 4.5)
	testing.expect_value(t, muted["text_token"].(json.String), "text_muted")
	testing.expect_value(t, c[2].(json.Object)["contrast"].(json.Float), 1.0)
	testing.expect_value(t, c[2].(json.Object)["text"].(json.String), "#00000000")
}
