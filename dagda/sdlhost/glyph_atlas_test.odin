#+test
package sdlhost

import "core:testing"
import "core:fmt"
import "core:sync"
import "core:os"
import "core:strings"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(test)
test_glyph_atlas_shelves_formats_and_overlap :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	font := Font{allocator = context.allocator}
	defer atlas_destroy(&font)
	mask := [200]u8{}
	mask[199] = 201
	g := Cached_Glyph{width = 200, height = 1, alpha = mask[:]}
	first := atlas_store(&font, &g)
	testing.expect_value(t, atlas_store(&font, &g), first)
	g.atlas = {}
	second := atlas_store(&font, &g)
	testing.expect_value(t, first.page, second.page)
	testing.expect_value(t, second.rect, sdl.Rect{0,1,200,1})
	p := font.atlas.pages[first.page-1]
	testing.expect_value(t, p.channels, 1)
	testing.expect_value(t, p.pixels[p.width+199], u8(201))

	surface := sdl.CreateSurface(4, 2, .RGBA32)
	if !testing.expect(t, surface != nil) { return }
	defer sdl.DestroySurface(surface)
	r := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t, r != nil) { return }
	defer sdl.DestroyRenderer(r)
	defer font_destroy_textures(&font)
	_ = sdl.SetRenderDrawColor(r, 0,0,0,255)
	_ = sdl.RenderClear(r)
	clip := sdl.Rect{1,0,2,2}
	_ = sdl.SetRenderClipRect(r, &clip)
	rgba := [8]u8{255,0,0,128, 255,0,0,128}
	color := Cached_Glyph{width = 2, height = 1, rgba = rgba[:]}
	b := atlas_batch_begin(&font,r)
	atlas_batch_glyph(&b,&color,-3,0,1,1,{0,255,0,255})
	testing.expect_value(t, len(font.atlas.draws), 0)
	atlas_batch_glyph(&b,&color,0,0,1,1,{0,255,0,255})
	atlas_batch_glyph(&b,&color,1,0,1,1,{0,0,255,255})
	testing.expect_value(t, b.area, sdl.Rect{1,0,2,1})
	testing.expect_value(t, font.atlas.pages[color.atlas.page-1].channels, 4)
	atlas_batch_draw(&b)
	_ = sdl.FlushRenderer(r)
	for expected, x in ([3]u8{0,192,128}) {
		color: sdl.Color
		testing.expect(t, sdl.ReadSurfacePixel(surface, i32(x), 0, &color.r, &color.g, &color.b, &color.a))
		testing.expect_value(t, color.r, expected)
	}
}

@(test)
test_glyph_cull_clip_and_legacy_overflow :: proc(t: ^testing.T) {
	h: Host
	if !testing.expect(t, font_init(&h.font)) { return }
	defer font_destroy(&h.font)
	row := dagda.Resolved_Element{info = {id = 1}, kind = .Label, text = "Visible overflow"}
	clip := sdl.Rect{0,0,100,100}
	testing.expect(t, !element_paint_visible(&h,row,{0,400,100,32},1,1,clip))
	testing.expect(t, element_paint_visible(&h,row,{-24,10,8,32},1,1,clip))
	testing.expect(t, !element_paint_visible(&h,row,{0,10,8,32},1,1,{}))
}

@(test)
test_atlas_page_budget_and_stale_slot :: proc(t: ^testing.T) {
	font := Font{allocator = context.allocator}
	defer atlas_destroy(&font)
	mask := make([]u8, 256*256)
	defer delete(mask)
	g := Cached_Glyph{width = 256, height = 256, alpha = mask}
	old := atlas_store(&font, &g)
	for size in 200..<256 {
		mask[0] = u8(size)
		next := Cached_Glyph{width = size, height = size, alpha = mask}
		testing.expect(t, atlas_store(&font, &next).page > 0)
		testing.expect(t, len(font.atlas.pages) <= ATLAS_PAGE_LIMIT)
	}
	mask[0] = 17
	fresh := atlas_store(&font, &g)
	testing.expect(t, fresh.generation != old.generation)
	testing.expect_value(t, font.atlas.pages[fresh.page-1].pixels[0], u8(17))
}

