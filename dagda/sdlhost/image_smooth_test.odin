#+test
package sdlhost

import "base:runtime"
import "core:sync"
import "core:testing"
import "core:time"
import "dagda:dagda"
import sdl "vendor:sdl3"

// #343: smooth sampling, decode-time downscaling, Cover, asynchronous
// decode with a placeholder, and the decoded-image cache cap.

@(private = "file")
smooth_item :: proc(pixels: []u8, w, h: int, mips := false) -> (Cached_Image, Decoded_Image) {
	a := runtime.heap_allocator()
	buf := make([]u8, len(pixels), a)
	copy(buf, pixels)
	d := Decoded_Image{pixels = buf, width = w, height = h, scale = 1, mip_levels = 1}
	if mips {
		_ = image_build_mips(&d)
	}
	item := Cached_Image{
		width = w, height = h, scale = 1, pixels = d.pixels, mips = d.mips,
		mip_levels = d.mip_levels, smooth = true, heap = true,
	}
	return item, d
}

@(private = "file")
grey_row :: proc(t: ^testing.T, item: Cached_Image, fit: dagda.Image_Fit, ew, eh: f32, y: f32, want: []u8) {
	m := image_fill_map(item, fit, 0, 0, 0, 0, false, ew, eh)
	for v, i in want {
		c, ok := image_fill_map_smooth(&m, item, f32(i) + 0.5, y, 1, 1)
		testing.expect(t, ok)
		testing.expectf(t, c[0] == v && c[3] == 255, "x=%d: got %v, want %d", i, c, v)
	}
}

@(test)
test_image_bounded_size :: proc(t: ^testing.T) {
	w, h := image_bounded_size(5472, 3648, 1600, 0)
	testing.expect_value(t, w, 1600)
	testing.expect_value(t, h, 1067)
	w, h = image_bounded_size(100, 50, 0, 0)
	testing.expect_value(t, w, 100)
	testing.expect_value(t, h, 50)
	w, h = image_bounded_size(100, 50, 10, 10)
	testing.expect_value(t, w, 10)
	testing.expect_value(t, h, 5)
	w, h = image_bounded_size(100, 50, 400, 400)
	testing.expect_value(t, w, 100)
	testing.expect_value(t, h, 50)
	w, h = image_bounded_size(3, 1000, 0, 10)
	testing.expect_value(t, w, 1)
	testing.expect_value(t, h, 10)
}

@(test)
test_image_area_resample_premultiplied :: proc(t: ^testing.T) {
	a := runtime.heap_allocator()
	// A 4x2 black and white checker averages to mid grey.
	checker: [4 * 2 * 4]u8
	for y in 0 ..< 2 {
		for x in 0 ..< 4 {
			v: u8 = (x + y) % 2 == 0 ? 255 : 0
			o := (y * 4 + x) * 4
			checker[o], checker[o + 1], checker[o + 2], checker[o + 3] = v, v, v, 255
		}
	}
	out, ok := image_area_resample(checker[:], 4, 2, 2, 1, a)
	defer delete(out, a)
	testing.expect(t, ok)
	testing.expect_value(t, [4]u8{out[0], out[1], out[2], out[3]}, [4]u8{128, 128, 128, 255})
	testing.expect_value(t, [4]u8{out[4], out[5], out[6], out[7]}, [4]u8{128, 128, 128, 255})
	// A transparent red pixel beside opaque blue gives no red fringe.
	pair := [8]u8{255, 0, 0, 0, 0, 0, 255, 255}
	half, hok := image_area_resample(pair[:], 2, 1, 1, 1, a)
	defer delete(half, a)
	testing.expect(t, hok)
	testing.expect_value(t, [4]u8{half[0], half[1], half[2], half[3]}, [4]u8{0, 0, 255, 128})
	// Three pixels into two: exact thirds of the middle pixel each way.
	tri := [12]u8{0, 0, 0, 255, 90, 90, 90, 255, 255, 255, 255, 255}
	two, tok := image_area_resample(tri[:], 3, 1, 2, 1, a)
	defer delete(two, a)
	testing.expect(t, tok)
	testing.expect_value(t, two[0], u8(30))  // (0*2 + 90*1) / 3
	testing.expect_value(t, two[4], u8(200)) // (90*1 + 255*2) / 3
}

