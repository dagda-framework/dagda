#+test
package sdlhost

import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(test)
test_custom_layer_composition :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	State :: struct {
		elements: [1]dagda.Canvas_Element,
		calls: int,
	}
	canvas :: proc(data: rawptr) -> dagda.Canvas {
		return {size={160,120}, elements=(^State)(data).elements[:]}
	}
	paint :: proc(data: rawptr, _: dagda.Object_Id, ctx: ^Draw_Context) {
		(^State)(data).calls += 1
		draw_fill_rect(ctx, {-10,-10,100,60}, {0,0,0,255})
		draw_stroke_rect(ctx, {0,0,80,40}, 6, {200,200,200,255})
		rgba := [4]u8{200,0,0,255}
		draw_rgba(ctx, {0,0,40,40}, 1, 1, rgba[:])
		polygon := [?]dagda.Point{{44,10},{60,10},{60,30},{44,30}}
		draw_polygon(ctx, polygon[:], {0,200,0,255})
	}
	state := State{elements={{info={17,"test.custom"}, kind=.Custom, bounds={10,10,80,40}}}}
	surface := sdl.CreateSurface(320,240,.RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	drawings := [?]Custom_Drawing{{id=17, paint=paint}}
	rotations := [?]dagda.Element_Rotation{{id=17, angle_degrees=90}}
	ids := [?]dagda.Object_Id{17}
	scroll := [?]dagda.Scroll_Container{{id=19, viewport={30,20,90,60}, content_size={90,60}, child_ids=ids[:]}}
	palette := dagda.Palette{sheet=dagda.Color{0,0,0,255}}
	e := embed_surface(surface, {160,120}, canvas, &state,
		{custom_drawings=drawings[:], rotations=rotations[:], scroll_containers=scroll[:], palette=&palette})
	if !testing.expect(t, e != nil) { return }
	defer embed_destroy(e)
	opacities := [?]dagda.Element_Opacity{{id=17, opacity=0.5}}
	e.host.app.opacities = opacities[:]
	for _ in 0..<2 { testing.expect(t, embed_step(e)) }
	testing.expect_value(t, state.calls, 1)
	// Centre (80,50). Rotation turns the red left half upward. The
	// scroll viewport clips the first ten logical rows of the rotated box.
	for sample in ([5][4]int{{80,57,0,100},{80,15,0,0},{80,25,100,0},{80,75,0,0},{62,65,100,100}}) {
		for dy in 0..<3 {
			for dx in 0..<3 {
				r,g,b,a: u8
				testing.expect(t, sdl.ReadSurfacePixel(surface, i32(2*sample[0]+dx),
					i32(2*sample[1]+dy), &r,&g,&b,&a))
				testing.expectf(t, abs(int(r)-sample[2]) <= 1 && abs(int(g)-sample[3]) <= 1,
					"block (%d,%d) offset (%d,%d): rg=(%d,%d), expected (%d,%d)",
					sample[0],sample[1],dx,dy,r,g,sample[2],sample[3])
			}
		}
	}
}

@(test)
test_custom_layer_gpu :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	gpu := os.get_env("DAGDA_GPU_RENDERER", context.temp_allocator)
	if gpu == "" { return }
	if !testing.expect(t, sdl.Init({.VIDEO})) { return }
	defer sdl.Quit()
	paint :: proc(_: rawptr, _: dagda.Object_Id, ctx: ^Draw_Context) {
		draw_fill_rect(ctx, {-10,-10,100,100}, {24,40,58,255})
		draw_fill_rect(ctx, {5,5,10,10}, {70,201,166,255})
	}
	for scale in 1..=2 {
		w := sdl.CreateWindow("Custom drawing", i32(40*scale), i32(40*scale), {.HIDDEN})
		if !testing.expect(t, w != nil) { return }
		defer sdl.DestroyWindow(w)
		r := sdl.CreateRenderer(w, strings.clone_to_cstring(gpu, context.temp_allocator))
		if !testing.expect(t, r != nil) { return }
		defer sdl.DestroyRenderer(r)
		h := Host{renderer=r, viewport={40,40}}
		drawings := [?]Custom_Drawing{{id=17, paint=paint, corner_radius=5}}
		elements := [?]dagda.Resolved_Element{{info={17,"chart.samples"}, kind=.Custom,
			bounds={10,10,20,20}, canvas_bounds={10,10,20,20}}}
		h.app.custom_drawings = drawings[:]
		h.frame.elements = elements[:]
		defer {
			for layer in h.custom_layers { delete(layer.image.pixels) }
			delete(h.custom_layers)
		}
		if !testing.expect(t, custom_rebuild(&h)) { return }
		defer image_fill_cache_destroy(&h.image_fill_cache)
		sdl.SetRenderDrawColor(r, 0,0,0,255)
		sdl.RenderClear(r)
		f := f32(scale)
		custom_paint(&h, elements[0], {10*f,10*f,20*f,20*f}, f,f,1)
		read := sdl.RenderReadPixels(r,nil)
		if !testing.expect(t, read != nil) { return }
		defer sdl.DestroySurface(read)
		for sample in ([3][5]int{{8,8,0,0,0},{12,16,24,40,58},{17,17,70,201,166}}) {
			for y in 0..<3 {
				for x in 0..<3 {
					r,g,b,a: u8
					testing.expect(t, sdl.ReadSurfacePixel(read,i32(sample[0]*scale+x),i32(sample[1]*scale+y),&r,&g,&b,&a))
					testing.expect(t, int(r)==sample[2] && int(g)==sample[3] && int(b)==sample[4])
				}
			}
		}
	}
}

// A layer larger than one texture must not fail the rebuild (which ends the
// app); it rasterises at a reduced size and still fills its bounds.
@(test)
test_custom_layer_oversize_is_clamped :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	State :: struct {
		elements: [1]dagda.Canvas_Element,
	}
	canvas :: proc(data: rawptr) -> dagda.Canvas {
		return {size={160,120}, elements=(^State)(data).elements[:]}
	}
	paint :: proc(_: rawptr, _: dagda.Object_Id, ctx: ^Draw_Context) {
		draw_fill_rect(ctx, {0,0,ctx.size.width,ctx.size.height}, {200,0,0,255})
	}
	// 10,000 x 1,000 points at 2x is 20,000 x 2,000 pixels: over both limits.
	state := State{elements={{info={21,"test.custom.huge"}, kind=.Custom, bounds={0,0,10000,1000}}}}
	surface := sdl.CreateSurface(320,240,.RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	drawings := [?]Custom_Drawing{{id=21, paint=paint}}
	e := embed_surface(surface, {160,120}, canvas, &state, {custom_drawings=drawings[:]})
	if !testing.expect(t, e != nil) { return }
	defer embed_destroy(e)
	testing.expect(t, embed_step(e))
	layer := custom_layer_of(&e.host, 21)
	if !testing.expect(t, layer != nil) { return }
	testing.expect(t, layer.image.width <= 16384 && layer.image.width*layer.image.height <= 16777216)
	r,g,b,a: u8
	testing.expect(t, sdl.ReadSurfacePixel(surface, 40, 40, &r,&g,&b,&a))
	testing.expectf(t, r >= 190 && g <= 10, "expected the clamped layer to fill its bounds, got rg=(%d,%d)", r, g)
}

@(test)
test_custom_element_can_be_disabled :: proc(t: ^testing.T) {
	testing.expect_value(t, dagda.element_actions(.Custom, false), dagda.Action_Set{.Activate})
	testing.expect_value(t, dagda.element_actions(.Custom, true), dagda.Action_Set{})
}
