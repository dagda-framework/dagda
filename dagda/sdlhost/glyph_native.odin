#+build !darwin
#+private
package sdlhost
Metal_Atlas :: struct {}
atlas_metal_release :: proc(metal: ^Metal_Atlas) {}
atlas_native_release :: proc(m: ^Atlas_Material) {}
atlas_native_quads :: proc(b: ^Atlas_Batch, p: ^Atlas_Page, run: []Atlas_Draw) -> bool { return false }
