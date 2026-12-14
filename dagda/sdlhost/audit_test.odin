#+test
package sdlhost

import "core:c"
import "core:encoding/json"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// #165: the final-frame audit measures text with the geometry the host
// paints it with, and reports each element's platform role and name.

@(private = "file")
AT_App :: struct {
	elements: [9]dagda.Canvas_Element,
}

LONG :: "A label far too long for its box"

// A 400x300 canvas pillarboxed into a 480x300 window (offset 40, scale 1).
@(private = "file")
at_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^AT_App)(user_data)
	a.elements = {
		{info = {id = 1, role = "fits"}, kind = .Label, text = "Hi", bounds = {20, 20, 200, 40}},
		{info = {id = 2, role = "spills"}, kind = .Label, text = LONG, bounds = {20, 70, 80, 40}},
		{info = {id = 3, role = "cut"}, kind = .Label, text = LONG, bounds = {20, 120, 80, 40}},
		// Fits as plain 24-point text; its span's 48-point size does not.
		{info = {id = 4, role = "rich"}, kind = .Label, text = "Paid in full", bounds = {220, 20, 170, 40}},
		{info = {id = 5, role = "field"}, kind = .Label, text = LONG, bounds = {220, 70, 60, 40}},
		{info = {id = 6, role = "blank"}, kind = .Button, text = "", bounds = {220, 120, 80, 40}},
		{info = {id = 7, role = "mislabelled"}, kind = .Button, text = "Go", bounds = {220, 170, 80, 40}},
		{info = {id = 8, role = "edge"}, kind = .Label, text = "edge", bounds = {-30, 180, 80, 30}},
		{info = {id = 9, role = "wide_button"}, kind = .Button, text = LONG, bounds = {20, 230, 90, 40}},
	}
	return {size = {width = 400, height = 300}, elements = a.elements[:]}
}

@(private = "file")
at_find :: proc(elements: json.Array, id: i64) -> json.Object {
	for v in elements {
		o := v.(json.Object)
		if o["id"].(json.Integer) == id {
			return o
		}
	}
	return nil
}

@(private = "file")
at_num :: proc(v: json.Value) -> f64 {
	#partial switch x in v {
	case json.Integer: return f64(x)
	case json.Float:   return f64(x)
	}
	return 0
}

@(private = "file")
at_right :: proc(el: json.Object) -> f64 {
	return at_num(el["text_fit"].(json.Object)["overflow"].(json.Object)["right"])
}

