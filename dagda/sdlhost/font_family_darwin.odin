#+build darwin
package sdlhost

import "core:os"
import "core:strings"
import cf "core:sys/darwin/CoreFoundation"

// kCTFontURLAttribute, kCTFontNameAttribute and CTFontDescriptorCopyAttribute
// are declared once, in appearance_darwin.odin.
foreign import coretext_family "system:CoreText.framework"
@(default_calling_convention = "c")
foreign coretext_family {
	kCTFontFamilyNameAttribute: rawptr
	kCTFontTraitsAttribute:     rawptr
	kCTFontSymbolicTrait:       rawptr
	kCTFontWeightTrait:         rawptr
	kCTFontWidthTrait:          rawptr

	CTFontCollectionCreateFromAvailableFonts :: proc(options: rawptr) -> rawptr ---
	CTFontCollectionCreateMatchingFontDescriptors :: proc(collection: rawptr) -> rawptr ---
}

@(private = "file")
CT_TRAIT_ITALIC :: u32(1 << 0)
@(private = "file")
CT_TRAIT_BOLD :: u32(1 << 1)
@(private = "file")
UTF8 :: cf.StringEncoding(0x08000100)

@(private = "file")
cf_copy_string :: proc(v: rawptr, buf: []u8) -> (string, bool) {
	if v == nil || cf.GetTypeID(cf.TypeRef(v)) != cf.StringGetTypeID() { return "", false }
	if !cf.StringGetCString(cf.StringRef(v), cstring(raw_data(buf)), cf.Index(len(buf)), UTF8) { return "", false }
	n := 0
	for n < len(buf) && buf[n] != 0 { n += 1 }
	return string(buf[:n]), n > 0
}

@(private = "file")
cf_trait_f64 :: proc(traits: rawptr, key: rawptr) -> f64 {
	v: f64
	if num := cf.DictionaryGetValue(cf.DictionaryRef(traits), key); num != nil {
		_ = cf.NumberGetValue(cf.NumberRef(num), .Float64Type, &v)
	}
	return v
}

// platform_find_family asks Core Text for the installed faces whose family
// name is name (#219). Every available font descriptor is checked, and only
// an exact family name (without regard to case) counts, so an unavailable
// family falls back to the UI font instead of a family Core Text considers
// similar. Each style takes the face with that bold and italic trait whose
// weight and width are closest to normal (regular) or bold. Every face is
// opened by its exact PostScript name; a descriptor without one is skipped.
@(private = "package")
platform_find_family :: proc(lib: FT_Library, name: string) -> (refs: [4]Family_Face_Ref, ok: bool) {
	coll := CTFontCollectionCreateFromAvailableFonts(nil)
	if coll == nil { return }
	defer cf.Release(cf.TypeRef(coll))
	descs := CTFontCollectionCreateMatchingFontDescriptors(coll)
	if descs == nil { return }
	defer cf.Release(cf.TypeRef(descs))

	cands: [dynamic]Family_Candidate
	defer {
		for cand in cands {
			delete(cand.ref.path)
			delete(cand.ref.hint)
		}
		delete(cands)
	}
	arr := cf.ArrayRef(descs)
	count := cf.ArrayGetCount(arr)
	name_buf: [512]u8
	path_buf: [1024]u8
	ps_buf: [1024]u8
	for i := cf.Index(0); i < count; i += 1 {
		desc := cf.ArrayGetValueAtIndex(arr, i)
		if desc == nil { continue }
		fam := CTFontDescriptorCopyAttribute(desc, kCTFontFamilyNameAttribute)
		if fam == nil { continue }
		fam_name, fam_ok := cf_copy_string(fam, name_buf[:])
		same := fam_ok && strings.equal_fold(fam_name, name)
		cf.Release(cf.TypeRef(fam))
		if !same { continue }

		url := CTFontDescriptorCopyAttribute(desc, kCTFontURLAttribute)
		if url == nil { continue }
		path: string
		if cf.GetTypeID(cf.TypeRef(url)) == cf.URLGetTypeID() &&
		   cf.URLGetFileSystemRepresentation(cf.URLRef(url), true, raw_data(path_buf[:]), cf.Index(len(path_buf))) {
			n := 0
			for n < len(path_buf) && path_buf[n] != 0 { n += 1 }
			path = string(path_buf[:n])
		}
		cf.Release(cf.TypeRef(url))
		if len(path) == 0 || !os.exists(path) { continue }
		// The face is opened by its PostScript name only (strictly, see
		// font_open_face_postscript): a descriptor without a usable one, or
		// one longer than the buffer, is skipped rather than guessed as face 0.
		ps: string
		if nm := CTFontDescriptorCopyAttribute(desc, kCTFontNameAttribute); nm != nil {
			if v, v_ok := cf_copy_string(nm, ps_buf[:]); v_ok {
				ps = strings.clone(v)
			}
			cf.Release(cf.TypeRef(nm))
		}
		if len(ps) == 0 { continue }
		bold, italic: bool
		weight, width: f64
		if traits := CTFontDescriptorCopyAttribute(desc, kCTFontTraitsAttribute); traits != nil {
			sym: u32
			if num := cf.DictionaryGetValue(cf.DictionaryRef(traits), kCTFontSymbolicTrait); num != nil {
				_ = cf.NumberGetValue(cf.NumberRef(num), .SInt32Type, &sym)
			}
			bold, italic = sym & CT_TRAIT_BOLD != 0, sym & CT_TRAIT_ITALIC != 0
			weight = cf_trait_f64(traits, kCTFontWeightTrait)
			width = cf_trait_f64(traits, kCTFontWidthTrait)
			cf.Release(cf.TypeRef(traits))
		}
		target := bold ? 0.4 : 0.0
		score := f32(abs(weight - target) + 0.5 * abs(width))
		append(&cands, Family_Candidate{
			ref    = {path = strings.clone(path), index = -1, hint = ps},
			bold   = bold,
			italic = italic,
			score  = score,
		})
	}
	return family_pick(cands[:])
}
