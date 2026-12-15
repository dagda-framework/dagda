#+private
package sdlhost

import "core:reflect"
import "core:strings"
import gl "vendor:OpenGL"
import sdl "vendor:sdl3"

// SDL's desktop GL renderer uses a compatibility context. Use its current
// framebuffer (also valid for texture targets). The backdrop stays on the
// GPU: copy a rectangle for a group of disjoint quads, refresh it before
// overlapping ink, then perform the software blitter's integer rounding.
GL_Atlas :: struct {
	ctx: sdl.GLContext,
	window: ^sdl.Window,
	api: GL_Calls,
	backdrop, program: u32,
	region_uniform: i32,
	failed: bool,
}
// Load from the active context. Dagda must not replace an application's
// process-wide OpenGL dispatch table.
GL_Calls :: struct {
	ActiveTexture: proc "system" (texture: u32),
	AttachShader: proc "system" (program: u32, shader: u32),
	BindTexture: proc "system" (target: u32, texture: u32),
	CompileShader: proc "system" (shader: u32),
	CopyTexImage2D: proc "system" (target: u32, level: i32, internalformat: u32, x: i32, y: i32, width: i32, height: i32, border: i32),
	CreateProgram: proc "system" () -> u32,
	CreateShader: proc "system" (type: u32) -> u32,
	DeleteProgram: proc "system" (program: u32),
	DeleteShader: proc "system" (shader: u32),
	DeleteTextures: proc "system" (n: i32, textures: [^]u32),
	Disable: proc "system" (cap: u32),
	Enable: proc "system" (cap: u32),
	GenTextures: proc "system" (n: i32, textures: [^]u32),
	GetIntegerv: proc "system" (pname: u32, data: ^i32),
	GetProgramiv: proc "system" (program: u32, pname: u32, params: [^]i32),
	GetShaderiv: proc "system" (shader: u32, pname: u32, params: [^]i32),
	GetUniformLocation: proc "system" (program: u32, name: cstring) -> i32,
	LinkProgram: proc "system" (program: u32),
	PixelStorei: proc "system" (pname: u32, param: i32),
	Scissor: proc "system" (x: i32, y: i32, width: i32, height: i32),
	ShaderSource: proc "system" (shader: u32, count: i32, string: [^]cstring, length: [^]i32),
	TexImage2D: proc "system" (target: u32, level: i32, internalformat: i32, width: i32, height: i32, border: i32, format: u32, type: u32, pixels: rawptr),
	TexParameteri: proc "system" (target: u32, pname: u32, param: i32),
	Uniform1i: proc "system" (location: i32, v0: i32),
	Uniform4f: proc "system" (location: i32, v0: f32, v1: f32, v2: f32, v3: f32),
	UseProgram: proc "system" (program: u32),
	Viewport: proc "system" (x: i32, y: i32, width: i32, height: i32),
	Begin: proc "system"(mode: u32),
	End: proc "system"(),
	Vertex2f: proc "system"(x, y: f32),
	TexCoord2f: proc "system"(x, y: f32),
	Color4ub: proc "system"(r,g,b,a: u8),
	PushAttrib: proc "system"(bits: u32),
	PopAttrib: proc "system"(),
}

atlas_gl_load :: proc(api: ^GL_Calls) -> bool {
	for field in reflect.struct_fields_zipped(GL_Calls) {
		name := strings.concatenate({"gl", field.name})
		defer delete(name)
		cname := strings.clone_to_cstring(name)
		defer delete(cname)
		fn := sdl.GL_GetProcAddress(cname)
		if fn == nil { return false }
		(^sdl.FunctionPointer)(uintptr(api)+field.offset)^ = fn
	}
	return true
}

atlas_gl_shader :: proc(api: ^GL_Calls, kind: u32, source: string) -> u32 {
	id := api.CreateShader(kind)
	length := i32(len(source))
	data := cstring(raw_data(source))
	api.ShaderSource(id,1,&data,&length)
	api.CompileShader(id)
	ok: i32
	api.GetShaderiv(id,gl.COMPILE_STATUS,&ok)
	if ok == 0 { api.DeleteShader(id); return 0 }
	return id
}

atlas_gl_program :: proc(api: ^GL_Calls) -> u32 {
	vs := atlas_gl_shader(api,gl.VERTEX_SHADER,
		"#version 120\nvoid main(){gl_Position=gl_Vertex;gl_FrontColor=gl_Color;gl_TexCoord[0]=gl_MultiTexCoord0;}")
	if vs == 0 { return 0 }
	defer api.DeleteShader(vs)
	source := #config(DAGDA_ATLAS_FORCE_SHADER_FAILURE, false) ? "invalid shader" : #load("glyph_atlas.frag",string)
	fs := atlas_gl_shader(api,gl.FRAGMENT_SHADER,source)
	if fs == 0 { return 0 }
	defer api.DeleteShader(fs)
	id := api.CreateProgram()
	api.AttachShader(id,vs)
	api.AttachShader(id,fs)
	api.LinkProgram(id)
	ok: i32
	api.GetProgramiv(id,gl.LINK_STATUS,&ok)
	if ok == 0 { api.DeleteProgram(id); return 0 }
	return id
}

atlas_gl_release :: proc(g: ^GL_Atlas) {
	defer g^ = {}
	if g.ctx == nil { return }
	api := &g.api
	window, ctx := sdl.GL_GetCurrentWindow(), sdl.GL_GetCurrentContext()
	if ctx != g.ctx && !sdl.GL_MakeCurrent(g.window,g.ctx) { return }
	defer if ctx != g.ctx { _ = sdl.GL_MakeCurrent(window,ctx) }
	api.DeleteProgram(g.program)
	api.DeleteTextures(1, &g.backdrop)
}