@(test)
test_invalid_popover_tail_restores_element_clip :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(128,128,.RGBA32)
	defer sdl.DestroySurface(surface)
	r := sdl.CreateSoftwareRenderer(surface)
	defer sdl.DestroyRenderer(r)
	h := Host{renderer = r}
	h.popover.has_tail, h.popover.tail_end = true, 1
	previous := sdl.Rect{100,100,5,5}
	_ = sdl.SetRenderClipRect(r, &previous)
	el := dagda.Resolved_Element{has_clip = true, clip_window = {10,10,40,40}}
	testing.expect(t, prepare_element_paint(&h,el,0,{10,10,40,40},1,1,{0,0,128,128},{},{}))
	actual: sdl.Rect
	_ = sdl.GetRenderClipRect(r,&actual)
	testing.expect_value(t, actual, sdl.Rect{10,10,40,40})
}

// Same alpha mask drawn twice over a changing background, with a partial
// clip, translucent foreground and overlapping bearings. Compare the result
// against the archived per-glyph texture path through SDL's software blitter.
@(test)
test_tinted_overlapping_quads :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	if !testing.expect(t, sdl.Init({.VIDEO})) { return }
	defer sdl.Quit()
	gpu := os.get_env("DAGDA_GPU_RENDERER", context.temp_allocator)
	driver := strings.clone_to_cstring(len(gpu)>0 ? gpu : "software", context.temp_allocator)
	win := sdl.CreateWindow("atlas", 64,32,{.HIDDEN})
	if !testing.expect(t, win != nil) { return }
	defer sdl.DestroyWindow(win)
	test_r := sdl.CreateRenderer(win, driver)
	if !testing.expect(t, test_r != nil) { return }
	defer sdl.DestroyRenderer(test_r)
	ref := sdl.CreateSurface(64,32,.XRGB8888)
	defer sdl.DestroySurface(ref)
	sw := sdl.CreateSoftwareRenderer(ref)
	defer sdl.DestroyRenderer(sw)
	font := Font{allocator = context.allocator}
	defer atlas_destroy(&font)
	mask: [16*16]u8
	pixels: [16*16]u32
	for &level,i in mask {
		level = u8(i)
		pixels[i] = 0xffffff | (u32(level)<<24)
	}
	g := Cached_Glyph{width=16,height=16,alpha=mask[:]}
	tex := sdl.CreateTexture(sw,.RGBA32,.STATIC,16,16)
	defer sdl.DestroyTexture(tex)
	_ = sdl.SetTextureBlendMode(tex,sdl.BLENDMODE_BLEND)
	_ = sdl.UpdateTexture(tex,nil,&pixels[0],64)
	// The second pass draws onto the same targets used by translucent fields.
	offscreen_sw := label_render_target(sw, 64, 32)
	offscreen_test := label_render_target(test_r, 64, 32)
	defer sdl.DestroyTexture(offscreen_sw)
	defer sdl.DestroyTexture(offscreen_test)
	for style in 0..<2 {
		if style == 1 {
			testing.expect(t,sdl.SetRenderTarget(sw,offscreen_sw))
			testing.expect(t,sdl.SetRenderTarget(test_r,offscreen_test))
		}
		for r in ([2]^sdl.Renderer{sw,test_r}) {
			_ = sdl.SetRenderClipRect(r,nil)
			for x in 0..<64 {
				_ = sdl.SetRenderDrawColor(r,u8(x*3),u8(220-2*x),u8(20+80*style),u8(255-style*90))
				col := sdl.FRect{f32(x),0,1,32}
				_ = sdl.RenderFillRect(r,&col)
			}
			clip := sdl.Rect{5,2,40,17}
			_ = sdl.SetRenderClipRect(r,&clip)
		}
		b := atlas_batch_begin(&font,test_r)
		for tint,i in ([3]sdl.Color{{255,255,255,255},{21,190,40,255},{191,33,214,145}}) {
			col := tint
			if style == 1 { col.r, col.b = col.b, col.r }
			x := 3+i*9
			atlas_batch_glyph(&b,&g,f32(x),4,1,1,col)
			_ = sdl.SetTextureColorMod(tex,col.r,col.g,col.b)
			_ = sdl.SetTextureAlphaMod(tex,col.a)
			dst := sdl.FRect{f32(x),4,16,16}
			_ = sdl.RenderTexture(sw,tex,nil,&dst)
		}
		atlas_batch_draw(&b)
		_ = sdl.FlushRenderer(sw)
		got := sdl.RenderReadPixels(test_r,nil)
		if !testing.expect(t, got != nil) { return }
		defer sdl.DestroySurface(got)
		reference := sdl.RenderReadPixels(sw,nil)
		if !testing.expect(t, reference != nil) { return }
		defer sdl.DestroySurface(reference)
		for y in i32(0)..<32 {
			for x in i32(0)..<64 {
				a,b: sdl.Color
				_ = sdl.ReadSurfacePixel(reference,x,y,&a.r,&a.g,&a.b,&a.a)
				_ = sdl.ReadSurfacePixel(got,x,y,&b.r,&b.g,&b.b,&b.a)
				if !testing.expectf(t,a==b,"pixel %d,%d: expected %v, got %v",x,y,a,b) { return }
			}
		}
	}
}

