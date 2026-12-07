#+build darwin
package sdlhost

import "base:intrinsics"
import "core:mem"
import "core:strings"
import objc "core:sys/darwin/ObjectiveC"
import NS "core:sys/darwin/Foundation"
import "dagda:dagda"

// macOS platform spelling (#158): AppKit's NSSpellChecker, the checker every
// Cocoa text view uses. It answers with the person's language settings and
// learned words; "Add to Dictionary" is learnWord:, which writes the person's
// own spelling dictionary shared with other apps. Unavailable when the
// language is not one the checker supports; the host then uses the bundled
// fallback.
//
// The checker is shared by the whole app, so the provider never changes its
// state: it finds the language in availableLanguages (read-only) and passes
// it to every call, and it never calls setLanguage:.

foreign import spell_appkit "system:AppKit.framework"
foreign import spell_objc "system:objc"

@(default_calling_convention = "c")
foreign spell_objc {
	objc_autoreleasePoolPush :: proc() -> rawptr ---
	objc_autoreleasePoolPop :: proc(pool: rawptr) ---
}

// Referencing a symbol makes the linker keep AppKit for this file.
@(default_calling_convention = "c")
foreign spell_appkit {
	NSApplicationLoad :: proc() -> bool ---
}

@(private = "file")
Obj :: ^NS.Object

@(private = "file")
send :: intrinsics.objc_send

@(private = "file")
Spell_Range16 :: struct {
	location: NS.UInteger,
	length:   NS.UInteger,
}

@(private = "file")
NS_NOT_FOUND :: NS.UInteger(0x7fff_ffff_ffff_ffff)

@(private = "file")
Mac_Spell :: struct {
	checker:  Obj, // [NSSpellChecker sharedSpellChecker], not retained (shared)
	language: Obj, // retained NSString
	tag:      NS.Integer,
}

@(private = "file")
cls :: proc "contextless" (name: cstring) -> Obj {
	return (Obj)(objc.objc_lookUpClass(name))
}

// An NSString with s's UTF-8 bytes, autoreleased into the caller's pool.
@(private = "file")
ns_str :: proc "contextless" (s: string) -> Obj {
	str := send(Obj, cls("NSString"), "alloc")
	str = send(Obj, str, "initWithBytes:length:encoding:", raw_data(s), NS.UInteger(len(s)), NS.UInteger(4))
	if str == nil {
		return nil
	}
	return send(Obj, str, "autorelease")
}

// spell_mac_language finds tag (en_US form) among the checker's
// availableLanguages, read-only: an exact match ignoring case and '-'/'_'
// first, else the bare language ("en" is how macOS lists US English). It
// returns the list's own string (owned by the list).
@(private = "file")
spell_mac_language :: proc(shared: Obj, tag: string) -> Obj {
	avail := send(Obj, shared, "availableLanguages")
	if avail == nil {
		return nil
	}
	same :: proc(a, b: string) -> bool {
		if len(a) != len(b) {
			return false
		}
		for i in 0 ..< len(a) {
			x, y := a[i], b[i]
			if x == '-' { x = '_' }
			if y == '-' { y = '_' }
			if x >= 'A' && x <= 'Z' { x += 32 }
			if y >= 'A' && y <= 'Z' { y += 32 }
			if x != y {
				return false
			}
		}
		return true
	}
	bare := tag
	if i := strings.index_byte(tag, '_'); i > 0 {
		bare = tag[:i]
	}
	n := send(NS.UInteger, avail, "count")
	fallback: Obj
	for i in 0 ..< n {
		item := send(Obj, avail, "objectAtIndex:", i)
		cs := item != nil ? send(cstring, item, "UTF8String") : nil
		if cs == nil {
			continue
		}
		name := string(cs)
		if same(name, tag) {
			return item
		}
		if fallback == nil && same(name, bare) {
			fallback = item
		}
	}
	return fallback
}

spell_platform_open :: proc(language: string) -> (checker: dagda.Spell_Checker, ok: bool) {
	pool := objc_autoreleasePoolPush()
	defer objc_autoreleasePoolPop(pool)
	_ = NSApplicationLoad()
	shared := send(Obj, cls("NSSpellChecker"), "sharedSpellChecker")
	if shared == nil {
		return {}, false
	}
	tag_buf: [32]u8
	tag := spell_language_tag(language, '_', tag_buf[:])
	if len(tag) == 0 {
		return {}, false
	}
	lang := spell_mac_language(shared, tag)
	if lang == nil {
		return {}, false
	}
	// Storage first: nothing is retained or opened until it exists.
	m, alloc_err := new(Mac_Spell)
	if alloc_err != nil || m == nil {
		return {}, false
	}
	m.checker = shared
	m.language = send(Obj, lang, "retain")
	if m.language == nil {
		free(m)
		return {}, false
	}
	m.tag = send(NS.Integer, cls("NSSpellChecker"), "uniqueSpellDocumentTag")
	return {
		name = "macos",
		ctx = m,
		check = proc(ctx: rawptr, word: string) -> bool {
			m := (^Mac_Spell)(ctx)
			pool := objc_autoreleasePoolPush()
			defer objc_autoreleasePoolPop(pool)
			s := ns_str(word)
			if s == nil {
				return true
			}
			r := send(Spell_Range16, m.checker, "checkSpellingOfString:startingAt:language:wrap:inSpellDocumentWithTag:wordCount:",
				s, NS.Integer(0), m.language, NS.BOOL(false), m.tag, rawptr(nil))
			return r.location == NS_NOT_FOUND || r.length == 0
		},
		suggest = proc(ctx: rawptr, word: string, max_count: int, allocator: mem.Allocator) -> []string {
			m := (^Mac_Spell)(ctx)
			pool := objc_autoreleasePoolPush()
			defer objc_autoreleasePoolPop(pool)
			s := ns_str(word)
			if s == nil {
				return nil
			}
			n16 := send(NS.UInteger, s, "length")
			guesses := send(Obj, m.checker, "guessesForWordRange:inString:language:inSpellDocumentWithTag:",
				Spell_Range16{0, n16}, s, m.language, m.tag)
			if guesses == nil {
				return nil
			}
			total := int(send(NS.UInteger, guesses, "count"))
			out, merr := make([dynamic]string, 0, min(total, max_count), allocator)
			if merr != nil {
				return nil
			}
			for i in 0 ..< total {
				if len(out) == max_count {
					break
				}
				g := send(Obj, guesses, "objectAtIndex:", NS.UInteger(i))
				cs := send(cstring, g, "UTF8String")
				if cs == nil || len(cs) == 0 {
					continue
				}
				cl, err := strings.clone(string(cs), allocator)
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
			m := (^Mac_Spell)(ctx)
			pool := objc_autoreleasePoolPush()
			defer objc_autoreleasePoolPop(pool)
			s := ns_str(word)
			if s == nil {
				return false
			}
			send(nil, m.checker, "learnWord:", s)
			return true
		},
		destroy = proc(ctx: rawptr) {
			m := (^Mac_Spell)(ctx)
			send(nil, m.checker, "closeSpellDocumentWithTag:", m.tag)
			send(nil, m.language, "release")
			free(m)
		},
	}, true
}
