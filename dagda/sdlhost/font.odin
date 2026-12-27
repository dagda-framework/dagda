package sdlhost

import "core:c"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:strings"
import "core:unicode/utf8"
import "dagda:dagda"
import sdl "vendor:sdl3"

when ODIN_OS == .Windows {
	foreign import freetype "system:freetype.lib"
} else {
	foreign import freetype "system:freetype"
}

FT_Error :: c.int
FT_Long :: c.long
FT_Pos :: c.long
FT_Fixed :: c.long
FT_Int :: c.int
FT_UInt :: c.uint
FT_Short :: i16
FT_UShort :: u16
FT_Library :: distinct rawptr
FT_Face :: ^FT_FaceRec

FT_LOAD_NO_SCALE   :: i32(1 << 0)
FT_LOAD_NO_HINTING :: i32(1 << 1)
FT_LOAD_RENDER     :: 4
FT_LOAD_NO_BITMAP  :: i32(1 << 3)

FT_PIXEL_MODE_NONE  :: u8(0)
FT_PIXEL_MODE_MONO  :: u8(1)
FT_PIXEL_MODE_GRAY  :: u8(2)
FT_PIXEL_MODE_GRAY2 :: u8(3)
FT_PIXEL_MODE_GRAY4 :: u8(4)
FT_PIXEL_MODE_LCD   :: u8(5)
FT_PIXEL_MODE_LCD_V :: u8(6)
FT_PIXEL_MODE_BGRA  :: u8(7)

FT_Vector :: struct {
	x: FT_Pos,
	y: FT_Pos,
}

FT_BBox :: struct {
	xMin: FT_Pos,
	yMin: FT_Pos,
	xMax: FT_Pos,
	yMax: FT_Pos,
}

FT_Generic :: struct {
	data:      rawptr,
	finalizer: rawptr,
}

FT_ListRec :: struct {
	head: rawptr,
	tail: rawptr,
}

FT_Bitmap :: struct {
	rows:         FT_UInt,
	width:        FT_UInt,
	pitch:        FT_Int,
	buffer:       [^]u8,
	num_grays:    u16,
	pixel_mode:   u8,
	palette_mode: u8,
	palette:      rawptr,
}

FT_Outline :: struct {
	n_contours: u16,
	n_points:   u16,
	points:     rawptr,
	tags:       rawptr,
	contours:   rawptr,
	flags:      FT_Int,
}

FT_Glyph_Metrics :: struct {
	width:        FT_Pos,
	height:       FT_Pos,
	horiBearingX: FT_Pos,
	horiBearingY: FT_Pos,
	horiAdvance:  FT_Pos,
	vertBearingX: FT_Pos,
	vertBearingY: FT_Pos,
	vertAdvance:  FT_Pos,
}

FT_Size_Metrics :: struct {
	x_ppem:      FT_UShort,
	y_ppem:      FT_UShort,
	x_scale:     FT_Fixed,
	y_scale:     FT_Fixed,
	ascender:    FT_Pos,
	descender:   FT_Pos,
	height:      FT_Pos,
	max_advance: FT_Pos,
}

FT_SizeRec :: struct {
	face:     FT_Face,
	generic:  FT_Generic,
	metrics:  FT_Size_Metrics,
	internal: rawptr,
}

FT_GlyphSlotRec :: struct {
	library:           FT_Library,
	face:              FT_Face,
	next:              ^FT_GlyphSlotRec,
	glyph_index:       FT_UInt,
	generic:           FT_Generic,
	metrics:           FT_Glyph_Metrics,
	linearHoriAdvance: FT_Fixed,
	linearVertAdvance: FT_Fixed,
	advance:           FT_Vector,
	format:            u32,
	bitmap:            FT_Bitmap,
	bitmap_left:       FT_Int,
	bitmap_top:        FT_Int,
	outline:           FT_Outline,
	num_subglyphs:     FT_UInt,
	subglyphs:         rawptr,
	control_data:      rawptr,
	control_len:       FT_Long,
	lsb_delta:         FT_Pos,
	rsb_delta:         FT_Pos,
	other:             rawptr,
	internal:          rawptr,
}

FT_FaceRec :: struct {
	num_faces:           FT_Long,
	face_index:          FT_Long,
	face_flags:          FT_Long,
	style_flags:         FT_Long,
	num_glyphs:          FT_Long,
	family_name:         cstring,
	style_name:          cstring,
	num_fixed_sizes:     FT_Int,
	available_sizes:     rawptr,
	num_charmaps:        FT_Int,
	charmaps:            rawptr,
	generic:             FT_Generic,
	bbox:                FT_BBox,
	units_per_EM:        FT_UShort,
	ascender:            FT_Short,
	descender:           FT_Short,
	height:              FT_Short,
	max_advance_width:   FT_Short,
	max_advance_height:  FT_Short,
	underline_position:  FT_Short,
	underline_thickness: FT_Short,
	glyph:               ^FT_GlyphSlotRec,
	size:                ^FT_SizeRec,
	charmap:             rawptr,
	driver:              rawptr,
	memory:              rawptr,
	stream:              rawptr,
	sizes_list:          FT_ListRec,
	autohint:            FT_Generic,
	extensions:          rawptr,
	internal:            rawptr,
}

#assert(size_of(FT_Bitmap) == 40)
#assert(offset_of(FT_Bitmap, buffer) == 16)
#assert(offset_of(FT_Bitmap, pixel_mode) == 26)
#assert(offset_of(FT_SizeRec, metrics) == 24)
when ODIN_OS == .Windows {
	// Windows x64 (LLP64): c.long / FT_Long / FT_Pos is 4 bytes.
	#assert(size_of(FT_Size_Metrics) == 28)
	#assert(offset_of(FT_Size_Metrics, ascender) == 12)
	#assert(size_of(FT_SizeRec) == 64)
	#assert(size_of(FT_GlyphSlotRec) == 248)
	#assert(offset_of(FT_GlyphSlotRec, advance) == 88)
	#assert(offset_of(FT_GlyphSlotRec, bitmap) == 104)
	#assert(offset_of(FT_GlyphSlotRec, bitmap_left) == 144)
	#assert(offset_of(FT_GlyphSlotRec, bitmap_top) == 148)
	#assert(size_of(FT_FaceRec) == 216)
	#assert(offset_of(FT_FaceRec, glyph) == 120)
	#assert(offset_of(FT_FaceRec, size) == 128)
} else {
	// Linux / macOS 64-bit (LP64): c.long / FT_Long / FT_Pos is 8 bytes.
	#assert(size_of(FT_Size_Metrics) == 56)
	#assert(offset_of(FT_Size_Metrics, ascender) == 24)
	#assert(size_of(FT_SizeRec) == 88)
	#assert(size_of(FT_GlyphSlotRec) == 304)
	#assert(offset_of(FT_GlyphSlotRec, advance) == 128)
	#assert(offset_of(FT_GlyphSlotRec, bitmap) == 152)
	#assert(offset_of(FT_GlyphSlotRec, bitmap_left) == 192)
	#assert(offset_of(FT_GlyphSlotRec, bitmap_top) == 196)
	#assert(size_of(FT_FaceRec) == 248)
	#assert(offset_of(FT_FaceRec, glyph) == 152)
	#assert(offset_of(FT_FaceRec, size) == 160)
}

