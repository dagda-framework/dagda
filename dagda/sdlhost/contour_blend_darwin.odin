#+build darwin
#+private
package sdlhost

import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"
import CA "vendor:darwin/QuartzCore"
import sdl "vendor:sdl3"

// Metal tile-memory programmable blending for exact SDL software parity (#319).
// Reads the colour attachment directly via [[color(0)]] inside SDL's active
// MTLRenderCommandEncoder with zero GPU readbacks, stalls, or allocations.
METAL_CONTOUR_SOURCE :: #load("contour_blend.metal", string)

Contour_Metal_State :: struct {
	pipelines: [2]^MTL.RenderPipelineState, // BGRA8Unorm and RGBA8Unorm
	failed:    bool,
}

contour_metal_release :: proc(metal: ^Contour_Metal_State) {
	for pipeline in metal.pipelines {
		if pipeline != nil {
			pipeline->release()
		}
	}
	metal^ = {}
}

contour_metal_draw_spans :: proc(metal: ^Contour_Metal_State, r: ^sdl.Renderer, spans: []Contour_Span, clip: sdl.Rect) -> bool {
	if metal.failed || len(spans) == 0 {
		return len(spans) == 0
	}
	if clip.w <= 0 || clip.h <= 0 {
		return true
	}
	encoder := (^MTL.RenderCommandEncoder)(sdl.GetRenderMetalCommandEncoder(r))
	if encoder == nil {
		return false
	}
	NS.scoped_autoreleasepool()
	dev := encoder->device()
	format := MTL.PixelFormat.BGRA8Unorm
	if target, ok := sdl.GetRenderTarget(r).?; ok && target != nil {
		#partial switch target.format {
		case .RGBA32: format = .RGBA8Unorm
		case .BGRA32:
		case: return false
		}
	} else {
		layer := (^CA.MetalLayer)(sdl.GetRenderMetalLayer(r))
		if layer == nil {
			return false
		}
		format = MTL.PixelFormat(layer->pixelFormat())
		if format != .BGRA8Unorm && format != .RGBA8Unorm {
			return false
		}
	}
	pipeline := &metal.pipelines[int(format == .RGBA8Unorm)]
	if pipeline^ == nil {
		metal.failed = true
		if !dev->supportsFamily(.Apple1) {
			return false
		}
		source := NS.String.alloc()->initWithOdinString(METAL_CONTOUR_SOURCE)
		defer source->release()
		lib, _ := dev->newLibraryWithSource(source, nil)
		if lib == nil {
			return false
		}
		defer lib->release()
		vs := lib->newFunctionWithName(NS.AT("contour_vertex"))
		fs := lib->newFunctionWithName(NS.AT("contour_fragment"))
		defer vs->release()
		defer fs->release()
		desc := MTL.RenderPipelineDescriptor.alloc()->init()
		defer desc->release()
		desc->setVertexFunction(vs)
		desc->setFragmentFunction(fs)
		desc->colorAttachments()->objectAtIndexedSubscript(0)->setPixelFormat(format)
		state, _ := dev->newRenderPipelineStateWithDescriptor(desc)
		if state == nil {
			return false
		}
		pipeline^ = state
		metal.failed = false
	}
	w, h: i32
	if !sdl.GetCurrentRenderOutputSize(r, &w, &h) || w <= 0 || h <= 0 {
		return false
	}
	c := intersect_sdl_rect(clip, {0, 0, w, h})
	if c.w <= 0 || c.h <= 0 {
		return true
	}
	encoder->setViewport({0, 0, f64(w), f64(h), 0, 1})
	encoder->setScissorRect({NS.UInteger(c.x), NS.UInteger(c.y), NS.UInteger(c.w), NS.UInteger(c.h)})
	encoder->setRenderPipelineState(pipeline^)
	size := [2]f32{f32(w), f32(h)}
	encoder->setVertexBytes(&size, size_of(size), 1)
	// setVertexBytes accepts up to 4 KiB per submission (200 * 20 = 4000 bytes).
	CHUNK :: 200
	#assert(CHUNK * size_of(Contour_Span) <= 4096)
	for offset := 0; offset < len(spans); offset += CHUNK {
		n := min(CHUNK, len(spans) - offset)
		encoder->setVertexBytes(&spans[offset], NS.UInteger(n * size_of(Contour_Span)), 0)
		encoder->drawPrimitives(.TriangleStrip, 0, 4, NS.UInteger(n))
	}
	return true
}