@(test)
test_window_density_option_and_override :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	key := "DAGDA_SDL_HIGH_PIXEL_DENSITY"
	previous, exists := os.lookup_env(key, context.temp_allocator)
	defer if exists { _ = os.set_env(key,previous) } else { _ = os.unset_env(key) }
	_ = os.unset_env(key)
	testing.expect(t, host_high_density(false,.Default))
	testing.expect(t, !host_high_density(true,.Default))
	testing.expect(t, !host_high_density(false,.One_X))
	testing.expect(t, host_high_density(true,.Native))
	for value in ([?]string{"0","false","NO","off"}) {
		_ = os.set_env(key,value)
		testing.expect(t, !host_high_density(false,.Native))
	}
	for value in ([?]string{"1","true","Yes","ON"}) {
		_ = os.set_env(key,value)
		testing.expect(t, host_high_density(true,.One_X))
	}
	for value in ([?]string{"","unknown"}) {
		_ = os.set_env(key,value)
		testing.expect(t, host_high_density(true,.Native))
		testing.expect(t, !host_high_density(false,.One_X))
	}
}

@(test)
test_atlas_large_mask_tiles_and_eviction_during_run :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	width :: 600
	height :: 260
	surf := sdl.CreateSurface(width, height, .XRGB8888)
	defer sdl.DestroySurface(surf)
	r := sdl.CreateSoftwareRenderer(surf)
	defer sdl.DestroyRenderer(r)
	font := Font{allocator = context.allocator}
	defer atlas_destroy(&font)
	mask := make([]u8, width*height)
	defer delete(mask)
	for &v,i in mask { v = u8(i%251) }
	large := Cached_Glyph{width = width, height = height, alpha = mask}
	b := atlas_batch_begin(&font,r)
	atlas_batch_glyph(&b,&large,0,0,1,1,{255,255,255,255})
	atlas_batch_draw(&b)
	testing.expect_value(t,len(font.atlas.pages),0)
	_ = sdl.FlushRenderer(r)
	for x in ([?]i32{254,255,256,257,510,511,512,599}) {
		for y in ([?]i32{0,255,256,259}) {
			pixel: sdl.Color
			_ = sdl.ReadSurfacePixel(surf,x,y,&pixel.r,&pixel.g,&pixel.b,&pixel.a)
			expected := [4]u8{0,0,0,255}
			atlas_tint(&expected,{255,255,255,255},mask[y*width+x])
			testing.expect_value(t,pixel.r,expected[0])
		}
	}

	// All draws queue before submission. Evict the first slot ten times,
	// then verify those earlier quads still reference their own masks.
	constant := make([]u8,ATLAS_EDGE*ATLAS_EDGE)
	defer delete(constant)
	for &v in constant { v = 255 }
	b = atlas_batch_begin(&font,r)
	for i in 0..<18 {
		g := Cached_Glyph{width = ATLAS_EDGE,height = ATLAS_EDGE,alpha = constant}
		atlas_batch_glyph(&b,&g,f32(i*16),0,1,1,{u8(10+i),40,80,255})
	}
	atlas_batch_draw(&b)
	_ = sdl.FlushRenderer(r)
	for i in 0..<18 {
		pixel: sdl.Color
		_ = sdl.ReadSurfacePixel(surf,i32(i*16),3,&pixel.r,&pixel.g,&pixel.b,&pixel.a)
		testing.expect_value(t,pixel.r,u8(10+i))
	}
	testing.expect_value(t,len(font.atlas.pages),ATLAS_PAGE_LIMIT)
}