@(test)
test_smooth_sampling_identity_and_magnify :: proc(t: ^testing.T) {
	// At one image pixel per device pixel, smooth sampling returns the
	// source pixels exactly.
	src: [4 * 1 * 4]u8
	vals := [4]u8{10, 200, 30, 250}
	for v, i in vals {
		src[i * 4], src[i * 4 + 1], src[i * 4 + 2], src[i * 4 + 3] = v, v, v, 255
	}
	item, d := smooth_item(src[:], 4, 1)
	defer decoded_image_free(&d)
	grey_row(t, item, .Stretch, 4, 1, 0.5, vals[:])

	// Two pixels magnified to four: bilinear between the pixel centres,
	// clamped at the edges.
	two := [8]u8{0, 0, 0, 255, 255, 255, 255, 255}
	item2, d2 := smooth_item(two[:], 2, 1)
	defer decoded_image_free(&d2)
	grey_row(t, item2, .Stretch, 4, 1, 0.5, {0, 64, 191, 255})
}

@(test)
test_smooth_sampling_minify_uses_mips :: proc(t: ^testing.T) {
	// A one-pixel checker shrunk eight times is mid grey, not black and
	// white as the nearest pixel would be.
	N :: 64
	src := make([]u8, N * N * 4)
	defer delete(src)
	for y in 0 ..< N {
		for x in 0 ..< N {
			v: u8 = (x + y) % 2 == 0 ? 255 : 0
			o := (y * N + x) * 4
			src[o], src[o + 1], src[o + 2], src[o + 3] = v, v, v, 255
		}
	}
	item, d := smooth_item(src, N, N, true)
	defer decoded_image_free(&d)
	testing.expect_value(t, item.mip_levels, 7)
	m := image_fill_map(item, .Stretch, 0, 0, 0, 0, false, 8, 8)
	for y in 0 ..< 8 {
		for x in 0 ..< 8 {
			c, _ := image_fill_map_smooth(&m, item, f32(x) + 0.5, f32(y) + 0.5, 1, 1)
			testing.expectf(t, c[0] >= 126 && c[0] <= 129, "(%d,%d) = %v", x, y, c)
		}
	}
	// At 2x the same element covers 16 device pixels: still grey.
	m2 := image_fill_map(item, .Stretch, 0, 0, 0, 0, false, 8, 8)
	c, _ := image_fill_map_smooth(&m2, item, 3.25, 3.25, 2, 2)
	testing.expectf(t, c[0] >= 126 && c[0] <= 129, "2x: %v", c)
}

@(test)
test_image_fit_cover_map :: proc(t: ^testing.T) {
	// A 200x100 image covering a 50x50 box: scaled by 0.5 to 100x50,
	// centred, 25 points cropped from each side.
	item := Cached_Image{width = 200, height = 100, scale = 1}
	m := image_fill_map(item, .Cover, 0, 0, 0, 0, false, 50, 50)
	testing.expect_value(t, m.fit_x, f32(-25))
	testing.expect_value(t, m.fit_y, f32(0))
	off, ok := image_fill_map_offset(m, item, 0.5, 0.5)
	testing.expect(t, ok)
	testing.expect_value(t, off, (1 * 200 + 51) * 4) // x: (0.5 + 25) / 100 * 200 = 51; y: 0.5 / 50 * 100 = 1
	off, ok = image_fill_map_offset(m, item, 49.5, 49.5)
	testing.expect(t, ok)
	testing.expect_value(t, off, (99 * 200 + 149) * 4)
	testing.expect_value(t, dagda.image_fit_name(.Cover), "cover")
}

