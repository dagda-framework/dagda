package sdlhost

import cf "core:sys/darwin/CoreFoundation"

platform_caret_period :: proc() -> (u64, u64) {
	period :: proc(key: cstring) -> u64 {
		name := cf.StringCreateWithCString(nil, key, cf.StringEncoding(0x08000100)) // UTF-8
		if name == nil { return 530 }
		defer cf.Release(name)
		valid: cf.Boolean
		ms := cf.PreferencesGetAppIntegerValue(name, cf.kPreferencesCurrentApplication, &valid)
		if !valid || ms < 0 { return 530 }
		return u64(ms)
	}
	return period("NSTextInsertionPointBlinkPeriodOn"), period("NSTextInsertionPointBlinkPeriodOff")
}
