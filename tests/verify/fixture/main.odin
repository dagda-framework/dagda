// Fixture for tests/verify/verify_test.py (#165): one small app whose defines
// turn on each failure `dagda verify` must catch.
//
//   (none)            passes: two tests reach different final states
//   EARLY_EXIT        the app exits 0 when Send is pressed, mid-script
//   UNNAMED           the Send button (an ID above 2^53) has no text, so no name
//   RICH_CLIP         a rich (one bold span) label too narrow for its text
//   BREAK_BUILD       a compile error
//   CORRUPT_PNG=N     after a normal run, damages its --final-frame frame.png:
//                     1 the PNG signature and "X", 2 cut inside IHDR,
//                     3 cut inside the image data, 4 without its IEND
package main

import "core:os"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

EARLY_EXIT  :: #config(EARLY_EXIT, false)
UNNAMED     :: #config(UNNAMED, false)
RICH_CLIP   :: #config(RICH_CLIP, false)
BREAK_BUILD :: #config(BREAK_BUILD, false)
CORRUPT_PNG :: #config(CORRUPT_PNG, 0)

STATUS :: dagda.Object_Id(1)
SEND   :: dagda.Object_Id(9007199254740999) // exact only as an integer, not as f64
NOW    :: dagda.Object_Id(3)
QUOTE  :: dagda.Object_Id(4)
RICH   :: dagda.Object_Id(5)

App_State :: struct {
	status:   string,
	elements: [5]dagda.Canvas_Element,
	spans:    [1]dagda.Text_Style_Span,
	rich:     [1]dagda.Styled_Text_Entry,
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^App_State)(data)
	s.elements = {
		{info = {id = STATUS, role = "fixture.status"}, kind = .Label, text = s.status, bounds = {20, 20, 360, 48}},
		{info = {id = SEND, role = "fixture.send"}, kind = .Button, text = UNNAMED ? "" : "Send", bounds = {20, 84, 160, 44}},
		{info = {id = NOW, role = "fixture.now"}, kind = .Button, text = "Now", bounds = {220, 84, 160, 44}},
		// Quotes, a backslash, braces, a percent sign and non-ASCII: the
		// report must stay valid JSON whatever an app's text holds.
		{info = {id = QUOTE, role = "fixture.\"quote\""}, kind = .Label, text = "\"hi\" \\ {x} %d é 🎉", bounds = {20, 144, 360, 48}},
		{info = {id = RICH, role = "fixture.rich"}, kind = .Label, text = "Paid in full", bounds = RICH_CLIP ? dagda.Rect{20, 208, 60, 48} : dagda.Rect{20, 208, 360, 48}},
	}
	return {size = {400, 280}, elements = s.elements[:]}
}

handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	s := (^App_State)(data)
	switch id {
	case SEND:
		when EARLY_EXIT {
			os.exit(0)
		}
		s.status = "Sent"
		return true
	case NOW:
		s.status = "Sent now"
		return true
	}
	return false
}

main :: proc() {
	when BREAK_BUILD {
		this_does_not_compile()
	}
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok { os.exit(2) }
	s := App_State{status = "Draft"}
	s.spans = {{start = 0, end = 4, style = {bold = true}}}
	s.rich = {{id = RICH, spans = s.spans[:]}}
	code := sdlhost.run({
		title = "Verify fixture", width = 400, height = 280, user_data = &s,
		canvas = canvas, handle = handle, styled_texts = s.rich[:],
	}, opts)
	when CORRUPT_PNG != 0 {
		corrupt_final_png(opts.final_frame_dir)
	}
	os.exit(code)
}

corrupt_final_png :: proc(dir: string) {
	if len(dir) == 0 { return }
	path := strings.concatenate({dir, "/frame.png"})
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil || len(data) < 64 { return }
	out: []u8
	switch CORRUPT_PNG {
	case 1: out = transmute([]u8)strings.concatenate({string(data[:8]), "X"})
	case 2: out = data[:20]               // signature, IHDR length and type, part of its body
	case 3: out = data[:len(data) / 2]   // inside the compressed image data
	case 4: out = data[:len(data) - 12]  // everything but the IEND chunk
	}
	_ = os.write_entire_file(path, out)
}
