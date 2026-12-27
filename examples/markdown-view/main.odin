// markdown-view demonstrates Dagda's native, selectable, inspectable,
// virtualized Markdown view (#408), covering every CommonMark + GFM construct:
// headings, paragraphs, emphasis, inline code, links, raw HTML as literal text,
// nested block quotes, nested ordered/unordered/task lists, fenced & indented
// code blocks, GFM tables, thematic breaks, and block/inline images through
// Dagda's image loader.
package main

import "core:encoding/endian"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import "dagda:dagda"
import md "dagda:dagda/markdown"
import mdview "dagda:dagda/markdown/view"
import "dagda:dagda/sdlhost"

DOC_ID :: dagda.Object_Id(1000)

ID_TOOLBAR_BG :: dagda.Object_Id(10)
ID_STATUS     :: dagda.Object_Id(11)
ID_THEME_BTN  :: dagda.Object_Id(12)
ID_MODE_BTN   :: dagda.Object_Id(13)
ID_COPYMD_BTN :: dagda.Object_Id(14)
ID_PREPEND_BTN :: dagda.Object_Id(15)
ID_PASTE_BG   :: dagda.Object_Id(20)
ID_PASTE_BOX  :: dagda.Object_Id(21)
ID_PASTE_CLR  :: dagda.Object_Id(22)

IMG_BANNER_ID :: u64(9001)
IMG_BADGE_ID  :: u64(9002)
IMG_ICON_ID   :: u64(9003)

DEFAULT_W :: 760
DEFAULT_H :: 640

FIXTURE_MARKDOWN :: `# Dagda Markdown View

Welcome to **Dagda** *native* ***Markdown*** with ~~deprecated~~ styling, ` + "`inline_code`" + `, [Dagda Docs](https://dagda.dev/docs "Official Docs"), [Release Notes][rel], and <https://github.com/dagda-framework/dagda>. Status: ![ok](badge.png) and ![star](icon.svg). Offline: ![build chart](offline.png).

Raw HTML is literal text: <script>alert("xss")</script> and <b>not bold</b>.

## Quotes and Lists

> Native text selection works across every block in reading order.
>> Nested quotes indent cleanly with themed bars.

- Unordered item with *emphasis*
  - Nested bullet with ` + "`code`" + `
- [x] CommonMark + GFM parser
- [ ] Companion code view hook (#409)

1. Ordered step one
2. Ordered step two

### Fenced Code Block

` + "```odin\npackage main\n\nimport \"dagda:dagda/markdown\"\n\nmain :: proc() {\n    doc := markdown.parse(\"# Hello\")\n    defer markdown.document_destroy(&doc)\n}\n```" + `

    indented_code_line := 42

### Feature Matrix

| Construct | Alignment | Reference |
| :--- | :---: | ---: |
| Headings & Lists | Centered | [CommonMark](https://commonmark.org) |
| Tables & Tasks | Centered | GFM |

---

![Dagda Banner](banner.png "Generated PNG banner")

[rel]: https://dagda.dev/releases "Releases"
`

ICON_SVG :: `<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24"><rect x="2" y="2" width="20" height="20" rx="5" fill="#2563EB"/><circle cx="12" cy="12" r="5" fill="#FFFFFF"/></svg>`

Demo_App :: struct {
	mv:            mdview.View,
	scheme:        md.Scheme,
	copy_md:       bool,
	prepended:     bool,
	long_sections: int,
	source_owned:  string,

	status_buf:    [256]u8,
	status_text:   string,
	link_hits:     int,

	paste_text:    string,
	editable:      [1]dagda.Object_Id,
	multiline:     [1]dagda.Object_Id,
	button_styles: [5]dagda.Button_Style_Entry,

	banner_png:    []u8,
	badge_rgba:    [20 * 20 * 4]u8,
	images:        [3]sdlhost.Image_Source,
	font_families: [1]sdlhost.Font_Family,
	has_mono_font: bool,
}

