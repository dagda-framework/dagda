#+test
package sdlhost

import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Mark the already-uploaded texture, then rebuild and draw repeatedly. The
// mark proves the host neither replaced the texture nor uploaded into it again.
@(test)
test_graphic_texture_cache_across_rebuilds :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(16, 16, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	r := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)
	h := Host{renderer=r, viewport={16,16}}
	defer destroy_image_cache(&h)
	defer dagda.frame_destroy(&h.frame)
	defer dagda.frame_destroy(&h.driver_frame)
	el := dagda.Canvas_Element{info={1,"pic"}, kind=.Image, bounds={0,0,16,16}}
	h.app.user_data = &el
	h.app.canvas = proc(data: rawptr) -> dagda.Canvas {
		return {size={16,16}, elements=([^]dagda.Canvas_Element)(data)[:1]}
	}
	sources := [?]Image_Source{
		{id=0, format=.PNG, bytes=#load("../../examples/shapes/tile.png", []u8)},
		{id=2, format=.JPEG, bytes=#load("../../examples/shapes/tests/solid.jpg", []u8)},
	}
	h.app.images = sources[:]
	graphics := [?]Graphic{{id=1, image_id=0}}
	h.app.graphics = graphics[:]
	if !testing.expect(t, host_rebuild_frame(&h)) { return }
	host_draw(&h)
	if !testing.expect_value(t, len(h.image_cache), 1) { return }
	texture := h.image_cache[0].texture
	mark := [4][4]u8{{7,8,9,255}, {7,8,9,255}, {7,8,9,255}, {7,8,9,255}}
	testing.expect(t, sdl.UpdateTexture(texture, nil, &mark[0], 8))
	for i in 1..=3 {
		el.bounds.x = f32(i)
		testing.expect(t, host_rebuild_frame(&h))
		host_draw(&h)
		sdl.FlushRenderer(r)
		color: sdl.Color
		testing.expect(t, sdl.ReadSurfacePixel(surface, 8, 8, &color.r, &color.g, &color.b, &color.a))
		testing.expect_value(t, color, sdl.Color{7,8,9,255})
		testing.expect(t, h.image_cache[0].texture == texture)
	}
	graphics[0].image_id = 2
	testing.expect(t, host_rebuild_frame(&h))
	host_draw(&h)
	testing.expect_value(t, len(h.image_cache), 2)
	sdl.FlushRenderer(r)
	color: sdl.Color
	testing.expect(t, sdl.ReadSurfacePixel(surface, 8, 8, &color.r, &color.g, &color.b, &color.a))
	testing.expect(t, color.r >= 197 && color.r <= 203 && color.g >= 37 && color.g <= 43 && color.b >= 17 && color.b <= 23)
	// Empty/truncated input paints nothing and releases partial decoder state.
	bad := sources[0]
	bad.bytes = bad.bytes[:8]
	testing.expect(t, load_image(r,bad).texture == nil)
	testing.expect(t, load_image(r,{format=.RGBA,width=2,height=2,bytes=bad.bytes}).texture == nil)
	h.app.images = sources[1:]
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, len(h.image_cache), 1)
	testing.expect_value(t, h.image_cache[0].id, u64(2))
	raw := [?]u8{110,120,130,255}
	sources[1] = {id=3, format=.RGBA, width=1, height=1, bytes=raw[:]}
	graphics[0].image_id = 3
	testing.expect(t, host_rebuild_frame(&h))
	host_draw(&h)
	sdl.FlushRenderer(r)
	testing.expect(t, sdl.ReadSurfacePixel(surface, 8, 8, &color.r, &color.g, &color.b, &color.a))
	testing.expect_value(t, color, sdl.Color{110,120,130,255})

	// A running app refreshes its borrowed slots in place. An empty slot
	// neither owns ID zero nor shadows a later live asset with that ID.
	h.app.images = sources[:]
	sources[0] = {}
	sources[1] = {id=0, format=.RGBA, width=1, height=1, bytes=raw[:]}
	graphics[0].image_id = 0
	testing.expect(t, host_rebuild_frame(&h))
	host_draw(&h)
	if !testing.expect_value(t, len(h.image_cache), 1) { return }
	testing.expect_value(t, h.image_cache[0].id, u64(0))
	sources[1] = {}
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, len(h.image_cache), 0)
}
