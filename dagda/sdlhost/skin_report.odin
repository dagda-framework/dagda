package sdlhost

import "core:fmt"
import "core:math"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/driver"

// Skins (#314). The controls package registers named token sets (skins)
// and reports them here through App.skin_report, so `dagda verify` (#165)
// can run each one and check its text contrast. The host only reads the
// report, when it writes the final frame's audit.json.

// Skin_Contrast is one role's text colour and the surface it is measured
// on (#313's surface_text_contrast): the role's surface, or its flat
// colour as a surface, rasterized at size (logical points, scale 1) and
// read under text_box. base is the opaque flat token, under any pixel of
// the surface that is not opaque.
Skin_Contrast :: struct {
	role:       string, // "surface", "control_hover", ...
	text_token: string, // "text" or "text_muted"
	text, base: dagda.Color,
	surface:    dagda.Surface,
	size:       dagda.Size,
	text_box:   dagda.Rect,
}

// Skin_Report is borrowed from the app (controls.Ui fills it). names lists
// every registered skin, the built-in "default" first; nothing is written
// while it is empty. active is the skin painting now, and contrast is
// measured for it.
Skin_Report :: struct {
	active:   string,
	names:    []string,
	contrast: []Skin_Contrast,
}

// SKIN_CONTRAST_REQUIRED is WCAG AA for body text, which every control's
// text is (the controls never paint large text).
SKIN_CONTRAST_REQUIRED :: 4.5

// skin_contrast_ratio is the worst WCAG 2 ratio of the text colour to any
// pixel of the role's surface under its text box, and that pixel. Without
// a surface raster (an empty box) it is the ratio to the opaque base.
skin_contrast_ratio :: proc(h: ^Host, c: Skin_Contrast) -> (ratio: f64, pixel: dagda.Color) {
	base := c.base
	base.a = 255
	if worst, px, ok := surface_text_contrast(h, c.surface, c.text, c.size, c.text_box, base, 1); ok {
		return worst, px
	}
	b := to_sdl_color(base)
	return contrast_ratio(composite_over(to_sdl_color(c.text), b), b), base
}

@(private = "file")
write_hex :: proc(b: ^strings.Builder, c: dagda.Color) {
	if c.a == 255 {
		fmt.sbprintf(b, `"#%02x%02x%02x"`, c.r, c.g, c.b)
	} else {
		fmt.sbprintf(b, `"#%02x%02x%02x%02x"`, c.r, c.g, c.b, c.a)
	}
}

// audit_write_skin adds `,"skin":{...}` to audit.json when the app reports
// a registered skin; other apps keep their audit unchanged.
@(private = "package")
audit_write_skin :: proc(h: ^Host, b: ^strings.Builder) {
	r := h.app.skin_report
	if r == nil || len(r.names) == 0 {
		return
	}
	strings.write_string(b, `,"skin":{"active":`)
	driver.write_json_string(b, r.active)
	strings.write_string(b, `,"registered":[`)
	for n, i in r.names {
		if i > 0 {
			strings.write_byte(b, ',')
		}
		driver.write_json_string(b, n)
	}
	strings.write_string(b, `],"contrast":[`)
	for c, i in r.contrast {
		if i > 0 {
			strings.write_byte(b, ',')
		}
		strings.write_string(b, `{"role":`)
		driver.write_json_string(b, c.role)
		strings.write_string(b, `,"text_token":`)
		driver.write_json_string(b, c.text_token)
		strings.write_string(b, `,"text":`)
		write_hex(b, c.text)
		// base is the worst surface pixel under the text box.
		raw, px := skin_contrast_ratio(h, c)
		strings.write_string(b, `,"base":`)
		write_hex(b, px)
		// Rounded down, so a reported 4.49 never passes as 4.5.
		ratio := math.floor(raw * 100) / 100
		fmt.sbprintf(b, `,"contrast":%.2f,"required":%.1f}`, ratio, SKIN_CONTRAST_REQUIRED)
	}
	strings.write_string(b, "]}")
}
