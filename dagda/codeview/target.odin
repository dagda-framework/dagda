package codeview

import "core:fmt"
import "core:mem"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

// Target owns the fixed-capacity borrowed tables that sdlhost.App reads on
// every rebuild, so a Code_View (or multiple code blocks emitted by a Markdown
// view) can build alongside an app's own controls with zero per-frame heap
// allocations (#409).

DEFAULT_RESERVED_ID :: dagda.Object_Id(0xDA6D_AC0D_FFFF_FFFF)

Target_Capacity :: struct {
	elements:          int,
	graphics:          int,
	label_styles:      int,
	button_styles:     int,
	styled_texts:      int,
	text_families:     int,
	selectable:        int,
	wrap_targets:      int,
	scroll_containers: int,
	spans:             int,
	child_ids:         int,
	text_bytes:        int,
}

DEFAULT_TARGET_CAPACITY :: Target_Capacity{
	elements          = 1024,
	graphics          = 512,
	label_styles      = 512,
	button_styles     = 128,
	styled_texts      = 256,
	text_families     = 512,
	selectable        = 256,
	wrap_targets      = 256,
	scroll_containers = 16,
	spans             = 8192,
	child_ids         = 1024,
	text_bytes        = 32768,
}

Target :: struct {
	allocator:   mem.Allocator,
	reserved_id: dagda.Object_Id,

	elements:          []dagda.Canvas_Element,
	graphics:          []sdlhost.Graphic,
	label_styles:      []dagda.Label_Style_Entry,
	button_styles:     []dagda.Button_Style_Entry,
	styled_texts:      []dagda.Styled_Text_Entry,
	text_families:     []dagda.Text_Family_Entry,
	selectable:        []dagda.Object_Id,
	wrap_targets:      []dagda.Object_Id,
	scroll_containers: []dagda.Scroll_Container,

	spans:     []dagda.Text_Style_Span,
	child_ids: []dagda.Object_Id,
	// Double-buffered frame text scratch (gutter numbers, badges) so strings
	// from the previous frame stay valid while the next frame builds.
	text:      [2][]u8,
	text_side: int,
	text_used: int,

	// Optional registered monospace family owned by Target so target_attach can
	// hand a stable slice to App.font_families.
	font_families:   [1]sdlhost.Font_Family,
	has_mono_family: bool,

	n_elements:          int,
	n_graphics:          int,
	n_label_styles:      int,
	n_button_styles:     int,
	n_styled_texts:      int,
	n_text_families:     int,
	n_selectable:        int,
	n_wrap_targets:      int,
	n_scroll_containers: int,
	n_spans:             int,
	n_child_ids:         int,
	overflow:            bool,
}

target_init :: proc(
	t: ^Target,
	cap := DEFAULT_TARGET_CAPACITY,
	reserved_id := DEFAULT_RESERVED_ID,
	allocator := context.allocator,
) -> bool {
	t^ = {allocator = allocator, reserved_id = reserved_id}
	ok := true
	alloc :: proc(ok: ^bool, $T: typeid, n: int, a: mem.Allocator) -> []T {
		s, err := make([]T, max(n, 1), a)
		if err != nil {
			ok^ = false
		}
		return s
	}
	t.elements = alloc(&ok, dagda.Canvas_Element, cap.elements, allocator)
	t.graphics = alloc(&ok, sdlhost.Graphic, cap.graphics, allocator)
	t.label_styles = alloc(&ok, dagda.Label_Style_Entry, cap.label_styles, allocator)
	t.button_styles = alloc(&ok, dagda.Button_Style_Entry, cap.button_styles, allocator)
	t.styled_texts = alloc(&ok, dagda.Styled_Text_Entry, cap.styled_texts, allocator)
	t.text_families = alloc(&ok, dagda.Text_Family_Entry, cap.text_families, allocator)
	t.selectable = alloc(&ok, dagda.Object_Id, cap.selectable, allocator)
	t.wrap_targets = alloc(&ok, dagda.Object_Id, cap.wrap_targets, allocator)
	t.scroll_containers = alloc(&ok, dagda.Scroll_Container, cap.scroll_containers, allocator)
	t.spans = alloc(&ok, dagda.Text_Style_Span, cap.spans, allocator)
	t.child_ids = alloc(&ok, dagda.Object_Id, cap.child_ids, allocator)
	t.text[0] = alloc(&ok, u8, cap.text_bytes, allocator)
	t.text[1] = alloc(&ok, u8, cap.text_bytes, allocator)
	if !ok {
		target_destroy(t)
		return false
	}
	if mono, found := default_monospace_family(); found {
		t.font_families[0] = mono
		t.has_mono_family = true
	}
	target_pad(t)
	return true
}