@(test)
test_cull_ten_thousand_labels_without_font_work :: proc(t: ^testing.T) {
	h: Host
	if !testing.expect(t,font_init(&h.font)) { return }
	defer font_destroy(&h.font)
	for i in 0..<10_000 {
		buf: [64]u8
		row := dagda.Resolved_Element{kind = .Label, text = fmt.bprintf(buf[:],"製品 %d",i)}
		if element_paint_visible(&h,row,{0,4000+32*f32(i),640,32},1,1,{0,0,640,400}) {
			testing.expect(t,false,"offscreen inventory row reached the text painter")
			return
		}
	}
	testing.expect(t,h.font.shaper == nil)
	testing.expect_value(t,len(h.font.glyphs),0)
	testing.expect_value(t,len(h.font.atlas.pages),0)
}

@(test)
test_unshaped_native_draw_keeps_only_native_bitmaps :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	font: Font
	if !testing.expect(t,font_init(&font)) { return }
	defer font_destroy(&font)
	// Force the same fallback taken by fonts without shaping data.
	font.shaper = new(Shaper, font.allocator)
	font.shaper.allocator = font.allocator
	font.shaper.failed = true
	surface := sdl.CreateSurface(200,64,.RGBA32)
	defer sdl.DestroySurface(surface)
	r := sdl.CreateSoftwareRenderer(surface)
	defer sdl.DestroyRenderer(r)
	defer font_destroy_textures(&font)
	width := font_measure_width(&font,"AV",16)
	testing.expect_value(t,len(font.advances),2)
	testing.expect_value(t,font_measure_width(&font,"AVAV",16),2*width)
	testing.expect_value(t,len(font.glyphs),0)
	testing.expect_value(t,font_draw_text_baseline_face(&font,r,"AV",0,20,16,{},{200,200,200,255},2,2),width)
	testing.expect_value(t,len(font.glyphs),2)
	for key in font.glyphs { testing.expect_value(t,key.px_height,u32(32)) }
}

@(test)
test_atlas_dense_frames_reuse_then_trim :: proc(t: ^testing.T) {
	font := Font{allocator = context.allocator}
	defer atlas_destroy(&font)
	mask := make([]u8, ATLAS_EDGE*ATLAS_EDGE)
	defer delete(mask)
	glyphs: [12]Cached_Glyph
	for &g in glyphs { g = {width = ATLAS_EDGE, height = ATLAS_EDGE, alpha = mask} }
	for count, frame in ([?]int{12,12,2,12}) {
		a := &font.atlas
		a.frame_start, a.in_frame = a.clock, true
		for &g,i in glyphs[:count] {
			old := g.atlas
			slot := atlas_store(&font,&g)
			testing.expect(t, slot.page > 0)
			if frame == 1 || frame >= 2 && i < ATLAS_PAGE_LIMIT { testing.expect_value(t,slot,old) }
		}
		atlas_frame_end(&font)
		testing.expect_value(t,len(a.pages),max(count,ATLAS_PAGE_LIMIT))
	}
}

