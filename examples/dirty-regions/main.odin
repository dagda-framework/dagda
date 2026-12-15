// dirty-regions demonstrates tile-based partial repaints (#363): a 960x640
// window (1920x1280 at 2x) containing a 200-row scrollable text list, a
// focused editable field with a blinking caret, and a rotating spinner.
//
// When only the caret blinks or the spinner advances, only the tiles covering
// those elements repaint while the rest of the window is reused from the
// persistent render target.
//
// Flags:
//   --spin           advance the spinner on a 16 ms timer
//   --full           set App.disable_dirty_regions = true
//   --bench          measure 60 frames of spinner updates and exit
//   --bench-frames N number of measured frames for --bench (default 60)
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "dagda:dagda"
import "dagda:dagda/sdlhost"
import sdl "vendor:sdl3"

ROW_COUNT :: 200
HEADER_COUNT :: 4
TOTAL_ELEMENTS :: HEADER_COUNT + ROW_COUNT

FIELD_ID :: dagda.Object_Id(1)
SPINNER_ID :: dagda.Object_Id(2)
SPINNER_TEXT_ID :: dagda.Object_Id(3)
STEP_BTN_ID :: dagda.Object_Id(4)
SCROLL_ID :: dagda.Object_Id(50)
ROW_ID_BASE :: dagda.Object_Id(100)

Demo :: struct {
	elements:     [TOTAL_ELEMENTS]dagda.Canvas_Element,
	row_ids:      [ROW_COUNT]dagda.Object_Id,
	row_texts:    [ROW_COUNT][80]u8,
	label_styles: [ROW_COUNT + 1]dagda.Label_Style_Entry,
	scroll:       [1]dagda.Scroll_Container,
	editable:     [1]dagda.Object_Id,
	graphics:     [1]sdlhost.Graphic,
	rotations:    [1]dagda.Element_Rotation,

	field_buf:    [128]u8,
	field_len:    int,
	spinner_buf:  [24]u8,
	spinner_step: int,

	handle:       sdlhost.Rebuild_Handle,
	focused_once: bool,
	auto_spin:    bool,
	force_full:   bool,

	bench:        bool,
	bench_frames: int,
	bench_sample: int,
	bench_start:  u64,
}

demo_canvas :: proc(data: rawptr) -> dagda.Canvas {
	d := (^Demo)(data)
	if d.bench {
		d.bench_start = sdl.GetTicksNS()
	}

	// Header bar (y = 12..48): focused search field, Step button, and spinner.
	d.elements[0] = {
		info   = {id = FIELD_ID, role = "field.input"},
		kind   = .Label,
		text   = string(d.field_buf[:d.field_len]),
		bounds = {16, 14, 340, 32},
	}
	d.elements[1] = {
		info   = {id = STEP_BTN_ID, role = "btn.step"},
		kind   = .Button,
		text   = "Tick Spinner",
		bounds = {372, 14, 132, 32},
	}
	d.elements[2] = {
		info   = {id = SPINNER_ID, role = "spinner.indicator"},
		kind   = .Rectangle,
		bounds = {860, 18, 24, 24},
	}
	d.elements[3] = {
		info   = {id = SPINNER_TEXT_ID, role = "spinner.count"},
		kind   = .Label,
		text   = fmt.bprintf(d.spinner_buf[:], "#%03d", d.spinner_step),
		bounds = {892, 14, 56, 32},
	}

	d.graphics[0] = {
		id            = SPINNER_ID,
		fill          = {86, 174, 255, 255},
		stroke        = {210, 232, 255, 255},
		stroke_width  = 2,
		corner_radius = 4,
	}
	d.rotations[0] = {
		id            = SPINNER_ID,
		angle_degrees = f32((d.spinner_step * 15) % 360),
	}
	d.label_styles[0] = {
		id    = SPINNER_TEXT_ID,
		style = {font_size = 14, align = .Left, box = .None},
	}

	// Dense 200-row scrollable text list occupying y = 60..628.
	for i in 0 ..< ROW_COUNT {
		id := ROW_ID_BASE + dagda.Object_Id(i)
		d.row_ids[i] = id
		d.elements[HEADER_COUNT + i] = {
			info   = {id = id, role = "list.row"},
			kind   = .Label,
			text   = fmt.bprintf(
				d.row_texts[i][:],
				"Entry %03d — Dagda dirty-region tile cache validation record (slot %02d)",
				i + 1,
				(i * 7) % 97,
			),
			bounds = {20, 62 + f32(i * 28), 900, 26},
		}
		d.label_styles[1 + i] = {
			id    = id,
			style = {font_size = 15, align = .Left, box = .None},
		}
	}

	d.scroll[0] = {
		id           = SCROLL_ID,
		role         = "list.scroll",
		viewport     = {16, 60, 928, 564},
		content_size = {916, f32(ROW_COUNT * 28 + 8)},
		child_ids    = d.row_ids[:],
	}

	if !d.focused_once {
		d.focused_once = true
		_ = sdlhost.request_text_focus(FIELD_ID)
	}

	return {size = {960, 640}, elements = d.elements[:]}
}

