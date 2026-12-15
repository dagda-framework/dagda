// inline-links demonstrates inline links, @mentions, #channels, strikethrough,
// and inline image runs in styled text (#342), across both selectable read-only
// labels and editable fields.
package main

import "core:encoding/endian"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:strings"
import "core:unicode/utf8"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

HEADING_ID        :: dagda.Object_Id(1)
MSG_ID            :: dagda.Object_Id(10)
COMPOSER_ID       :: dagda.Object_Id(20)
STATUS_ID         :: dagda.Object_Id(30)
RESET_BTN_ID      :: dagda.Object_Id(40)

LINK_DOCS_ID      :: dagda.Object_Id(101)
MENTION_ALICE_ID  :: dagda.Object_Id(102)
CHANNEL_DESIGN_ID :: dagda.Object_Id(103)
MENTION_BOB_ID    :: dagda.Object_Id(104)

IMG_EMOJI_ID :: u64(500)
IMG_BADGE_ID :: u64(501)
IMG_ASYNC_ID :: u64(502)

MSG_TEXT           :: "Replaced old API - read Docs and ping @alice \uFFFC in #design \uFFFC \uFFFC!"
INITIAL_COMPOSER   :: "Draft for @bob \uFFFC - old note"

Demo_App :: struct {
	narrow:           bool,
	composer_text:    string,
	status_text:      string,
	status_buf:       [128]u8,
	docs_hits:        int,
	alice_hits:       int,
	design_hits:      int,
	bob_hits:         int,
	elements:         [5]dagda.Canvas_Element,
	selectable:       [1]dagda.Object_Id,
	editable:         [1]dagda.Object_Id,
	multiline:        [1]dagda.Object_Id,
	wrap:             [2]dagda.Object_Id,
	label_styles:     [3]dagda.Label_Style_Entry,
	msg_spans:        [1]dagda.Text_Style_Span,
	composer_spans:   [1]dagda.Text_Style_Span,
	styled:           [2]dagda.Styled_Text_Entry,
	links:            [4]dagda.Text_Link,
	inline_imgs:      [4]dagda.Inline_Image,
	images:           [3]sdlhost.Image_Source,
	emoji_rgba:       [24 * 24 * 4]u8,
	badge_rgba:       [32 * 18 * 4]u8,
	async_png:        []u8,
	a11y:             [3]sdlhost.Accessibility_Node,
	palette:          dagda.Palette,
}