@(test)
test_unicode_ink_band :: proc(t: ^testing.T) {
	h: Host
	if !testing.expect(t,font_init(&h.font)) { return }
	defer font_destroy(&h.font)
	clip := sdl.Rect{0,0,120,100}
	for text in ([?]string{"Crème brûlée à Noël", "😀😃😄😁", "กุ้งแม่น้ำ", "á̧́́", "製品在庫"}) {
		el := dagda.Resolved_Element{kind = .Label,text = text}
		testing.expect(t, !element_paint_visible(&h,el,{0,320,120,32},1,1,clip))
		testing.expect(t, element_paint_visible(&h,el,{0,96,120,32},1,1,clip))
		testing.expect(t, !element_paint_visible(&h,el,{320,0,120,32},1,1,clip))
	}
	overflow := dagda.Resolved_Element{kind = .Label,text = "Crème brûlée à Noël"}
	testing.expect(t,element_paint_visible(&h,overflow,{-120,0,10,32},1,1,clip))
}

@(test)
test_logical_and_raster_advances :: proc(t: ^testing.T) {
	font: Font
	if !testing.expect(t,font_init(&font)) { return }
	defer font_destroy(&font)
	for height in ([?]f32{14,24,48}) {
		for ch in "A界😀 " {
			advance := font_logical_advance(&font,ch,height,{})
			g := font_get_glyph(&font,ch,height)
			testing.expect_value(t,advance,g.advance_x)
		}
	}
	testing.expect_value(t,len(font.advances),12)
	font_clear_metrics(&font)
	testing.expect_value(t,len(font.advances),0)
}

@(test)
test_cull_contains_rendered_unicode_ink :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	surface := sdl.CreateSurface(320,256,.RGBA32)
	if !testing.expect(t,surface != nil) { return }
	defer sdl.DestroySurface(surface)
	renderer := sdl.CreateSoftwareRenderer(surface)
	if !testing.expect(t,renderer != nil) { return }
	defer sdl.DestroyRenderer(renderer)
	h := Host{renderer = renderer}
	if !testing.expect(t,font_init(&h.font)) { return }
	defer font_destroy(&h.font)
	// A narrow legacy label can paint past its right edge. Test the actual
	// first and last painted pixel of each scanline, including stacked ink.
	box := dagda.Rect{8,160,24,28}
	for text in ([?]string{"Crème brûlée", "á́́́́́́́́́́́", "नमस्ते", "กุ้งแม่น้ำ", "😀界"}) {
		el := dagda.Resolved_Element{kind = .Label, text = text}
		_ = sdl.SetRenderDrawColor(renderer,0,0,0,0)
		_ = sdl.RenderClear(renderer)
		px := f32(24)
		x := label_single_line_x(box,font_measure_width(&h.font,text,px),{},0,false)
		font_draw_text(&h.font,renderer,text,x,box.y+(box.height-px)*0.5,px,{255,255,255,255})
		_ = sdl.FlushRenderer(renderer)
		found := false
		for y in 0..<int(surface.h) {
			row := ([^]u8)(surface.pixels)[y*int(surface.pitch):][:int(surface.w)*4]
			first, last := surface.w, i32(-1)
			for x in i32(0)..<surface.w {
				if row[4*x+3] != 0 { first, last = min(first,x), x }
			}
			if last < 0 { continue }
			found = true
			for edge in ([2]i32{first,last}) {
				testing.expectf(t,text_band_visible(&h,el,box,px,1,1,{edge,i32(y),1,1}),"culled %s at %d,%d",text,edge,y)
			}
		}
		testing.expect(t,found)
	}
}

@(test)
test_atlas_failure_lifetime :: proc(t: ^testing.T) {
	font := Font{allocator = context.allocator}
	font.atlas.gl.failed = true
	when ODIN_OS == .Darwin { font.atlas.metal.failed = true }
	font_clear_metrics(&font)
	testing.expect(t,font.atlas.gl.failed)
	when ODIN_OS == .Darwin { testing.expect(t,font.atlas.metal.failed) }
	atlas_release_renderer(&font.atlas)
	testing.expect(t,!font.atlas.gl.failed)
	when ODIN_OS == .Darwin { testing.expect(t,!font.atlas.metal.failed) }
}