find_monospace_font :: proc(a: ^Demo_App) {
	when ODIN_OS == .Darwin {
		candidates := [?]string{
			"/System/Library/Fonts/Supplemental/Courier New.ttf",
			"/System/Library/Fonts/SFNSMono.ttf",
			"/System/Library/Fonts/Menlo.ttc",
		}
		name := "Menlo"
	} else when ODIN_OS == .Windows {
		candidates := [?]string{
			"C:\\Windows\\Fonts\\consola.ttf",
			"C:\\Windows\\Fonts\\cour.ttf",
		}
		name := "Consolas"
	} else {
		candidates := [?]string{
			"/usr/share/fonts/truetype/liberation/LiberationMono-Regular.ttf",
			"/usr/share/fonts/liberation/LiberationMono-Regular.ttf",
			"/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
		}
		name := "Liberation Mono"
	}
	for p in candidates {
		if os.exists(p) {
			a.font_families[0] = {name = name, regular = p}
			a.has_mono_font = true
			return
		}
	}
}

build_uncompressed_png :: proc(w, h: int, rgba: []u8) -> []u8 {
	out := make([dynamic]u8, 0, w * h * 4 + 128)
	append(&out, 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n')
	put_be32 :: proc(dst: ^[dynamic]u8, v: u32) {
		buf: [4]u8
		endian.put_u32(buf[:], .Big, v)
		append(dst, ..buf[:])
	}
	write_chunk :: proc(dst: ^[dynamic]u8, tag: [4]u8, data: []u8) {
		put_be32(dst, u32(len(data)))
		start := len(dst^)
		append(dst, tag[0], tag[1], tag[2], tag[3])
		append(dst, ..data)
		crc := hash.crc32(dst^[start:])
		put_be32(dst, crc)
	}
	ihdr: [13]u8
	endian.put_u32(ihdr[0:4], .Big, u32(w))
	endian.put_u32(ihdr[4:8], .Big, u32(h))
	ihdr[8] = 8
	ihdr[9] = 6
	write_chunk(&out, {'I', 'H', 'D', 'R'}, ihdr[:])

	row_bytes := 1 + w * 4
	raw := make([]u8, h * row_bytes)
	defer delete(raw)
	for y in 0 ..< h {
		dst_off := y * row_bytes
		raw[dst_off] = 0
		copy(raw[dst_off + 1:dst_off + row_bytes], rgba[y * w * 4:(y + 1) * w * 4])
	}
	zlib := make([dynamic]u8, 0, len(raw) + 16)
	defer delete(zlib)
	append(&zlib, 0x78, 0x01)
	pos := 0
	for pos < len(raw) {
		chunk_len := min(len(raw) - pos, 65535)
		final_flag: u8 = (pos + chunk_len >= len(raw)) ? 1 : 0
		append(&zlib, final_flag)
		l16 := u16(chunk_len)
		nl16 := ~l16
		append(&zlib, u8(l16 & 0xff), u8(l16 >> 8), u8(nl16 & 0xff), u8(nl16 >> 8))
		append(&zlib, ..raw[pos:pos + chunk_len])
		pos += chunk_len
	}
	put_be32(&zlib, hash.adler32(raw))
	write_chunk(&out, {'I', 'D', 'A', 'T'}, zlib[:])
	write_chunk(&out, {'I', 'E', 'N', 'D'}, nil)
	return out[:]
}

build_demo_images :: proc(a: ^Demo_App) {
	// 240x64 gradient-striped banner PNG decoded through Dagda's PNG loader.
	bw, bh :: 240, 64
	rgba := make([]u8, bw * bh * 4)
	defer delete(rgba)
	for y in 0 ..< bh {
		for x in 0 ..< bw {
			off := (y * bw + x) * 4
			r, g, b: u8 = 36, 98, 210
			if x < 2 || y < 2 || x >= bw - 2 || y >= bh - 2 {
				r, g, b = 18, 56, 140
			} else if (x / 16 + y / 16) % 2 == 0 {
				r, g, b = 52, 124, 232
			}
			rgba[off + 0] = r
			rgba[off + 1] = g
			rgba[off + 2] = b
			rgba[off + 3] = 255
		}
	}
	a.banner_png = build_uncompressed_png(bw, bh, rgba)

	// 20x20 emerald badge for inline image.
	for y in 0 ..< 20 {
		for x in 0 ..< 20 {
			off := (y * 20 + x) * 4
			r, g, b: u8 = 34, 197, 94
			if x == 0 || y == 0 || x == 19 || y == 19 {
				r, g, b = 21, 128, 61
			}
			a.badge_rgba[off + 0] = r
			a.badge_rgba[off + 1] = g
			a.badge_rgba[off + 2] = b
			a.badge_rgba[off + 3] = 255
		}
	}

	a.images = {
		{id = IMG_BANNER_ID, format = .PNG, bytes = a.banner_png, sampling = .Smooth},
		{id = IMG_BADGE_ID, format = .RGBA, width = 20, height = 20, bytes = a.badge_rgba[:]},
		{id = IMG_ICON_ID, format = .SVG, bytes = transmute([]u8)string(ICON_SVG)},
	}
}

resolve_image :: proc(user_data: rawptr, src: string) -> (res: mdview.Image_Resolution, ok: bool) {
	_ = user_data
	switch src {
	case "banner.png":
		return {image_id = IMG_BANNER_ID, width = 240, height = 64}, true
	case "badge.png":
		return {image_id = IMG_BADGE_ID, width = 20, height = 20}, true
	case "icon.svg":
		return {image_id = IMG_ICON_ID, width = 20, height = 20}, true
	}
	return {}, false
}

build_long_markdown :: proc(sections: int) -> string {
	b: strings.Builder
	strings.builder_init(&b)
	strings.write_string(&b, FIXTURE_MARKDOWN)
	for i in 1 ..= sections {
		fmt.sbprintf(&b, "\n## Virtualized Section %d\n\nThis is paragraph **%d** with a [section link](https://dagda.dev/s/%d) and `code_%d`.\n", i, i, i, i)
	}
	return strings.to_string(b)
}

PREPEND_NOTICE :: "Prepended notice paragraph.\n\n"

apply_current_markdown :: proc(a: ^Demo_App) {
	base := a.long_sections > 0 ? build_long_markdown(a.long_sections) : ""
	defer delete(base)
	src := a.long_sections > 0 ? base : FIXTURE_MARKDOWN
	delete(a.source_owned)
	if a.prepended {
		a.source_owned = strings.concatenate({PREPEND_NOTICE, src})
		mdview.view_set_markdown(&a.mv, a.source_owned)
	} else if a.long_sections > 0 {
		a.source_owned = strings.clone(src)
		mdview.view_set_markdown(&a.mv, a.source_owned)
	} else {
		a.source_owned = ""
		mdview.view_set_markdown(&a.mv, FIXTURE_MARKDOWN)
	}
}

url_scheme_allowed :: proc(url: string) -> bool {
	return strings.has_prefix(url, "https://") ||
	       strings.has_prefix(url, "http://") ||
	       strings.has_prefix(url, "mailto:")
}

demo_build_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^Demo_App)(user_data)
	vp, ok := sdlhost.current_viewport()
	if !ok || vp.width <= 0 || vp.height <= 0 {
		vp = {DEFAULT_W, DEFAULT_H}
	}

	t := a.mv.theme
	bar_h := f32(44)
	foot_h := f32(52)
	doc_vp := dagda.Rect{x = 0, y = bar_h, width = vp.width, height = max(vp.height - bar_h - foot_h, 120)}

	mdview.view_begin(&a.mv, vp)

	// 1. Scrollable virtualized Markdown document.
	mdview.view_build_document(&a.mv, doc_vp)

	// 2. Top toolbar chrome.
	if mdview.view_emit_element(&a.mv, {
		info   = {id = ID_TOOLBAR_BG, role = "app.toolbar"},
		kind   = .Rectangle,
		bounds = {0, 0, vp.width, bar_h},
	}) {
		mdview.view_emit_graphic(&a.mv, {id = ID_TOOLBAR_BG, fill = t.surface, stroke = t.border, stroke_width = 1})
	}

	btn_style := dagda.Button_Style{
		fill          = t.sheet,
		hover         = t.selection,
		pressed       = t.selection,
		border        = t.border,
		text          = t.text,
		corner_radius = 4,
		font_size     = 13,
	}
	a.button_styles = {
		{id = ID_PREPEND_BTN, style = btn_style},
		{id = ID_THEME_BTN, style = btn_style},
		{id = ID_MODE_BTN, style = btn_style},
		{id = ID_COPYMD_BTN, style = btn_style},
		{id = ID_PASTE_CLR, style = btn_style},
	}

	status_w := max(vp.width - 462, 100)
	if mdview.view_emit_element(&a.mv, {
		info   = {id = ID_STATUS, role = "app.status"},
		kind   = .Label,
		text   = a.status_text,
		bounds = {12, 7, status_w, 30},
	}) {
		mdview.view_emit_label_style(&a.mv, {
			id    = ID_STATUS,
			style = {box = .None, align = .Left, valign = .Middle, inset = 4, font_size = 13, color = t.text},
		})
	}

	rx := vp.width - 442
	_ = mdview.view_emit_element(&a.mv, {
		info   = {id = ID_PREPEND_BTN, role = "app.prepend"},
		kind   = .Button,
		text   = a.prepended ? "Unprepend" : "Prepend",
		bounds = {rx, 7, 84, 30},
	})
	_ = mdview.view_emit_element(&a.mv, {
		info   = {id = ID_THEME_BTN, role = "app.theme"},
		kind   = .Button,
		text   = a.scheme == .Dark ? "Theme: Dark" : "Theme: Light",
		bounds = {rx + 90, 7, 108, 30},
	})
	_ = mdview.view_emit_element(&a.mv, {
		info   = {id = ID_MODE_BTN, role = "app.copy_mode"},
		kind   = .Button,
		text   = a.copy_md ? "Copy: MD" : "Copy: Plain",
		bounds = {rx + 204, 7, 112, 30},
	})
	_ = mdview.view_emit_element(&a.mv, {
		info   = {id = ID_COPYMD_BTN, role = "app.copy_md"},
		kind   = .Button,
		text   = "Copy as MD",
		bounds = {rx + 322, 7, 108, 30},
	})

	// 3. Bottom paste verification bar.
	fy := vp.height - foot_h
	if mdview.view_emit_element(&a.mv, {
		info   = {id = ID_PASTE_BG, role = "paste.bar"},
		kind   = .Rectangle,
		bounds = {0, fy, vp.width, foot_h},
	}) {
		mdview.view_emit_graphic(&a.mv, {id = ID_PASTE_BG, fill = t.surface, stroke = t.border, stroke_width = 1})
	}
	_ = mdview.view_emit_element(&a.mv, {
		info   = {id = ID_PASTE_BOX, role = "paste.box"},
		kind   = .Label,
		text   = a.paste_text,
		bounds = {12, fy + 8, max(vp.width - 108, 120), foot_h - 16},
	})
	_ = mdview.view_emit_element(&a.mv, {
		info   = {id = ID_PASTE_CLR, role = "paste.clear"},
		kind   = .Button,
		text   = "Clear",
		bounds = {vp.width - 88, fy + 10, 76, 32},
	})

	return mdview.view_end(&a.mv)
}

