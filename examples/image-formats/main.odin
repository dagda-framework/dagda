package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

// Image formats showcase (#344):
//   Row 1: still lossy VP8 WebP, still lossless VP8L WebP (with alpha),
//          animated WebP, animated GIF, and animated PNG (APNG).
//   Row 2: multi-colour SVG icon, monochrome SVG icon tinted blue (48 pt) and
//          red (64 pt), monochrome SVG icon tinted green on a rounded Surface,
//          and an async-decoded smooth WebP.
//
// All three animated images use 100 ms per frame and loop infinitely on the
// host clock. Start with `--clock driven` to step frames deterministically,
// or `--reduced-motion` to lock animations to their first frame.

CANVAS_W :: 640
CANVAS_H :: 360

BG :: dagda.Color{236, 238, 242, 255}
CARD_BG :: dagda.Color{222, 226, 234, 255}

IMG_WEBP_LOSSY :: u64(1)
IMG_WEBP_LOSSLESS :: u64(2)
IMG_WEBP_ANIM :: u64(3)
IMG_GIF_ANIM :: u64(4)
IMG_APNG_ANIM :: u64(5)
IMG_SVG_COLOR :: u64(6)
IMG_SVG_MONO :: u64(7)
IMG_WEBP_ASYNC :: u64(8)

ID_BG :: dagda.Object_Id(1)
ID_WEBP_LOSSY :: dagda.Object_Id(2)
ID_WEBP_LOSSLESS :: dagda.Object_Id(3)
ID_WEBP_ANIM :: dagda.Object_Id(4)
ID_GIF_ANIM :: dagda.Object_Id(5)
ID_APNG_ANIM :: dagda.Object_Id(6)
ID_SVG_COLOR :: dagda.Object_Id(7)
ID_SVG_TINT_BLUE :: dagda.Object_Id(8)
ID_SVG_TINT_RED :: dagda.Object_Id(9)
ID_SVG_SURFACE :: dagda.Object_Id(10)
ID_WEBP_ASYNC :: dagda.Object_Id(11)
ID_TOGGLE_OFFSCREEN :: dagda.Object_Id(12)
ID_STATUS :: dagda.Object_Id(13)
ID_TITLE :: dagda.Object_Id(14)

State :: struct {
	elements:      [14]dagda.Canvas_Element,
	graphics:      [11]sdlhost.Graphic,
	images:        [8]sdlhost.Image_Source,
	webp_lossless: []u8,
	webp_anim:     []u8,
	gif_anim:      []u8,
	apng_anim:     []u8,
	webp_async:    []u8,
	offscreen:     bool,
	async_ready:   bool,
	status_buf:    [64]u8,
	status:        string,
}

build_canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^State)(data)
	off_x: f32 = s.offscreen ? 2000 : 0
	s.elements[3].bounds.x = 256 + off_x
	s.elements[4].bounds.x = 376 + off_x
	s.elements[5].bounds.x = 496 + off_x
	s.elements[11].text = s.offscreen ? "Show anim" : "Hide anim"
	s.elements[12].text = s.async_ready ? s.status : "decoding"
	return {size = {CANVAS_W, CANVAS_H}, elements = s.elements[:]}
}

handle_action :: proc(data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	s := (^State)(data)
	if id == ID_TOGGLE_OFFSCREEN && action == .Activate {
		s.offscreen = !s.offscreen
		return true
	}
	return false
}

on_image :: proc(data: rawptr, id: u64, w, h: int, ok: bool) {
	s := (^State)(data)
	if id != IMG_WEBP_ASYNC {
		return
	}
	s.async_ready = true
	s.status = ok ? fmt.bprintf(s.status_buf[:], "ready %dx%d", w, h) : "failed"
}

