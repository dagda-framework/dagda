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

// Skin_Contrast is one role's text colour and the base colour it is
// measured against: the role surface's colour (over the flat token when
// translucent), or the flat token. The host computes the WCAG ratio.
Skin_Contrast :: struct {
	role:       string, // "surface", "control_hover", ...
	text_token: string, // "text" or "text_muted"
	text, base: dagda.Color,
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

// skin_contrast_ratio is the WCAG 2 ratio of the text colour, composited
// over the base, to the base (taken as opaque).
skin_contrast_ratio :: proc(c: Skin_Contrast) -> f64 {
	base := to_sdl_color(c.base)
	base.a = 255
	return contrast_ratio(composite_over(to_sdl_color(c.text), base), base)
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
		strings.write_string(b, `,"base":`)
		write_hex(b, c.base)
		// Rounded down, so a reported 4.49 never passes as 4.5.
		ratio := math.floor(skin_contrast_ratio(c) * 100) / 100
		fmt.sbprintf(b, `,"contrast":%.2f,"required":%.1f}`, ratio, SKIN_CONTRAST_REQUIRED)
	}
	strings.write_string(b, "]}")
}
