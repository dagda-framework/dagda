#+build !linux
#+build !darwin
#+build !windows
package sdlhost

// platform_find_family looks up an installed family by name. Outside Linux,
// macOS and Windows only App.font_families are searched: an installed family
// that is not registered falls back to the UI font.
@(private = "package")
platform_find_family :: proc(lib: FT_Library, name: string) -> (refs: [4]Family_Face_Ref, ok: bool) {
	return {}, false
}
