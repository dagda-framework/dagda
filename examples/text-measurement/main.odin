// text-measurement demonstrates the public text measurement API (#339):
// measuring plain single-line text, wrapped paragraphs, styled text with
// paragraph indents, RTL Arabic text, and emoji text inside App.canvas,
// sizing each bubble directly from the measured metrics.
//
// Toggle "Narrow / Wide" (or resize with --size) to re-measure and reflow
// every bubble live; system text_scale scales the font sizes and measurements
// together.
//
// stdout: READY on startup, then "MODE narrow" or "MODE wide" on toggle.
package main

import "core:fmt"
import "core:math"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

ID_HEADER       :: dagda.Object_Id(1)
ID_BUBBLE_PLAIN :: dagda.Object_Id(2)
ID_BUBBLE_STYLE :: dagda.Object_Id(3)
ID_BUBBLE_RTL   :: dagda.Object_Id(4)
ID_BUBBLE_EMOJI :: dagda.Object_Id(5)
ID_SUMMARY      :: dagda.Object_Id(6)
ID_TOGGLE       :: dagda.Object_Id(7)

DEFAULT_W :: f32(680)
DEFAULT_H :: f32(580)
MARGIN    :: f32(16)
GAP       :: f32(12)

PLAIN_TEXT :: "Dagda measures wrapped paragraphs through the shared shaper and bidi engine, so message bubbles grow to fit their text without guessing."
STYLE_TEXT :: "- Lead note: Styled spans with larger emphasis and italic words wrap with a hanging indent.\nSecond paragraph with its own left indent."
RTL_TEXT   :: "مرحبا بالعالم هذا نص عربي طويل يلتف على عدة أسطر داخل الفقاعة بدقة"
EMOJI_TEXT :: "Release check 😀🚀🌍 — emoji and ZWJ sequences 👩‍💻 measure and wrap identically to painted labels."

App_State :: struct {
	narrow:       bool,
	summary_buf:  [128]u8,
	elements:     [7]dagda.Canvas_Element,
	label_styles: [6]dagda.Label_Style_Entry,
	styled_spans: [3]dagda.Text_Style_Span,
	styled_list:  [1]dagda.Styled_Text_Entry,
	indents:      [2]dagda.Paragraph_Indent,
	wrap_ids:     [4]dagda.Object_Id,
}

