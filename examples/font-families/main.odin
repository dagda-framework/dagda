// font-families shows per-run and default font families (#219).
//
//   font.caption     editable "Caption credit": the field's default family
//                    is DejaVu Serif and a span sets "credit" (and anything
//                    typed after it) in DejaVu Sans
//   font.present     the same mixed caption, read-only (presentation)
//   font.ref.serif   editable reference, all DejaVu Serif (default family)
//   font.ref.sans    editable reference, all DejaVu Sans (default family)
//   font.missing     read-only, default family "No Such Family": UI font
//   font.ui          read-only, no family: the UI font
//
// Both families are registered from the DejaVu files in tests/fonts/dejavu
// (App.font_families), so the text looks the same on every machine; pass
// --fonts DIR to load them from elsewhere. Every element uses the same
// explicit size, so a word's pixels and caret steps can be compared between
// the mixed caption and the references.
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:unicode/utf8"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

CAPTION :: dagda.Object_Id(1)
PRESENT :: dagda.Object_Id(2)
REF_SERIF :: dagda.Object_Id(3)
REF_SANS :: dagda.Object_Id(4)
MISSING :: dagda.Object_Id(5)
UI :: dagda.Object_Id(6)

TEXT :: "Caption credit"
SIZE :: 28
SERIF :: "DejaVu Serif"
SANS :: "DejaVu Sans"

FONTS_DIR :: #directory + "/../../tests/fonts/dejavu/"

Field :: struct {
	id:     dagda.Object_Id,
	role:   string,
	text:   string, // owned
	family: string, // default family, "" for none
	split:  int,    // mixed fields: "credit" (in Sans) starts here; -1 otherwise
	y:      f32,
}

App_State :: struct {
	fields:   [6]Field,
	spans:    [6][2]dagda.Text_Style_Span,
	styled:   [6]dagda.Styled_Text_Entry,
	families: [6]sdlhost.Text_Family_Entry,
	editable: [3]dagda.Object_Id,
	elements: [6]dagda.Canvas_Element,
	fonts:    [2]sdlhost.Font_Family,
	paths:    [3]string,
}

state_init :: proc(s: ^App_State, dir: string) {
	s.fields = {
		{CAPTION, "font.caption", strings.clone(TEXT), SERIF, 8, 20},
		{PRESENT, "font.present", strings.clone(TEXT), SERIF, 8, 100},
		{REF_SERIF, "font.ref.serif", strings.clone(TEXT), SERIF, -1, 180},
		{REF_SANS, "font.ref.sans", strings.clone(TEXT), SANS, -1, 260},
		{MISSING, "font.missing", strings.clone(TEXT), "No Such Family", -1, 340},
		{UI, "font.ui", strings.clone(TEXT), "", -1, 420},
	}
	s.editable = {CAPTION, REF_SERIF, REF_SANS}
	s.paths = {
		strings.concatenate({dir, "DejaVuSerif.ttf"}),
		strings.concatenate({dir, "DejaVuSerif-Bold.ttf"}),
		strings.concatenate({dir, "DejaVuSans.ttf"}),
	}
	s.fonts = {
		{name = SERIF, regular = s.paths[0], bold = s.paths[1]},
		{name = SANS, regular = s.paths[2]},
	}
}

state_destroy :: proc(s: ^App_State) {
	for f in s.fields { delete(f.text) }
	for p in s.paths { delete(p) }
}

// The Sans span follows edits: text inserted or removed before it moves it.
on_commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	s := (^App_State)(user_data)
	for &f in s.fields {
		if f.id != id || !utf8.valid_string(new_text) || new_text == f.text {
			continue
		}
		if f.split >= 0 {
			common := 0
			for common < len(f.text) && common < len(new_text) && f.text[common] == new_text[common] {
				common += 1
			}
			if common < f.split {
				f.split = max(common, f.split + len(new_text) - len(f.text))
			}
			f.split = clamp(f.split, 0, len(new_text))
		}
		delete(f.text)
		f.text = strings.clone(new_text)
		fmt.printf("COMMIT id=%d text=%s\n", u64(id), f.text)
		_ = os.flush(os.stdout)
		return true
	}
	return false
}

canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^App_State)(user_data)
	for &f, i in s.fields {
		n := 0
		if len(f.text) > 0 {
			s.spans[i][n] = {start = 0, end = len(f.text), style = {font_size = SIZE}}
			n += 1
		}
		if f.split >= 0 && f.split < len(f.text) {
			s.spans[i][n] = {start = f.split, end = len(f.text), style = {font_family = SANS}}
			n += 1
		}
		s.styled[i] = {id = f.id, spans = s.spans[i][:n]}
		s.families[i] = {id = f.id, family = f.family}
		s.elements[i] = {info = {id = f.id, role = f.role}, kind = .Label, text = f.text, bounds = {x = 20, y = f.y, width = 700, height = 64}}
	}
	return {size = {width = 740, height = 500}, elements = s.elements[:]}
}

main :: proc() {
	dir := FONTS_DIR
	host_args: [dynamic]string
	defer delete(host_args)
	for i := 1; i < len(os.args); i += 1 {
		if os.args[i] == "--fonts" && i + 1 < len(os.args) {
			i += 1
			dir = os.args[i]
			if !strings.has_suffix(dir, "/") { dir = strings.concatenate({dir, "/"}) }
		} else {
			append(&host_args, os.args[i])
		}
	}
	opts, ok := sdlhost.parse_cli_args(host_args[:])
	if !ok {
		fmt.eprintln("usage: font-families [--fonts DIR] [--size WxH] [--socket <path>] [--control-stdin] [--snap PNG] [--tree JSON]")
		os.exit(2)
	}
	s: App_State
	state_init(&s, dir)
	defer state_destroy(&s)
	app := sdlhost.App{
		title                 = "Dagda — Font families",
		width                 = 740,
		height                = 500,
		user_data             = &s,
		canvas                = canvas,
		text_edit             = {enabled = true, on_commit = on_commit},
		editable_text_targets = s.editable[:],
		styled_texts          = s.styled[:],
		text_families         = s.families[:],
		font_families         = s.fonts[:],
	}
	fmt.println("READY")
	_ = os.flush(os.stdout)
	if code := sdlhost.run(app, opts); code != 0 {
		os.exit(code)
	}
}
