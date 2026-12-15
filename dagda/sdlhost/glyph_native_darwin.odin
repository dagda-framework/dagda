#+private
package sdlhost

import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"
import sdl "vendor:sdl3"

// The software blitter truncates each product before addition. Fixed-function
// Metal blending rounds the sum. Read the attachment in tile memory so a
// later quad sees the exact byte written by an overlapping earlier glyph.
METAL_GLYPH_SOURCE :: #load("glyph_atlas.metal", string)

Metal_Atlas :: struct { pipeline: ^MTL.RenderPipelineState, format: MTL.PixelFormat }

atlas_metal_release :: proc(metal: ^Metal_Atlas) {
	metal.pipeline->release()
	metal^ = {}
}

atlas_native_release :: proc(m: ^Atlas_Material) {
	(^MTL.Texture)(m.metal_texture)->release()
}

atlas_native_quads :: proc(b: ^Atlas_Batch, page: ^Atlas_Page, run: []Atlas_Draw) -> bool {
	r := b.renderer
	metal := &b.font.atlas.metal
	encoder := (^MTL.RenderCommandEncoder)(sdl.GetRenderMetalCommandEncoder(r))
	if encoder == nil { return false }
	NS.scoped_autoreleasepool()
	m := &page.material
	dev := encoder->device()
	format := MTL.PixelFormat.BGRA8Unorm
	if target, ok := sdl.GetRenderTarget(r).?; ok && target != nil {
		#partial switch target.format {
		case .RGBA32: format = .RGBA8Unorm
		case .BGRA32:
		case: return false
		}
	}
	if metal.pipeline == nil || metal.format != format {
		source := NS.String.alloc()->initWithOdinString(METAL_GLYPH_SOURCE)
		defer source->release()
		lib, _ := dev->newLibraryWithSource(source, nil)
		if lib == nil { return false }
		defer lib->release()
		vs := lib->newFunctionWithName(NS.AT("glyph_vertex"))
		fs := lib->newFunctionWithName(NS.AT("glyph_fragment"))
		defer vs->release()
		defer fs->release()
		desc := MTL.RenderPipelineDescriptor.alloc()->init()
		defer desc->release()
		desc->setVertexFunction(vs)
		desc->setFragmentFunction(fs)
		desc->colorAttachments()->objectAtIndexedSubscript(0)->setPixelFormat(format)
		state, _ := dev->newRenderPipelineStateWithDescriptor(desc)
		if state == nil { return false }
		metal.pipeline->release()
		metal.pipeline, metal.format = state, format
	}
	if m.metal_texture == nil || m.native_version != page.version {
		// A preceding draw can still be sampling the previous generation.
		desc := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(.R8Uint, NS.UInteger(page.width), NS.UInteger(page.height), false)
		desc->setStorageMode(.Shared)
		tex := dev->newTextureWithDescriptor(desc)
		if tex == nil { return false }
		tex->replaceRegion({size = {NS.UInteger(page.width),NS.UInteger(page.height),1}}, 0, raw_data(page.pixels), NS.UInteger(page.width))
		(^MTL.Texture)(m.metal_texture)->release()
		m.metal_texture, m.native_version = tex, page.version
	}
	w, h: i32
	_ = sdl.GetCurrentRenderOutputSize(r, &w, &h)
	encoder->setViewport({0,0,f64(w),f64(h),0,1})
	clip := b.clip
	encoder->setScissorRect({NS.UInteger(clip.x),NS.UInteger(clip.y),NS.UInteger(clip.w),NS.UInteger(clip.h)})
	encoder->setRenderPipelineState(metal.pipeline)
	encoder->setFragmentTexture((^MTL.Texture)(m.metal_texture), 0)
	size := [2]f32{f32(w), f32(h)}
	encoder->setVertexBytes(&size, size_of(size), 1)
	// setVertexBytes accepts up to 4 KiB per submission.
	instances: [64]struct {dst, src: sdl.Rect, tint: sdl.Color}
	for offset := 0; offset < len(run); offset += len(instances) {
		n := min(len(instances), len(run)-offset)
		for cmd,i in run[offset:][:n] { instances[i] = {cmd.dst, cmd.glyph.atlas.rect, cmd.tint} }
		encoder->setVertexBytes(&instances[0], NS.UInteger(n*size_of(instances[0])), 0)
		encoder->drawPrimitives(.TriangleStrip, 0, 4, NS.UInteger(n))
	}
	return true
}