target_destroy :: proc(t: ^Target) {
	if t == nil {
		return
	}
	a := t.allocator
	if a.procedure == nil {
		a = context.allocator
	}
	delete(t.elements, a)
	delete(t.graphics, a)
	delete(t.label_styles, a)
	delete(t.button_styles, a)
	delete(t.styled_texts, a)
	delete(t.text_families, a)
	delete(t.selectable, a)
	delete(t.wrap_targets, a)
	delete(t.scroll_containers, a)
	delete(t.spans, a)
	delete(t.child_ids, a)
	delete(t.text[0], a)
	delete(t.text[1], a)
	t^ = {}
}

// target_attach binds Target's borrowed tables (and default monospace font
// family, when available) onto app before sdlhost.run.
target_attach :: proc(t: ^Target, app: ^sdlhost.App) {
	app.graphics = t.graphics
	app.label_styles = t.label_styles
	app.button_styles = t.button_styles
	app.styled_texts = t.styled_texts
	app.text_families = t.text_families
	app.selectable_text_targets = t.selectable
	app.wrap_text_targets = t.wrap_targets
	app.scroll_containers = t.scroll_containers
	if t.has_mono_family && len(app.font_families) == 0 {
		app.font_families = t.font_families[:]
	}
}

target_begin :: proc(t: ^Target) {
	t.n_elements = 0
	t.n_graphics = 0
	t.n_label_styles = 0
	t.n_button_styles = 0
	t.n_styled_texts = 0
	t.n_text_families = 0
	t.n_selectable = 0
	t.n_wrap_targets = 0
	t.n_scroll_containers = 0
	t.n_spans = 0
	t.n_child_ids = 0
	t.overflow = false
	t.text_side = 1 - t.text_side
	t.text_used = 0
}

target_pad :: proc(t: ^Target) {
	r := t.reserved_id
	for &g in t.graphics[t.n_graphics:] { g = {id = r} }
	for &e in t.label_styles[t.n_label_styles:] { e = {id = r} }
	for &e in t.button_styles[t.n_button_styles:] { e = {id = r} }
	for &e in t.styled_texts[t.n_styled_texts:] { e = {id = r} }
	for &e in t.text_families[t.n_text_families:] { e = {id = r} }
	for &e in t.selectable[t.n_selectable:] { e = r }
	for &e in t.wrap_targets[t.n_wrap_targets:] { e = r }
	for &e in t.scroll_containers[t.n_scroll_containers:] { e = {id = r} }
}

target_end :: proc(t: ^Target, size: dagda.Size) -> dagda.Canvas {
	target_pad(t)
	return dagda.Canvas{
		size     = size,
		elements = t.elements[:t.n_elements],
	}
}

// --- Target append helpers ---------------------------------------------------

target_add_element :: proc(t: ^Target, el: dagda.Canvas_Element) -> bool {
	if t.n_elements >= len(t.elements) {
		t.overflow = true
		return false
	}
	t.elements[t.n_elements] = el
	t.n_elements += 1
	return true
}

target_add_graphic :: proc(t: ^Target, g: sdlhost.Graphic) -> bool {
	if t.n_graphics >= len(t.graphics) {
		t.overflow = true
		return false
	}
	t.graphics[t.n_graphics] = g
	t.n_graphics += 1
	return true
}

target_add_rect :: proc(
	t: ^Target,
	id: dagda.Object_Id,
	role: string,
	bounds: dagda.Rect,
	fill: dagda.Color,
	stroke: dagda.Color = {},
	stroke_width: f32 = 0,
	corner_radius: f32 = 0,
) -> bool {
	if !target_add_element(t, {info = {id = id, role = role}, kind = .Rectangle, bounds = bounds}) {
		return false
	}
	return target_add_graphic(t, {
		id            = id,
		fill          = fill,
		stroke        = stroke,
		stroke_width  = stroke_width,
		corner_radius = corner_radius,
	})
}