demo_handle :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate {
		return false
	}
	d := (^Demo)(data)
	if id == STEP_BTN_ID {
		d.spinner_step += 1
		return true
	}
	return false
}

demo_commit :: proc(data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	if id != FIELD_ID {
		return false
	}
	d := (^Demo)(data)
	n := min(len(text), len(d.field_buf))
	copy(d.field_buf[:n], text[:n])
	d.field_len = n
	return true
}

demo_timer :: proc(data: rawptr, timer_id: sdlhost.Timer_Id) -> bool {
	_ = timer_id
	d := (^Demo)(data)
	d.spinner_step += 1
	return true
}

demo_ready :: proc(data: rawptr, handle: sdlhost.Rebuild_Handle) {
	d := (^Demo)(data)
	d.handle = handle
	if d.auto_spin {
		_ = sdlhost.set_interval(16, demo_timer, d)
	}
}

demo_present :: proc(data: rawptr) {
	d := (^Demo)(data)
	if !d.bench {
		return
	}
	WARMUP :: 5
	if d.bench_sample >= WARMUP {
		fmt.printf("frame_us %d\n", (sdl.GetTicksNS() - d.bench_start) / 1000)
	}
	d.bench_sample += 1
	if d.bench_sample >= WARMUP + d.bench_frames {
		_ = sdlhost.request_close(d.handle)
	} else {
		d.spinner_step += 1
		_ = sdlhost.request_rebuild(d.handle)
	}
}

main :: proc() {
	opts, args, ok := sdlhost.parse_cli_args_split(os.args[1:], context.allocator)
	if !ok {
		os.exit(2)
	}
	defer delete(args)

	d := new(Demo)
	defer free(d)
	initial := "Filter records..."
	copy(d.field_buf[:], initial)
	d.field_len = len(initial)
	d.editable = {FIELD_ID}
	d.bench_frames = 60

	for i := 0; i < len(args); i += 1 {
		switch args[i] {
		case "--spin":
			d.auto_spin = true
		case "--full":
			d.force_full = true
		case "--bench":
			d.bench = true
		case "--bench-frames":
			if i + 1 >= len(args) { os.exit(2) }
			i += 1
			n, parsed := strconv.parse_int(args[i])
			if !parsed || n <= 0 { os.exit(2) }
			d.bench_frames = n
		case:
			fmt.eprintf("unknown argument: %s\n", args[i])
			os.exit(2)
		}
	}

	app := sdlhost.App{
		title                 = "Dirty regions",
		width                 = 960,
		height                = 640,
		user_data             = d,
		canvas                = demo_canvas,
		handle                = demo_handle,
		text_edit             = {enabled = true, target_id = FIELD_ID, on_commit = demo_commit},
		editable_text_targets = d.editable[:],
		label_styles          = d.label_styles[:],
		scroll_containers     = d.scroll[:],
		graphics              = d.graphics[:],
		rotations             = d.rotations[:],
		rebuild_handle        = &d.handle,
		on_ready              = demo_ready,
		on_present            = demo_present,
		disable_dirty_regions = d.force_full,
	}

	if code := sdlhost.run(app, opts); code != 0 {
		os.exit(code)
	}
}