// build_uncompressed_png writes a valid minimal RGBA8 PNG (40x20, 2:1 aspect)
// using stored zlib blocks so the example needs no external asset files while
// exercising #343 asynchronous worker PNG decode for an inline image.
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
	ihdr[8] = 8 // bit depth
	ihdr[9] = 6 // RGBA
	write_chunk(&out, {'I', 'H', 'D', 'R'}, ihdr[:])

	row_bytes := 1 + w * 4
	raw := make([]u8, h * row_bytes)
	defer delete(raw)
	for y in 0 ..< h {
		dst_off := y * row_bytes
		raw[dst_off] = 0 // filter: None
		copy(raw[dst_off + 1:dst_off + row_bytes], rgba[y * w * 4:(y + 1) * w * 4])
	}
	zlib := make([dynamic]u8, 0, len(raw) + 16)
	defer delete(zlib)
	append(&zlib, 0x78, 0x01) // zlib header (no compression)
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
	// 24x24 gold custom emoji square with a dark border and simple smile dots.
	for y in 0 ..< 24 {
		for x in 0 ..< 24 {
			off := (y * 24 + x) * 4
			r, g, b: u8 = 245, 196, 48
			if x == 0 || y == 0 || x == 23 || y == 23 {
				r, g, b = 180, 128, 20
			} else if (y >= 7 && y <= 10) && ((x >= 6 && x <= 9) || (x >= 14 && x <= 17)) {
				r, g, b = 36, 30, 18
			} else if y >= 15 && y <= 17 && x >= 7 && x <= 16 {
				r, g, b = 36, 30, 18
			}
			a.emoji_rgba[off + 0] = r
			a.emoji_rgba[off + 1] = g
			a.emoji_rgba[off + 2] = b
			a.emoji_rgba[off + 3] = 255
		}
	}
	// 32x18 bright cyan smooth-sampled inline badge.
	for y in 0 ..< 18 {
		for x in 0 ..< 32 {
			off := (y * 32 + x) * 4
			r, g, b: u8 = 36, 204, 232
			if x == 0 || y == 0 || x == 31 || y == 17 {
				r, g, b = 18, 128, 160
			}
			a.badge_rgba[off + 0] = r
			a.badge_rgba[off + 1] = g
			a.badge_rgba[off + 2] = b
			a.badge_rgba[off + 3] = 255
		}
	}
	// 40x20 (2:1) emerald PNG decoded asynchronously on a worker (#343).
	async_rgba := make([]u8, 40 * 20 * 4)
	defer delete(async_rgba)
	for y in 0 ..< 20 {
		for x in 0 ..< 40 {
			off := (y * 40 + x) * 4
			r, g, b: u8 = 46, 214, 132
			if x == 0 || y == 0 || x == 39 || y == 19 {
				r, g, b = 22, 132, 82
			}
			async_rgba[off + 0] = r
			async_rgba[off + 1] = g
			async_rgba[off + 2] = b
			async_rgba[off + 3] = 255
		}
	}
	a.async_png = build_uncompressed_png(40, 20, async_rgba)

	a.images = {
		{id = IMG_EMOJI_ID, format = .RGBA, width = 24, height = 24, bytes = a.emoji_rgba[:]},
		{id = IMG_BADGE_ID, format = .RGBA, width = 32, height = 18, bytes = a.badge_rgba[:], sampling = .Smooth},
		{id = IMG_ASYNC_ID, format = .PNG, bytes = a.async_png, sampling = .Smooth, async = true, placeholder = dagda.Color{140, 120, 200, 255}},
	}
}

sync_composer_runs :: proc(a: ^Demo_App) {
	// Keep composer's strikethrough, @bob entity, and inline emoji aligned to
	// current composer_text bytes.
	if idx := strings.index(a.composer_text, "old note"); idx >= 0 {
		a.composer_spans[0] = {
			start = idx,
			end   = idx + len("old note"),
			style = {strikethrough = true, color = dagda.Color{235, 110, 140, 255}},
		}
		a.styled[1] = {id = COMPOSER_ID, spans = a.composer_spans[:]}
	} else {
		a.styled[1] = {id = COMPOSER_ID}
	}

	if idx := strings.index(a.composer_text, "@bob"); idx >= 0 {
		a.links[3] = {
			id          = COMPOSER_ID,
			start       = idx,
			end         = idx + len("@bob"),
			action_id   = MENTION_BOB_ID,
			role        = "composer.mention.bob",
			kind        = .Entity,
			style       = {color = dagda.Color{130, 232, 168, 255}, bold = true, background = dagda.Color{32, 66, 52, 255}},
			hover_style = {underline = true},
		}
	} else {
		a.links[3] = {}
	}

	if idx := strings.index(a.composer_text, "\uFFFC"); idx >= 0 {
		a.inline_imgs[3] = {id = COMPOSER_ID, start = idx, end = idx + len("\uFFFC"), image_id = IMG_EMOJI_ID}
	} else {
		a.inline_imgs[3] = {}
	}
}

