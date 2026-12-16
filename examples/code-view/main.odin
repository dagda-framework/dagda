// code-view demonstrates Dagda's read-only syntax-highlighted code and diff
// view (#409):
//   - Highlighted file with monospace font, sticky line-number gutter, current-
//     line highlight, horizontal scroll / soft wrap, and selection/copy that
//     never includes the gutter.
//   - 100,000-line virtualised file with jump-to-line-50000 and single-line
//     incremental edit (re-lexes only 1 line).
//   - Diff mode (two-text diff with word-level highlights and expandable
//     collapsed regions, plus unified patch mode) in Unified or Side-by-Side
//     layout, in both dark and light themes.
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:unicode/utf8"
import "dagda:dagda"
import "dagda:dagda/codeview"
import "dagda:dagda/controls"
import "dagda:dagda/highlight"
import "dagda:dagda/sdlhost"

CANVAS_W :: f32(920)
CANVAS_H :: f32(600)

VIEW_RECT :: dagda.Rect{x = 12, y = 76, width = 896, height = 446}

// Stable element IDs.
ID_MODE_CODE    :: dagda.Object_Id(1)
ID_MODE_LARGE   :: dagda.Object_Id(2)
ID_MODE_DIFF    :: dagda.Object_Id(3)
ID_DIFF_LAYOUT  :: dagda.Object_Id(4)
ID_TOGGLE_WRAP  :: dagda.Object_Id(5)
ID_TOGGLE_THEME :: dagda.Object_Id(6)
ID_EDIT_LINE    :: dagda.Object_Id(7)
ID_JUMP_50K     :: dagda.Object_Id(8)
ID_STATUS       :: dagda.Object_Id(10)
ID_PASTE        :: dagda.Object_Id(20)
ID_CLEAR_PASTE  :: dagda.Object_Id(21)
ID_CODE_VIEW    :: dagda.Object_Id(1000)

SAMPLE_ODIN :: `package main

import "core:fmt"
/* Multi-line block comment
   /* nested comment carried across lines */
   closes cleanly below */

MAX_ITEMS :: 1024

@(private = "file")
format_banner :: proc(name: string, count: int) -> string {
	raw := ` + "`" + `multi-line raw string
continues onto the next line` + "`" + `
	// A deliberately long line to exercise horizontal scrolling while the line-number gutter stays pinned on the left edge of the viewport!
	_ = raw
	return fmt.tprintf("Hello %s (%d items)", name, count)
}

main :: proc() {
	enabled := true
	if enabled {
		fmt.println(format_banner("Dagda", 42))
	}
}
`

SAMPLE_DIFF_OLD :: `package server

import "core:fmt"

DEFAULT_PORT :: 8080

Config :: struct {
	host:    string,
	port:    int,
	timeout: int,
}

make_config :: proc() -> Config {
	return Config{host = "localhost", port = 8080, timeout = 30}
}

step_01 :: proc() -> int { return 1 }
step_02 :: proc() -> int { return 2 }
step_03 :: proc() -> int { return 3 }
step_04 :: proc() -> int { return 4 }
step_05 :: proc() -> int { return 5 }
step_06 :: proc() -> int { return 6 }
step_07 :: proc() -> int { return 7 }
step_08 :: proc() -> int { return 8 }
step_09 :: proc() -> int { return 9 }
step_10 :: proc() -> int { return 10 }
step_11 :: proc() -> int { return 11 }
step_12 :: proc() -> int { return 12 }
step_13 :: proc() -> int { return 13 }
step_14 :: proc() -> int { return 14 }
step_15 :: proc() -> int { return 15 }
step_16 :: proc() -> int { return 16 }

greet :: proc(target: string) {
	fmt.printf("hello world from %s\n", target)
}
`

SAMPLE_DIFF_NEW :: `package server

import "core:fmt"

DEFAULT_PORT :: 9090

Config :: struct {
	host:    string,
	port:    int,
	timeout: int,
}

make_config :: proc() -> Config {
	return Config{host = "127.0.0.1", port = 9090, timeout = 60}
}

step_01 :: proc() -> int { return 1 }
step_02 :: proc() -> int { return 2 }
step_03 :: proc() -> int { return 3 }
step_04 :: proc() -> int { return 4 }
step_05 :: proc() -> int { return 5 }
step_06 :: proc() -> int { return 6 }
step_07 :: proc() -> int { return 7 }
step_08 :: proc() -> int { return 8 }
step_09 :: proc() -> int { return 9 }
step_10 :: proc() -> int { return 10 }
step_11 :: proc() -> int { return 11 }
step_12 :: proc() -> int { return 12 }
step_13 :: proc() -> int { return 13 }
step_14 :: proc() -> int { return 14 }
step_15 :: proc() -> int { return 15 }
step_16 :: proc() -> int { return 16 }

greet :: proc(target: string) {
	fmt.printf("hello dagda from %s\n", target)
}
`