demo_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	a := (^Demo_App)(user_data)
	if action != .Activate {
		return false
	}
	if ev, ok := mdview.view_handle_link(&a.mv, id, action); ok {
		if !url_scheme_allowed(ev.url) {
			a.status_text = fmt.bprintf(a.status_buf[:], "Blocked unsafe URL scheme")
			return true
		}
		a.link_hits += 1
		a.status_text = fmt.bprintf(a.status_buf[:], "Link (%d): %s", a.link_hits, ev.url)
		fmt.printf("LINK_OPEN id=%d url=%s text=%s count=%d\n", u64(ev.action_id), ev.url, ev.text, a.link_hits)
		_ = os.flush(os.stdout)
		return true
	}
	switch id {
	case ID_PREPEND_BTN:
		a.prepended = !a.prepended
		apply_current_markdown(a)
		a.status_text = fmt.bprintf(a.status_buf[:], a.prepended ? "Prepended paragraph" : "Removed prepended paragraph")
		return true
	case ID_THEME_BTN:
		a.scheme = a.scheme == .Dark ? .Light : .Dark
		mdview.view_set_scheme(&a.mv, a.scheme)
		a.status_text = fmt.bprintf(a.status_buf[:], "Theme: %s", a.scheme == .Dark ? "dark" : "light")
		return true
	case ID_MODE_BTN:
		a.copy_md = !a.copy_md
		mdview.view_set_copy_mode(&a.mv, a.copy_md ? .Markdown : .Plain_Text)
		a.status_text = fmt.bprintf(a.status_buf[:], "Copy mode: %s", a.copy_md ? "markdown" : "plain")
		return true
	case ID_COPYMD_BTN:
		if mdview.view_copy_selection_as_markdown(&a.mv) {
			a.status_text = fmt.bprintf(a.status_buf[:], "Copied selection as Markdown")
		} else {
			a.status_text = fmt.bprintf(a.status_buf[:], "No selection to copy")
		}
		return true
	case ID_PASTE_CLR:
		delete(a.paste_text)
		a.paste_text = strings.clone("")
		return true
	}
	return false
}