atlas_gl_release_texture :: proc(g: ^GL_Atlas, m: ^Atlas_Material) {
	if m.gl_texture == 0 { return }
	window, ctx := sdl.GL_GetCurrentWindow(), sdl.GL_GetCurrentContext()
	if ctx != g.ctx && !sdl.GL_MakeCurrent(g.window,g.ctx) { return }
	defer if ctx != g.ctx { _ = sdl.GL_MakeCurrent(window,ctx) }
	g.api.DeleteTextures(1,&m.gl_texture)
}

atlas_gl_quads :: proc(b: ^Atlas_Batch, page: ^Atlas_Page, run: []Atlas_Draw) -> bool {
	g := &b.font.atlas.gl
	if g.failed { return false }
	r := b.renderer
	if !sdl.FlushRenderer(r) { return false }
	ctx := sdl.GL_GetCurrentContext()
	if ctx == nil || sdl.GL_GetCurrentWindow() != sdl.GetRenderWindow(r) { return false }
	m := &page.material
	api := &g.api
	if g.program == 0 {
		g.failed = true
		when #config(DAGDA_ATLAS_FORCE_SHADER_FAILURE, false) { b.font.atlas.shader_attempts += 1 }
		if !atlas_gl_load(api) { return false }
		program := atlas_gl_program(api)
		if program == 0 { return false }
		g.ctx, g.window, g.program = ctx, sdl.GetRenderWindow(r), program
		g.failed = false
		g.region_uniform = api.GetUniformLocation(program,"region")
		api.GenTextures(1,&g.backdrop)
	}
	api.PushAttrib(0xfffff) // GL_ALL_ATTRIB_BITS, includes multi-texture bindings
	defer api.PopAttrib()
	program: i32
	api.GetIntegerv(gl.CURRENT_PROGRAM,&program)
	api.UseProgram(g.program)
	defer api.UseProgram(u32(program))
	api.Disable(gl.BLEND)
	api.Disable(gl.DITHER)
	api.ActiveTexture(gl.TEXTURE0)
	if m.gl_texture == 0 { api.GenTextures(1,&m.gl_texture) }
	api.BindTexture(gl.TEXTURE_2D,m.gl_texture)
	if m.native_version != page.version {
		alignment, row_length: i32
		api.GetIntegerv(gl.UNPACK_ALIGNMENT,&alignment)
		api.GetIntegerv(gl.UNPACK_ROW_LENGTH,&row_length)
		api.PixelStorei(gl.UNPACK_ROW_LENGTH,0)
		api.PixelStorei(gl.UNPACK_ALIGNMENT,1)
		api.TexImage2D(gl.TEXTURE_2D,0,gl.ALPHA8,i32(page.width),i32(page.height),0,gl.ALPHA,gl.UNSIGNED_BYTE,raw_data(page.pixels))
		api.PixelStorei(gl.UNPACK_ALIGNMENT,alignment)
		api.PixelStorei(gl.UNPACK_ROW_LENGTH,row_length)
		api.TexParameteri(gl.TEXTURE_2D,gl.TEXTURE_MIN_FILTER,gl.NEAREST)
		api.TexParameteri(gl.TEXTURE_2D,gl.TEXTURE_MAG_FILTER,gl.NEAREST)
		m.native_version = page.version
	}
	api.ActiveTexture(gl.TEXTURE1)
	api.BindTexture(gl.TEXTURE_2D,g.backdrop)
	api.TexParameteri(gl.TEXTURE_2D,gl.TEXTURE_MIN_FILTER,gl.NEAREST)
	api.TexParameteri(gl.TEXTURE_2D,gl.TEXTURE_MAG_FILTER,gl.NEAREST)
	api.Uniform1i(api.GetUniformLocation(g.program,"backdrop"),1)
	w,h: i32
	_ = sdl.GetCurrentRenderOutputSize(r,&w,&h)
	target := (sdl.GetRenderTarget(r).? or_else nil) != nil
	api.Viewport(0,0,w,h)
	clip := b.clip
	api.Enable(gl.SCISSOR_TEST)
	api.Scissor(clip.x,target ? clip.y : h-clip.y-clip.h,clip.w,clip.h)
	for start := 0; start < len(run); {
		end := start+1
		area := intersect_sdl_rect(run[start].dst,clip)
		for end < len(run) {
			next := intersect_sdl_rect(run[end].dst,clip)
			if sdl.HasRectIntersection(area,next) { break }
			_ = sdl.GetRectUnion(area,next,&area)
			end += 1
		}
		y0 := target ? area.y : h-area.y-area.h
		api.CopyTexImage2D(gl.TEXTURE_2D,0,gl.RGBA8,area.x,y0,area.w,area.h,0)
		api.Uniform4f(g.region_uniform,f32(area.x),f32(y0),f32(area.w),f32(area.h))
		api.Begin(7) // GL_QUADS
		for cmd in run[start:end] {
			api.Color4ub(cmd.tint.r,cmd.tint.g,cmd.tint.b,cmd.tint.a)
			for corner in 0..<4 {
				x,y := i32(corner==1 || corner==2),i32(corner>=2)
				src,dst := cmd.glyph.atlas.rect,cmd.dst
				api.TexCoord2f(f32(src.x+x*src.w)/f32(page.width),f32(src.y+y*src.h)/f32(page.height))
				py := 2*f32(dst.y+y*dst.h)/f32(h)-1
				api.Vertex2f(2*f32(dst.x+x*dst.w)/f32(w)-1,target ? py : -py)
			}
		}
		api.End()
		start = end
	}
	return true
}
