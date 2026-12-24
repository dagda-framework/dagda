package dagda

// Fonts the SDL host tries, in order, when DAGDA_FONT is unset. Kept here,
// free of any native dependency, so tools (dagda doctor) check the same list
// the host loads from.
DEFAULT_FONT_PATHS :: [?]string{
	"/usr/share/fonts/liberation/LiberationSans-Regular.ttf",
	"/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf",
	"/usr/share/fonts/liberation-sans/LiberationSans-Regular.ttf",
	"/usr/share/fonts/TTF/DejaVuSans.ttf",
	"/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
	"/usr/share/fonts/noto/NotoSans-Regular.ttf",
	"/usr/share/fonts/truetype/noto/NotoSans-Regular.ttf",
	"/System/Library/Fonts/Supplemental/Arial.ttf",
	"/System/Library/Fonts/Supplemental/Arial Unicode.ttf",
	"/Library/Fonts/LiberationSans-Regular.ttf",
	"C:/Windows/Fonts/arial.ttf",
	"C:/Windows/Fonts/segoeui.ttf",
}

// Ui_Font_Source picks where the SDL host's interface font comes from
// (sdlhost App.ui_font, overridden by DAGDA_UI_FONT=system|bundled).
// DAGDA_FONT, when set to a font that opens, wins over both.
Ui_Font_Source :: enum u8 {
	// Inter, compiled into the app (assets/fonts/inter), for live and
	// headless runs alike. A build with -define:DAGDA_BUNDLED_FONT=false, or
	// a bundled face that fails to open, falls back to .System.
	Bundled,
	// The platform's interface font on live runs (fontconfig, Core Text,
	// the Windows message font; App.follow_desktop_font honoured), else the
	// first of DEFAULT_FONT_PATHS that opens.
	System,
}

// Pseudo paths of the bundled Inter faces, as Font.font_path, the driver's
// "font_path" and dagda doctor report them. No file exists at these paths.
BUNDLED_UI_FONT_PATH :: "dagda:bundled/InterVariable.ttf"
BUNDLED_UI_FONT_ITALIC_PATH :: "dagda:bundled/InterVariable-Italic.ttf"
