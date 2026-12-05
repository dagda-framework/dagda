package sdlhost

foreign import user32 "system:user32.lib"
foreign user32 {
	GetCaretBlinkTime :: proc "system" () -> u32 ---
}

platform_caret_period :: proc() -> (u64, u64) {
	ms := GetCaretBlinkTime()
	if ms == max(u32) { return 0, 0 }
	if ms == 0 { return 530, 530 }
	return u64(ms), u64(ms)
}