@(default_calling_convention = "c")
foreign freetype {
	FT_Load_Sfnt_Table :: proc(face: FT_Face, tag: c.ulong, offset: c.long, buffer: [^]u8, length: ^c.ulong) -> FT_Error ---
	FT_Face_GetCharVariantIndex :: proc(face: FT_Face, charcode, selector: c.ulong) -> FT_UInt ---
	FT_Select_Size :: proc(face: FT_Face, strike: c.int) -> FT_Error ---
	FT_Init_FreeType   :: proc(alibrary: ^FT_Library) -> FT_Error ---
	FT_Done_FreeType   :: proc(library: FT_Library) -> FT_Error ---
	FT_New_Face        :: proc(library: FT_Library, filepathname: cstring, face_index: c.long, aface: ^FT_Face) -> FT_Error ---
	FT_Done_Face       :: proc(face: FT_Face) -> FT_Error ---
	FT_Set_Pixel_Sizes :: proc(face: FT_Face, pixel_width: u32, pixel_height: u32) -> FT_Error ---
	FT_Get_Char_Index      :: proc(face: FT_Face, charcode: c.ulong) -> u32 ---
	FT_Load_Glyph          :: proc(face: FT_Face, glyph_index: u32, load_flags: i32) -> FT_Error ---
	FT_Outline_Get_CBox    :: proc(outline: ^FT_Outline, acbox: ^FT_BBox) ---
	FT_Outline_Translate   :: proc(outline: ^FT_Outline, xOffset: FT_Pos, yOffset: FT_Pos) ---
	FT_Render_Glyph        :: proc(slot: ^FT_GlyphSlotRec, render_mode: c.int) -> FT_Error ---
	FT_Get_Postscript_Name :: proc(face: FT_Face) -> cstring ---
}

// Font_Style_Face is one face of a font: the four rich-text styles, then the
// upright Medium (500) and Semibold (600) weights labels and buttons use
// (dagda.Font_Weight). Every glyph, advance, cap-height, shaped-glyph,
// measurement and paragraph cache keys on it, so two weights never share an
// entry. A variable font gets one face per weight (its wght axis set, other
// axes as the primary has them); a static font uses a sibling file, else
// font_weight_style picks the nearest face it has.
Font_Style_Face :: enum u8 {
	Regular,
	Bold,
	Italic,
	Bold_Italic,
	Medium,
	Semibold,
}

// The rich-text styles (Text_Style bold and italic), in Font_Style_Face
// order; families (font_family.odin) resolve only these.
@(private = "package")
FONT_RICH_STYLES :: 4

// font_style_weight is the wght design coordinate a style asks for, or 0
// when it keeps the primary face's weight.
@(private = "package")
font_style_weight :: proc "contextless" (style: Font_Style_Face) -> f32 {
	switch style {
	case .Regular, .Italic:     return 0
	case .Bold, .Bold_Italic:   return 700
	case .Medium:               return 500
	case .Semibold:             return 600
	}
	return 0
}

// font_weight_style returns the face style a label or button of weight w is
// measured and drawn with: Medium and Semibold when the font has those faces
// (a variable font's instances, or Medium/SemiBold sibling files), else the
// nearest it has (Medium -> Regular, Semibold -> Bold). Rich text's bold
// stays Bold (700).
font_weight_style :: proc(font: ^Font, w: dagda.Font_Weight) -> Font_Style_Face {
	switch w {
	case .Regular: return .Regular
	case .Bold:    return .Bold
	case .Medium, .Semibold:
		if font == nil || !font.loaded { return .Regular }
		want := w == .Medium ? Font_Style_Face.Medium : .Semibold
		font_ensure_styled_faces(font, want)
		if font.styled_faces[want].face != nil { return want }
		return w == .Medium ? .Regular : .Bold
	}
	return .Regular
}

font_style_face :: proc(bold, italic: bool) -> Font_Style_Face {
	if bold && italic { return .Bold_Italic }
	if bold { return .Bold }
	if italic { return .Italic }
	return .Regular
}

Glyph_Key :: struct {
	codepoint: rune,
	px_height: u32,
	style:     Font_Style_Face,
	family:    u8, // 0: the UI font; see Run_Face (#219)
	phase:     u8, // 0..3 horizontal subpixel phase (#396)
	tone:      Glyph_Tone,
	lcd:       bool,
}

Glyph_Color_Key :: struct {
	codepoint: rune,
	style:     Font_Style_Face,
	family:    u8,
}

Cached_Glyph :: struct {
	width:        int,
	height:       int,
	bearing_x:    int,
	bearing_y:    int,
	advance_x:    f32,
	alpha:        []u8,
	texture:      ^sdl.Texture, // legacy field; atlas pages own the textures
	tex_renderer: ^sdl.Renderer,
	rgba:         []u8, // straight RGBA for intrinsic-colour glyphs
	atlas:        Atlas_Slot,
	last_frame:   u64, // frame index when this glyph was last used (#396)
	lcd:          bool, // alpha holds three coverage samples per physical pixel
}

Fallback_Face :: struct {
	face:       FT_Face,
	path:       string,
	current_px: u32,
}

