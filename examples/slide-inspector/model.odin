package main

import "core:math"
import "core:strconv"
import "core:strings"
import "dagda:dagda"

// The deck: six slides, each with its own layout, background, transition,
// title and body text style and one shape. Everything the inspector shows is
// a field of the selected slide; every path that changes one (a click, a key,
// a drag, a colour picker, a dropdown, a driver invoke or a driver edit) ends
// in one of the set_* procs below.

Layout :: enum u8 {
	Title_Slide,
	Title_Content,
	Two_Content,
	Section,
}

LAYOUT_NAMES := [Layout]string{
	.Title_Slide   = "Title slide",
	.Title_Content = "Title and content",
	.Two_Content   = "Two content",
	.Section       = "Section header",
}

Background :: enum u8 {
	Solid,
	Gradient,
}

Transition :: enum u8 {
	None,
	Fade,
	Push,
	Wipe,
}

TRANSITION_NAMES := [Transition]string{
	.None = "None",
	.Fade = "Fade",
	.Push = "Push",
	.Wipe = "Wipe",
}

Font :: enum u8 {
	Sans,
	Serif,
	Mono,
}

FONT_NAMES := [Font]string{
	.Sans  = "Sans",
	.Serif = "Serif",
	.Mono  = "Mono",
}

// The families the slide text uses (App.font_families, registered in main
// when the files exist; otherwise the host falls back to the UI font).
FONT_FAMILIES := [Font]string{
	.Sans  = "",
	.Serif = "Slide Serif",
	.Mono  = "Slide Mono",
}

Align :: enum u8 {
	Left,
	Center,
	Right,
}

Shape_Kind :: enum u8 {
	Rectangle,
	Ellipse,
}

Slide :: struct {
	uid:          int, // stable identity: IDs of its thumbnail derive from it
	title_buf:    [96]u8,
	title_len:    int,
	body:         [3]string,
	layout:       Layout,
	background:   Background,
	bg:           dagda.Color,
	bg_end:       dagda.Color,
	angle:        f32,
	transition:   Transition,
	duration:     f32,
	font:         Font,
	title_size:   f32,
	title_color:  dagda.Color,
	bold:         bool,
	align:        Align,
	body_size:    f32,
	body_color:   dagda.Color,
	shape_kind:   Shape_Kind,
	fill:         dagda.Color,
	opacity:      f32,
	border_color: dagda.Color,
	border_width: f32,
	radius:       f32,
	shadow:       bool,
	shadow_blur:  f32,
}

slide_title :: proc(s: ^Slide) -> string {
	return string(s.title_buf[:s.title_len])
}

slide_set_title :: proc(s: ^Slide, text: string) {
	s.title_len = copy(s.title_buf[:], text)
	// Never cut a UTF-8 sequence in half.
	for s.title_len > 0 && s.title_len < len(text) && (s.title_buf[s.title_len] & 0xC0) == 0x80 {
		s.title_len -= 1
	}
}

// --- colours -----------------------------------------------------------------

Named_Color :: struct {
	name:  string,
	color: dagda.Color,
}

// The deck's palette: the swatches every colour picker offers.
PALETTE := [16]Named_Color{
	{"White", {0xFF, 0xFF, 0xFF, 255}},
	{"Paper", {0xF6, 0xF1, 0xE7, 255}},
	{"Mist", {0xE4, 0xEB, 0xF5, 255}},
	{"Slate", {0x64, 0x74, 0x8B, 255}},
	{"Charcoal", {0x1F, 0x29, 0x37, 255}},
	{"Ink", {0x0B, 0x12, 0x20, 255}},
	{"Navy", {0x1B, 0x2A, 0x4A, 255}},
	{"Blue", {0x2F, 0x6F, 0xE0, 255}},
	{"Sky", {0x5B, 0xB4, 0xF0, 255}},
	{"Teal", {0x14, 0xB8, 0xA6, 255}},
	{"Green", {0x22, 0xA0, 0x6B, 255}},
	{"Lime", {0xA3, 0xD6, 0x5C, 255}},
	{"Amber", {0xF5, 0xB8, 0x3D, 255}},
	{"Orange", {0xF0, 0x7A, 0x3C, 255}},
	{"Red", {0xE5, 0x48, 0x4D, 255}},
	{"Violet", {0x8B, 0x5C, 0xF6, 255}},
}