@(private = "file")
Async_Scene :: struct {
	el:      dagda.Canvas_Element,
	calls:   int,
	last_ok: bool,
	last_w:  int,
	last_h:  int,
}

@(private = "file")
async_canvas :: proc(data: rawptr) -> dagda.Canvas {
	s := (^Async_Scene)(data)
	return {size = {16, 16}, elements = ([^]dagda.Canvas_Element)(&s.el)[:1]}
}

@(private = "file")
async_on_image :: proc(data: rawptr, id: u64, w, h: int, ok: bool) {
	s := (^Async_Scene)(data)
	s.calls += 1
	s.last_ok, s.last_w, s.last_h = ok, w, h
}

@(private = "file")
read_px :: proc(r: ^sdl.Renderer, surface: ^sdl.Surface, x, y: c_int_t) -> sdl.Color {
	sdl.FlushRenderer(r)
	c: sdl.Color
	_ = sdl.ReadSurfacePixel(surface, x, y, &c.r, &c.g, &c.b, &c.a)
	return c
}

@(private = "file")
c_int_t :: i32

@(private = "file")
any_pending :: proc(h: ^Host) -> bool {
	for item in h.image_cache {
		if item.pending { return true }
	}
	return false
}

@(test)
test_async_image_placeholder_then_pixels :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(16, 16, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	r := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)
	h := Host{renderer = r, viewport = {16, 16}}
	defer dagda.frame_destroy(&h.frame)
	defer dagda.frame_destroy(&h.driver_frame)
	defer image_fill_cache_destroy(&h.image_fill_cache)
	defer destroy_image_cache(&h)
	s := Async_Scene{el = {info = {1, "pic"}, kind = .Image, bounds = {0, 0, 16, 16}}}
	h.app.user_data = &s
	h.app.canvas = async_canvas
	h.app.on_image = async_on_image
	raw := [4]u8{110, 120, 130, 255}
	sources := [?]Image_Source{
		{id = 7, format = .RGBA, width = 1, height = 1, bytes = raw[:], async = true, placeholder = {9, 99, 199, 255}},
	}
	h.app.images = sources[:]
	graphics := [?]Graphic{{id = 1, image_id = 7}}
	h.app.graphics = graphics[:]

	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	host_draw(&h)
	// The first draw only queues the decode: the entry is pending and
	// the placeholder fills the element.
	testing.expect(t, h.image_async.decoder != nil)
	testing.expect(t, any_pending(&h))
	testing.expect_value(t, read_px(r, surface, 8, 8), sdl.Color{9, 99, 199, 255})
	testing.expect_value(t, s.calls, 0)

	testing.expect(t, image_async_wait(&h, 10 * time.Second))
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	testing.expect_value(t, s.calls, 1)
	testing.expect(t, s.last_ok)
	testing.expect_value(t, s.last_w, 1)
	testing.expect(t, !any_pending(&h))
	host_draw(&h)
	testing.expect_value(t, read_px(r, surface, 8, 8), sdl.Color{110, 120, 130, 255})

	// The app may change its bytes at any rebuild: the worker had a copy.
	raw = {1, 2, 3, 4}
	host_draw(&h)
	testing.expect_value(t, read_px(r, surface, 8, 8), sdl.Color{110, 120, 130, 255})
}