Font :: struct {
	paragraph_cache: Paragraph_Cache,
	allocator:    mem.Allocator, // persistent font, glyph, and paragraph storage
	lib:          FT_Library,
	face:         FT_Face,
	loaded:       bool,
	font_path:    string,
	current_px:   u32,
	styled_faces: [Font_Style_Face]Fallback_Face,
	fallbacks:    [dynamic]Fallback_Face,
	glyphs:       map[Glyph_Key]Cached_Glyph,
	shaper:       ^Shaper, // shaped-text state (shape.odin), loaded on first use
	// Per-run families (font_family.odin, #219): resolved on first use,
	// index i is Run_Face.family i + 1. registered is App.font_families
	// (borrowed); system_families allows installed families too (off for
	// deterministic headless runs).
	families:        [dynamic]^Font_Family_Faces,
	family_misses:   [dynamic]string, // names not found (font_family.odin)
	registered:      []Font_Family,
	system_families: bool,
	// follow_desktop loads the desktop's interface font as the primary face
	// and reloads it when the desktop changes it (App.follow_desktop_font,
	// #307). Off, the system face is the one Dagda has always loaded.
	follow_desktop:  bool,
	// Cached text measurements for measure_text* (#339); cleared whenever
	// faces change (font_clear_metrics) and freed on font_destroy.
	measure_cache:   Text_Measure_Cache,
	atlas: Glyph_Atlas,
	// Ink bounds in em (paint_cull.odin): ink_extent_em over every face ever
	// loaded, primary_ink_em for the current primary face alone.
	ink_extent_em: dagda.Point,
	primary_ink_em: dagda.Point,
	advances: map[Glyph_Key]f32,
	legacy_text: bool, // opt-out to v0.18.0 text rasterization (#396)
	glyph_is_color: map[Glyph_Color_Key]bool, // cached resolved-face colour flag for unshaped drawing (#396)
	cap_heights: map[Glyph_Key]f32,
	lcd_order: LCD_Order,
	// Deferred font face loading (#185): styled siblings and fallback/colour
	// faces are opened on first use when font_init_ex is called with lazy=true.
	// The upright faces (Bold, Medium, Semibold) and the italic ones (Italic,
	// Bold_Italic) are separate groups: chrome draws Medium and Semibold on
	// the first frame, but most windows never draw italic text.
	styled_pending:    bool,
	italic_pending:    bool,
	fallbacks_pending: bool,
	fallbacks_system:  bool,
	// Where the primary face came from (font_init_ex): the bundled Inter,
	// DAGDA_FONT, the platform font or DEFAULT_FONT_PATHS.
	primary_source:    Font_Primary_Source,
}

Font_Primary_Source :: enum u8 {
	None,
	Default_Paths, // DEFAULT_FONT_PATHS (or font_init_with_paths)
	Env,           // DAGDA_FONT
	Bundled,       // the bundled Inter (font_bundled.odin)
	System,        // the platform's interface font
}

// font_primary_source_name is the driver's spelling of a Font_Primary_Source.
font_primary_source_name :: proc(s: Font_Primary_Source) -> string {
	switch s {
	case .None:          return "none"
	case .Default_Paths: return "default_paths"
	case .Env:           return "env"
	case .Bundled:       return "bundled"
	case .System:        return "system"
	}
	return "none"
}

DEFAULT_FONT_PATHS :: dagda.DEFAULT_FONT_PATHS

DEFAULT_FALLBACK_FONT_PATHS :: [?]string{
	// Arabic (shaped text, #183). Arial and Segoe UI on Windows and the macOS
	// system font already cover Arabic.
	"/usr/share/fonts/noto/NotoSansArabic-Regular.ttf",
	"/usr/share/fonts/truetype/noto/NotoSansArabic-Regular.ttf",
	"/usr/share/fonts/google-noto/NotoSansArabic-Regular.ttf",
	"/System/Library/Fonts/GeezaPro.ttc",
	// Japanese and CJK.
	"/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc",
	"/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
	"/usr/share/fonts/google-noto-cjk/NotoSansCJK-Regular.ttc",
	"/usr/share/fonts/google-noto-sans-cjk-fonts/NotoSansCJK-Regular.ttc",
	"/usr/share/fonts/noto-cjk/NotoSansKR-Regular.otf",
	"/usr/share/fonts/opentype/noto/NotoSansKR-Regular.otf",
	"/usr/share/fonts/truetype/nanum/NanumGothic.ttf",
	"/usr/share/fonts/nanum/NanumGothic.ttf",
	"/usr/share/fonts/TTF/DejaVuSans.ttf",
	"/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
	"/System/Library/Fonts/AppleSDGothicNeo.ttc",
	"/System/Library/Fonts/Supplemental/AppleGothic.ttf",
	"/System/Library/Fonts/Supplemental/Arial Unicode.ttf",
	"/System/Library/Fonts/Hiragino Sans GB.ttc",
	"C:/Windows/Fonts/malgun.ttf",
	"/System/Library/Fonts/ヒラギノ角ゴシック W3.ttc",
	"C:/Windows/Fonts/YuGothM.ttc",
	"C:/Windows/Fonts/meiryo.ttc",
	"C:/Windows/Fonts/msgothic.ttc",
}

font_init :: proc(font: ^Font) -> bool {
	return font_init_ex(font, false)
}

