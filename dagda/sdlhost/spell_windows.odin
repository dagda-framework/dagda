#+build windows
package sdlhost

import "core:mem"
import "core:slice"
import "core:strings"
import win32 "core:sys/windows"
import "dagda:dagda"

// Windows platform spelling (#158): the Spell Checking API
// (ISpellCheckerFactory, Windows 8 and later), the checker Windows' own text
// controls use, with the languages the person has installed. "Add to
// Dictionary" is ISpellChecker::Add, which writes the person's own word list
// shared with other apps. Unavailable when COM cannot create the factory or
// the language is not installed; the host then uses the bundled fallback.

@(private = "file")
CLSID_SpellCheckerFactory := win32.GUID{0x7AB36653, 0x1796, 0x484B, {0xBD, 0xFA, 0xE7, 0x4F, 0x1D, 0xB7, 0xC1, 0xDC}}
@(private = "file")
IID_ISpellCheckerFactory := win32.GUID{0x8E018A9D, 0x2415, 0x4677, {0xBF, 0x08, 0x79, 0x4E, 0xA6, 0x1F, 0x94, 0xBB}}

@(private = "file")
Unknown_Vtbl :: struct {
	query_interface: proc "system" (this: rawptr, riid: ^win32.GUID, out: ^rawptr) -> win32.HRESULT,
	add_ref:         proc "system" (this: rawptr) -> u32,
	release:         proc "system" (this: rawptr) -> u32,
}

@(private = "file")
Factory_Vtbl :: struct {
	using unknown:        Unknown_Vtbl,
	get_languages:        rawptr,
	is_supported:         proc "system" (this: rawptr, tag: win32.wstring, supported: ^win32.BOOL) -> win32.HRESULT,
	create_spell_checker: proc "system" (this: rawptr, tag: win32.wstring, out: ^rawptr) -> win32.HRESULT,
}

@(private = "file")
Checker_Vtbl :: struct {
	using unknown:    Unknown_Vtbl,
	get_language_tag: rawptr,
	check:            proc "system" (this: rawptr, text: win32.wstring, errors: ^rawptr) -> win32.HRESULT,
	suggest:          proc "system" (this: rawptr, word: win32.wstring, out: ^rawptr) -> win32.HRESULT,
	add:              proc "system" (this: rawptr, word: win32.wstring) -> win32.HRESULT,
}

@(private = "file")
Enum_Error_Vtbl :: struct {
	using unknown: Unknown_Vtbl,
	next:          proc "system" (this: rawptr, out: ^rawptr) -> win32.HRESULT,
}

@(private = "file")
Enum_String_Vtbl :: struct {
	using unknown: Unknown_Vtbl,
	next:          proc "system" (this: rawptr, celt: u32, out: ^win32.wstring, fetched: ^u32) -> win32.HRESULT,
}

// A COM object is a pointer to its vtable pointer.
@(private = "file")
vtbl :: proc "contextless" ($T: typeid, obj: rawptr) -> ^T {
	return (^^T)(obj)^
}

@(private = "file")
com_release :: proc "contextless" (obj: rawptr) {
	if obj != nil {
		vtbl(Unknown_Vtbl, obj).release(obj)
	}
}

@(private = "file")
Win_Spell :: struct {
	checker:   rawptr, // ISpellChecker
	com_init:  bool,   // this open's CoInitializeEx returned S_OK or S_FALSE: destroy owes one CoUninitialize
	// Words ISpellChecker::Add accepted in this process, sorted. Windows
	// applies Add to the user dictionary asynchronously (the checker's
	// SpellingChanged event follows later), so the same checker can still
	// report the word misspelled right after Add returns S_OK. The
	// Spell_Checker contract is that a learned word is correct at once.
	learned:   [dynamic]string,
	allocator: mem.Allocator,
}

@(private = "file")
RPC_E_CHANGED_MODE :: u32(0x8001_0106)

// wide copies s into buf as a NUL-terminated UTF-16 string, or nil when it
// does not fit.
@(private = "file")
wide :: proc(s: string, buf: []u16) -> win32.wstring {
	n := win32.MultiByteToWideChar(win32.CP_UTF8, 0, raw_data(s), i32(len(s)), raw_data(buf), i32(len(buf) - 1))
	if n <= 0 && len(s) > 0 {
		return nil
	}
	buf[n] = 0
	return win32.wstring(raw_data(buf))
}

