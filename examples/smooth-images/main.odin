package main

import "core:fmt"
import "core:math"
import "core:os"
import "core:sync"
import "core:thread"
import "core:time"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

// Smooth images, asynchronous decode and avatar masks (#343).
//
// Top row: the same 64x64 face drawn at 72 points with nearest sampling
// (the default) and with smooth sampling, then as a circle and a rounded
// square avatar (image surfaces with Cover fit), a circle cut from a wide
// photo, and a 12x12 icon blown up nearest and smooth. Second row: four
// small circle avatars, the photo fitted smooth, and a 20-megapixel JPEG
// (5472x3648, made in code at startup) decoded on a worker, shrunk at
// decode time to 1600 pixels wide, and painted smooth with Cover. Until
// it is ready its placeholder colour shows.
//
// photo.status says "decoding" or "ready WxH"; photo.frames reports the
// frames presented while the JPEG decoded and the longest gap between two
// of them. A ticker thread asks for a rebuild every 8 ms until the photo
// is ready, so the host keeps presenting frames through the decode.
//
// --sync-decode decodes the JPEG on the host thread instead: the frame
// that first draws it stalls for the whole decode (the negative control
// the acceptance test uses).

CANVAS_W :: 700
CANVAS_H :: 400
FACE_PX :: 32
SMALL_PX :: 64
ICON_PX :: 12
PHOTO_W :: 320
PHOTO_H :: 200
BIG_W :: 5472
BIG_H :: 3648
PLACEHOLDER :: dagda.Color{120, 130, 150, 255}
BG :: dagda.Color{236, 238, 242, 255}

ID_FACE_NEAREST :: 1
ID_FACE_SMOOTH :: 2
ID_ICON_NEAREST :: 3
ID_PHOTO :: 4
ID_ICON_SMOOTH :: 5
ID_BIG :: 6
ID_SMALL_BASE :: 10 // 10..13: small faces in four colours

State :: struct {
	elements:   [16]dagda.Canvas_Element,
	graphics:   [14]sdlhost.Graphic,
	images:     [10]sdlhost.Image_Source,
	face:       [FACE_PX * FACE_PX * 4]u8,
	small:      [4][SMALL_PX * SMALL_PX * 4]u8,
	icon:       [ICON_PX * ICON_PX * 4]u8,
	photo:      []u8,
	big:        []u8,
	status_buf: [64]u8,
	frames_buf: [96]u8,
	status:     string,
	frames:     string,
	// Frame timing while the JPEG decodes (host thread only).
	ready:      bool,
	decoding:   bool,
	last_ns:    time.Tick,
	have_last:  bool,
	max_gap:    time.Duration,
	frames_n:   int,
	// Ticker: stop is read by the worker, written on the host thread.
	stop:       bool,
	handle:     sdlhost.Rebuild_Handle,
	ticker:     ^thread.Thread,
}

set :: proc(pix: []u8, w, x, y: int, c: dagda.Color) {
	o := (y * w + x) * 4
	pix[o], pix[o + 1], pix[o + 2], pix[o + 3] = c.r, c.g, c.b, c.a
}

// draw_face paints a flat-shaded face with hard edges, so nearest scaling
// shows steps and smooth scaling does not.
draw_face :: proc(pix: []u8, n: int, back, skin: dagda.Color) {
	c := f32(n) / 2
	for y in 0 ..< n {
		for x in 0 ..< n {
			fx, fy := f32(x) + 0.5 - c, f32(y) + 0.5 - c
			col := back
			if fx * fx + (fy + 2) * (fy + 2) < (0.36 * f32(n)) * (0.36 * f32(n)) { col = skin }
			ex := abs(fx) - 0.14 * f32(n)
			ey := fy + 0.08 * f32(n)
			if ex * ex + ey * ey < (0.05 * f32(n)) * (0.05 * f32(n)) { col = {40, 40, 60, 255} }
			if fy > 0.1 * f32(n) && fy < 0.16 * f32(n) && abs(fx) < 0.14 * f32(n) { col = {150, 60, 60, 255} }
			set(pix, n, x, y, col)
		}
	}
}

photo_colour :: proc(x, y, w, h: f32) -> [3]f32 {
	u, v := x / w, y / h
	// Sky, a sun, and two rolling hills.
	r := 90 + 120 * v
	g := 150 + 70 * v
	b: f32 = 235
	sx, sy := u - 0.72, v - 0.3
	if sx * sx * 2.5 + sy * sy < 0.012 { r, g, b = 255, 214, 90 }
	if v > 0.62 + 0.08 * math.sin(u * 9) { r, g, b = 70 + 40 * u, 140 - 40 * v, 70 }
	if v > 0.78 + 0.05 * math.sin(u * 5 + 1) { r, g, b = 40, 95, 55 }
	return {r, g, b}
}