// font_init_ex loads the UI font and its fallback chain. The primary face is
// the first of these that opens:
//   1. DAGDA_FONT
//   2. the bundled Inter, when ui_font is .Bundled (after DAGDA_UI_FONT and
//      follow_desktop, see ui_font_source_resolve) and the build carries it
//   3. the platform's interface font, when use_system_fonts
//   4. DEFAULT_FONT_PATHS
// Fallbacks for scripts and emoji (platform, DEFAULT_FALLBACK_FONT_PATHS,
// COLOR_FONT_PATHS) and per-run families are discovered the same way
// whichever face is primary; use_system_fonts alone decides whether
// installed fonts take part.
font_init_ex :: proc(font: ^Font, use_system_fonts: bool, follow_desktop := false, lazy := false, ui_font := Ui_Font_Source.Bundled) -> bool {
	if FT_Init_FreeType(&font.lib) != 0 {
		fmt.eprintln("FT_Init_FreeType failed")
		return false
	}
	loaded := false
	if custom_path, ok := os.lookup_env("DAGDA_FONT", context.allocator); ok {
		defer delete(custom_path)
		if font_load_face(font, custom_path, lazy_styled = lazy) {
			loaded = true
			font.primary_source = .Env
		}
	}
	if !loaded && ui_font_source_resolve(ui_font, follow_desktop) == .Bundled && DAGDA_BUNDLED_FONT {
		if font_load_face(font, BUNDLED_UI_FONT_PATH, lazy_styled = lazy) {
			loaded = true
			font.primary_source = .Bundled
		}
	}
	sys_fonts: Platform_Font_List
	has_sys_fonts := false
	if use_system_fonts && (!loaded || !lazy) {
		sys_fonts, has_sys_fonts = platform_system_fonts(follow_desktop, include_fallbacks = !lazy)
	}
	font.system_families = use_system_fonts
	font.follow_desktop = follow_desktop
	font.legacy_text = smooth_text_env_legacy()
	defer if has_sys_fonts {
		platform_font_list_destroy(&sys_fonts)
	}
	if !loaded && has_sys_fonts && len(sys_fonts.primary.path) > 0 {
		if font_load_face(font, sys_fonts.primary.path, sys_fonts.primary.face_index, sys_fonts.primary.face_hint, lazy_styled = lazy) {
			loaded = true
			font.primary_source = .System
		}
	}
	if !loaded {
		for path in DEFAULT_FONT_PATHS {
			if font_load_face(font, path, lazy_styled = lazy) {
				loaded = true
				font.primary_source = .Default_Paths
				break
			}
		}
	}
	if !loaded {
		FT_Done_FreeType(font.lib)
		font.lib = nil
		fmt.eprintln("No TrueType font found. Set DAGDA_FONT or install ttf-liberation / fonts-liberation.")
		return false
	}
	if lazy {
		font.fallbacks_pending = true
		font.fallbacks_system = use_system_fonts
		return true
	}
	if has_sys_fonts {
		for fb in sys_fonts.fallbacks {
			_ = font_add_fallback_face(font, fb.path, fb.face_index, fb.face_hint)
		}
	}
	for path in DEFAULT_FALLBACK_FONT_PATHS {
		_ = font_add_fallback_face(font, path)
	}
	for path in COLOR_FONT_PATHS {
		if font_add_fallback_face(font, path) { break }
	}
	return true
}

// Styled_Group splits the styled faces by what opens them: the upright
// weights or italic.
@(private = "package")
Styled_Group :: enum u8 {
	Upright, // Bold, Medium, Semibold
	Italic,  // Italic, Bold_Italic
}

@(private = "package")
font_style_group :: proc "contextless" (style: Font_Style_Face) -> Styled_Group {
	return style == .Italic || style == .Bold_Italic ? .Italic : .Upright
}

// font_ensure_styled_faces opens the sibling/variation faces in style's
// group on its first use when font_init_ex ran with lazy=true (#185): a
// Medium label opens Bold, Medium and Semibold; italic text opens Italic
// and Bold_Italic. Does not clear already-cached metrics or tear down an
// active Shaper. Regular opens nothing.
@(private = "package")
font_ensure_styled_faces :: proc(font: ^Font, style: Font_Style_Face) {
	if style == .Regular || font == nil || !font.loaded || font.lib == nil {
		return
	}
	group := font_style_group(style)
	pending := group == .Italic ? &font.italic_pending : &font.styled_pending
	if !pending^ {
		return
	}
	pending^ = false
	if font.allocator.procedure != nil {
		context.allocator = font.allocator
	}
	font_load_styled_siblings_ex(font, font.font_path, clear_metrics = false, groups = {group})
}

// font_ensure_fallbacks opens the deferred system, default and colour fallback
// faces on first miss from the primary face (or first emoji lookup) when
// font_init_ex ran with lazy=true (#185). Does not clear already-cached
// primary glyphs or tear down an active Shaper.
@(private = "package")
font_ensure_fallbacks :: proc(font: ^Font) {
	if font == nil || !font.fallbacks_pending || !font.loaded || font.lib == nil {
		return
	}
	font.fallbacks_pending = false
	if font.allocator.procedure != nil {
		context.allocator = font.allocator
	}
	if font.fallbacks_system {
		if sys_fonts, ok := platform_system_fonts(font.follow_desktop, include_fallbacks = true); ok {
			defer platform_font_list_destroy(&sys_fonts)
			for fb in sys_fonts.fallbacks {
				_ = font_add_fallback_face_ex(font, fb.path, fb.face_index, fb.face_hint, clear_metrics = false)
			}
		}
	}
	for path in DEFAULT_FALLBACK_FONT_PATHS {
		_ = font_add_fallback_face_ex(font, path, clear_metrics = false)
	}
	for path in COLOR_FONT_PATHS {
		if font_add_fallback_face_ex(font, path, clear_metrics = false) { break }
	}
}

// font_reload_system_primary loads the desktop's current interface font as
// the primary face of a font that follows the desktop (Font.follow_desktop),
// when the desktop now names a different one (#307). Other fonts, fonts from
// DAGDA_FONT and deterministic (headless) fonts are left alone. Glyph, shaping and
// paragraph caches are cleared by font_load_face; the fallback chain stays.
font_reload_system_primary :: proc(font: ^Font) -> bool {
	if font == nil || !font.loaded || !font.system_families || !font.follow_desktop || font.lib == nil ||
	   font.primary_source == .Bundled || font.primary_source == .Env {
		return false
	}
	if v, ok := os.lookup_env("DAGDA_FONT", context.allocator); ok {
		delete(v)
		return false
	}
	sys, ok := platform_system_fonts(true, include_fallbacks = false)
	if !ok {
		return false
	}
	defer platform_font_list_destroy(&sys)
	p := sys.primary
	if len(p.path) == 0 {
		return false
	}
	if p.path == font.font_path && font.face != nil && (p.face_index < 0 || c.long(font.face.face_index) == p.face_index) {
		return false
	}
	if !font_load_face(font, p.path, p.face_index, p.face_hint, lazy_styled = true) {
		return false
	}
	font.primary_source = .System
	return true
}

font_init_with_paths :: proc(font: ^Font, primary_path: string, fallback_paths: []string = nil) -> bool {
	if FT_Init_FreeType(&font.lib) != 0 {
		return false
	}
	font.legacy_text = smooth_text_env_legacy()
	if !font_load_face(font, primary_path) {
		FT_Done_FreeType(font.lib)
		font.lib = nil
		return false
	}
	font.primary_source = .Default_Paths
	for path in fallback_paths {
		_ = font_add_fallback_face(font, path)
	}
	return true
}