// spell_platform_open and the checker's destroy run on the host thread (the
// one that initialised COM for it), as every Spell_Checker call does.
spell_platform_open :: proc(language: string) -> (checker: dagda.Spell_Checker, ok: bool) {
	// S_OK and S_FALSE (already initialised) each take a reference that one
	// CoUninitialize on this thread must return. RPC_E_CHANGED_MODE (another
	// apartment model on this thread, set by SDL) leaves COM usable but takes
	// no reference, so it is never uninitialised.
	hr := win32.CoInitializeEx(nil, .APARTMENTTHREADED)
	if hr < 0 && u32(hr) != RPC_E_CHANGED_MODE {
		return {}, false
	}
	com_init := hr >= 0
	// Unwind in reverse on every failure: COM objects are released (by the
	// deferred releases below, which run first), then COM is uninitialised.
	defer if !ok && com_init {
		win32.CoUninitialize()
	}
	factory: rawptr
	if win32.CoCreateInstance(&CLSID_SpellCheckerFactory, nil, win32.CLSCTX_INPROC_SERVER, &IID_ISpellCheckerFactory, &factory) < 0 || factory == nil {
		return {}, false
	}
	defer com_release(factory)
	tag_buf: [32]u8
	tag := spell_language_tag(language, '-', tag_buf[:])
	if len(tag) == 0 {
		return {}, false
	}
	wtag_buf: [32]u16
	wtag := wide(tag, wtag_buf[:])
	if wtag == nil {
		return {}, false
	}
	supported: win32.BOOL
	if vtbl(Factory_Vtbl, factory).is_supported(factory, wtag, &supported) < 0 || !supported {
		return {}, false
	}
	sc: rawptr
	if vtbl(Factory_Vtbl, factory).create_spell_checker(factory, wtag, &sc) < 0 || sc == nil {
		return {}, false
	}
	w, alloc_err := new(Win_Spell)
	if alloc_err != nil || w == nil {
		com_release(sc)
		return {}, false
	}
	w^ = {checker = sc, com_init = com_init, allocator = context.allocator}
	w.learned.allocator = context.allocator
	ok = true
	return {
		name = "windows",
		ctx = w,
		check = proc(ctx: rawptr, word: string) -> bool {
			w := (^Win_Spell)(ctx)
			if _, found := slice.binary_search(w.learned[:], word); found {
				return true
			}
			buf: [dagda.SPELL_MAX_WORD_BYTES + 1]u16
			ws := wide(word, buf[:])
			if ws == nil {
				return true
			}
			errors: rawptr
			if vtbl(Checker_Vtbl, w.checker).check(w.checker, ws, &errors) < 0 || errors == nil {
				return true
			}
			defer com_release(errors)
			err: rawptr
			hr := vtbl(Enum_Error_Vtbl, errors).next(errors, &err)
			com_release(err)
			return hr != 0 // S_OK: an error was reported for the word
		},
		suggest = proc(ctx: rawptr, word: string, max_count: int, allocator: mem.Allocator) -> []string {
			w := (^Win_Spell)(ctx)
			buf: [dagda.SPELL_MAX_WORD_BYTES + 1]u16
			ws := wide(word, buf[:])
			if ws == nil {
				return nil
			}
			list: rawptr
			if vtbl(Checker_Vtbl, w.checker).suggest(w.checker, ws, &list) < 0 || list == nil {
				return nil
			}
			defer com_release(list)
			out, merr := make([dynamic]string, 0, max_count, allocator)
			if merr != nil {
				return nil
			}
			for len(out) < max_count {
				s: win32.wstring
				fetched: u32
				if vtbl(Enum_String_Vtbl, list).next(list, 1, &s, &fetched) != 0 || fetched != 1 || s == nil {
					break
				}
				u, err := win32.wstring_to_utf8(s, -1, allocator)
				win32.CoTaskMemFree(rawptr(s))
				if err != nil {
					break
				}
				if len(u) == 0 || u == word {
					delete(u, allocator)
					continue
				}
				if _, aerr := append(&out, u); aerr != nil {
					delete(u, allocator)
					break
				}
			}
			return out[:]
		},
		learn = proc(ctx: rawptr, word: string) -> bool {
			w := (^Win_Spell)(ctx)
			buf: [dagda.SPELL_MAX_WORD_BYTES + 1]u16
			ws := wide(word, buf[:])
			if ws == nil {
				return false
			}
			if vtbl(Checker_Vtbl, w.checker).add(w.checker, ws) < 0 {
				return false
			}
			at, found := slice.binary_search(w.learned[:], word)
			if !found {
				if key, err := strings.clone(word, w.allocator); err == nil {
					if _, ierr := inject_at(&w.learned, at, key); ierr != nil {
						delete(key, w.allocator)
					}
				}
			}
			return true
		},
		destroy = proc(ctx: rawptr) {
			w := (^Win_Spell)(ctx)
			com_release(w.checker)
			for k in w.learned {
				delete(k, w.allocator)
			}
			delete(w.learned)
			if w.com_init {
				win32.CoUninitialize()
			}
			free(w)
		},
	}, true
}