demo_init :: proc(a: ^Demo_App, narrow: bool) {
	a.narrow = narrow
	a.composer_text = strings.clone(INITIAL_COMPOSER)
	a.status_text = fmt.bprintf(a.status_buf[:], "Ready")
	build_demo_images(a)

	a.selectable = {MSG_ID}
	a.editable = {COMPOSER_ID}
	a.multiline = {COMPOSER_ID}
	a.wrap = {MSG_ID, COMPOSER_ID}
	a.label_styles = {
		{id = HEADING_ID, style = {box = .None, align = .Left, valign = .Middle, font_size = 22}},
		{id = MSG_ID, style = {align = .Left, valign = .Top, font_size = 18}},
		{id = STATUS_ID, style = {align = .Left, valign = .Middle, font_size = 15, color = dagda.Color{195, 208, 226, 255}}},
	}

	// Strikethrough on "old API" in MSG_TEXT.
	old_idx := strings.index(MSG_TEXT, "old API")
	a.msg_spans[0] = {
		start = old_idx,
		end   = old_idx + len("old API"),
		style = {strikethrough = true, color = dagda.Color{245, 72, 196, 255}},
	}
	a.styled[0] = {id = MSG_ID, spans = a.msg_spans[:]}

	msg := MSG_TEXT
	docs_idx := strings.index(msg, "Docs")
	alice_idx := strings.index(msg, "@alice")
	design_idx := strings.index(msg, "#design")
	emoji_idx := strings.index(msg, "\uFFFC")
	badge_idx := emoji_idx + len("\uFFFC") + strings.index(msg[emoji_idx + len("\uFFFC"):], "\uFFFC")
	async_idx := badge_idx + len("\uFFFC") + strings.index(msg[badge_idx + len("\uFFFC"):], "\uFFFC")

	a.links[0] = {
		id          = MSG_ID,
		start       = docs_idx,
		end         = docs_idx + len("Docs"),
		action_id   = LINK_DOCS_ID,
		role        = "msg.link.docs",
		kind        = .Link,
		style       = {color = dagda.Color{104, 184, 255, 255}, underline = true},
		hover_style = {color = dagda.Color{255, 224, 112, 255}, underline = true},
	}
	a.links[1] = {
		id          = MSG_ID,
		start       = alice_idx,
		end         = alice_idx + len("@alice"),
		action_id   = MENTION_ALICE_ID,
		role        = "msg.mention.alice",
		kind        = .Entity,
		style       = {color = dagda.Color{130, 232, 168, 255}, bold = true, background = dagda.Color{32, 66, 52, 255}},
		hover_style = {underline = true, background = dagda.Color{46, 92, 72, 255}},
	}
	a.links[2] = {
		id          = MSG_ID,
		start       = design_idx,
		end         = design_idx + len("#design"),
		action_id   = CHANNEL_DESIGN_ID,
		role        = "msg.channel.design",
		kind        = .Entity,
		style       = {color = dagda.Color{194, 162, 255, 255}, bold = true, background = dagda.Color{54, 42, 78, 255}},
		hover_style = {underline = true},
	}

	a.inline_imgs[0] = {id = MSG_ID, start = emoji_idx, end = emoji_idx + len("\uFFFC"), image_id = IMG_EMOJI_ID}
	a.inline_imgs[1] = {id = MSG_ID, start = badge_idx, end = badge_idx + len("\uFFFC"), image_id = IMG_BADGE_ID, width = 32, height = 18}
	a.inline_imgs[2] = {id = MSG_ID, start = async_idx, end = async_idx + len("\uFFFC"), image_id = IMG_ASYNC_ID}

	sync_composer_runs(a)

	a.a11y = {
		{id = HEADING_ID, role = .Heading, level = 1},
		{id = MSG_ID, name = "Channel message"},
		{id = COMPOSER_ID, name = "Message composer"},
	}
	a.palette = {
		field_selection = dagda.Color{58, 122, 214, 255},
	}
}

demo_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^Demo_App)(user_data)
	msg_w: f32 = a.narrow ? 210 : 560
	msg_h: f32 = a.narrow ? 132 : 124
	a.elements = {
		{info = {id = HEADING_ID, role = "doc.heading"}, kind = .Label, text = "Inline Links, Mentions & Runs", bounds = {20, 14, 560, 32}},
		{info = {id = MSG_ID, role = "msg.body"}, kind = .Label, text = MSG_TEXT, bounds = {20, 56, msg_w, msg_h}},
		{info = {id = COMPOSER_ID, role = "msg.composer"}, kind = .Label, text = a.composer_text, bounds = {20, 192, 560, 88}},
		{info = {id = STATUS_ID, role = "app.status"}, kind = .Label, text = a.status_text, bounds = {20, 294, 440, 40}},
		{info = {id = RESET_BTN_ID, role = "app.reset"}, kind = .Button, text = "Reset", bounds = {476, 294, 104, 40}},
	}
	return {size = {600, 354}, elements = a.elements[:]}
}

