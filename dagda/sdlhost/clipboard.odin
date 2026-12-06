package sdlhost

import "core:mem"
import "core:strings"
import sdl "vendor:sdl3"

// Binary MIME clipboard support for sdlhost (GH #214).
//
// Desktop mode backs binary queries and reads with SDL3's SDL_HasClipboardData /
// SDL_GetClipboardData / SDL_SetClipboardData. Headless/test mode (--control-stdin
// or unit tests using Memory_Clipboard) uses deterministic in-memory storage.
//
// Byte ownership:
//   clipboard_data returns a freshly allocated []u8 owned by the caller using
//   the supplied allocator. Free it with delete(data, allocator) when ok is true.
//   UTF-8 text clipboard operations (clipboard_get / clipboard_set and editable
//   text field Ctrl+V / Cmd+V paste) continue to work unchanged.

MIME_IMAGE_PNG  :: "image/png"
MIME_IMAGE_JPEG :: "image/jpeg"

@(private = "package")
Clipboard_Has_Data_Proc :: #type proc(ctx: rawptr, mime_type: string) -> bool

@(private = "package")
Clipboard_Get_Data_Proc :: #type proc(ctx: rawptr, mime_type: string, allocator: mem.Allocator) -> ([]u8, bool)

@(private = "package")
Clipboard_Set_Data_Proc :: #type proc(ctx: rawptr, mime_type: string, data: []u8) -> bool

@(private = "package")
Memory_Clipboard_Entry :: struct {
	mime_type: string,
	data:      []u8,
}

@(private = "file")
valid_mime_type :: proc(mime_type: string) -> bool {
	return len(mime_type) > 0 && strings.index_byte(mime_type, 0) < 0
}

@(private = "package")
memory_clipboard_clear_entries :: proc(mc: ^Memory_Clipboard) {
	if mc == nil {
		return
	}
	alloc := mc.allocator.procedure != nil ? mc.allocator : context.allocator
	for entry in mc.entries {
		delete(entry.mime_type, alloc)
		delete(entry.data, alloc)
	}
	clear(&mc.entries)
}

@(private = "package")
memory_clipboard_set_data :: proc(ctx: rawptr, mime_type: string, data: []u8) -> bool {
	mc := (^Memory_Clipboard)(ctx)
	if mc == nil || !valid_mime_type(mime_type) || len(data) == 0 {
		return false
	}
	alloc := mc.allocator.procedure != nil ? mc.allocator : context.allocator
	cloned_mime, mime_err := strings.clone(mime_type, alloc)
	if mime_err != nil || len(cloned_mime) != len(mime_type) {
		delete(cloned_mime, alloc)
		return false
	}
	cloned_data, data_err := make([]u8, len(data), alloc)
	if data_err != nil || len(cloned_data) != len(data) {
		delete(cloned_mime, alloc)
		delete(cloned_data, alloc)
		return false
	}
	copy(cloned_data, data)

	// Setting binary clipboard data replaces any previous text or MIME contents,
	// matching OS/SDL_SetClipboardData semantics.
	delete(mc.text, alloc)
	mc.text = ""
	memory_clipboard_clear_entries(mc)
	mc.allocator = alloc
	if mc.entries.allocator.procedure == nil {
		mc.entries.allocator = alloc
	}
	prev_len := len(mc.entries)
	_, app_err := append(&mc.entries, Memory_Clipboard_Entry{
		mime_type = cloned_mime,
		data      = cloned_data,
	})
	if app_err != nil || len(mc.entries) != prev_len + 1 {
		delete(cloned_mime, alloc)
		delete(cloned_data, alloc)
		return false
	}
	return true
}

@(private = "package")
memory_clipboard_has_data :: proc(ctx: rawptr, mime_type: string) -> bool {
	mc := (^Memory_Clipboard)(ctx)
	if mc == nil || !valid_mime_type(mime_type) {
		return false
	}
	for entry in mc.entries {
		if entry.mime_type == mime_type && len(entry.data) > 0 {
			return true
		}
	}
	return false
}

@(private = "package")
memory_clipboard_get_data :: proc(ctx: rawptr, mime_type: string, allocator := context.allocator) -> ([]u8, bool) {
	mc := (^Memory_Clipboard)(ctx)
	if mc == nil || !valid_mime_type(mime_type) {
		return nil, false
	}
	for entry in mc.entries {
		if entry.mime_type == mime_type && len(entry.data) > 0 {
			out, err := make([]u8, len(entry.data), allocator)
			if err != nil || len(out) != len(entry.data) {
				delete(out, allocator)
				return nil, false
			}
			copy(out, entry.data)
			return out, true
		}
	}
	return nil, false
}

// Single contiguous sdl.malloc allocation for SDL_SetClipboardData callbacks:
// [SDL_Clipboard_Header | mime bytes (NUL-terminated) | payload bytes]
@(private = "file")
SDL_Clipboard_Header :: struct {
	mime_len: uint,
	data_len: uint,
}