@(test)
test_audit_measures_text_and_names :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(c.int(480), c.int(300), .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	renderer := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, renderer != nil) { return }
	defer sdl.DestroyRenderer(renderer)

	a: AT_App
	h: Host
	editable := [?]dagda.Object_Id{5}
	styles := [?]dagda.Label_Style_Entry{{id = 3, style = {align = .Left}}}
	spans := [?]dagda.Text_Style_Span{
		{start = 0, end = 4, style = {bold = true}},
		{start = 0, end = 12, style = {font_size = 48}},
		// Near-white on yellow (#291): measured, and far below 3:1.
		{start = 5, end = 7, style = {background = dagda.Color{255, 255, 0, 255}, color = dagda.Color{250, 250, 250, 255}}},
	}
	rich := [?]dagda.Styled_Text_Entry{{id = 4, spans = spans[:]}}
	nodes := [?]Accessibility_Node{{id = 5, name = "Notes"}, {id = 7, role = .Label, name = "Go"}}
	h.app = App{
		title = "Audit", width = 480, height = 300, user_data = &a, canvas = at_canvas,
		text_edit = {enabled = true}, editable_text_targets = editable[:],
		label_styles = styles[:], styled_texts = rich[:], accessibility_nodes = nodes[:],
	}
	h.viewport = {width = 480, height = 300}
	h.renderer = renderer
	h.menu.highlighted = -1
	if !testing.expect(t, font_init(&h.font)) { return }
	defer {
		font_destroy_textures(&h.font)
		font_destroy(&h.font)
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
		delete(h.label_styles)
		delete(h.styled_texts)
		delete(h.styled_text_spans)
		delete(h.styled_text_aligns)
	}
	if !testing.expect(t, host_rebuild_frame(&h)) { return }

	b: strings.Builder
	strings.builder_init(&b)
	defer strings.builder_destroy(&b)
	script := Final_Script_Status{path = "s.dtest", steps = 4, completed = 2, passed = false}
	if !testing.expect(t, write_audit(&h, &b, &script)) { return }
	v, err := json.parse(b.buf[:], parse_integers = true)
	if !testing.expectf(t, err == nil, "audit is not JSON: %v\n%s", err, strings.to_string(b)) { return }
	defer json.destroy_value(v)
	root := v.(json.Object)
	sc := root["script"].(json.Object)
	testing.expect_value(t, sc["completed"].(json.Integer), 2)
	testing.expect_value(t, sc["steps"].(json.Integer), 4)
	testing.expect_value(t, sc["passed"].(json.Boolean), false)
	els := root["elements"].(json.Array)

	fits := at_find(els, 1)
	testing.expect_value(t, fits["text_fit"].(json.Object)["intent"].(json.String), "fit")
	testing.expect(t, at_right(fits) == 0)

	// Unstyled: painted past its right edge. Styled: clipped at the
	// interior. Both are text that does not fit.
	for id in ([]i64{2, 3}) {
		el := at_find(els, id)
		fit := el["text_fit"].(json.Object)
		testing.expectf(t, at_right(el) > 100, "element %d overflows by %v", id, at_right(el))
		_, null := fit["clipped_by"].(json.Null)
		testing.expectf(t, null, "element %d overflows its own bounds, so nothing else is blamed", id)
	}
	// Rich text is measured through the styled layout, not skipped.
	rich_el := at_find(els, 4)
	testing.expect_value(t, rich_el["text_fit"].(json.Object)["intent"].(json.String), "fit")
	testing.expectf(t, at_right(rich_el) > 30, "rich label overflows by %v", at_right(rich_el))
	testing.expectf(t, at_num(rich_el["text_fit"].(json.Object)["px"]) == 48, "rich label measured at its span's size, not %v", rich_el["text_fit"].(json.Object)["px"])
	// Its highlight is reported with the contrast verify checks (#291);
	// labels without highlights have no "highlights" key.
	hls := rich_el["highlights"].(json.Array)
	if testing.expect_value(t, len(hls), 1) {
		hl := hls[0].(json.Object)
		testing.expect_value(t, hl["start"].(json.Integer), 5)
		testing.expect_value(t, hl["end"].(json.Integer), 7)
		testing.expect_value(t, at_num(hl["required"]), 3)
		testing.expectf(t, at_num(hl["contrast"]) < 1.2, "contrast %v", hl["contrast"])
		bg := hl["background"].(json.Object)
		testing.expect(t, bg["r"].(json.Integer) == 255 && bg["g"].(json.Integer) == 255 && bg["b"].(json.Integer) == 0)
	}
	_, fits_has := fits["highlights"]
	testing.expect(t, !fits_has)
	// An editable field scrolls: measured, but intentional.
	field := at_find(els, 5)
	testing.expect_value(t, field["text_fit"].(json.Object)["intent"].(json.String), "scrolls")
	testing.expect(t, at_right(field) > 0)
	testing.expect_value(t, field["a11y"].(json.Object)["name"].(json.String), "Notes")
	testing.expect_value(t, field["a11y"].(json.Object)["interactive"].(json.Boolean), true)
	// A button with no text has no name; one overridden to a label role is
	// interactive with a non-interactive role.
	blank := at_find(els, 6)["a11y"].(json.Object)
	testing.expect_value(t, blank["name"].(json.String), "")
	testing.expect_value(t, blank["interactive"].(json.Boolean), true)
	_, no_text := at_find(els, 6)["text_fit"].(json.Null)
	testing.expect(t, no_text)
	mis := at_find(els, 7)["a11y"].(json.Object)
	testing.expect_value(t, mis["role"].(json.String), "label")
	testing.expect_value(t, mis["interactive"].(json.Boolean), true)
	// Text inside its own bounds but cut by the canvas edge is clipped by
	// the canvas.
	edge := at_find(els, 8)["text_fit"].(json.Object)
	testing.expect_value(t, edge["clipped_by"].(json.String), "canvas")
	testing.expect(t, at_num(edge["overflow"].(json.Object)["left"]) > 0)
	// A button's label is measured with the button's own font size.
	testing.expect(t, at_right(at_find(els, 9)) > 100)
	testing.expect(t, at_num(at_find(els, 9)["text_fit"].(json.Object)["px"]) == 18)
}

@(test)
test_final_frame_cli_args :: proc(t: ^testing.T) {
	opts, ok := parse_cli_args({"--final-frame", "out"})
	testing.expect(t, ok && run_is_headless(opts) && opts.final_frame_dir == "out")
	opts, ok = parse_cli_args({"--final-frame", "out", "--script", "s.dtest", "--size", "360x400"})
	testing.expect(t, ok && !run_is_headless(opts), "with a script the files are written when it ends")
	for args in ([?][]string{
		{"--final-frame"}, {"--final-frame", ""},
		{"--final-frame", "o", "--socket", "s"}, {"--final-frame", "o", "--control-stdin"},
		{"--final-frame", "o", "--driver"}, {"--final-frame", "o", "--snap", "a.png"},
		{"--final-frame", "o", "--tree", "t.json"},
	}) {
		_, ok = parse_cli_args(args)
		testing.expectf(t, !ok, "%v is refused", args)
	}
}

@(test)
test_final_frame_writes_three_files :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(c.int(480), c.int(300), .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	renderer := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, renderer != nil) { return }
	defer sdl.DestroyRenderer(renderer)
	a: AT_App
	h: Host
	h.app = App{title = "Audit", width = 480, height = 300, user_data = &a, canvas = at_canvas}
	h.viewport = {width = 480, height = 300}
	h.renderer = renderer
	h.menu.highlighted = -1
	if !testing.expect(t, font_init(&h.font)) { return }
	defer {
		font_destroy_textures(&h.font)
		font_destroy(&h.font)
		text_edit_destroy(&h.text_edit)
		dagda.frame_destroy(&h.driver_frame)
		dagda.frame_destroy(&h.frame)
	}
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	// A directory of its own: a fixed name collided when two suite runs
	// shared the machine (#333).
	tmp, terr := os.make_directory_temp("", "dagda-final-frame-*", context.temp_allocator)
	if !testing.expect(t, terr == nil) { return }
	defer os.remove_all(tmp)
	dir := strings.concatenate({tmp, "/nested"}, context.temp_allocator)
	testing.expect(t, host_write_final_frame(&h, dir))
	for name in ([]string{"frame.png", "tree.json", "audit.json"}) {
		p := strings.concatenate({dir, "/", name}, context.temp_allocator)
		data, err := os.read_entire_file(p, context.temp_allocator)
		testing.expectf(t, err == nil && len(data) > 0, "%s written", name)
	}
}