SAMPLE_PATCH :: `--- a/counter.odin
+++ b/counter.odin
@@ -1,6 +1,7 @@
 package main
 
 main :: proc() {
-	count := 0
+	count := 1
+	fmt.println("ready", count)
 }
`

Demo_Mode :: enum u8 {
	Code,
	Large,
	Diff,
	Patch,
}

Demo_App :: struct {
	demo_mode:    Demo_Mode,
	scheme:       controls.Scheme,
	tokens:       controls.Tokens,
	palette:      dagda.Palette,
	language:     string,
	edit_counter: int,

	cv:           codeview.Code_View,
	target:       codeview.Target,
	large_source: string, // generated lazily on first switch to Large mode

	paste_text:   string,
	editable:     [1]dagda.Object_Id,
	multiline:    [1]dagda.Object_Id,
	status_buf:   [192]u8,
}

ensure_large_source :: proc(a: ^Demo_App) -> string {
	if len(a.large_source) > 0 {
		return a.large_source
	}
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, 100_000 * 64)
	for i in 0 ..< 100_000 {
		switch i % 4 {
		case 0:
			fmt.sbprintf(&b, "item_%06d :: proc(x: int) -> int {{ return x + %d }} // row %d\n", i, i, i + 1)
		case 1:
			fmt.sbprintf(&b, "\tlabel_%06d := \"entry-%d\" // synthetic 100k line sample\n", i, i)
		case 2:
			fmt.sbprintf(&b, "\tif x > %d {{ return %d }}\n", i, i * 2)
		case 3:
			fmt.sbprintf(&b, "\tvalue_%06d: f64 = %d.5\n", i, i)
		}
	}
	a.large_source = strings.to_string(b)
	return a.large_source
}

apply_scheme :: proc(a: ^Demo_App, scheme: controls.Scheme) {
	a.scheme = scheme
	a.tokens = controls.tokens(scheme)
	a.palette = controls.palette_of(a.tokens)
	codeview.set_theme(&a.cv, a.tokens.code)
}

switch_mode :: proc(a: ^Demo_App, mode: Demo_Mode) {
	a.demo_mode = mode
	switch mode {
	case .Code:
		codeview.set_code(&a.cv, a.language, SAMPLE_ODIN)
		codeview.set_current_line(&a.cv, 2)
	case .Large:
		src := ensure_large_source(a)
		codeview.set_code(&a.cv, "odin", src)
		codeview.set_current_line(&a.cv, 0)
	case .Diff:
		codeview.set_diff_texts(&a.cv, "odin", SAMPLE_DIFF_OLD, SAMPLE_DIFF_NEW, context_lines = 2)
		codeview.set_current_line(&a.cv, -1)
	case .Patch:
		codeview.set_unified_diff(&a.cv, "odin", SAMPLE_PATCH)
		codeview.set_current_line(&a.cv, -1)
	}
	_ = sdlhost.scroll_set_offset(ID_CODE_VIEW, {0, 0})
}

