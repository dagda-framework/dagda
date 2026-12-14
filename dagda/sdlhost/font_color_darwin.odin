#+build darwin
#+private
package sdlhost

import cf "core:sys/darwin/CoreFoundation"

COLOR_UTF8 :: cf.StringEncoding(0x08000100)

foreign import color_ct "system:CoreText.framework"
@(default_calling_convention="c")
foreign color_ct {
	kCTFontAttributeName: rawptr
	CTFontCreateWithName :: proc(name: cf.StringRef, size: f64, transform: rawptr) -> rawptr ---
	CTLineCreateWithAttributedString :: proc(s: cf.AttributedStringRef) -> cf.TypeRef ---
	CTLineGetGlyphRuns :: proc(line: cf.TypeRef) -> cf.ArrayRef ---
	CTRunGetGlyphCount :: proc(run: rawptr) -> cf.Index ---
	CTRunGetGlyphs :: proc(run: rawptr, range: cf.Range, glyphs: ^u16) ---
	CTRunGetAttributes :: proc(run: rawptr) -> cf.DictionaryRef ---
}

// Apple Color Emoji uses AAT morx ligatures. Let Core Text apply the
// substitutions, then draw the resulting glyph ID from the same FT face.
apple_emoji_sequence_id :: proc(fb: ^Fallback_Face, cluster: string) -> u16 {
	ps := FT_Get_Postscript_Name(fb.face)
	if ps == nil { return 0 }
	name := cf.StringCreateWithCString(nil, ps, COLOR_UTF8)
	if name == nil { return 0 }
	defer cf.Release(name)
	font := CTFontCreateWithName(name, 16, nil)
	if font == nil { return 0 }
	defer cf.Release(cf.TypeRef(font))
	key := kCTFontAttributeName
	attrs := cf.DictionaryCreate(nil, &key, &font, 1, nil, nil)
	if attrs == nil { return 0 }
	defer cf.Release(attrs)
	str := cf.StringCreateWithBytes(nil, (^u8)(raw_data(cluster)), cf.Index(len(cluster)), COLOR_UTF8, false)
	if str == nil { return 0 }
	defer cf.Release(str)
	attr := cf.AttributedStringCreate(nil, str, attrs)
	if attr == nil { return 0 }
	defer cf.Release(attr)
	line := CTLineCreateWithAttributedString(attr)
	if line == nil { return 0 }
	defer cf.Release(line)
	runs := CTLineGetGlyphRuns(line)
	if cf.ArrayGetCount(runs) != 1 { return 0 }
	run := cf.ArrayGetValueAtIndex(runs, 0)
	if CTRunGetGlyphCount(run) != 1 { return 0 }
	actual := cf.DictionaryGetValue(CTRunGetAttributes(run), key)
	if actual == nil { return 0 }
	run_name := CTFontCopyPostScriptName(actual)
	if run_name == nil { return 0 }
	defer cf.Release(cf.TypeRef(run_name))
	if !cf.Equal(cf.TypeRef(run_name), cf.TypeRef(name)) { return 0 }
	id: u16
	CTRunGetGlyphs(run, {0,1}, &id)
	return id
}