big_colour :: proc(bx, by, bw, bh: int) -> [3]f32 {
	return photo_colour(f32(bx) + 0.5, f32(by) + 0.5, f32(bw), f32(bh))
}

canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^State)(data)
	s.status = s.ready ? s.status : "decoding"
	s.frames = fmt.bprintf(s.frames_buf[:], "%d frames, gap %.1f ms", s.frames_n, f64(s.max_gap) / f64(time.Millisecond))
	s.elements[14].text = s.status
	s.elements[15].text = s.frames
	return {size = {CANVAS_W, CANVAS_H}, elements = s.elements[:]}
}

on_image :: proc(data: rawptr, id: u64, w, h: int, ok: bool) {
	s := (^State)(data)
	if id != ID_BIG { return }
	s.ready = true
	s.status = ok ? fmt.bprintf(s.status_buf[:], "ready %dx%d", w, h) : "failed"
	sync.atomic_store(&s.stop, true)
}

on_present :: proc(data: rawptr) {
	s := (^State)(data)
	now := time.tick_now()
	if s.decoding && s.have_last {
		gap := time.tick_diff(s.last_ns, now)
		s.max_gap = max(s.max_gap, gap)
	}
	if s.decoding || !s.have_last {
		s.frames_n += 1
	}
	s.last_ns = now
	s.have_last = true
	// The first frame asks for the photo; from then on it is decoding,
	// up to and including the first frame that paints it.
	s.decoding = !s.ready
}

ticker :: proc(data: rawptr) {
	s := (^State)(data)
	deadline := time.tick_now()
	for !sync.atomic_load(&s.stop) && time.tick_since(deadline) < 30 * time.Second {
		_ = sdlhost.request_rebuild(s.handle)
		time.sleep(8 * time.Millisecond)
	}
	// One more frame so the ready status paints.
	_ = sdlhost.request_rebuild(s.handle)
}

on_ready :: proc(data: rawptr, handle: sdlhost.Rebuild_Handle) {
	s := (^State)(data)
	s.handle = handle
	s.ticker = thread.create_and_start_with_data(s, ticker)
}