demo_commit :: proc(user_data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	a := (^Demo_App)(user_data)
	if id != COMPOSER_ID || !utf8.valid_string(text) || strings.contains_rune(text, '\r') {
		return false
	}
	delete(a.composer_text)
	a.composer_text = strings.clone(text)
	sync_composer_runs(a)
	return true
}

demo_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	a := (^Demo_App)(user_data)
	if action != .Activate {
		return false
	}
	switch id {
	case LINK_DOCS_ID:
		a.docs_hits += 1
		a.status_text = fmt.bprintf(a.status_buf[:], "Activated: docs https://dagda.dev (%d)", a.docs_hits)
		fmt.printf("ACTIVATE id=%d target=docs count=%d\n", u64(id), a.docs_hits)
		_ = os.flush(os.stdout)
		return true
	case MENTION_ALICE_ID:
		a.alice_hits += 1
		a.status_text = fmt.bprintf(a.status_buf[:], "Activated: @alice (%d)", a.alice_hits)
		fmt.printf("ACTIVATE id=%d target=alice count=%d\n", u64(id), a.alice_hits)
		_ = os.flush(os.stdout)
		return true
	case CHANNEL_DESIGN_ID:
		a.design_hits += 1
		a.status_text = fmt.bprintf(a.status_buf[:], "Activated: #design (%d)", a.design_hits)
		fmt.printf("ACTIVATE id=%d target=design count=%d\n", u64(id), a.design_hits)
		_ = os.flush(os.stdout)
		return true
	case MENTION_BOB_ID:
		a.bob_hits += 1
		a.status_text = fmt.bprintf(a.status_buf[:], "Activated: @bob (%d)", a.bob_hits)
		fmt.printf("ACTIVATE id=%d target=bob count=%d\n", u64(id), a.bob_hits)
		_ = os.flush(os.stdout)
		return true
	case RESET_BTN_ID:
		a.docs_hits = 0
		a.alice_hits = 0
		a.design_hits = 0
		a.bob_hits = 0
		delete(a.composer_text)
		a.composer_text = strings.clone(INITIAL_COMPOSER)
		sync_composer_runs(a)
		a.status_text = fmt.bprintf(a.status_buf[:], "Ready")
		return true
	}
	return false
}

main :: proc() {
	narrow := false
	host_args: [dynamic]string
	defer delete(host_args)
	for i := 1; i < len(os.args); i += 1 {
		if os.args[i] == "--narrow" {
			narrow = true
		} else {
			append(&host_args, os.args[i])
		}
	}
	opts, ok := sdlhost.parse_cli_args(host_args[:])
	if !ok {
		fmt.eprintln("usage: inline-links [--narrow] [--size WxH] [--socket <path>] [--control-stdin] [--snap <png>] [--tree <json>]")
		os.exit(2)
	}

	state: Demo_App
	demo_init(&state, narrow)
	defer delete(state.composer_text)
	defer delete(state.async_png)

	app := sdlhost.App{
		title                   = "Dagda — Inline Links, Mentions & Runs",
		width                   = 600,
		height                  = 354,
		user_data               = &state,
		canvas                  = demo_canvas,
		handle                  = demo_handle,
		text_edit               = {enabled = true, on_commit = demo_commit},
		editable_text_targets   = state.editable[:],
		multiline_text_targets  = state.multiline[:],
		wrap_text_targets       = state.wrap[:],
		selectable_text_targets = state.selectable[:],
		label_styles            = state.label_styles[:],
		styled_texts            = state.styled[:],
		text_links              = state.links[:],
		inline_images           = state.inline_imgs[:],
		images                  = state.images[:],
		accessibility_nodes     = state.a11y[:],
		palette                 = &state.palette,
	}

	fmt.println("READY")
	_ = os.flush(os.stdout)
	if code := sdlhost.run(app, opts); code != 0 {
		os.exit(code)
	}
}