pal :: proc(name: string) -> dagda.Color {
	for c in PALETTE {
		if c.name == name {
			return c.color
		}
	}
	return {0, 0, 0, 255}
}

// --- the inspector's value controls --------------------------------------------

// Sliders: each is one f32 field of the selected slide. The range, step and
// unit are also the slider's tooltip, so an agent reading inspect learns them
// (inspect itself reports no range for a slider).
Slider_Spec :: struct {
	id:      dagda.Object_Id,
	role:    string,
	caption: string,
	lo, hi:  f32,
	step:    f32,
	format:  string,
	tooltip: string,
}

// Colour pickers: each is one colour field of the selected slide.
Picker_Spec :: struct {
	id:      dagda.Object_Id,
	role:    string,
	swatch:  string, // its swatches' role
	caption: string,
	tooltip: string,
}

// Inspector control IDs (100..199 value controls, 200..299 structure).
BG_KIND :: dagda.Object_Id(100)
BG_SOLID :: dagda.Object_Id(101)
BG_GRADIENT :: dagda.Object_Id(102)
BG_COLOR :: dagda.Object_Id(103)
BG_END :: dagda.Object_Id(104)
BG_ANGLE :: dagda.Object_Id(105)
LAYOUT :: dagda.Object_Id(106)
TRANSITION :: dagda.Object_Id(107)
DURATION :: dagda.Object_Id(108)
FONT :: dagda.Object_Id(110)
TITLE_SIZE :: dagda.Object_Id(111)
TITLE_COLOR :: dagda.Object_Id(112)
BOLD :: dagda.Object_Id(113)
ALIGN :: dagda.Object_Id(114)
ALIGN_LEFT :: dagda.Object_Id(115)
ALIGN_CENTER :: dagda.Object_Id(116)
ALIGN_RIGHT :: dagda.Object_Id(117)
BODY_SIZE :: dagda.Object_Id(118)
BODY_COLOR :: dagda.Object_Id(119)
TITLE_TEXT :: dagda.Object_Id(120)
SHAPE_KIND :: dagda.Object_Id(130)
SHAPE_RECT :: dagda.Object_Id(131)
SHAPE_ELLIPSE :: dagda.Object_Id(132)
FILL :: dagda.Object_Id(133)
OPACITY :: dagda.Object_Id(134)
BORDER_COLOR :: dagda.Object_Id(135)
BORDER_WIDTH :: dagda.Object_Id(136)
RADIUS :: dagda.Object_Id(137)
SHADOW :: dagda.Object_Id(138)
SHADOW_BLUR :: dagda.Object_Id(139)

SLIDERS := [?]Slider_Spec{
	{BG_ANGLE, "slide.background.angle", "Angle", 0, 360, 15, "%.0f°", "Gradient angle: 0 to 360 degrees, step 15. Set with the set_value edit"},
	{DURATION, "slide.transition.duration", "Duration", 0.2, 3, 0.1, "%.1f s", "Transition duration: 0.2 to 3.0 seconds, step 0.1. Set with the set_value edit"},
	{TITLE_SIZE, "text.title.size", "Size", 24, 72, 2, "%.0f pt", "Title size: 24 to 72 pt, step 2. Set with the set_value edit"},
	{BODY_SIZE, "text.body.size", "Size", 14, 36, 1, "%.0f pt", "Body size: 14 to 36 pt, step 1. Set with the set_value edit"},
	{OPACITY, "shape.fill.opacity", "Opacity", 0, 100, 5, "%.0f%%", "Fill opacity: 0 to 100 percent, step 5. Set with the set_value edit"},
	{BORDER_WIDTH, "shape.border.width", "Width", 0, 12, 1, "%.0f px", "Border width: 0 to 12 px, step 1; 0 is no border. Set with the set_value edit"},
	{RADIUS, "shape.corner_radius", "Radius", 0, 60, 2, "%.0f px", "Corner radius: 0 to 60 px, step 2. Set with the set_value edit"},
	{SHADOW_BLUR, "shape.shadow.blur", "Blur", 0, 40, 2, "%.0f px", "Shadow blur: 0 to 40 px, step 2. Set with the set_value edit"},
}