build_canvas :: proc(ud: rawptr) -> dagda.Canvas {
	st := (^App_State)(ud)
	vp, has_vp := sdlhost.current_viewport()
	win := has_vp ? vp : dagda.Size{DEFAULT_W, DEFAULT_H}

	ts := sdlhost.system_appearance().text_scale
	title_px := 20 * ts
	body_px := 15 * ts
	note_px := 13 * ts

	// Place header and toggle button on one row if they fit, else stack cleanly.
	btn_w: f32 = 156
	btn_h: f32 = 36
	header_text := "Text Measurement (#339)"
	header_sz := sdlhost.measure_text(header_text, title_px)
	header_w := math.ceil(header_sz.width)
	row_avail := win.width - 2 * MARGIN

	st.elements[0] = {
		info   = {id = ID_HEADER, role = "header.title"},
		kind   = .Label,
		text   = header_text,
		bounds = {MARGIN, MARGIN, header_w, header_sz.height},
	}
	st.label_styles[0] = {
		id    = ID_HEADER,
		style = {box = .None, inset = 0, font_size = title_px, align = .Left, valign = .Middle},
	}

	y: f32
	if header_w + GAP + btn_w <= row_avail {
		st.elements[6] = {
			info   = {id = ID_TOGGLE, role = "controls.toggle_width"},
			kind   = .Button,
			text   = st.narrow ? "Wide bubbles" : "Narrow bubbles",
			bounds = {win.width - MARGIN - btn_w, MARGIN, btn_w, btn_h},
		}
		y = MARGIN + max(header_sz.height, btn_h) + GAP
	} else {
		btn_y := MARGIN + header_sz.height + 8
		st.elements[6] = {
			info   = {id = ID_TOGGLE, role = "controls.toggle_width"},
			kind   = .Button,
			text   = st.narrow ? "Wide bubbles" : "Narrow bubbles",
			bounds = {MARGIN, btn_y, btn_w, btn_h},
		}
		y = btn_y + btn_h + GAP
	}

	// Column width for bubbles (narrow mode caps at 280pt so lines visibly wrap more).
	col_w := max(win.width - 2 * MARGIN, 120)
	bubble_w := st.narrow ? min(col_w, f32(280)) : min(col_w, f32(560))
	inner_w := max(bubble_w - 2 * sdlhost.LABEL_INSET, 60)

	// 1. Plain wrapped bubble.
	m_plain, _ := sdlhost.measure_text_metrics(PLAIN_TEXT, body_px, inner_w)
	plain_h := m_plain.size.height + 24
	st.elements[1] = {
		info   = {id = ID_BUBBLE_PLAIN, role = "bubble.plain"},
		kind   = .Label,
		text   = PLAIN_TEXT,
		bounds = {MARGIN, y, bubble_w, plain_h},
	}
	st.label_styles[1] = {
		id    = ID_BUBBLE_PLAIN,
		style = {font_size = body_px, align = .Left, valign = .Top},
	}
	y += plain_h + GAP

	// 2. Styled + hanging-indent wrapped bubble.
	st.styled_spans = {
		{start = 2, end = 12, style = {bold = true, color = dagda.Color{255, 214, 110, 255}}},
		{start = 31, end = 46, style = {font_size = 19 * ts, bold = true, color = dagda.Color{130, 220, 255, 255}}},
		{start = 51, end = 63, style = {italic = true}},
	}
	st.styled_list = {
		{id = ID_BUBBLE_STYLE, spans = st.styled_spans[:]},
	}
	st.indents = {
		{id = ID_BUBBLE_STYLE, paragraph = 0, left = 24, first_line = -12},
		{id = ID_BUBBLE_STYLE, paragraph = 1, left = 24, first_line = 0},
	}
	m_style, _ := sdlhost.measure_styled_text(STYLE_TEXT, body_px, st.styled_list[0], st.indents[:], inner_w)
	style_h := m_style.size.height + 24
	st.elements[2] = {
		info   = {id = ID_BUBBLE_STYLE, role = "bubble.styled"},
		kind   = .Label,
		text   = STYLE_TEXT,
		bounds = {MARGIN, y, bubble_w, style_h},
	}
	st.label_styles[2] = {
		id    = ID_BUBBLE_STYLE,
		style = {font_size = body_px, align = .Left, valign = .Top},
	}
	y += style_h + GAP

	// 3. RTL wrapped bubble.
	m_rtl, _ := sdlhost.measure_text_metrics(RTL_TEXT, body_px, inner_w)
	rtl_h := m_rtl.size.height + 24
	st.elements[3] = {
		info   = {id = ID_BUBBLE_RTL, role = "bubble.rtl"},
		kind   = .Label,
		text   = RTL_TEXT,
		bounds = {MARGIN, y, bubble_w, rtl_h},
	}
	st.label_styles[3] = {
		id    = ID_BUBBLE_RTL,
		style = {font_size = body_px, align = .Right, valign = .Top},
	}
	y += rtl_h + GAP

	// 4. Emoji wrapped bubble.
	m_emoji, _ := sdlhost.measure_text_metrics(EMOJI_TEXT, body_px, inner_w)
	emoji_h := m_emoji.size.height + 24
	st.elements[4] = {
		info   = {id = ID_BUBBLE_EMOJI, role = "bubble.emoji"},
		kind   = .Label,
		text   = EMOJI_TEXT,
		bounds = {MARGIN, y, bubble_w, emoji_h},
	}
	st.label_styles[4] = {
		id    = ID_BUBBLE_EMOJI,
		style = {font_size = body_px, align = .Left, valign = .Top},
	}
	y += emoji_h + GAP

	// 5. Summary line reporting line counts and first-line baseline.
	summary := fmt.bprintf(
		st.summary_buf[:],
		"Lines: plain=%d styled=%d rtl=%d emoji=%d | baseline=%.1f | scale=%.2f",
		m_plain.line_count,
		m_style.line_count,
		m_rtl.line_count,
		m_emoji.line_count,
		m_style.baseline,
		ts,
	)
	sum_sz := sdlhost.measure_text(summary, note_px)
	st.elements[5] = {
		info   = {id = ID_SUMMARY, role = "status.summary"},
		kind   = .Label,
		text   = summary,
		bounds = {MARGIN, y, math.ceil(sum_sz.width), sum_sz.height},
	}
	st.label_styles[5] = {
		id    = ID_SUMMARY,
		style = {box = .None, inset = 0, font_size = note_px, align = .Left, valign = .Middle, color = dagda.Color{170, 185, 210, 255}},
	}

	canvas_h := max(win.height, y + sum_sz.height + MARGIN)
	return {size = {width = win.width, height = canvas_h}, elements = st.elements[:]}
}

handle_action :: proc(ud: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if id == ID_TOGGLE && action == .Activate {
		st := (^App_State)(ud)
		st.narrow = !st.narrow
		fmt.printf("MODE %s\n", st.narrow ? "narrow" : "wide")
		_ = os.flush(os.stdout)
		return true
	}
	return false
}

on_ready :: proc(ud: rawptr, h: sdlhost.Rebuild_Handle) {
	fmt.println("READY")
	_ = os.flush(os.stdout)
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		fmt.eprintln("usage: text-measurement [--size WxH] [--socket PATH] [--snap PNG] [--tree JSON] [--final-frame DIR]")
		os.exit(2)
	}
	st := App_State{
		wrap_ids = {ID_BUBBLE_PLAIN, ID_BUBBLE_STYLE, ID_BUBBLE_RTL, ID_BUBBLE_EMOJI},
	}
	os.exit(sdlhost.run({
		title             = "Dagda — Text Measurement",
		width             = i32(DEFAULT_W),
		height            = i32(DEFAULT_H),
		user_data         = &st,
		canvas            = build_canvas,
		handle            = handle_action,
		on_ready          = on_ready,
		label_styles      = st.label_styles[:],
		styled_texts      = st.styled_list[:],
		paragraph_indents = st.indents[:],
		wrap_text_targets = st.wrap_ids[:],
	}, opts))
}
