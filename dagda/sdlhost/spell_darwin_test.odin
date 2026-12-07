#+build darwin
package sdlhost

import "base:intrinsics"
import "core:log"
import "core:os"
import "core:testing"
import objc "core:sys/darwin/ObjectiveC"
import NS "core:sys/darwin/Foundation"
import "dagda:dagda"

// #158: NSSpellChecker is shared by the whole app. Another part of the app
// (a Cocoa text view, say) sets its language; opening, using and destroying
// Dagda's provider must leave that language as it was. Runs with the native
// smoke (DAGDA_SPELL_NATIVE_SMOKE; "require" fails when there is no checker).
@(test)
test_spell_mac_provider_keeps_shared_language :: proc(t: ^testing.T) {
	mode := os.get_env("DAGDA_SPELL_NATIVE_SMOKE", context.allocator)
	defer delete(mode)
	if len(mode) == 0 {
		return
	}
	send :: intrinsics.objc_send
	Obj :: ^NS.Object
	pool := objc_autoreleasePoolPush()
	defer objc_autoreleasePoolPop(pool)
	_ = NSApplicationLoad()
	shared := send(Obj, (Obj)(objc.objc_lookUpClass("NSSpellChecker")), "sharedSpellChecker")
	if !testing.expect(t, shared != nil, "no NSSpellChecker") {
		return
	}
	name :: proc(o: ^NS.Object) -> string {
		if o == nil {
			return ""
		}
		cs := intrinsics.objc_send(cstring, o, "UTF8String")
		return cs == nil ? "" : string(cs)
	}
	original := send(Obj, send(Obj, shared, "language"), "retain")
	defer {
		_ = send(NS.BOOL, shared, "setLanguage:", original)
		send(nil, original, "release")
	}
	// The other user's choice: an available language that is not US
	// English, so a provider that set en_US/en would be caught.
	avail := send(Obj, shared, "availableLanguages")
	other: Obj
	for i in 0 ..< send(NS.UInteger, avail, "count") {
		item := send(Obj, avail, "objectAtIndex:", i)
		n := name(item)
		if n != "en" && n != "en_US" && len(n) > 0 {
			other = item
			if n[0] != 'e' {
				break // prefer another language entirely
			}
		}
	}
	if !testing.expect(t, other != nil, "only US English is available") {
		return
	}
	testing.expect(t, bool(send(NS.BOOL, shared, "setLanguage:", other)))
	before := name(send(Obj, shared, "language"))
	log.infof("spell smoke: shared checker language set to %q by another user", before)
	for _ in 0 ..< 2 {
		c, ok := spell_platform_open("en-US")
		if !ok {
			testing.expect(t, mode != "require", "no platform spell checker for en-US")
			return
		}
		testing.expect(t, !c.check(c.ctx, "recieve"), "en-US check did not use en-US")
		s := c.suggest(c.ctx, "recieve", 3, context.allocator)
		dagda.spell_suggestions_destroy(s)
		testing.expect_value(t, name(send(Obj, shared, "language")), before)
		c.destroy(c.ctx)
		testing.expect_value(t, name(send(Obj, shared, "language")), before)
	}
}