PICKERS := [?]Picker_Spec{
	{BG_COLOR, "slide.background.color", "slide.background.color.swatch", "Colour", "Background colour: a palette swatch, or any #RRGGBB with the set_color edit"},
	{BG_END, "slide.background.end_color", "slide.background.end_color.swatch", "End colour", "Gradient end colour: a palette swatch, or any #RRGGBB with the set_color edit"},
	{TITLE_COLOR, "text.title.color", "text.title.color.swatch", "Colour", "Title colour: a palette swatch, or any #RRGGBB with the set_color edit"},
	{BODY_COLOR, "text.body.color", "text.body.color.swatch", "Colour", "Body colour: a palette swatch, or any #RRGGBB with the set_color edit"},
	{FILL, "shape.fill.color", "shape.fill.color.swatch", "Colour", "Shape fill: a palette swatch, or any #RRGGBB with the set_color edit"},
	{BORDER_COLOR, "shape.border.color", "shape.border.color.swatch", "Colour", "Border colour: a palette swatch, or any #RRGGBB with the set_color edit"},
}

// swatch_id is swatch i (a PALETTE entry) of picker p (a PICKERS entry).
swatch_id :: proc(p, i: int) -> dagda.Object_Id {
	return dagda.Object_Id(1000 + 100 * p + i)
}

slider_spec :: proc(id: dagda.Object_Id) -> (Slider_Spec, bool) {
	for s in SLIDERS {
		if s.id == id {
			return s, true
		}
	}
	return {}, false
}

picker_index :: proc(id: dagda.Object_Id) -> int {
	for p, i in PICKERS {
		if p.id == id {
			return i
		}
	}
	return -1
}

slider_value :: proc(s: ^Slide, id: dagda.Object_Id) -> ^f32 {
	switch id {
	case BG_ANGLE:     return &s.angle
	case DURATION:     return &s.duration
	case TITLE_SIZE:   return &s.title_size
	case BODY_SIZE:    return &s.body_size
	case OPACITY:      return &s.opacity
	case BORDER_WIDTH: return &s.border_width
	case RADIUS:       return &s.radius
	case SHADOW_BLUR:  return &s.shadow_blur
	}
	return nil
}

picker_value :: proc(s: ^Slide, id: dagda.Object_Id) -> ^dagda.Color {
	switch id {
	case BG_COLOR:     return &s.bg
	case BG_END:       return &s.bg_end
	case TITLE_COLOR:  return &s.title_color
	case BODY_COLOR:   return &s.body_color
	case FILL:         return &s.fill
	case BORDER_COLOR: return &s.border_color
	}
	return nil
}

// Dependent controls. A hidden control is not built at all; a disabled one is
// built, shown faded, offers no actions and refuses driver edits.
control_shown :: proc(s: ^Slide, id: dagda.Object_Id) -> bool {
	switch id {
	case BG_END, BG_ANGLE: return s.background == .Gradient
	case SHADOW_BLUR:      return s.shadow
	}
	return true
}

control_enabled :: proc(s: ^Slide, id: dagda.Object_Id) -> bool {
	switch id {
	case DURATION:     return s.transition != .None
	case BORDER_COLOR: return s.border_width > 0
	case RADIUS:       return s.shape_kind == .Rectangle
	}
	return control_shown(s, id)
}

