#+build darwin
package main

import "base:intrinsics"
import "core:fmt"
import objc "core:sys/darwin/ObjectiveC"
import NS "core:sys/darwin/Foundation"

foreign import probe_appkit "system:AppKit.framework"

@(default_calling_convention = "c")
foreign probe_appkit {
	NSApplicationLoad :: proc() -> bool ---
}

Obj :: ^NS.Object
send :: intrinsics.objc_send

probe_shared: Obj
probe_original: Obj // retained
probe_language: string

name_of :: proc(o: Obj) -> string {
	if o == nil {
		return ""
	}
	cs := send(cstring, o, "UTF8String")
	return cs == nil ? "" : string(cs)
}

// language_probe_begin plays another user of the app-wide NSSpellChecker (a
// Cocoa text view): it sets a language other than US English, which the
// provider must leave alone.
language_probe_begin :: proc() -> bool {
	_ = NSApplicationLoad()
	probe_shared = send(Obj, (Obj)(objc.objc_lookUpClass("NSSpellChecker")), "sharedSpellChecker")
	if probe_shared == nil {
		return false
	}
	probe_original = send(Obj, send(Obj, probe_shared, "language"), "retain")
	avail := send(Obj, probe_shared, "availableLanguages")
	other: Obj
	for i in 0 ..< send(NS.UInteger, avail, "count") {
		item := send(Obj, avail, "objectAtIndex:", i)
		n := name_of(item)
		if len(n) > 0 && n != "en" && n != "en_US" {
			other = item
			if n[0] != 'e' {
				break // prefer another language entirely
			}
		}
	}
	if other == nil || !bool(send(NS.BOOL, probe_shared, "setLanguage:", other)) {
		return false
	}
	probe_language = name_of(send(Obj, probe_shared, "language"))
	fmt.printfln("probe: shared checker language set to %q by another user", probe_language)
	return len(probe_language) > 0
}

language_probe_unchanged :: proc() -> bool {
	now := name_of(send(Obj, probe_shared, "language"))
	if now != probe_language {
		fmt.eprintfln("probe: shared language is now %q, was %q", now, probe_language)
	}
	return now == probe_language
}

language_probe_end :: proc() {
	if probe_shared != nil && probe_original != nil {
		_ = send(NS.BOOL, probe_shared, "setLanguage:", probe_original)
		send(nil, probe_original, "release")
	}
}