@(test)
test_async_image_failure_and_removal :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(16, 16, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	r := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)
	h := Host{renderer = r, viewport = {16, 16}}
	defer dagda.frame_destroy(&h.frame)
	defer dagda.frame_destroy(&h.driver_frame)
	defer image_fill_cache_destroy(&h.image_fill_cache)
	defer destroy_image_cache(&h)
	s := Async_Scene{el = {info = {1, "pic"}, kind = .Image, bounds = {0, 0, 16, 16}}}
	h.app.user_data = &s
	h.app.canvas = async_canvas
	h.app.on_image = async_on_image
	junk := [?]u8{1, 2, 3, 4, 5, 6, 7, 8}
	sources := [?]Image_Source{{id = 3, format = .PNG, bytes = junk[:], async = true, placeholder = {200, 0, 0, 255}}}
	h.app.images = sources[:]
	graphics := [?]Graphic{{id = 1, image_id = 3}}
	h.app.graphics = graphics[:]
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	host_draw(&h)
	testing.expect(t, image_async_wait(&h, 10 * time.Second))
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	testing.expect_value(t, s.calls, 1)
	testing.expect(t, !s.last_ok)
	// A failed decode is remembered: later draws neither retry nor paint.
	sdl.SetRenderDrawColor(r, 0, 0, 0, 255)
	sdl.RenderClear(r)
	host_draw(&h)
	host_draw(&h)
	testing.expect(t, !image_async_busy(&h))
	testing.expect_value(t, read_px(r, surface, 8, 8), sdl.Color{26, 31, 42, 255}) // the canvas sheet

	// An image removed while it decodes is dropped when it finishes.
	ok_px := [4]u8{5, 6, 7, 255}
	sources[0] = {id = 4, format = .RGBA, width = 1, height = 1, bytes = ok_px[:], async = true}
	graphics[0].image_id = 4
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	host_draw(&h)
	testing.expect(t, any_pending(&h))
	sources[0] = {}
	testing.expect(t, image_async_wait(&h, 10 * time.Second))
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	testing.expect_value(t, len(h.image_cache), 0)
	testing.expect_value(t, s.calls, 1)
}

@(test)
test_async_image_does_not_decode_on_host_thread :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(16, 16, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	r := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)
	h := Host{renderer = r, viewport = {16, 16}}
	defer dagda.frame_destroy(&h.frame)
	defer dagda.frame_destroy(&h.driver_frame)
	defer image_fill_cache_destroy(&h.image_fill_cache)
	s := Async_Scene{el = {info = {1, "pic"}, kind = .Image, bounds = {0, 0, 16, 16}}}
	h.app.user_data = &s
	h.app.canvas = async_canvas
	// A 4000x3000 smooth image bounded to 400 pixels: decoding, shrinking
	// and the mips all run on the worker, so the draw that asks for it
	// returns with the entry still pending.
	W :: 4000
	H :: 3000
	big := make([]u8, W * H * 4)
	defer delete(big)
	for i in 0 ..< W * H { big[i * 4 + 3] = 255 }
	sources := [?]Image_Source{{id = 1, format = .RGBA, width = W, height = H, bytes = big, async = true, sampling = .Smooth, max_width = 400, placeholder = {1, 2, 3, 255}}}
	h.app.images = sources[:]
	graphics := [?]Graphic{{id = 1, image_id = 1}}
	h.app.graphics = graphics[:]
	if !testing.expect(t, host_rebuild_frame(&h)) { destroy_image_cache(&h); return }
	host_draw(&h)
	testing.expect(t, any_pending(&h))
	testing.expect(t, image_async_wait(&h, 30 * time.Second))
	testing.expect(t, host_rebuild_frame(&h))
	if testing.expect_value(t, len(h.image_cache), 1) {
		item := h.image_cache[0]
		testing.expect_value(t, item.width, 400)
		testing.expect_value(t, item.height, 300)
		testing.expect(t, item.smooth && item.texture == nil && item.mip_levels > 1)
		// Natural size is kept: 400 px at scale 0.1 is 4000 points.
		nw, nh := image_natural_size(item)
		testing.expect(t, abs(nw - W) < 0.01 && abs(nh - H) < 0.01)
	}
	// Destroying the host while a decode runs leaves the worker to drop it.
	sources[0].id = 2
	graphics[0].image_id = 2
	testing.expect(t, host_rebuild_frame(&h))
	host_draw(&h)
	testing.expect(t, any_pending(&h))
	destroy_image_cache(&h)
	testing.expect(t, h.image_async.decoder == nil)
}