snap_value :: proc(v, lo, hi, step: f32) -> f32 {
	x := clamp(v, lo, hi)
	if step > 0 {
		x = lo + math.round((x - lo) / step) * step
		x = clamp(x, lo, hi)
	}
	// Keep 0.2 + 13 * 0.1 at 1.5, not 1.5000001.
	return math.round(x * 10000) / 10000
}

// parse_number accepts "18", "18.5", and a trailing unit or percent sign
// ("18 pt", "40%", "0.6s").
parse_number :: proc(text: string) -> (f32, bool) {
	t := strings.trim_space(text)
	end := 0
	for end < len(t) && (t[end] == '-' || t[end] == '.' || t[end] == '+' || (t[end] >= '0' && t[end] <= '9')) {
		end += 1
	}
	if end == 0 {
		return 0, false
	}
	return strconv.parse_f32(t[:end])
}

hex_of :: proc(buf: []u8, c: dagda.Color) -> string {
	return dagda.color_hex(buf, c, false)
}

palette_name :: proc(c: dagda.Color) -> string {
	for p in PALETTE {
		if p.color == c {
			return p.name
		}
	}
	return ""
}

// --- the starting deck ------------------------------------------------------------

deck_init :: proc(m: ^Model) {
	base := Slide{
		layout = .Title_Content, background = .Solid, bg = pal("White"), bg_end = pal("Mist"), angle = 90,
		transition = .Fade, duration = 0.6, font = .Sans, title_size = 40, title_color = pal("Ink"),
		align = .Left, body_size = 20, body_color = pal("Slate"), shape_kind = .Rectangle,
		fill = pal("Blue"), opacity = 100, border_color = pal("Navy"), border_width = 0, radius = 12,
		shadow = true, shadow_blur = 18, bold = true,
	}
	s := base
	s.uid = 1
	slide_set_title(&s, "Quarterly update")
	s.body = {"Product and platform review", "", ""}
	s.layout, s.background, s.bg, s.bg_end, s.angle = .Title_Slide, .Gradient, pal("Navy"), pal("Violet"), 135
	s.title_color, s.body_color, s.title_size, s.fill, s.shadow = pal("White"), pal("Mist"), 56, pal("Amber"), false
	s.radius, s.transition = 4, .None
	m.slides[0] = s

	s = base
	s.uid = 2
	slide_set_title(&s, "Where we are")
	s.body = {"Three releases shipped on schedule", "Support volume down a fifth", "Two teams merged into one"}
	m.slides[1] = s

	s = base
	s.uid = 3
	slide_set_title(&s, "Customer growth")
	s.body = {"New accounts up in every region", "Renewals at an all-time high", "Expansion led by mid-size teams"}
	s.layout, s.bg, s.fill, s.shape_kind, s.transition = .Two_Content, pal("Mist"), pal("Teal"), .Ellipse, .Push
	m.slides[2] = s

	s = base
	s.uid = 4
	slide_set_title(&s, "Roadmap")
	s.body = {"What we build next, and why", "", ""}
	s.layout, s.bg, s.title_color, s.body_color, s.fill = .Section, pal("Charcoal"), pal("White"), pal("Mist"), pal("Amber")
	s.radius, s.shadow, s.title_size = 0, false, 52
	m.slides[3] = s

	s = base
	s.uid = 5
	slide_set_title(&s, "Risks and mitigations")
	s.body = {"Hiring pace in two key roles", "A vendor contract up for renewal", "Migration work competing for time"}
	s.bg, s.fill, s.border_width, s.border_color, s.font = pal("Paper"), pal("Orange"), 4, pal("Charcoal"), .Serif
	s.transition = .Wipe
	m.slides[4] = s

	s = base
	s.uid = 6
	slide_set_title(&s, "Questions")
	s.body = {"Thank you", "", ""}
	s.layout, s.background, s.bg, s.bg_end, s.angle = .Title_Slide, .Gradient, pal("Teal"), pal("Blue"), 90
	s.title_color, s.body_color, s.fill, s.align, s.shadow = pal("White"), pal("Mist"), pal("White"), .Center, false
	s.title_size = 60
	m.slides[5] = s

	m.selected = 1
}