@(private = "file")
ft_face_matches_hint :: proc(face: FT_Face, hint: string) -> bool {
	if face == nil || len(hint) == 0 { return false }
	if ps := FT_Get_Postscript_Name(face); ps != nil {
		if strings.equal_fold(string(ps), hint) { return true }
	}
	if face.family_name != nil {
		if strings.equal_fold(string(face.family_name), hint) { return true }
	}
	return false
}

// Open the native face and acquire its lifetime-owned path before publishing
// either. A host allocator can decline a request with an empty result.
// When face_index >= 0, opens that exact TTC/font face index. When face_index < 0
// and face_hint is non-empty, scans collection faces to match PostScript or
// family name (falling back to face 0 if no face matches).
@(private = "package")
font_open_face :: proc(lib: FT_Library, path: string, owner: mem.Allocator, face_index: c.long = 0, face_hint: string = "") -> (Fallback_Face, bool) {
	if len(path) == 0 { return {}, false }
	buf, buf_err := make([]u8, len(path) + 1)
	defer delete(buf)
	if buf_err != nil || len(buf) != len(path) + 1 { return {}, false }
	copy(buf, path)
	buf[len(path)] = 0
	cpath := cstring(raw_data(buf))
	req_idx := face_index >= 0 ? face_index : c.long(0)
	face: FT_Face
	if font_new_face(lib, path, cpath, req_idx, &face) != 0 { return {}, false }
	if face_index < 0 && len(face_hint) > 0 && face.num_faces > 1 && !ft_face_matches_hint(face, face_hint) {
		limit := min(face.num_faces, c.long(64))
		for idx := c.long(1); idx < limit; idx += 1 {
			probe: FT_Face
			if font_new_face(lib, path, cpath, idx, &probe) != 0 { continue }
			if ft_face_matches_hint(probe, face_hint) {
				FT_Done_Face(face)
				face = probe
				break
			}
			FT_Done_Face(probe)
		}
	}
	owned, err := strings.clone(path, owner)
	if err != nil || len(owned) != len(path) {
		delete(owned, owner)
		FT_Done_Face(face)
		return {}, false
	}
	return {face = face, path = owned}, true
}

font_try_load_styled_face :: proc(font: ^Font, style: Font_Style_Face, path: string, clear_metrics := true) -> bool {
	if font.styled_faces[style].face != nil { return false }
	candidate, ok := font_open_face(font.lib, path, font.allocator)
	if !ok { return false }
	if clear_metrics { font_clear_metrics(font) }
	font_note_ink_extent(font, candidate.face)
	font.styled_faces[style] = candidate
	return true
}

font_load_styled_siblings :: proc(font: ^Font, base_path: string) {
	font_load_styled_siblings_ex(font, base_path, clear_metrics = true, groups = {.Upright, .Italic})
}