main :: proc() {
	sync_decode := false
	args := make([dynamic]string, 0, len(os.args))
	for a in os.args[1:] {
		if a == "--sync-decode" { sync_decode = true; continue }
		append(&args, a)
	}
	opts, ok := sdlhost.parse_cli_args(args[:])
	if !ok {
		os.exit(2)
	}
	s := new(State)
	draw_face(s.face[:], FACE_PX, {90, 140, 210, 255}, {240, 200, 160, 255})
	backs := [4]dagda.Color{{220, 90, 80, 255}, {80, 170, 110, 255}, {150, 100, 200, 255}, {230, 170, 60, 255}}
	skins := [4]dagda.Color{{250, 220, 190, 255}, {200, 150, 110, 255}, {170, 120, 90, 255}, {245, 205, 170, 255}}
	for i in 0 ..< 4 { draw_face(s.small[i][:], SMALL_PX, backs[i], skins[i]) }
	for y in 0 ..< ICON_PX {
		for x in 0 ..< ICON_PX {
			on := (x >= 2 && x < 10 && (y == 2 || y == 9)) || (y >= 2 && y < 10 && (x == 2 || x == 9)) || (x == y && x > 3 && x < 8)
			set(s.icon[:], ICON_PX, x, y, on ? dagda.Color{30, 60, 140, 255} : dagda.Color{0, 0, 0, 0})
		}
	}
	s.photo = make([]u8, PHOTO_W * PHOTO_H * 4)
	for y in 0 ..< PHOTO_H {
		for x in 0 ..< PHOTO_W {
			c := photo_colour(f32(x) + 0.5, f32(y) + 0.5, PHOTO_W, PHOTO_H)
			set(s.photo, PHOTO_W, x, y, {u8(c[0]), u8(c[1]), u8(c[2]), 255})
		}
	}
	s.big = synth_jpeg(BIG_W, BIG_H, big_colour)

	s.images[0] = {id = ID_FACE_NEAREST, format = .RGBA, width = FACE_PX, height = FACE_PX, bytes = s.face[:]}
	s.images[1] = {id = ID_FACE_SMOOTH, format = .RGBA, width = FACE_PX, height = FACE_PX, bytes = s.face[:], sampling = .Smooth}
	s.images[2] = {id = ID_ICON_NEAREST, format = .RGBA, width = ICON_PX, height = ICON_PX, bytes = s.icon[:]}
	s.images[3] = {id = ID_PHOTO, format = .RGBA, width = PHOTO_W, height = PHOTO_H, bytes = s.photo, sampling = .Smooth}
	s.images[4] = {id = ID_ICON_SMOOTH, format = .RGBA, width = ICON_PX, height = ICON_PX, bytes = s.icon[:], sampling = .Smooth}
	s.images[5] = {
		id = ID_BIG, format = .JPEG, bytes = s.big, sampling = .Smooth,
		async = !sync_decode, placeholder = PLACEHOLDER, max_width = 1600,
	}
	for i in 0 ..< 4 {
		s.images[6 + i] = {id = u64(ID_SMALL_BASE + i), format = .RGBA, width = SMALL_PX, height = SMALL_PX, bytes = s.small[i][:], sampling = .Smooth}
	}

	avatar :: proc(id: u64) -> dagda.Surface {
		return dagda.Surface{color = {0, 0, 0, 0}, image = dagda.Surface_Image{id = id, fit = .Cover}}
	}
	s.elements = {
		{info = {1, "slide.bg"}, kind = .Rectangle, bounds = {0, 0, CANVAS_W, CANVAS_H}},
		{info = {2, "avatar.nearest"}, kind = .Image, bounds = {16, 16, 72, 72}},
		{info = {3, "avatar.smooth"}, kind = .Image, bounds = {96, 16, 72, 72}},
		{info = {4, "avatar.circle"}, kind = .Ellipse, bounds = {176, 16, 72, 72}},
		{info = {5, "avatar.rounded"}, kind = .Rectangle, bounds = {256, 16, 72, 72}},
		{info = {6, "avatar.photo_circle"}, kind = .Ellipse, bounds = {336, 16, 72, 72}},
		{info = {7, "icon.nearest"}, kind = .Image, bounds = {416, 16, 72, 72}},
		{info = {8, "icon.smooth"}, kind = .Image, bounds = {496, 16, 72, 72}},
		{info = {9, "avatar.small_1"}, kind = .Ellipse, bounds = {16, 104, 32, 32}},
		{info = {10, "avatar.small_2"}, kind = .Ellipse, bounds = {56, 104, 32, 32}},
		{info = {11, "avatar.small_3"}, kind = .Ellipse, bounds = {96, 104, 32, 32}},
		{info = {12, "avatar.small_4"}, kind = .Ellipse, bounds = {136, 104, 32, 32}},
		{info = {13, "photo.fit"}, kind = .Image, bounds = {16, 152, 240, 200}},
		{info = {14, "photo.large"}, kind = .Rectangle, bounds = {272, 104, 412, 248}},
		{info = {15, "photo.status"}, kind = .Label, bounds = {16, 364, 330, 28}},
		{info = {16, "photo.frames"}, kind = .Label, bounds = {354, 364, 330, 28}},
	}
	s.graphics = {
		{id = 1, fill = BG},
		{id = 2, image_id = ID_FACE_NEAREST},
		{id = 3, image_id = ID_FACE_SMOOTH},
		{id = 4, surface = avatar(ID_FACE_SMOOTH)},
		{id = 5, corner_radius = 18, surface = avatar(ID_FACE_SMOOTH)},
		{id = 6, surface = avatar(ID_PHOTO)},
		{id = 7, image_id = ID_ICON_NEAREST},
		{id = 8, image_id = ID_ICON_SMOOTH},
		{id = 9, surface = avatar(ID_SMALL_BASE)},
		{id = 10, surface = avatar(ID_SMALL_BASE + 1)},
		{id = 11, surface = avatar(ID_SMALL_BASE + 2)},
		{id = 12, surface = avatar(ID_SMALL_BASE + 3)},
		{id = 13, image_id = ID_PHOTO, image_fit = .Fit},
		{id = 14, corner_radius = 12, surface = avatar(ID_BIG)},
	}
	code := sdlhost.run({
		title      = "Smooth images",
		width      = CANVAS_W,
		height     = CANVAS_H,
		user_data  = s,
		canvas     = canvas,
		graphics   = s.graphics[:],
		images     = s.images[:],
		on_image   = on_image,
		on_present = on_present,
		on_ready   = on_ready,
	}, opts)
	sync.atomic_store(&s.stop, true)
	if s.ticker != nil {
		thread.join(s.ticker)
		thread.destroy(s.ticker)
	}
	os.exit(code)
}
