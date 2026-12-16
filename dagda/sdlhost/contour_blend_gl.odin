#+private
package sdlhost

import "core:reflect"
import "core:strings"
import gl "vendor:OpenGL"
import sdl "vendor:sdl3"

// OpenGL GPU-side exact integer blending for contour edges and translucent
// fills (#319). Copies the current framebuffer region once into a reused
// backdrop texture via glCopyTexSubImage2D (no CPU readback) and composites
// all pairwise-disjoint spans with SDL3 software's truncating integer formula.
Contour_GL_State :: struct {
	ctx:                   sdl.GLContext,
	window:                ^sdl.Window,
	api:                   Contour_GL_Calls,
	backdrop, program:     u32,
	backdrop_w, backdrop_h: i32,
	region_uniform:        i32,
	backdrop_uniform:      i32,
	failed:                bool,
}

Contour_GL_Calls :: struct {
	ActiveTexture:      proc "system" (texture: u32),
	AttachShader:       proc "system" (program: u32, shader: u32),
	BindTexture:        proc "system" (target: u32, texture: u32),
	CompileShader:      proc "system" (shader: u32),
	CopyTexSubImage2D:  proc "system" (target: u32, level: i32, xoffset: i32, yoffset: i32, x: i32, y: i32, width: i32, height: i32),
	CreateProgram:      proc "system" () -> u32,
	CreateShader:       proc "system" (type: u32) -> u32,
	DeleteProgram:      proc "system" (program: u32),
	DeleteShader:       proc "system" (shader: u32),
	DeleteTextures:     proc "system" (n: i32, textures: [^]u32),
	Disable:            proc "system" (cap: u32),
	Enable:             proc "system" (cap: u32),
	GenTextures:        proc "system" (n: i32, textures: [^]u32),
	GetIntegerv:        proc "system" (pname: u32, data: ^i32),
	GetProgramiv:       proc "system" (program: u32, pname: u32, params: [^]i32),
	GetShaderiv:        proc "system" (shader: u32, pname: u32, params: [^]i32),
	GetUniformLocation: proc "system" (program: u32, name: cstring) -> i32,
	LinkProgram:        proc "system" (program: u32),
	Scissor:            proc "system" (x: i32, y: i32, width: i32, height: i32),
	ShaderSource:       proc "system" (shader: u32, count: i32, string: [^]cstring, length: [^]i32),
	TexImage2D:         proc "system" (target: u32, level: i32, internalformat: i32, width: i32, height: i32, border: i32, format: u32, type: u32, pixels: rawptr),
	TexParameteri:      proc "system" (target: u32, pname: u32, param: i32),
	Uniform1i:          proc "system" (location: i32, v0: i32),
	Uniform4f:          proc "system" (location: i32, v0: f32, v1: f32, v2: f32, v3: f32),
	UseProgram:         proc "system" (program: u32),
	Viewport:           proc "system" (x: i32, y: i32, width: i32, height: i32),
	Begin:              proc "system" (mode: u32),
	End:                proc "system" (),
	Vertex2f:           proc "system" (x, y: f32),
	Color4ub:           proc "system" (r, g, b, a: u8),
	PushAttrib:         proc "system" (bits: u32),
	PopAttrib:          proc "system" (),
}

contour_gl_load :: proc(api: ^Contour_GL_Calls) -> bool {
	for field in reflect.struct_fields_zipped(Contour_GL_Calls) {
		name := strings.concatenate({"gl", field.name})
		defer delete(name)
		cname := strings.clone_to_cstring(name)
		defer delete(cname)
		fn := sdl.GL_GetProcAddress(cname)
		if fn == nil {
			return false
		}
		(^sdl.FunctionPointer)(uintptr(api) + field.offset)^ = fn
	}
	return true
}

contour_gl_shader :: proc(api: ^Contour_GL_Calls, kind: u32, source: string) -> u32 {
	id := api.CreateShader(kind)
	length := i32(len(source))
	data := cstring(raw_data(source))
	api.ShaderSource(id, 1, &data, &length)
	api.CompileShader(id)
	ok: i32
	api.GetShaderiv(id, gl.COMPILE_STATUS, &ok)
	if ok == 0 {
		api.DeleteShader(id)
		return 0
	}
	return id
}