target_add_label_style :: proc(t: ^Target, id: dagda.Object_Id, style: dagda.Label_Style) -> bool {
	if t.n_label_styles >= len(t.label_styles) {
		t.overflow = true
		return false
	}
	t.label_styles[t.n_label_styles] = {id = id, style = style}
	t.n_label_styles += 1
	return true
}

target_add_button_style :: proc(t: ^Target, id: dagda.Object_Id, style: dagda.Button_Style) -> bool {
	if t.n_button_styles >= len(t.button_styles) {
		t.overflow = true
		return false
	}
	t.button_styles[t.n_button_styles] = {id = id, style = style}
	t.n_button_styles += 1
	return true
}

target_add_text_family :: proc(t: ^Target, id: dagda.Object_Id, family: string) -> bool {
	if len(family) == 0 {
		return true
	}
	if t.n_text_families >= len(t.text_families) {
		t.overflow = true
		return false
	}
	t.text_families[t.n_text_families] = {id = id, family = family}
	t.n_text_families += 1
	return true
}

target_add_selectable :: proc(t: ^Target, id: dagda.Object_Id) -> bool {
	if t.n_selectable >= len(t.selectable) {
		t.overflow = true
		return false
	}
	t.selectable[t.n_selectable] = id
	t.n_selectable += 1
	return true
}

target_add_wrap :: proc(t: ^Target, id: dagda.Object_Id) -> bool {
	if t.n_wrap_targets >= len(t.wrap_targets) {
		t.overflow = true
		return false
	}
	t.wrap_targets[t.n_wrap_targets] = id
	t.n_wrap_targets += 1
	return true
}

target_add_styled_spans :: proc(t: ^Target, id: dagda.Object_Id, spans: []dagda.Text_Style_Span) -> bool {
	if len(spans) == 0 {
		return true
	}
	if t.n_styled_texts >= len(t.styled_texts) || t.n_spans + len(spans) > len(t.spans) {
		t.overflow = true
		return false
	}
	start := t.n_spans
	copy(t.spans[start:start + len(spans)], spans)
	t.n_spans += len(spans)
	t.styled_texts[t.n_styled_texts] = {id = id, spans = t.spans[start:t.n_spans]}
	t.n_styled_texts += 1
	return true
}

target_add_scroll :: proc(t: ^Target, sc: dagda.Scroll_Container) -> bool {
	if t.n_scroll_containers >= len(t.scroll_containers) {
		t.overflow = true
		return false
	}
	t.scroll_containers[t.n_scroll_containers] = sc
	t.n_scroll_containers += 1
	return true
}

target_alloc_child_slice :: proc(t: ^Target, ids: []dagda.Object_Id) -> []dagda.Object_Id {
	if len(ids) == 0 {
		return nil
	}
	if t.n_child_ids + len(ids) > len(t.child_ids) {
		t.overflow = true
		return nil
	}
	start := t.n_child_ids
	copy(t.child_ids[start:start + len(ids)], ids)
	t.n_child_ids += len(ids)
	return t.child_ids[start:t.n_child_ids]
}

target_fmt_text :: proc(t: ^Target, format: string, args: ..any) -> string {
	buf := t.text[t.text_side]
	if t.text_used >= len(buf) {
		t.overflow = true
		return ""
	}
	s := fmt.bprintf(buf[t.text_used:], format, ..args)
	t.text_used += len(s)
	return s
}

// part_id derives a deterministic 64-bit sub-element ID from owner and part
// using SplitMix64, avoiding collisions with sequential app or line IDs.
part_id :: proc(owner: dagda.Object_Id, part: u64) -> dagda.Object_Id {
	z := u64(owner) + 0x9E37_79B9_7F4A_7C15 * (part + 1)
	z = (z ~ (z >> 30)) * 0xBF58_476D_1CE4_E5B9
	z = (z ~ (z >> 27)) * 0x94D0_49BB_1331_11EB
	return dagda.Object_Id(z ~ (z >> 31))
}
