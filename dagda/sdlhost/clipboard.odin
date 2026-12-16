package sdlhost

import "core:mem"
import "core:strings"
import sdl "vendor:sdl3"

// Binary MIME clipboard support for sdlhost (GH #214).
//
// Desktop mode backs binary queries and reads with SDL3's SDL_HasClipboardData /
// SDL_GetClipboardData. Headless/test mode (--control-stdin or unit tests using
// Memory_Clipboard) uses deterministic in-memory storage.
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

@(private = "file")
valid_mime_type :: proc(mime_type: string) -> bool {
	return len(mime_type) > 0 && strings.index_byte(mime_type, 0) < 0
}

@(private = "package")
memory_clipboard_clear_data :: proc(mc: ^Memory_Clipboard) {
	if mc == nil {
		return
	}
	alloc := mc.allocator.procedure != nil ? mc.allocator : context.allocator
	delete(mc.mime_type, alloc)
	delete(mc.data, alloc)
	mc.mime_type = ""
	mc.data = nil
}

@(private = "package")
memory_clipboard_set_data :: proc(ctx: rawptr, mime_type: string, data: []u8) -> bool {
	mc := (^Memory_Clipboard)(ctx)
	if mc == nil || !valid_mime_type(mime_type) || len(data) == 0 {
		return false
	}
	alloc := mc.allocator.procedure != nil ? mc.allocator : context.allocator
	// Stage all allocations before replacing prior clipboard contents so OOM
	// leaves previous text or MIME data intact.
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
	// matching OS clipboard semantics.
	delete(mc.text, alloc)
	mc.text = ""
	memory_clipboard_clear_data(mc)
	mc.mime_type = cloned_mime
	mc.data = cloned_data
	mc.allocator = alloc
	return true
}

@(private = "package")
memory_clipboard_has_data :: proc(ctx: rawptr, mime_type: string) -> bool {
	mc := (^Memory_Clipboard)(ctx)
	if mc == nil || !valid_mime_type(mime_type) {
		return false
	}
	return mc.mime_type == mime_type && len(mc.data) > 0
}

@(private = "package")
memory_clipboard_get_data :: proc(ctx: rawptr, mime_type: string, allocator := context.allocator) -> ([]u8, bool) {
	mc := (^Memory_Clipboard)(ctx)
	if mc == nil || !valid_mime_type(mime_type) {
		return nil, false
	}
	if mc.mime_type != mime_type || len(mc.data) == 0 {
		return nil, false
	}
	out, err := make([]u8, len(mc.data), allocator)
	if err != nil || len(out) != len(mc.data) {
		delete(out, allocator)
		return nil, false
	}
	copy(out, mc.data)
	return out, true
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

// clipboard_set_data seeds binary MIME data into an in-memory/custom clipboard
// backend (used by --control-stdin `clipboard-file` and unit tests). Desktop
// binary clipboard access in sdlhost is read-only.
@(private = "package")
clipboard_set_data :: proc(cb: Clipboard, mime_type: string, data: []u8) -> bool {
	if !valid_mime_type(mime_type) || len(data) == 0 {
		return false
	}
	if cb.set_data != nil {
		return cb.set_data(cb.ctx, mime_type, data)
	}
	return false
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

// set_clipboard_text writes UTF-8 text to the active host window's clipboard.
// Permitted on the host thread during host-delivered callbacks (App.handle,
// App.on_key, App.on_action, etc.). Returns false outside host callbacks.
set_clipboard_text :: proc(text: string) -> bool {
	if dispatch_host == nil || dispatch_in_builder {
		return false
	}
	return clipboard_set(dispatch_host.clipboard, text)
}