contour_gl_program :: proc(api: ^Contour_GL_Calls) -> u32 {
	vs := contour_gl_shader(api, gl.VERTEX_SHADER,
		"#version 120\nvoid main(){gl_Position=gl_Vertex;gl_FrontColor=gl_Color;}")
	if vs == 0 {
		return 0
	}
	defer api.DeleteShader(vs)
	fs := contour_gl_shader(api, gl.FRAGMENT_SHADER, #load("contour_blend.frag", string))
	if fs == 0 {
		return 0
	}
	defer api.DeleteShader(fs)
	id := api.CreateProgram()
	api.AttachShader(id, vs)
	api.AttachShader(id, fs)
	api.LinkProgram(id)
	ok: i32
	api.GetProgramiv(id, gl.LINK_STATUS, &ok)
	if ok == 0 {
		api.DeleteProgram(id)
		return 0
	}
	return id
}

contour_gl_release :: proc(g: ^Contour_GL_State) {
	defer g^ = {}
	if g.ctx == nil {
		return
	}
	window, ctx := sdl.GL_GetCurrentWindow(), sdl.GL_GetCurrentContext()
	if ctx != g.ctx && !sdl.GL_MakeCurrent(g.window, g.ctx) {
		return
	}
	defer if ctx != g.ctx { _ = sdl.GL_MakeCurrent(window, ctx) }
	if g.program != 0 {
		g.api.DeleteProgram(g.program)
	}
	if g.backdrop != 0 {
		g.api.DeleteTextures(1, &g.backdrop)
	}
}

contour_gl_draw_spans :: proc(g: ^Contour_GL_State, r: ^sdl.Renderer, spans: []Contour_Span, union_rect: sdl.Rect) -> bool {
	if g.failed || len(spans) == 0 {
		return len(spans) == 0
	}
	if !sdl.FlushRenderer(r) {
		return false
	}
	ctx := sdl.GL_GetCurrentContext()
	if ctx == nil || sdl.GL_GetCurrentWindow() != sdl.GetRenderWindow(r) {
		return false
	}
	api := &g.api
	if g.program == 0 {
		g.failed = true
		if !contour_gl_load(api) {
			return false
		}
		program := contour_gl_program(api)
		if program == 0 {
			return false
		}
		g.ctx = ctx
		g.window = sdl.GetRenderWindow(r)
		g.program = program
		g.region_uniform = api.GetUniformLocation(program, "region")
		g.backdrop_uniform = api.GetUniformLocation(program, "backdrop")
		api.GenTextures(1, &g.backdrop)
		g.failed = false
	}
	w, h: i32
	if !sdl.GetCurrentRenderOutputSize(r, &w, &h) || w <= 0 || h <= 0 {
		return false
	}
	area := intersect_sdl_rect(union_rect, {0, 0, w, h})
	if area.w <= 0 || area.h <= 0 {
		return true
	}

	api.PushAttrib(0xfffff)
	defer api.PopAttrib()
	prev_program: i32
	api.GetIntegerv(gl.CURRENT_PROGRAM, &prev_program)
	api.UseProgram(g.program)
	defer api.UseProgram(u32(prev_program))

	api.Disable(gl.BLEND)
	api.Disable(gl.DITHER)
	api.ActiveTexture(gl.TEXTURE0)
	api.BindTexture(gl.TEXTURE_2D, g.backdrop)
	if area.w > g.backdrop_w || area.h > g.backdrop_h {
		g.backdrop_w = max(g.backdrop_w, area.w)
		g.backdrop_h = max(g.backdrop_h, area.h)
		api.TexImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, g.backdrop_w, g.backdrop_h, 0, gl.RGBA, gl.UNSIGNED_BYTE, nil)
		api.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST)
		api.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST)
		api.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
		api.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
	}

	target := (sdl.GetRenderTarget(r).? or_else nil) != nil
	api.Viewport(0, 0, w, h)
	y0 := target ? area.y : h - area.y - area.h
	api.Enable(gl.SCISSOR_TEST)
	api.Scissor(area.x, y0, area.w, area.h)
	api.CopyTexSubImage2D(gl.TEXTURE_2D, 0, 0, 0, area.x, y0, area.w, area.h)
	api.Uniform1i(g.backdrop_uniform, 0)
	api.Uniform4f(g.region_uniform, f32(area.x), f32(y0), f32(g.backdrop_w), f32(g.backdrop_h))

	inv_w := 2.0 / f32(w)
	inv_h := 2.0 / f32(h)
	api.Begin(7) // GL_QUADS
	for sp in spans {
		api.Color4ub(sp.color.r, sp.color.g, sp.color.b, sp.color.a)
		fx0 := f32(sp.dst.x) * inv_w - 1
		fx1 := f32(sp.dst.x + sp.dst.w) * inv_w - 1
		fy0 := f32(sp.dst.y) * inv_h - 1
		fy1 := f32(sp.dst.y + sp.dst.h) * inv_h - 1
		if !target {
			fy0, fy1 = -fy0, -fy1
		}
		api.Vertex2f(fx0, fy0)
		api.Vertex2f(fx1, fy0)
		api.Vertex2f(fx1, fy1)
		api.Vertex2f(fx0, fy1)
	}
	api.End()
	return true
}