build_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^Demo_App)(user_data)
	t := &a.target
	tok := a.tokens

	codeview.target_begin(t)

	// Toolbar buttons.
	Button_Def :: struct {
		id:     dagda.Object_Id,
		role:   string,
		label:  string,
		w:      f32,
		active: bool,
	}
	btns := [?]Button_Def{
		{ID_MODE_CODE, "demo.mode.code", "Code", 76, a.demo_mode == .Code},
		{ID_MODE_LARGE, "demo.mode.large", "100k Lines", 104, a.demo_mode == .Large},
		{ID_MODE_DIFF, "demo.mode.diff", "Diff", 70, a.demo_mode == .Diff || a.demo_mode == .Patch},
		{ID_DIFF_LAYOUT, "demo.diff.layout", a.cv.opts.diff_layout == .Side_By_Side ? "Unified" : "Side-by-Side", 118, a.cv.opts.diff_layout == .Side_By_Side},
		{ID_TOGGLE_WRAP, "demo.toggle.wrap", a.cv.opts.wrap ? "Wrap: On" : "Wrap: Off", 96, a.cv.opts.wrap},
		{ID_TOGGLE_THEME, "demo.toggle.theme", a.scheme == .Dark ? "Light" : "Dark", 76, a.scheme == .Light},
		{ID_EDIT_LINE, "demo.edit.line", "Edit 1L", 82, false},
		{ID_JUMP_50K, "demo.jump.50k", "Jump 50k", 94, false},
	}

	bx: f32 = 12
	for b in btns {
		_ = codeview.target_add_element(t, {
			info   = {id = b.id, role = b.role},
			kind   = .Button,
			text   = b.label,
			bounds = {bx, 10, b.w, 30},
		})
		_ = codeview.target_add_button_style(t, b.id, {
			fill          = b.active ? tok.accent : tok.control,
			hover         = b.active ? tok.accent_hover : tok.control_hover,
			pressed       = b.active ? tok.accent_pressed : tok.control_pressed,
			border        = b.active ? tok.accent : tok.border,
			text          = b.active ? tok.text_on_accent : tok.text,
			font_size     = 13,
			corner_radius = 5,
		})
		bx += b.w + 8
	}

	// Emit the code view itself first so last_visible_rows is up to date for status.
	codeview.emit(&a.cv, t, VIEW_RECT)

	mode_name := "code"
	switch a.demo_mode {
	case .Code:  mode_name = "code"
	case .Large: mode_name = "large"
	case .Diff:  mode_name = a.cv.opts.diff_layout == .Side_By_Side ? "diff-sbs" : "diff-unified"
	case .Patch: mode_name = "patch"
	}
	status := fmt.bprintf(
		a.status_buf[:],
		"mode=%s | lang=%s | rows=%d | visible=%d | wrap=%v | relexed=%d",
		mode_name,
		a.demo_mode == .Code ? a.language : "odin",
		codeview.line_count(&a.cv),
		a.cv.last_visible_rows,
		a.cv.opts.wrap,
		a.cv.doc.last_relexed_lines,
	)
	_ = codeview.target_add_element(t, {
		info   = {id = ID_STATUS, role = "demo.status"},
		kind   = .Label,
		text   = status,
		bounds = {12, 46, 896, 24},
	})
	_ = codeview.target_add_label_style(t, ID_STATUS, {
		box       = .None,
		color     = tok.text_muted,
		font_size = 12,
		align     = .Left,
		valign    = .Middle,
		inset     = 4,
	})

	// Paste target box for testing clipboard copy (verifying gutter is excluded).
	_ = codeview.target_add_element(t, {
		info   = {id = ID_PASTE, role = "paste.box"},
		kind   = .Label,
		text   = a.paste_text,
		bounds = {12, 532, 796, 56},
	})
	_ = codeview.target_add_element(t, {
		info   = {id = ID_CLEAR_PASTE, role = "paste.clear"},
		kind   = .Button,
		text   = "Clear",
		bounds = {816, 532, 92, 56},
	})
	_ = codeview.target_add_button_style(t, ID_CLEAR_PASTE, {
		fill          = tok.control,
		hover         = tok.control_hover,
		pressed       = tok.control_pressed,
		border        = tok.border,
		text          = tok.text,
		font_size     = 13,
		corner_radius = 5,
	})

	return codeview.target_end(t, {CANVAS_W, CANVAS_H})
}

on_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate {
		return false
	}
	a := (^Demo_App)(user_data)

	// Delegate collapsed diff hunk buttons through the one handler.
	if codeview.handle(&a.cv, id, action) {
		return true
	}

	switch id {
	case ID_MODE_CODE:
		switch_mode(a, .Code)
		return true
	case ID_MODE_LARGE:
		switch_mode(a, .Large)
		return true
	case ID_MODE_DIFF:
		switch_mode(a, .Diff)
		return true
	case ID_DIFF_LAYOUT:
		next: highlight.Diff_Layout = a.cv.opts.diff_layout == .Unified ? .Side_By_Side : .Unified
		codeview.set_diff_layout(&a.cv, next)
		return true
	case ID_TOGGLE_WRAP:
		codeview.set_wrap(&a.cv, !a.cv.opts.wrap)
		return true
	case ID_TOGGLE_THEME:
		apply_scheme(a, a.scheme == .Dark ? .Light : .Dark)
		return true
	case ID_EDIT_LINE:
		if a.cv.mode == .Code && codeview.line_count(&a.cv) > 0 {
			a.edit_counter += 1
			target_line := a.demo_mode == .Large ? 50_000 : 2
			if target_line >= codeview.line_count(&a.cv) {
				target_line = 0
			}
			// Ensure states up to target_line first so edit measures incremental cost cleanly.
			_ = highlight.doc_ensure_states_to(&a.cv.doc, min(target_line + 10, codeview.line_count(&a.cv) - 1))
			buf: [128]u8
			new_line := fmt.bprintf(buf[:], "edited_%d :: proc(x: int) -> int {{ return x + %d }} // edit #%d", target_line, a.edit_counter, a.edit_counter)
			_ = codeview.edit_line(&a.cv, target_line, new_line)
			return true
		}
		return false
	case ID_JUMP_50K:
		if codeview.line_count(&a.cv) > 50_000 {
			_ = sdlhost.scroll_to_row(ID_CODE_VIEW, 50_000, .Top)
			return true
		}
		return false
	case ID_CLEAR_PASTE:
		delete(a.paste_text)
		a.paste_text = strings.clone("")
		return true
	}
	return false
}

