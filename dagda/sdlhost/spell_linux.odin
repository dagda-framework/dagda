package sdlhost

import "core:c"
import "core:dynlib"
import "core:mem"
import "core:strings"
import "dagda:dagda"

// Linux platform spelling (#158): Enchant 2, the spelling layer GTK and GNOME
// applications use, loaded at run time with core:dynlib so the build needs no
// Enchant headers and an app still starts where Enchant is not installed.
// Enchant picks a backend (Hunspell, Nuspell, Aspell...) and the person's
// dictionaries; "Add to Dictionary" writes their personal word list
// (~/.config/enchant/<lang>.dic). Unavailable when the library, a backend or
// a dictionary for the language is missing; the host then uses the bundled
// fallback.

@(private = "file")
Enchant :: struct {
	lib:          dynlib.Library,
	broker:       rawptr,
	dict:         rawptr,
	name:         [64]u8,
	name_len:     int,
	broker_free:  proc "c" (broker: rawptr),
	free_dict:    proc "c" (broker: rawptr, dict: rawptr),
	dict_check:   proc "c" (dict: rawptr, word: [^]u8, len: c.ssize_t) -> c.int,
	dict_suggest: proc "c" (dict: rawptr, word: [^]u8, len: c.ssize_t, out_n: ^c.size_t) -> [^]cstring,
	free_list:    proc "c" (dict: rawptr, list: [^]cstring),
	dict_add:     proc "c" (dict: rawptr, word: [^]u8, len: c.ssize_t),
}

// libenchant is loaded once per process and never unloaded: it registers
// GObject types with the process's GLib, and unloading it leaves those types
// dangling, so the next load aborts inside GLib. Loaded on the host thread.
@(private = "file")
enchant_lib: dynlib.Library
@(private = "file")
enchant_lib_tried: bool

spell_platform_open :: proc(language: string) -> (checker: dagda.Spell_Checker, ok: bool) {
	if !enchant_lib_tried {
		enchant_lib_tried = true
		loaded: bool
		enchant_lib, loaded = dynlib.load_library("libenchant-2.so.2")
		if !loaded {
			enchant_lib, loaded = dynlib.load_library("libenchant-2.so")
		}
		if !loaded {
			enchant_lib = nil
		}
	}
	lib := enchant_lib
	if lib == nil {
		return {}, false
	}
	// Built on the stack and copied to the heap last, so one unwind covers
	// every failure, allocation included: the dictionary, then the broker.
	en := Enchant{lib = lib}
	e := &en
	defer if !ok {
		if en.dict != nil {
			en.free_dict(en.broker, en.dict)
		}
		if en.broker != nil {
			en.broker_free(en.broker)
		}
	}
	sym :: proc(lib: dynlib.Library, name: string, dst: ^$T) -> bool {
		p, found := dynlib.symbol_address(lib, name)
		if !found || p == nil {
			return false
		}
		dst^ = cast(T)p
		return true
	}
	broker_init: proc "c" () -> rawptr
	dict_exists: proc "c" (broker: rawptr, tag: cstring) -> c.int
	request_dict: proc "c" (broker: rawptr, tag: cstring) -> rawptr
	describe: proc "c" (dict: rawptr, fn: proc "c" (lang, provider_name, provider_desc, provider_file: cstring, user_data: rawptr), user_data: rawptr)
	if !sym(lib, "enchant_broker_init", &broker_init) ||
	   !sym(lib, "enchant_broker_free", &e.broker_free) ||
	   !sym(lib, "enchant_broker_dict_exists", &dict_exists) ||
	   !sym(lib, "enchant_broker_request_dict", &request_dict) ||
	   !sym(lib, "enchant_broker_free_dict", &e.free_dict) ||
	   !sym(lib, "enchant_dict_check", &e.dict_check) ||
	   !sym(lib, "enchant_dict_suggest", &e.dict_suggest) ||
	   !sym(lib, "enchant_dict_free_string_list", &e.free_list) ||
	   !sym(lib, "enchant_dict_add", &e.dict_add) {
		return {}, false
	}
	_ = sym(lib, "enchant_dict_describe", &describe)

	// Enchant tags are en_US; Dagda's language is BCP 47 (en-US).
	tag_buf: [32]u8
	tag := spell_language_tag(language, '_', tag_buf[:])
	if len(tag) == 0 {
		return {}, false
	}
	e.broker = broker_init()
	if e.broker == nil {
		return {}, false
	}
	if dict_exists(e.broker, cstring(raw_data(tag_buf[:]))) == 0 {
		return {}, false
	}
	e.dict = request_dict(e.broker, cstring(raw_data(tag_buf[:])))
	if e.dict == nil {
		return {}, false
	}
	// Name the backend that answers ("enchant:hunspell"), for inspect.
	prefix := "enchant"
	copy(e.name[:], prefix)
	e.name_len = len(prefix)
	if describe != nil {
		describe(e.dict, proc "c" (lang, provider_name, provider_desc, provider_file: cstring, user_data: rawptr) {
			e := (^Enchant)(user_data)
			if provider_name == nil {
				return
			}
			n := e.name_len
			e.name[n] = ':'
			n += 1
			for p := ([^]u8)(provider_name); p[0] != 0 && n < len(e.name) - 1; p = p[1:] {
				e.name[n] = p[0]
				n += 1
			}
			e.name_len = n
		}, e)
	}
	heap, alloc_err := new(Enchant)
	if alloc_err != nil || heap == nil {
		return {}, false
	}
	heap^ = en
	e = heap
	ok = true
	return {
		name = string(e.name[:e.name_len]),
		ctx = e,
		check = proc(ctx: rawptr, word: string) -> bool {
			e := (^Enchant)(ctx)
			// 0 is correct, > 0 misspelled, < 0 an error: never mark on error.
			return e.dict_check(e.dict, raw_data(word), c.ssize_t(len(word))) <= 0
		},
		suggest = proc(ctx: rawptr, word: string, max_count: int, allocator: mem.Allocator) -> []string {
			e := (^Enchant)(ctx)
			n: c.size_t
			list := e.dict_suggest(e.dict, raw_data(word), c.ssize_t(len(word)), &n)
			if list == nil {
				return nil
			}
			defer e.free_list(e.dict, list)
			count := min(int(n), max_count)
			out, merr := make([dynamic]string, 0, count, allocator)
			if merr != nil {
				return nil
			}
			for i in 0 ..< int(n) {
				if len(out) == count {
					break
				}
				s := string(list[i])
				if len(s) == 0 || s == word {
					continue
				}
				cl, err := strings.clone(s, allocator)
				if err != nil {
					break
				}
				if _, aerr := append(&out, cl); aerr != nil {
					delete(cl, allocator)
					break
				}
			}
			return out[:]
		},
		learn = proc(ctx: rawptr, word: string) -> bool {
			e := (^Enchant)(ctx)
			e.dict_add(e.dict, raw_data(word), c.ssize_t(len(word)))
			return true
		},
		destroy = proc(ctx: rawptr) {
			e := (^Enchant)(ctx)
			e.free_dict(e.broker, e.dict)
			e.broker_free(e.broker)
			free(e) // the library stays loaded (see enchant_lib)
		},
	}, true
}