demo_commit :: proc(user_data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	a := (^Demo_App)(user_data)
	if id != ID_PASTE_BOX || !utf8.valid_string(text) || strings.contains_rune(text, '\r') {
		return false
	}
	delete(a.paste_text)
	a.paste_text = strings.clone(text)
	return true
}

demo_label_copy :: proc(
	user_data: rawptr,
	ranges: []sdlhost.Label_Selection_Range,
	plain_text: string,
	allocator := context.allocator,
) -> (string, bool) {
	a := (^Demo_App)(user_data)
	return mdview.view_format_copy(&a.mv, ranges, plain_text, allocator)
}

demo_ready :: proc(user_data: rawptr, handle: sdlhost.Rebuild_Handle) {
	_ = user_data
	_ = handle
	fmt.println("READY")
	_ = os.flush(os.stdout)
}

main :: proc() {
	opts, app_argv, ok := sdlhost.parse_cli_args_split(os.args[1:])
	if !ok {
		fmt.eprintln("usage: markdown-view [host-flags...] [--theme light|dark] [--copy-markdown] [--long N]")
		os.exit(2)
	}

	scheme := md.Scheme.Dark
	copy_md := false
	long_n := 0

	for i := 0; i < len(app_argv); i += 1 {
		arg := app_argv[i]
		if arg == "--theme" && i + 1 < len(app_argv) {
			i += 1
			switch app_argv[i] {
			case "dark":  scheme = .Dark
			case "light": scheme = .Light
			case:
				fmt.eprintf("markdown-view: invalid --theme %q\n", app_argv[i])
				os.exit(2)
			}
			continue
		}
		if arg == "--copy-markdown" {
			copy_md = true
			continue
		}
		if arg == "--long" && i + 1 < len(app_argv) {
			i += 1
			n, parsed := strconv.parse_int(app_argv[i])
			if !parsed || n < 0 {
				fmt.eprintf("markdown-view: invalid --long %q\n", app_argv[i])
				os.exit(2)
			}
			long_n = n
			continue
		}
		fmt.eprintf("markdown-view: unknown argument %q\n", arg)
		os.exit(2)
	}

	a := new(Demo_App)

	a.scheme = scheme
	a.copy_md = copy_md
	a.long_sections = long_n
	a.paste_text = strings.clone("")
	a.status_text = fmt.bprintf(a.status_buf[:], "Ready")
	a.editable = {ID_PASTE_BOX}
	a.multiline = {ID_PASTE_BOX}

	build_demo_images(a)
	find_monospace_font(a)

	if !mdview.view_init(&a.mv, DOC_ID, scheme) {
		fmt.eprintln("markdown-view: failed to initialize view")
		os.exit(1)
	}
	mdview.view_set_copy_mode(&a.mv, copy_md ? .Markdown : .Plain_Text)
	mdview.view_set_image_resolver(&a.mv, resolve_image, a)

	apply_current_markdown(a)

	app := sdlhost.App{
		title                  = "Dagda — Markdown View",
		width                  = DEFAULT_W,
		height                 = DEFAULT_H,
		user_data              = a,
		canvas                 = demo_build_canvas,
		handle                 = demo_handle,
		on_ready               = demo_ready,
		text_edit              = {enabled = true, on_commit = demo_commit},
		editable_text_targets  = a.editable[:],
		multiline_text_targets = a.multiline[:],
		button_styles          = a.button_styles[:],
		images                 = a.images[:],
		font_families          = a.has_mono_font ? a.font_families[:] : nil,
		on_label_copy          = demo_label_copy,
	}
	mdview.view_attach(&a.mv, &app)

	code := sdlhost.run(app, opts)
	mdview.view_destroy(&a.mv)
	delete(a.source_owned)
	delete(a.paste_text)
	delete(a.banner_png)
	free(a)
	if code != 0 {
		os.exit(code)
	}
}