@(test)
test_image_cache_cap_evicts_least_recently_drawn :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(16, 16, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	r := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)
	h := Host{renderer = r, viewport = {16, 16}}
	defer dagda.frame_destroy(&h.frame)
	defer dagda.frame_destroy(&h.driver_frame)
	defer destroy_image_cache(&h)
	s := Async_Scene{el = {info = {1, "pic"}, kind = .Image, bounds = {0, 0, 16, 16}}}
	h.app.user_data = &s
	h.app.canvas = async_canvas
	a_px, b_px: [16 * 16 * 4]u8
	for i in 0 ..< 256 {
		a_px[i * 4], a_px[i * 4 + 3] = 255, 255
		b_px[i * 4 + 2], b_px[i * 4 + 3] = 255, 255
	}
	sources := [?]Image_Source{
		{id = 1, format = .RGBA, width = 16, height = 16, bytes = a_px[:]},
		{id = 2, format = .RGBA, width = 16, height = 16, bytes = b_px[:]},
	}
	h.app.images = sources[:]
	graphics := [?]Graphic{{id = 1, image_id = 1}}
	h.app.graphics = graphics[:]
	// Each texture is 1024 bytes; the cap holds one.
	h.app.image_cache_max_bytes = 1500
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	host_draw(&h)
	testing.expect_value(t, len(h.image_cache), 1)
	graphics[0].image_id = 2
	testing.expect(t, host_rebuild_frame(&h))
	host_draw(&h)
	if testing.expect_value(t, len(h.image_cache), 1) {
		testing.expect_value(t, h.image_cache[0].id, u64(2))
	}
	testing.expect_value(t, read_px(r, surface, 8, 8), sdl.Color{0, 0, 255, 255})
	// Drawn again, the evicted image loads again and paints.
	graphics[0].image_id = 1
	testing.expect(t, host_rebuild_frame(&h))
	host_draw(&h)
	testing.expect_value(t, read_px(r, surface, 8, 8), sdl.Color{255, 0, 0, 255})
	// No #343 option: no decoder was ever made.
	testing.expect(t, h.image_async.decoder == nil)
	// Negative means no cap.
	h.app.image_cache_max_bytes = -1
	graphics[0].image_id = 2
	testing.expect(t, host_rebuild_frame(&h))
	host_draw(&h)
	testing.expect_value(t, len(h.image_cache), 2)
}

@(test)
test_smooth_graphic_paints_on_cpu :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(16, 16, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	r := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)
	h := Host{renderer = r, viewport = {16, 16}}
	defer dagda.frame_destroy(&h.frame)
	defer dagda.frame_destroy(&h.driver_frame)
	defer image_fill_cache_destroy(&h.image_fill_cache)
	defer destroy_image_cache(&h)
	s := Async_Scene{el = {info = {1, "pic"}, kind = .Image, bounds = {0, 0, 4, 1}}}
	h.app.user_data = &s
	h.app.canvas = async_canvas
	two := [8]u8{0, 0, 0, 255, 255, 255, 255, 255}
	sources := [?]Image_Source{{id = 1, format = .RGBA, width = 2, height = 1, bytes = two[:], sampling = .Smooth}}
	h.app.images = sources[:]
	graphics := [?]Graphic{{id = 1, image_id = 1}}
	h.app.graphics = graphics[:]
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	sdl.SetRenderDrawColor(r, 0, 0, 0, 255)
	sdl.RenderClear(r)
	host_draw(&h)
	want := [4]u8{0, 64, 191, 255}
	for v, x in want {
		testing.expect_value(t, read_px(r, surface, i32(x), 0).r, v)
	}
	if testing.expect_value(t, len(h.image_cache), 1) {
		testing.expect(t, h.image_cache[0].texture == nil)
	}
}