main :: proc() {
	opts, ok := sdlhost.parse_cli_args(os.args[1:])
	if !ok {
		os.exit(2)
	}

	s := new(State)

	// Synthesize assets in every format. Animated WebP, GIF, and APNG each use
	// 4 frames (100 ms per frame) covering partial sub-frames, disposal modes,
	// and transparency / alpha blending.
	s.webp_lossless = synth_still_webp(16, 16, {48, 176, 112, 180})
	webp_frames := [4]Webp_Anim_Spec{
		{x = 0, y = 0, w = 16, h = 16, color = {210, 44, 52, 255}, delay_ms = 100, dispose_bg = false, no_blend = true},
		{x = 8, y = 8, w = 8, h = 8, color = {44, 188, 92, 180}, delay_ms = 100, dispose_bg = true, no_blend = false},
		{x = 0, y = 0, w = 8, h = 8, color = {44, 96, 224, 255}, delay_ms = 100, dispose_bg = true, no_blend = true},
		{x = 0, y = 8, w = 8, h = 8, color = {232, 180, 36, 180}, delay_ms = 100, dispose_bg = false, no_blend = false},
	}
	s.webp_anim = synth_anim_webp_frames(16, 16, webp_frames[:])

	gif_pal := [4][3]u8{{232, 168, 36}, {32, 176, 176}, {152, 68, 212}, {220, 76, 128}}
	gif_frames := [4]Gif_Anim_Spec{
		{x = 0, y = 0, w = 16, h = 16, left_idx = 0, right_idx = 0, delay_cs = 10, dispose = 1, has_trans = false},
		{x = 8, y = 8, w = 8, h = 8, left_idx = 1, right_idx = 1, delay_cs = 10, dispose = 2, has_trans = false},
		{x = 0, y = 0, w = 8, h = 8, left_idx = 3, right_idx = 2, delay_cs = 10, dispose = 3, has_trans = true, trans_idx = 3},
		{x = 0, y = 8, w = 8, h = 8, left_idx = 3, right_idx = 3, delay_cs = 10, dispose = 1, has_trans = false},
	}
	s.gif_anim = synth_anim_gif_frames(16, 16, gif_pal, gif_frames[:])

	apng_frames := [4]Apng_Anim_Spec{
		{x = 0, y = 0, w = 16, h = 16, color = {236, 92, 68, 255}, delay_num = 1, delay_den = 10, dispose_op = 0, blend_op = 0},
		{x = 8, y = 0, w = 8, h = 8, color = {124, 200, 48, 255}, delay_num = 1, delay_den = 10, dispose_op = 2, blend_op = 0},
		{x = 0, y = 8, w = 8, h = 8, color = {56, 164, 236, 180}, delay_num = 1, delay_den = 10, dispose_op = 1, blend_op = 1},
		{x = 8, y = 8, w = 8, h = 8, color = {92, 84, 212, 255}, delay_num = 1, delay_den = 10, dispose_op = 0, blend_op = 0},
	}
	s.apng_anim = synth_apng_frames(16, 16, apng_frames[:])

	s.webp_async = synth_still_webp(32, 32, {84, 128, 210, 255})

	svg_color_bytes := transmute([]u8)string(SVG_COLOR_ICON)
	svg_mono_bytes := transmute([]u8)string(SVG_MONO_ICON)

	s.images = {
		{id = IMG_WEBP_LOSSY, format = .WebP, bytes = LOSSY_VP8_WEBP[:]},
		{id = IMG_WEBP_LOSSLESS, format = .WebP, bytes = s.webp_lossless, sampling = .Smooth},
		{id = IMG_WEBP_ANIM, format = .WebP, bytes = s.webp_anim},
		{id = IMG_GIF_ANIM, format = .GIF, bytes = s.gif_anim},
		{id = IMG_APNG_ANIM, format = .APNG, bytes = s.apng_anim},
		{id = IMG_SVG_COLOR, format = .SVG, bytes = svg_color_bytes},
		{id = IMG_SVG_MONO, format = .SVG, bytes = svg_mono_bytes},
		{id = IMG_WEBP_ASYNC, format = .WebP, bytes = s.webp_async, sampling = .Smooth, async = true, placeholder = {130, 140, 160, 255}},
	}

	s.elements = {
		{info = {ID_BG, "formats.bg"}, kind = .Rectangle, bounds = {0, 0, CANVAS_W, CANVAS_H}},
		{info = {ID_WEBP_LOSSY, "format.webp_lossy"}, kind = .Image, bounds = {16, 56, 96, 96}},
		{info = {ID_WEBP_LOSSLESS, "format.webp_lossless"}, kind = .Image, bounds = {136, 56, 96, 96}},
		{info = {ID_WEBP_ANIM, "format.webp_anim"}, kind = .Image, bounds = {256, 56, 96, 96}},
		{info = {ID_GIF_ANIM, "format.gif_anim"}, kind = .Image, bounds = {376, 56, 96, 96}},
		{info = {ID_APNG_ANIM, "format.apng_anim"}, kind = .Image, bounds = {496, 56, 96, 96}},
		{info = {ID_SVG_COLOR, "format.svg_color"}, kind = .Image, bounds = {16, 176, 64, 64}},
		{info = {ID_SVG_TINT_BLUE, "format.svg_tint_blue"}, kind = .Image, bounds = {104, 184, 48, 48}},
		{info = {ID_SVG_TINT_RED, "format.svg_tint_red"}, kind = .Image, bounds = {176, 176, 64, 64}},
		{info = {ID_SVG_SURFACE, "format.svg_surface"}, kind = .Rectangle, bounds = {264, 176, 64, 64}},
		{info = {ID_WEBP_ASYNC, "format.webp_async"}, kind = .Image, bounds = {352, 176, 64, 64}},
		{info = {ID_TOGGLE_OFFSCREEN, "format.toggle_offscreen"}, kind = .Button, text = "Hide anim", bounds = {16, 288, 160, 44}},
		{info = {ID_STATUS, "format.status"}, kind = .Label, text = "decoding", bounds = {196, 294, 240, 32}},
		{info = {ID_TITLE, "format.title"}, kind = .Label, text = "Image formats", bounds = {16, 12, 320, 34}},
	}

	s.graphics = {
		{id = ID_BG, fill = BG},
		{id = ID_WEBP_LOSSY, image_id = IMG_WEBP_LOSSY, image_fit = .Stretch},
		{id = ID_WEBP_LOSSLESS, image_id = IMG_WEBP_LOSSLESS, image_fit = .Stretch},
		{id = ID_WEBP_ANIM, image_id = IMG_WEBP_ANIM, image_fit = .Stretch},
		{id = ID_GIF_ANIM, image_id = IMG_GIF_ANIM, image_fit = .Stretch},
		{id = ID_APNG_ANIM, image_id = IMG_APNG_ANIM, image_fit = .Stretch},
		{id = ID_SVG_COLOR, image_id = IMG_SVG_COLOR, image_fit = .Fit},
		{id = ID_SVG_TINT_BLUE, image_id = IMG_SVG_MONO, image_fit = .Fit, image_tint = {28, 108, 224, 255}},
		{id = ID_SVG_TINT_RED, image_id = IMG_SVG_MONO, image_fit = .Fit, image_tint = {216, 48, 64, 255}},
		{
			id = ID_SVG_SURFACE, corner_radius = 12,
			surface = dagda.Surface{
				color = CARD_BG,
				image = dagda.Surface_Image{id = IMG_SVG_MONO, fit = .Fit, tint = {32, 168, 88, 255}},
			},
		},
		{id = ID_WEBP_ASYNC, image_id = IMG_WEBP_ASYNC, image_fit = .Stretch},
	}

	code := sdlhost.run({
		title      = "Image formats",
		width      = CANVAS_W,
		height     = CANVAS_H,
		user_data  = s,
		canvas     = build_canvas,
		handle     = handle_action,
		graphics   = s.graphics[:],
		images     = s.images[:],
		on_image   = on_image,
	}, opts)
	delete(s.webp_lossless)
	delete(s.webp_anim)
	delete(s.gif_anim)
	delete(s.apng_anim)
	delete(s.webp_async)
	free(s)
	os.exit(code)
}