on_pointer :: proc(user_data: rawptr, ev: sdlhost.Pointer_Event) -> bool {
	a := (^Demo_App)(user_data)
	return codeview.handle_pointer(&a.cv, ev)
}

on_commit :: proc(user_data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	a := (^Demo_App)(user_data)
	if id != ID_PASTE || !utf8.valid_string(text) {
		return false
	}
	delete(a.paste_text)
	a.paste_text = strings.clone(text)
	return true
}

on_ready :: proc(user_data: rawptr, handle: sdlhost.Rebuild_Handle) {
	_ = user_data
	_ = handle
	fmt.println("READY")
	_ = os.flush(os.stdout)
}

main :: proc() {
	opts, app_argv, ok := sdlhost.parse_cli_args_split(os.args[1:])
	if !ok {
		fmt.eprintln("usage: code-view [host-flags...] [--mode code|large|diff|patch] [--diff-layout unified|side-by-side] [--wrap] [--no-gutter] [--theme dark|light] [--lang NAME]")
		os.exit(2)
	}

	start_mode := Demo_Mode.Code
	scheme := controls.Scheme.Dark
	diff_layout := highlight.Diff_Layout.Unified
	wrap := false
	show_gutter := true
	language := "odin"

	for i := 0; i < len(app_argv); i += 1 {
		arg := app_argv[i]
		if arg == "--mode" && i + 1 < len(app_argv) {
			i += 1
			switch app_argv[i] {
			case "code":  start_mode = .Code
			case "large": start_mode = .Large
			case "diff":  start_mode = .Diff
			case "patch": start_mode = .Patch
			case:
				fmt.eprintf("code-view: unknown --mode %q\n", app_argv[i])
				os.exit(2)
			}
			continue
		}
		if arg == "--diff-layout" && i + 1 < len(app_argv) {
			i += 1
			switch app_argv[i] {
			case "unified":      diff_layout = .Unified
			case "side-by-side": diff_layout = .Side_By_Side
			case:
				fmt.eprintf("code-view: unknown --diff-layout %q\n", app_argv[i])
				os.exit(2)
			}
			continue
		}
		if arg == "--theme" && i + 1 < len(app_argv) {
			i += 1
			switch app_argv[i] {
			case "dark":  scheme = .Dark
			case "light": scheme = .Light
			case:
				fmt.eprintf("code-view: unknown --theme %q\n", app_argv[i])
				os.exit(2)
			}
			continue
		}
		if arg == "--lang" && i + 1 < len(app_argv) {
			i += 1
			language = app_argv[i]
			continue
		}
		if arg == "--wrap" {
			wrap = true
			continue
		}
		if arg == "--no-gutter" {
			show_gutter = false
			continue
		}
		fmt.eprintf("code-view: unknown argument %q\n", arg)
		os.exit(2)
	}

	a := new(Demo_App)
	a.language = language
	a.paste_text = strings.clone("")
	a.editable = {ID_PASTE}
	a.multiline = {ID_PASTE}

	if !codeview.target_init(&a.target) {
		fmt.eprintln("code-view: failed to initialize target tables")
		free(a)
		os.exit(1)
	}

	cv_opts := codeview.default_options(dark = scheme == .Dark)
	cv_opts.wrap = wrap
	cv_opts.show_line_numbers = show_gutter
	cv_opts.diff_layout = diff_layout
	codeview.init(&a.cv, ID_CODE_VIEW, cv_opts)
	apply_scheme(a, scheme)
	switch_mode(a, start_mode)

	app := sdlhost.App{
		title                  = "Dagda — Code View",
		width                  = i32(CANVAS_W),
		height                 = i32(CANVAS_H),
		user_data              = a,
		canvas                 = build_canvas,
		handle                 = on_handle,
		on_pointer             = on_pointer,
		on_ready               = on_ready,
		text_edit              = {enabled = true, on_commit = on_commit},
		editable_text_targets  = a.editable[:],
		multiline_text_targets = a.multiline[:],
		palette                = &a.palette,
	}
	codeview.target_attach(&a.target, &app)

	code := sdlhost.run(app, opts)
	codeview.destroy(&a.cv)
	codeview.target_destroy(&a.target)
	delete(a.large_source)
	delete(a.paste_text)
	free(a)
	if code != 0 {
		os.exit(code)
	}
}