@(private = "file")
sdl_clipboard_data_cb :: proc "c" (userdata: rawptr, mime_type: cstring, size: ^uint) -> rawptr {
	if size != nil {
		size^ = 0
	}
	if userdata == nil || mime_type == nil {
		return nil
	}
	hdr := (^SDL_Clipboard_Header)(userdata)
	base := ([^]u8)(userdata)
	mime_ptr := base[size_of(SDL_Clipboard_Header):]
	req := ([^]u8)(mime_type)
	for i := uint(0); i < hdr.mime_len; i += 1 {
		if req[i] != mime_ptr[i] {
			return nil
		}
	}
	if req[hdr.mime_len] != 0 {
		return nil
	}
	if size != nil {
		size^ = hdr.data_len
	}
	return &base[size_of(SDL_Clipboard_Header) + hdr.mime_len + 1]
}

@(private = "file")
sdl_clipboard_cleanup_cb :: proc "c" (userdata: rawptr) {
	if userdata != nil {
		sdl.free(userdata)
	}
}

@(private = "package")
clipboard_has_data :: proc(cb: Clipboard, mime_type: string) -> bool {
	if !valid_mime_type(mime_type) {
		return false
	}
	if cb.has_data != nil {
		return cb.has_data(cb.ctx, mime_type)
	}
	// Custom non-desktop clipboard mocks without binary hooks do not fall
	// through to the host desktop clipboard.
	if cb.get != nil || cb.set != nil {
		return false
	}
	cstr, err := strings.clone_to_cstring(mime_type)
	if err != nil {
		return false
	}
	defer delete(cstr)
	return sdl.HasClipboardData(cstr)
}

@(private = "package")
clipboard_get_data :: proc(cb: Clipboard, mime_type: string, allocator := context.allocator) -> ([]u8, bool) {
	if !valid_mime_type(mime_type) {
		return nil, false
	}
	if cb.get_data != nil {
		return cb.get_data(cb.ctx, mime_type, allocator)
	}
	if cb.get != nil || cb.set != nil {
		return nil, false
	}
	cstr, err := strings.clone_to_cstring(mime_type)
	if err != nil {
		return nil, false
	}
	defer delete(cstr)
	if !sdl.HasClipboardData(cstr) {
		return nil, false
	}
	size: uint
	raw := sdl.GetClipboardData(cstr, &size)
	if raw == nil {
		return nil, false
	}
	defer sdl.free(raw)
	if size == 0 || size > uint(max(int)) {
		return nil, false
	}
	out, alloc_err := make([]u8, int(size), allocator)
	if alloc_err != nil || len(out) != int(size) {
		delete(out, allocator)
		return nil, false
	}
	mem.copy(raw_data(out), raw, int(size))
	return out, true
}

@(private = "package")
clipboard_set_data :: proc(cb: Clipboard, mime_type: string, data: []u8) -> bool {
	if !valid_mime_type(mime_type) || len(data) == 0 {
		return false
	}
	if cb.set_data != nil {
		return cb.set_data(cb.ctx, mime_type, data)
	}
	if cb.get != nil || cb.set != nil {
		return false
	}
	total := uint(size_of(SDL_Clipboard_Header)) + uint(len(mime_type)) + 1 + uint(len(data))
	buf := sdl.malloc(total)
	if buf == nil {
		return false
	}
	hdr := (^SDL_Clipboard_Header)(buf)
	hdr.mime_len = uint(len(mime_type))
	hdr.data_len = uint(len(data))
	base := ([^]u8)(buf)
	mem.copy(&base[size_of(SDL_Clipboard_Header)], raw_data(mime_type), len(mime_type))
	base[size_of(SDL_Clipboard_Header) + len(mime_type)] = 0
	mem.copy(&base[size_of(SDL_Clipboard_Header) + len(mime_type) + 1], raw_data(data), len(data))

	mime_cstr := cstring(&base[size_of(SDL_Clipboard_Header)])
	mimes := [1]cstring{mime_cstr}
	if !sdl.SetClipboardData(sdl_clipboard_data_cb, sdl_clipboard_cleanup_cb, buf, raw_data(mimes[:]), 1) {
		sdl.free(buf)
		return false
	}
	return true
}

// has_clipboard_data reports whether the active host window's clipboard
// currently holds non-empty binary data for mime_type (for example "image/png"
// or "image/jpeg"). Permitted on the host thread during host-delivered
// callbacks (App.view, App.canvas, App.handle, App.on_paste, App.on_key,
// App.on_file_drop, App.on_text_selection). Returns false outside host
// callbacks, on other threads, or for empty/invalid MIME types.
has_clipboard_data :: proc(mime_type: string) -> bool {
	if dispatch_host == nil {
		return false
	}
	return clipboard_has_data(dispatch_host.clipboard, mime_type)
}

// clipboard_data reads binary clipboard bytes for mime_type (for example
// "image/png" or "image/jpeg") from the active host window's clipboard.
//
// Ownership: when ok is true, data is a freshly allocated slice owned by the
// caller using allocator; release it with delete(data, allocator). When ok is
// false, data is nil and nothing needs to be freed.
//
// Permitted on the host thread during host-delivered callbacks (App.handle,
// App.on_paste, App.on_key, App.on_file_drop, App.view, App.canvas,
// App.on_text_selection). Returns nil, false outside host callbacks, when
// mime_type is absent or invalid, or on allocation failure.
clipboard_data :: proc(mime_type: string, allocator := context.allocator) -> (data: []u8, ok: bool) {
	if dispatch_host == nil {
		return nil, false
	}
	return clipboard_get_data(dispatch_host.clipboard, mime_type, allocator)
}
