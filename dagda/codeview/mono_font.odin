package codeview

import "core:os"
import "dagda:dagda/sdlhost"

// DEFAULT_MONO_FAMILY is the registered font-family name used by codeview when
// the app does not specify its own monospace family. Registering the resolved
// system monospace files via App.font_families ensures both windowed runs and
// deterministic headless --snap/--tree captures use a real monospace face.
DEFAULT_MONO_FAMILY :: "Dagda Mono"

Mono_Font_Candidate :: struct {
	regular:     string,
	bold:        string,
	italic:      string,
	bold_italic: string,
}

DEFAULT_MONO_CANDIDATES := [?]Mono_Font_Candidate{
	// Linux (Liberation Mono, DejaVu Sans Mono, Noto Sans Mono)
	{
		regular     = "/usr/share/fonts/truetype/liberation/LiberationMono-Regular.ttf",
		bold        = "/usr/share/fonts/truetype/liberation/LiberationMono-Bold.ttf",
		italic      = "/usr/share/fonts/truetype/liberation/LiberationMono-Italic.ttf",
		bold_italic = "/usr/share/fonts/truetype/liberation/LiberationMono-BoldItalic.ttf",
	},
	{
		regular     = "/usr/share/fonts/liberation/LiberationMono-Regular.ttf",
		bold        = "/usr/share/fonts/liberation/LiberationMono-Bold.ttf",
		italic      = "/usr/share/fonts/liberation/LiberationMono-Italic.ttf",
		bold_italic = "/usr/share/fonts/liberation/LiberationMono-BoldItalic.ttf",
	},
	{
		regular     = "/usr/share/fonts/liberation-mono/LiberationMono-Regular.ttf",
		bold        = "/usr/share/fonts/liberation-mono/LiberationMono-Bold.ttf",
		italic      = "/usr/share/fonts/liberation-mono/LiberationMono-Italic.ttf",
		bold_italic = "/usr/share/fonts/liberation-mono/LiberationMono-BoldItalic.ttf",
	},
	{
		regular     = "/usr/share/fonts/TTF/DejaVuSansMono.ttf",
		bold        = "/usr/share/fonts/TTF/DejaVuSansMono-Bold.ttf",
		italic      = "/usr/share/fonts/TTF/DejaVuSansMono-Oblique.ttf",
		bold_italic = "/usr/share/fonts/TTF/DejaVuSansMono-BoldOblique.ttf",
	},
	{
		regular     = "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
		bold        = "/usr/share/fonts/truetype/dejavu/DejaVuSansMono-Bold.ttf",
		italic      = "/usr/share/fonts/truetype/dejavu/DejaVuSansMono-Oblique.ttf",
		bold_italic = "/usr/share/fonts/truetype/dejavu/DejaVuSansMono-BoldOblique.ttf",
	},
	{
		regular     = "/usr/share/fonts/noto/NotoSansMono-Regular.ttf",
		bold        = "/usr/share/fonts/noto/NotoSansMono-Bold.ttf",
	},
	// macOS (Courier New has explicit bold/italic TTF siblings; SFNSMono / Menlo / Monaco fallbacks)
	{
		regular     = "/System/Library/Fonts/Supplemental/Courier New.ttf",
		bold        = "/System/Library/Fonts/Supplemental/Courier New Bold.ttf",
		italic      = "/System/Library/Fonts/Supplemental/Courier New Italic.ttf",
		bold_italic = "/System/Library/Fonts/Supplemental/Courier New Bold Italic.ttf",
	},
	{
		regular     = "/System/Library/Fonts/SFNSMono.ttf",
	},
	{
		regular     = "/System/Library/Fonts/Menlo.ttc",
	},
	{
		regular     = "/System/Library/Fonts/Monaco.ttf",
	},
	// Windows
	{
		regular     = "C:/Windows/Fonts/consola.ttf",
		bold        = "C:/Windows/Fonts/consolab.ttf",
		italic      = "C:/Windows/Fonts/consolai.ttf",
		bold_italic = "C:/Windows/Fonts/consolaz.ttf",
	},
	{
		regular     = "C:/Windows/Fonts/cour.ttf",
		bold        = "C:/Windows/Fonts/courbd.ttf",
		italic      = "C:/Windows/Fonts/couri.ttf",
		bold_italic = "C:/Windows/Fonts/courbi.ttf",
	},
}

// default_monospace_family probes installed monospace font files in a
// deterministic platform order and returns a Font_Family suitable for
// sdlhost.App.font_families. Returns ok=false only if none of the candidates
// exist (in which case Dagda falls back cleanly to the host UI font).
default_monospace_family :: proc() -> (fam: sdlhost.Font_Family, ok: bool) {
	for cand in DEFAULT_MONO_CANDIDATES {
		if os.is_file(cand.regular) {
			fam.name = DEFAULT_MONO_FAMILY
			fam.regular = cand.regular
			if len(cand.bold) > 0 && os.is_file(cand.bold) {
				fam.bold = cand.bold
			}
			if len(cand.italic) > 0 && os.is_file(cand.italic) {
				fam.italic = cand.italic
			}
			if len(cand.bold_italic) > 0 && os.is_file(cand.bold_italic) {
				fam.bold_italic = cand.bold_italic
			}
			return fam, true
		}
	}
	return {}, false
}