@(private = "file")
font_load_styled_siblings_ex :: proc(font: ^Font, base_path: string, clear_metrics: bool, groups: bit_set[Styled_Group]) {
	// Sibling file names per style, after the primary's suffix `from`; ""
	// means the family has no such file (a variable font's weights come from
	// its axes below).
	Replacement_Pair :: struct {
		from:  string,
		names: [Font_Style_Face]string,
	}
	patterns := [?]Replacement_Pair{
		{"-Regular.ttf", #partial {.Bold = "-Bold.ttf", .Italic = "-Italic.ttf", .Bold_Italic = "-BoldItalic.ttf", .Medium = "-Medium.ttf", .Semibold = "-SemiBold.ttf"}},
		{"-Regular.otf", #partial {.Bold = "-Bold.otf", .Italic = "-Italic.otf", .Bold_Italic = "-BoldItalic.otf", .Medium = "-Medium.otf", .Semibold = "-SemiBold.otf"}},
		{"DejaVuSans.ttf", #partial {.Bold = "DejaVuSans-Bold.ttf", .Italic = "DejaVuSans-Oblique.ttf", .Bold_Italic = "DejaVuSans-BoldOblique.ttf"}},
		{"SFNS.ttf", #partial {.Bold = "SFNSBold.ttf", .Italic = "SFNSItalic.ttf", .Bold_Italic = "SFNSBoldItalic.ttf"}},
		{"Arial.ttf", #partial {.Bold = "Arial Bold.ttf", .Italic = "Arial Italic.ttf", .Bold_Italic = "Arial Bold Italic.ttf"}},
		{"arial.ttf", #partial {.Bold = "arialbd.ttf", .Italic = "ariali.ttf", .Bold_Italic = "arialbi.ttf"}},
		{"segoeui.ttf", #partial {.Bold = "segoeuib.ttf", .Italic = "segoeuii.ttf", .Bold_Italic = "segoeuiz.ttf", .Semibold = "seguisb.ttf"}},
		// Inter's variable fonts (the bundled copy, or an installed one):
		// the roman file has no italic axis, so italic is its own file.
		{"InterVariable.ttf", #partial {.Italic = "InterVariable-Italic.ttf"}},
	}
	for p in patterns {
		if strings.has_suffix(base_path, p.from) {
			prefix := base_path[:len(base_path) - len(p.from)]
			for name, style in p.names {
				if len(name) == 0 || font_style_group(style) not_in groups { continue }
				path := strings.concatenate({prefix, name})
				defer delete(path)
				_ = font_try_load_styled_face(font, style, path, clear_metrics)
			}
			break
		}
	}
	if .Upright in groups {
		font_try_style_variation(font, .Bold, font.face, base_path)
	}
	if .Italic in groups {
		font_try_style_variation(font, .Italic, font.face, base_path)
		italic := font.styled_faces[.Italic]
		font_try_style_variation(font, .Bold_Italic, italic.face, italic.path, italic_source = true)
		font_try_style_variation(font, .Bold_Italic, font.face, base_path, allow_upright = italic.face == nil)
	}
	if .Upright in groups {
		font_try_style_variation(font, .Medium, font.face, base_path)
		font_try_style_variation(font, .Semibold, font.face, base_path)
	}
}

font_load_face :: proc(font: ^Font, path: string, face_index: c.long = 0, face_hint: string = "", lazy_styled := false) -> bool {
	owner := font.allocator
	if owner.procedure == nil { owner = context.allocator }
	// path may be borrowed from the current font. Acquire it before replacing
	// the old primary and its siblings or publishing the candidate allocator.
	candidate, ok := font_open_face(font.lib, path, owner, face_index, face_hint)
	if !ok { return false }
	font_clear_metrics(font)
	font_clear_primary(font)
	font.allocator = owner
	font.face, font.font_path, font.loaded = candidate.face, candidate.path, true
	font_note_ink_extent(font, candidate.face)
	font.primary_ink_em = face_ink_extent_em(candidate.face)
	if lazy_styled {
		font.styled_pending, font.italic_pending = true, true
	} else {
		font_load_styled_siblings(font, candidate.path)
	}
	return true
}

font_add_fallback_face :: proc(font: ^Font, path: string, face_index: c.long = 0, face_hint: string = "") -> bool {
	return font_add_fallback_face_ex(font, path, face_index, face_hint, clear_metrics = true)
}

@(private = "file")
font_add_fallback_face_ex :: proc(font: ^Font, path: string, face_index: c.long = 0, face_hint: string = "", clear_metrics := true) -> bool {
	if !font.loaded || font.lib == nil || len(path) == 0 {
		return false
	}
	if face_index >= 0 {
		if path == font.font_path && font.face != nil && font.face.face_index == face_index {
			return false
		}
		for fb in font.fallbacks {
			if fb.path == path && fb.face != nil && fb.face.face_index == face_index {
				return false
			}
		}
	}
	candidate, ok := font_open_face(font.lib, path, font.allocator, face_index, face_hint)
	if !ok { return false }
	// Deduplicate by resolved (path, face_index) after collection matching.
	if candidate.path == font.font_path && font.face != nil && candidate.face.face_index == font.face.face_index {
		delete(candidate.path, font.allocator)
		FT_Done_Face(candidate.face)
		return false
	}
	for fb in font.fallbacks {
		if fb.path == candidate.path && fb.face != nil && fb.face.face_index == candidate.face.face_index {
			delete(candidate.path, font.allocator)
			FT_Done_Face(candidate.face)
			return false
		}
	}
	if font.fallbacks.allocator.procedure == nil { font.fallbacks.allocator = font.allocator }
	prev_len := len(font.fallbacks)
	if _, err := append(&font.fallbacks, candidate); err != nil || len(font.fallbacks) != prev_len + 1 {
		delete(candidate.path, font.allocator)
		FT_Done_Face(candidate.face)
		return false
	}
	font_note_ink_extent(font, candidate.face)
	if clear_metrics { font_clear_metrics(font) }
	return true
}

// font_destroy_textures releases all cached SDL textures while their owning
// SDL_Renderer is still alive.
font_destroy_textures :: proc(font: ^Font) {
	atlas_destroy(font)
}

// Both intrinsic advances and rasterized glyphs depend on the face set.
@(private = "package")
font_clear_metrics :: proc(font: ^Font) {
	paragraph_cache_clear(&font.paragraph_cache)
	text_measure_cache_clear(&font.measure_cache, font.allocator)
	font_shaper_destroy(font)
	atlas_clear_pages(font)
	for _, &g in font.glyphs {
		delete(g.alpha, font.allocator)
		delete(g.rgba, font.allocator)
	}
	delete(font.glyphs)
	font.glyphs = nil
	delete(font.advances)
	font.advances = nil
	delete(font.glyph_is_color)
	font.glyph_is_color = nil
	delete(font.cap_heights)
	font.cap_heights = nil
}

@(private = "package")
font_clear_primary :: proc(font: ^Font) {
	delete(font.font_path, font.allocator)
	font.font_path = ""
	for &sf in font.styled_faces {
		delete(sf.path, font.allocator)
		sf.path = ""
		if sf.face != nil {
			FT_Done_Face(sf.face)
			sf.face = nil
		}
		sf.current_px = 0
	}
	if font.face != nil { FT_Done_Face(font.face) }
	font.face = nil
	font.current_px = 0
	font.styled_pending, font.italic_pending = false, false
}

font_destroy :: proc(font: ^Font) {
	font_clear_metrics(font)
	atlas_release_renderer(&font.atlas)
	font_families_destroy(font)
	font_clear_primary(font)
	for &fb in font.fallbacks {
		delete(fb.path, font.allocator)
		if fb.face != nil {
			FT_Done_Face(fb.face)
			fb.face = nil
		}
	}
	delete(font.fallbacks)
	if font.lib != nil { FT_Done_FreeType(font.lib) }
	font^ = {}
}

font_set_size :: proc(font: ^Font, px_height: u32) {
	if font.current_px != px_height {
		_ = FT_Set_Pixel_Sizes(font.face, 0, px_height)
		font.current_px = px_height
	}
}

@(private = "package")
font_ascender_face :: proc(font: ^Font, px_height: f32, face: Run_Face) -> f32 {
	if !font.loaded {
		return px_height
	}
	px := u32(max(math.round(px_height), 1))
	if ff, _ := font_family_style_face(font, face); ff != nil {
		fallback_face_size(ff, px)
		return f32(ff.face.size.metrics.ascender) / 64.0
	}
	style := face.style
	if style != .Regular {
		font_ensure_styled_faces(font, style)
		sf := &font.styled_faces[style]
		if sf.face != nil {
			if sf.current_px != px {
				_ = FT_Set_Pixel_Sizes(sf.face, 0, px)
				sf.current_px = px
			}
			return f32(sf.face.size.metrics.ascender) / 64.0
		}
	}
	font_set_size(font, px)
	return f32(font.face.size.metrics.ascender) / 64.0
}

font_ascender :: proc(font: ^Font, px_height: f32) -> f32 {
	return font_ascender_face(font, px_height, {})
}

// font_descender_face returns the positive depth below the baseline for face
// at px_height (FreeType's metrics.descender is negative). Falls back to
// px_height * 0.2 when no font is loaded.
@(private = "package")
font_descender_face :: proc(font: ^Font, px_height: f32, face: Run_Face) -> f32 {
	if !font.loaded {
		return px_height * 0.2
	}
	px := u32(max(math.round(px_height), 1))
	if ff, _ := font_family_style_face(font, face); ff != nil {
		fallback_face_size(ff, px)
		return max(-f32(ff.face.size.metrics.descender) / 64.0, 0)
	}
	style := face.style
	if style != .Regular {
		font_ensure_styled_faces(font, style)
		sf := &font.styled_faces[style]
		if sf.face != nil {
			if sf.current_px != px {
				_ = FT_Set_Pixel_Sizes(sf.face, 0, px)
				sf.current_px = px
			}
			return max(-f32(sf.face.size.metrics.descender) / 64.0, 0)
		}
	}
	font_set_size(font, px)
	return max(-f32(font.face.size.metrics.descender) / 64.0, 0)
}

copy_ft_bitmap_alpha :: proc(bmp: FT_Bitmap, allocator := context.allocator, lcd := false) -> (alpha: []u8, ok: bool) {
	w := int(bmp.width)
	h := int(bmp.rows)
	if w == 0 || h == 0 {
		return nil, true
	}
	if bmp.buffer == nil {
		return nil, false
	}
	if lcd {
		if bmp.pixel_mode != FT_PIXEL_MODE_LCD || w % 3 != 0 { return nil, false }
	} else if bmp.pixel_mode != FT_PIXEL_MODE_GRAY || bmp.num_grays != 256 {
		return nil, false
	}
	pitch := int(bmp.pitch)
	stride := pitch >= 0 ? pitch : -pitch
	if stride < w {
		return nil, false
	}
	err: mem.Allocator_Error
	alpha, err = make([]u8, w * h, allocator)
	if err != nil || len(alpha) != w * h {
		return nil, false
	}
	for row in 0 ..< h {
		src_row := pitch > 0 ? row * stride : (h - 1 - row) * stride
		for col in 0 ..< w {
			alpha[row * w + col] = bmp.buffer[src_row + col]
		}
	}
	return alpha, true
}

@(private = "package")
font_resolve_glyph_face :: proc(font: ^Font, ch: rune, px: u32, run_face: Run_Face) -> (face: FT_Face, glyph_idx: u32) {
	face, glyph_idx = font_find_glyph_face(font, ch, px, run_face)
	if glyph_idx == 0 && nonbreaking_space(ch) {
		return font_find_glyph_face(font, ' ', px, run_face)
	}
	return
}

@(private = "package")
nonbreaking_space :: proc(ch: rune) -> bool { return ch == 0x00a0 || ch == 0x202f }

@(private = "package")
font_find_glyph_face :: proc(font: ^Font, ch: rune, px: u32, run_face: Run_Face) -> (face: FT_Face, glyph_idx: u32) {
	if emoji_presentation(ch) {
		if color_face, id := font_color_fallback(font, ch, px); id != 0 { return color_face, id }
	}
	// The run's family first (its style face, else its regular face), then
	// the UI font's chain.
	if ff, _ := font_family_style_face(font, run_face); ff != nil {
		if idx := FT_Get_Char_Index(ff.face, c.ulong(ch)); idx != 0 {
			fallback_face_size(ff, px)
			return ff.face, idx
		}
		if fam := font_family_faces(font, run_face); fam != nil && ff != &fam.faces[.Regular] {
			reg := &fam.faces[.Regular]
			if idx := FT_Get_Char_Index(reg.face, c.ulong(ch)); idx != 0 {
				fallback_face_size(reg, px)
				return reg.face, idx
			}
		}
	}
	style := run_face.style
	if style != .Regular {
		font_ensure_styled_faces(font, style)
		sf := &font.styled_faces[style]
		if sf.face != nil {
			idx := FT_Get_Char_Index(sf.face, c.ulong(ch))
			if idx != 0 {
				if sf.current_px != px {
					_ = FT_Set_Pixel_Sizes(sf.face, 0, px)
					sf.current_px = px
				}
				return sf.face, idx
			}
		}
	}
	glyph_idx = FT_Get_Char_Index(font.face, c.ulong(ch))
	if glyph_idx != 0 || !fallback_wanted(ch) {
		font_set_size(font, px)
		return font.face, glyph_idx
	}
	font_ensure_fallbacks(font)
	for &fb in font.fallbacks {
		fb_idx := FT_Get_Char_Index(fb.face, c.ulong(ch))
		if fb_idx != 0 {
			if fb.current_px != px {
				_ = FT_Set_Pixel_Sizes(fb.face, 0, px)
				fb.current_px = px
			}
			return fb.face, fb_idx
		}
	}
	font_set_size(font, px)
	return font.face, 0
}

font_resolve_glyph :: proc(font: ^Font, ch: rune, px: u32) -> (face: FT_Face, glyph_idx: u32) {
	return font_resolve_glyph_face(font, ch, px, {})
}

@(private = "package")
font_get_glyph_face :: proc(font: ^Font, ch: rune, px_height: f32, style: Run_Face, phase: u8 = 0, tone: Glyph_Tone = .Raw, lcd := false) -> ^Cached_Glyph {
	px := u32(max(math.round(px_height), 1))
	key := Glyph_Key{codepoint = ch, px_height = px, style = style.style, family = style.family, phase = phase, tone = tone, lcd = lcd}
	if g, ok := &font.glyphs[key]; ok {
		g.last_frame = font.atlas.frame
		return g
	}
	// The next draw or a face change can run in a different allocator scope.
	context.allocator = font.allocator
	face, glyph_idx := font_resolve_glyph_face(font, ch, px, style)
	if font_is_color(face) {
		key.phase = 0
		key.tone = .Raw
		key.lcd = false
		if g, ok := &font.glyphs[key]; ok {
			g.last_frame = font.atlas.frame
			return g
		}
	}
	font.atlas.trace_rasters += 1
	g, ok := font_raster_glyph_ex(face, glyph_idx, px, font.legacy_text, key.phase, key.tone, key.lcd)
	if !ok { g.advance_x = f32(px) * 0.5 }
	g.last_frame = font.atlas.frame
	font.glyphs[key] = g
	return &font.glyphs[key]
}

font_get_glyph :: proc(font: ^Font, ch: rune, px_height: f32) -> ^Cached_Glyph {
	return font_get_glyph_face(font, ch, px_height, {})
}

// FreeType's hinted logical advance is independent of the backing raster.
// Loading outline metrics does not render or allocate a second bitmap.
font_logical_advance :: proc(font: ^Font, ch: rune, height: f32, style: Run_Face) -> f32 {
	px := u32(max(math.round(height), 1))
	key := Glyph_Key{codepoint = ch, px_height = px, style = style.style, family = style.family}
	if g, ok := font.glyphs[key]; ok { return g.advance_x }
	if advance, ok := font.advances[key]; ok { return advance }
	context.allocator = font.allocator
	face, id := font_resolve_glyph_face(font, ch, px, style)
	scale, ok := font_load_sized_glyph(face, id, px, font_hint_load_flags(font))
	advance := f32(px)*0.5
	if ok { advance = f32(face.glyph.advance.x)*scale/64 }
	font.advances[key] = advance
	return advance
}

@(private = "package")
font_measure_width_face :: proc(font: ^Font, text: string, px_height: f32, style: Run_Face) -> f32 {
	when FRAME_PROBE { if probe.active != .None { probe.widths += 1 } }
	if !font.loaded || len(text) == 0 {
		return 0
	}
	if line := shape_line(font, text, px_height, style); line != nil {
		return line.width
	}
	width: f32 = 0
	for ch in text {
		width += font_logical_advance(font, ch, px_height, style)
	}
	return width
}

// font_measure_width measures one line of UI-font text at weight (the face
// font_draw_text draws it with).
font_measure_width :: proc(font: ^Font, text: string, px_height: f32, weight := dagda.Font_Weight.Regular) -> f32 {
	return font_measure_width_face(font, text, px_height, {style = font_weight_style(font, weight)})
}

// Return the nearest caret in a single left-to-right line of UTF-8 text,
// as a byte offset on a grapheme boundary (0 through len(text)). At a
// midpoint the trailing boundary wins. An empty line returns 0.
//
// Use the font and px_height passed to font_draw_text. line_x is measured
// from that call's text origin, in the same units as font_measure_width.
// Subtract the text origin after converting the pointer to drawing space.
// If a pane scales the finished drawing, undo that transform first. If it
// draws at a scaled font size, use that size and the rendered coordinates.
font_hit_test_caret :: proc(font: ^Font, text: string, px_height, line_x: f32) -> int {
	if !font.loaded {
		return 0
	}
	if line := shape_line(font, text, px_height, {}); line != nil {
		offset, _ := shaped_hit_test(line, line_x)
		return offset
	}
	if line_x <= 0 {
		return 0
	}
	left: f32
	it := utf8.decode_grapheme_iterator_make(text)
	for {
		cluster, grapheme, ok := utf8.decode_grapheme_iterate(&it)
		if !ok {
			return len(text)
		}
		advance := font_measure_width(font, cluster, px_height)
		if line_x < left + advance * 0.5 {
			return grapheme.byte_index
		}
		left += advance
	}
}

@(private = "package")
font_draw_text_baseline_face :: proc(
	font: ^Font,
	renderer: ^sdl.Renderer,
	text: string,
	x, baseline: f32,
	px_height: f32,
	style: Run_Face,
	color: sdl.Color,
	scale_x: f32 = 1.0,
	scale_y: f32 = 1.0,
	device_baseline := false,
) -> f32 {
	if !font.loaded || len(text) == 0 {
		return 0
	}
	if line := shape_line(font, text, px_height, style); line != nil {
		return shaped_draw(font, renderer, line, x, baseline, color, scale_x, scale_y, device_baseline = device_baseline)
	}
	batch := atlas_batch_begin(font, renderer)
	raster_px := u32(max(math.round(px_height * scale_y), 1))
	lcd := lcd_text_enabled(font, scale_x, scale_y)
	pen_x := x
	for ch in text {
		is_color := false
		if !font.legacy_text {
			ckey := Glyph_Color_Key{codepoint = ch, style = style.style, family = style.family}
			if cached, ok := font.glyph_is_color[ckey]; ok {
				is_color = cached
			} else {
				face, _ := font_resolve_glyph_face(font, ch, raster_px, style)
				is_color = font_is_color(face)
				context.allocator = font.allocator
				font.glyph_is_color[ckey] = is_color
			}
		}
		phys_x, phase := smooth_text_subpixel_position(pen_x, scale_x, scale_y, raster_px, font.legacy_text, !is_color)
		tone := is_color ? Glyph_Tone.Raw : smooth_text_tone(color, font.legacy_text)
		g := font_get_glyph_face(font, ch, px_height * scale_y, style, phase, tone, lcd && !is_color)
		atlas_batch_glyph_at(&batch, g, phys_x, baseline, scale_x, scale_y, color, device_baseline)
		pen_x += scale_y == 1 ? g.advance_x : font_logical_advance(font, ch, px_height, style)
	}
	if !atlas_batch_draw(&batch) && lcd {
		font.atlas.lcd_unavailable = true
		return font_draw_text_baseline_face(font, renderer, text, x, baseline, px_height, style, color, scale_x, scale_y, device_baseline)
	}
	return pen_x - x
}

font_draw_text :: proc(
	font: ^Font,
	renderer: ^sdl.Renderer,
	text: string,
	x, y: f32,
	px_height: f32,
	color: sdl.Color,
	scale_x: f32 = 1.0,
	scale_y: f32 = 1.0,
	device_baseline := false,
	weight := dagda.Font_Weight.Regular,
) -> f32 {
	if !font.loaded || len(text) == 0 {
		return 0
	}
	face := Run_Face{style = font_weight_style(font, weight)}
	baseline := y + font_ascender_face(font, px_height, face)
	return font_draw_text_baseline_face(font, renderer, text, x, baseline, px_height, face, color, scale_x, scale_y, device_baseline)
}

// The public *_styled procedures and font_draw_text_baseline keep their
// Font_Style_Face signatures (the UI font in that style). Per-run families
// (#219) go through the package's *_face procedures with a Run_Face.

font_ascender_styled :: proc(font: ^Font, px_height: f32, style: Font_Style_Face) -> f32 {
	return font_ascender_face(font, px_height, {style = style})
}

font_resolve_glyph_styled :: proc(font: ^Font, ch: rune, px: u32, style: Font_Style_Face) -> (face: FT_Face, glyph_idx: u32) {
	return font_resolve_glyph_face(font, ch, px, {style = style})
}

font_get_glyph_styled :: proc(font: ^Font, ch: rune, px_height: f32, style: Font_Style_Face) -> ^Cached_Glyph {
	return font_get_glyph_face(font, ch, px_height, {style = style})
}

font_measure_width_styled :: proc(font: ^Font, text: string, px_height: f32, style: Font_Style_Face) -> f32 {
	return font_measure_width_face(font, text, px_height, {style = style})
}

font_draw_text_baseline :: proc(
	font: ^Font,
	renderer: ^sdl.Renderer,
	text: string,
	x, baseline: f32,
	px_height: f32,
	style: Font_Style_Face,
	color: sdl.Color,
	scale_x: f32 = 1.0,
	scale_y: f32 = 1.0,
) -> f32 {
	return font_draw_text_baseline_face(font, renderer, text, x, baseline, px_height, {style = style}, color, scale_x, scale_y)
}
