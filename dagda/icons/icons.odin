package icons

import "core:strings"

// Bundled vector icon set (#442).
//
// Uniform 24x24 viewBox, 2-unit stroke, round caps and joins, pure Odin with
// no SDL or OS imports (compiles for js_wasm32). Derived primarily from Lucide
// (ISC) and Feather Icons (MIT); see LICENSES/Lucide-Feather-ISC-MIT.txt.
//
// Lookup icons by enum (`Icon.Save`) or by kebab-case name (`by_name("save")`,
// supporting common aliases such as "cut", "edit", "close", "stop"). Passing
// `image_id(icon)` to `sdlhost.Graphic.image_id`, `dagda.Button_Style.icon_image_id`,
// `sdlhost.App.menu_icons`, or `controls.icon` / `controls.toolbar_icon_button`
// draws the icon as a crisp vector at any display scale and tints it from the
// active skin.

// Reserved high-bit image ID namespace so bundled icon IDs never collide with
// app-defined sequential Image_Source IDs.
ICON_IMAGE_ID_BASE :: u64(0xDA6D_1C00_0000_0000)
ICON_IMAGE_ID_MASK :: u64(0xFFFF_FFFF_0000_0000)

Icon :: enum u16 {
	None = 0,

	// File actions
	File,
	File_Plus,
	Folder,
	Folder_Open,
	Save,
	Download,
	Upload,
	Printer,
	Share,
	External_Link,

	// Edit
	Undo,
	Redo,
	Scissors,
	Copy,
	Clipboard,
	Trash,
	Pencil,
	Bold,
	Italic,
	Underline,
	Link,
	Sliders,

	// View
	Eye,
	Eye_Off,
	Search,
	Zoom_In,
	Zoom_Out,
	Maximize,
	Minimize,
	Sidebar,
	Grid,
	List,
	Sun,
	Moon,

	// Navigation
	Arrow_Left,
	Arrow_Right,
	Arrow_Up,
	Arrow_Down,
	Chevron_Left,
	Chevron_Right,
	Chevron_Up,
	Chevron_Down,
	Home,
	Menu,
	More_Horizontal,
	More_Vertical,
	Close,
	Plus,
	Minus,
	Refresh,

	// Media
	Play,
	Pause,
	Stop,
	Skip_Back,
	Skip_Forward,
	Volume,
	Volume_Mute,
	Image,
	Mic,
	Camera,

	// Status & alerts
	Check,
	Check_Circle,
	Alert_Circle,
	Alert_Triangle,
	Info,
	Help_Circle,
	Bell,
	Lock,
	Unlock,
	Star,
	Settings,

	// Appended for the default theme: the system appearance, an inspector and
	// a console or log.
	Monitor,
	Scan,
	Terminal,
}

@(private = "file")
SVG_HEAD :: `<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="#000000" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">`
@(private = "file")
SVG_TAIL :: `</svg>`

@(private = "file")
Icon_Def :: struct {
	name: string,
	svg:  string,
}

@(private = "file")
ICON_TABLE := [Icon]Icon_Def{
	.None = {},

	// --- File actions ---
	.File = {
		name = "file",
		svg  = SVG_HEAD + `<path d="M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8z"/><polyline points="14 2 14 8 20 8"/>` + SVG_TAIL,
	},
	.File_Plus = {
		name = "file-plus",
		svg  = SVG_HEAD + `<path d="M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8z"/><polyline points="14 2 14 8 20 8"/><line x1="12" y1="18" x2="12" y2="12"/><line x1="9" y1="15" x2="15" y2="15"/>` + SVG_TAIL,
	},
	.Folder = {
		name = "folder",
		svg  = SVG_HEAD + `<path d="M22 19a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h5l2 3h9a2 2 0 0 1 2 2z"/>` + SVG_TAIL,
	},
	.Folder_Open = {
		name = "folder-open",
		svg  = SVG_HEAD + `<path d="M2 19a2 2 0 0 0 2 2h15.5a2 2 0 0 0 1.9-1.4L23 12H7l-2.5 8"/><path d="M2 19V5a2 2 0 0 1 2-2h5l2 3h8a2 2 0 0 1 2 2v4"/>` + SVG_TAIL,
	},
	.Save = {
		name = "save",
		svg  = SVG_HEAD + `<path d="M19 21H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h11l5 5v11a2 2 0 0 1-2 2z"/><polyline points="17 21 17 13 7 13 7 21"/><polyline points="7 3 7 8 15 8"/>` + SVG_TAIL,
	},
	.Download = {
		name = "download",
		svg  = SVG_HEAD + `<path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/><polyline points="7 10 12 15 17 10"/><line x1="12" y1="15" x2="12" y2="3"/>` + SVG_TAIL,
	},
	.Upload = {
		name = "upload",
		svg  = SVG_HEAD + `<path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/><polyline points="17 8 12 3 7 8"/><line x1="12" y1="3" x2="12" y2="15"/>` + SVG_TAIL,
	},
	.Printer = {
		name = "printer",
		svg  = SVG_HEAD + `<polyline points="6 9 6 2 18 2 18 9"/><path d="M6 18H4a2 2 0 0 1-2-2v-5a2 2 0 0 1 2-2h16a2 2 0 0 1 2 2v5a2 2 0 0 1-2 2h-2"/><rect x="6" y="14" width="12" height="8"/>` + SVG_TAIL,
	},
	.Share = {
		name = "share",
		svg  = SVG_HEAD + `<circle cx="18" cy="5" r="3"/><circle cx="6" cy="12" r="3"/><circle cx="18" cy="19" r="3"/><line x1="8.6" y1="13.5" x2="15.4" y2="17.5"/><line x1="15.4" y1="6.5" x2="8.6" y2="10.5"/>` + SVG_TAIL,
	},
	.External_Link = {
		name = "external-link",
		svg  = SVG_HEAD + `<path d="M18 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h6"/><polyline points="15 3 21 3 21 9"/><line x1="10" y1="14" x2="21" y2="3"/>` + SVG_TAIL,
	},

	// --- Edit ---
	.Undo = {
		name = "undo",
		svg  = SVG_HEAD + `<polyline points="9 14 4 9 9 4"/><path d="M20 20v-7a4 4 0 0 0-4-4H4"/>` + SVG_TAIL,
	},
	.Redo = {
		name = "redo",
		svg  = SVG_HEAD + `<polyline points="15 14 20 9 15 4"/><path d="M4 20v-7a4 4 0 0 1 4-4h12"/>` + SVG_TAIL,
	},
	.Scissors = {
		name = "scissors",
		svg  = SVG_HEAD + `<circle cx="6" cy="6" r="3"/><circle cx="6" cy="18" r="3"/><line x1="20" y1="4" x2="8.1" y2="15.9"/><line x1="14.5" y1="14.5" x2="20" y2="20"/><line x1="8.1" y1="8.1" x2="12" y2="12"/>` + SVG_TAIL,
	},
	.Copy = {
		name = "copy",
		svg  = SVG_HEAD + `<rect x="9" y="9" width="13" height="13" rx="2" ry="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"/>` + SVG_TAIL,
	},
	.Clipboard = {
		name = "clipboard",
		svg  = SVG_HEAD + `<rect x="8" y="2" width="8" height="4" rx="1" ry="1"/><path d="M16 4h2a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V6a2 2 0 0 1 2-2h2"/>` + SVG_TAIL,
	},
	.Trash = {
		name = "trash",
		svg  = SVG_HEAD + `<polyline points="3 6 5 6 21 6"/><path d="M19 6v14a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2V6m3 0V4a2 2 0 0 1 2-2h4a2 2 0 0 1 2 2v2"/><line x1="10" y1="11" x2="10" y2="17"/><line x1="14" y1="11" x2="14" y2="17"/>` + SVG_TAIL,
	},
	.Pencil = {
		name = "pencil",
		svg  = SVG_HEAD + `<path d="M17 3a2.8 2.8 0 0 1 4 4L7.5 20.5 2 22l1.5-5.5L17 3z"/>` + SVG_TAIL,
	},
	.Bold = {
		name = "bold",
		svg  = SVG_HEAD + `<path d="M6 4h8a4 4 0 0 1 0 8H6z"/><path d="M6 12h9a4 4 0 0 1 0 8H6z"/>` + SVG_TAIL,
	},
	.Italic = {
		name = "italic",
		svg  = SVG_HEAD + `<line x1="19" y1="4" x2="10" y2="4"/><line x1="14" y1="20" x2="5" y2="20"/><line x1="15" y1="4" x2="9" y2="20"/>` + SVG_TAIL,
	},
	.Underline = {
		name = "underline",
		svg  = SVG_HEAD + `<path d="M6 4v6a6 6 0 0 0 12 0V4"/><line x1="4" y1="20" x2="20" y2="20"/>` + SVG_TAIL,
	},
	.Link = {
		name = "link",
		svg  = SVG_HEAD + `<path d="M10 13a5 5 0 0 0 7.5 0.5l3-3a5 5 0 0 0-7-7l-1.7 1.7"/><path d="M14 11a5 5 0 0 0-7.5-0.5l-3 3a5 5 0 0 0 7 7l1.7-1.7"/>` + SVG_TAIL,
	},
	.Sliders = {
		name = "sliders",
		svg  = SVG_HEAD + `<line x1="4" y1="21" x2="4" y2="14"/><line x1="4" y1="10" x2="4" y2="3"/><line x1="12" y1="21" x2="12" y2="12"/><line x1="12" y1="8" x2="12" y2="3"/><line x1="20" y1="21" x2="20" y2="16"/><line x1="20" y1="12" x2="20" y2="3"/><line x1="2" y1="14" x2="6" y2="14"/><line x1="10" y1="8" x2="14" y2="8"/><line x1="18" y1="16" x2="22" y2="16"/>` + SVG_TAIL,
	},

	// --- View ---
	.Eye = {
		name = "eye",
		svg  = SVG_HEAD + `<path d="M2 12s3.5-7 10-7 10 7 10 7-3.5 7-10 7-10-7-10-7z"/><circle cx="12" cy="12" r="3"/>` + SVG_TAIL,
	},
	.Eye_Off = {
		name = "eye-off",
		svg  = SVG_HEAD + `<path d="M17.9 17.9A10.1 10.1 0 0 1 12 19c-6.5 0-10-7-10-7a18 18 0 0 1 5.1-5.9"/><path d="M9.9 5.2A9.8 9.8 0 0 1 12 5c6.5 0 10 7 10 7a18 18 0 0 1-2.2 3.2"/><line x1="2" y1="2" x2="22" y2="22"/>` + SVG_TAIL,
	},
	.Search = {
		name = "search",
		svg  = SVG_HEAD + `<circle cx="11" cy="11" r="7"/><line x1="21" y1="21" x2="16.2" y2="16.2"/>` + SVG_TAIL,
	},
	.Zoom_In = {
		name = "zoom-in",
		svg  = SVG_HEAD + `<circle cx="11" cy="11" r="7"/><line x1="21" y1="21" x2="16.2" y2="16.2"/><line x1="11" y1="8" x2="11" y2="14"/><line x1="8" y1="11" x2="14" y2="11"/>` + SVG_TAIL,
	},
	.Zoom_Out = {
		name = "zoom-out",
		svg  = SVG_HEAD + `<circle cx="11" cy="11" r="7"/><line x1="21" y1="21" x2="16.2" y2="16.2"/><line x1="8" y1="11" x2="14" y2="11"/>` + SVG_TAIL,
	},
	.Maximize = {
		name = "maximize",
		svg  = SVG_HEAD + `<polyline points="15 3 21 3 21 9"/><polyline points="9 21 3 21 3 15"/><line x1="21" y1="3" x2="14" y2="10"/><line x1="3" y1="21" x2="10" y2="14"/>` + SVG_TAIL,
	},
	.Minimize = {
		name = "minimize",
		svg  = SVG_HEAD + `<polyline points="4 14 10 14 10 20"/><polyline points="20 10 14 10 14 4"/><line x1="14" y1="10" x2="21" y2="3"/><line x1="3" y1="21" x2="10" y2="14"/>` + SVG_TAIL,
	},
	.Sidebar = {
		name = "sidebar",
		svg  = SVG_HEAD + `<rect x="3" y="3" width="18" height="18" rx="2" ry="2"/><line x1="9" y1="3" x2="9" y2="21"/>` + SVG_TAIL,
	},
	.Grid = {
		name = "grid",
		svg  = SVG_HEAD + `<rect x="3" y="3" width="7" height="7" rx="1"/><rect x="14" y="3" width="7" height="7" rx="1"/><rect x="14" y="14" width="7" height="7" rx="1"/><rect x="3" y="14" width="7" height="7" rx="1"/>` + SVG_TAIL,
	},
	.List = {
		name = "list",
		svg  = SVG_HEAD + `<line x1="8" y1="6" x2="21" y2="6"/><line x1="8" y1="12" x2="21" y2="12"/><line x1="8" y1="18" x2="21" y2="18"/><circle cx="3.5" cy="6" r="0.6"/><circle cx="3.5" cy="12" r="0.6"/><circle cx="3.5" cy="18" r="0.6"/>` + SVG_TAIL,
	},
	.Sun = {
		name = "sun",
		svg  = SVG_HEAD + `<circle cx="12" cy="12" r="4"/><line x1="12" y1="2" x2="12" y2="4"/><line x1="12" y1="20" x2="12" y2="22"/><line x1="4.9" y1="4.9" x2="6.3" y2="6.3"/><line x1="17.7" y1="17.7" x2="19.1" y2="19.1"/><line x1="2" y1="12" x2="4" y2="12"/><line x1="20" y1="12" x2="22" y2="12"/><line x1="6.3" y1="17.7" x2="4.9" y2="19.1"/><line x1="19.1" y1="4.9" x2="17.7" y2="6.3"/>` + SVG_TAIL,
	},
	.Moon = {
		name = "moon",
		svg  = SVG_HEAD + `<path d="M21 12.8A9 9 0 1 1 11.2 3a7 7 0 0 0 9.8 9.8z"/>` + SVG_TAIL,
	},

	// --- Navigation ---
	.Arrow_Left = {
		name = "arrow-left",
		svg  = SVG_HEAD + `<line x1="19" y1="12" x2="5" y2="12"/><polyline points="12 19 5 12 12 5"/>` + SVG_TAIL,
	},
	.Arrow_Right = {
		name = "arrow-right",
		svg  = SVG_HEAD + `<line x1="5" y1="12" x2="19" y2="12"/><polyline points="12 5 19 12 12 19"/>` + SVG_TAIL,
	},
	.Arrow_Up = {
		name = "arrow-up",
		svg  = SVG_HEAD + `<line x1="12" y1="19" x2="12" y2="5"/><polyline points="5 12 12 5 19 12"/>` + SVG_TAIL,
	},
	.Arrow_Down = {
		name = "arrow-down",
		svg  = SVG_HEAD + `<line x1="12" y1="5" x2="12" y2="19"/><polyline points="19 12 12 19 5 12"/>` + SVG_TAIL,
	},
	.Chevron_Left = {
		name = "chevron-left",
		svg  = SVG_HEAD + `<polyline points="15 18 9 12 15 6"/>` + SVG_TAIL,
	},
	.Chevron_Right = {
		name = "chevron-right",
		svg  = SVG_HEAD + `<polyline points="9 18 15 12 9 6"/>` + SVG_TAIL,
	},
	.Chevron_Up = {
		name = "chevron-up",
		svg  = SVG_HEAD + `<polyline points="18 15 12 9 6 15"/>` + SVG_TAIL,
	},
	.Chevron_Down = {
		name = "chevron-down",
		svg  = SVG_HEAD + `<polyline points="6 9 12 15 18 9"/>` + SVG_TAIL,
	},
	.Home = {
		name = "home",
		svg  = SVG_HEAD + `<path d="M3 10l9-7 9 7v10a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z"/><polyline points="9 22 9 12 15 12 15 22"/>` + SVG_TAIL,
	},
	.Menu = {
		name = "menu",
		svg  = SVG_HEAD + `<line x1="3" y1="6" x2="21" y2="6"/><line x1="3" y1="12" x2="21" y2="12"/><line x1="3" y1="18" x2="21" y2="18"/>` + SVG_TAIL,
	},
	.More_Horizontal = {
		name = "more-horizontal",
		svg  = SVG_HEAD + `<circle cx="12" cy="12" r="1.2"/><circle cx="19" cy="12" r="1.2"/><circle cx="5" cy="12" r="1.2"/>` + SVG_TAIL,
	},
	.More_Vertical = {
		name = "more-vertical",
		svg  = SVG_HEAD + `<circle cx="12" cy="12" r="1.2"/><circle cx="12" cy="5" r="1.2"/><circle cx="12" cy="19" r="1.2"/>` + SVG_TAIL,
	},
	.Close = {
		name = "x",
		svg  = SVG_HEAD + `<line x1="18" y1="6" x2="6" y2="18"/><line x1="6" y1="6" x2="18" y2="18"/>` + SVG_TAIL,
	},
	.Plus = {
		name = "plus",
		svg  = SVG_HEAD + `<line x1="12" y1="5" x2="12" y2="19"/><line x1="5" y1="12" x2="19" y2="12"/>` + SVG_TAIL,
	},
	.Minus = {
		name = "minus",
		svg  = SVG_HEAD + `<line x1="5" y1="12" x2="19" y2="12"/>` + SVG_TAIL,
	},
	.Refresh = {
		name = "refresh",
		svg  = SVG_HEAD + `<polyline points="23 4 23 10 17 10"/><path d="M20.5 15a9 9 0 1 1-2.1-9.4L23 10"/>` + SVG_TAIL,
	},

	// --- Media ---
	.Play = {
		name = "play",
		svg  = SVG_HEAD + `<polygon points="6 4 20 12 6 20 6 4"/>` + SVG_TAIL,
	},
	.Pause = {
		name = "pause",
		svg  = SVG_HEAD + `<rect x="6" y="4" width="4" height="16" rx="1"/><rect x="14" y="4" width="4" height="16" rx="1"/>` + SVG_TAIL,
	},
	.Stop = {
		name = "square",
		svg  = SVG_HEAD + `<rect x="4" y="4" width="16" height="16" rx="2" ry="2"/>` + SVG_TAIL,
	},
	.Skip_Back = {
		name = "skip-back",
		svg  = SVG_HEAD + `<polygon points="19 20 9 12 19 4 19 20"/><line x1="5" y1="19" x2="5" y2="5"/>` + SVG_TAIL,
	},
	.Skip_Forward = {
		name = "skip-forward",
		svg  = SVG_HEAD + `<polygon points="5 4 15 12 5 20 5 4"/><line x1="19" y1="5" x2="19" y2="19"/>` + SVG_TAIL,
	},
	.Volume = {
		name = "volume-2",
		svg  = SVG_HEAD + `<polygon points="11 5 6 9 2 9 2 15 6 15 11 19 11 5"/><path d="M15.5 8.5a5 5 0 0 1 0 7"/><path d="M19 5a10 10 0 0 1 0 14"/>` + SVG_TAIL,
	},
	.Volume_Mute = {
		name = "volume-x",
		svg  = SVG_HEAD + `<polygon points="11 5 6 9 2 9 2 15 6 15 11 19 11 5"/><line x1="22" y1="9" x2="16" y2="15"/><line x1="16" y1="9" x2="22" y2="15"/>` + SVG_TAIL,
	},
	.Image = {
		name = "image",
		svg  = SVG_HEAD + `<rect x="3" y="3" width="18" height="18" rx="2" ry="2"/><circle cx="8.5" cy="8.5" r="1.5"/><polyline points="21 15 16 10 5 21"/>` + SVG_TAIL,
	},
	.Mic = {
		name = "mic",
		svg  = SVG_HEAD + `<rect x="9" y="2" width="6" height="11" rx="3"/><path d="M19 10v2a7 7 0 0 1-14 0v-2"/><line x1="12" y1="19" x2="12" y2="22"/><line x1="8" y1="22" x2="16" y2="22"/>` + SVG_TAIL,
	},
	.Camera = {
		name = "camera",
		svg  = SVG_HEAD + `<path d="M23 19a2 2 0 0 1-2 2H3a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h4l2-3h6l2 3h4a2 2 0 0 1 2 2z"/><circle cx="12" cy="13" r="4"/>` + SVG_TAIL,
	},

	// --- Status & alerts ---
	.Check = {
		name = "check",
		svg  = SVG_HEAD + `<polyline points="20 6 9 17 4 12"/>` + SVG_TAIL,
	},
	.Check_Circle = {
		name = "check-circle",
		svg  = SVG_HEAD + `<circle cx="12" cy="12" r="9"/><polyline points="9 12 11 14 15 10"/>` + SVG_TAIL,
	},
	.Alert_Circle = {
		name = "alert-circle",
		svg  = SVG_HEAD + `<circle cx="12" cy="12" r="9"/><line x1="12" y1="7.5" x2="12" y2="12.5"/><circle cx="12" cy="16" r="0.5"/>` + SVG_TAIL,
	},
	.Alert_Triangle = {
		name = "alert-triangle",
		svg  = SVG_HEAD + `<path d="M10.3 3.9L1.8 18a2 2 0 0 0 1.7 3h17a2 2 0 0 0 1.7-3L13.7 3.9a2 2 0 0 0-3.4 0z"/><line x1="12" y1="9" x2="12" y2="13"/><circle cx="12" cy="16.8" r="0.5"/>` + SVG_TAIL,
	},
	.Info = {
		name = "info",
		svg  = SVG_HEAD + `<circle cx="12" cy="12" r="9"/><circle cx="12" cy="8" r="0.5"/><line x1="12" y1="11.5" x2="12" y2="16.5"/>` + SVG_TAIL,
	},
	.Help_Circle = {
		name = "help-circle",
		svg  = SVG_HEAD + `<circle cx="12" cy="12" r="9"/><path d="M9.2 9a2.8 2.8 0 0 1 5.6 0.8c0 1.9-2.8 2.6-2.8 3.6"/><circle cx="12" cy="16.8" r="0.5"/>` + SVG_TAIL,
	},
	.Bell = {
		name = "bell",
		svg  = SVG_HEAD + `<path d="M18 8A6 6 0 0 0 6 8c0 7-3 9-3 9h18s-3-2-3-9"/><path d="M13.7 21a2 2 0 0 1-3.4 0"/>` + SVG_TAIL,
	},
	.Lock = {
		name = "lock",
		svg  = SVG_HEAD + `<rect x="4" y="11" width="16" height="10" rx="2" ry="2"/><path d="M8 11V7a4 4 0 0 1 8 0v4"/>` + SVG_TAIL,
	},
	.Unlock = {
		name = "unlock",
		svg  = SVG_HEAD + `<rect x="4" y="11" width="16" height="10" rx="2" ry="2"/><path d="M8 11V7a4 4 0 0 1 7.4-2"/>` + SVG_TAIL,
	},
	.Star = {
		name = "star",
		svg  = SVG_HEAD + `<polygon points="12 2 15.1 8.3 22 9.3 17 14.1 18.2 21 12 17.8 5.8 21 7 14.1 2 9.3 8.9 8.3 12 2"/>` + SVG_TAIL,
	},
	.Settings = {
		name = "settings",
		svg  = SVG_HEAD + `<circle cx="12" cy="12" r="3"/><path d="M10.3 2.3h3.4l0.6 2.5a7.2 7.2 0 0 1 2.2 1.3l2.4-0.8 1.7 3-1.9 1.7a7.2 7.2 0 0 1 0 2.6l1.9 1.7-1.7 3-2.4-0.8a7.2 7.2 0 0 1-2.2 1.3l-0.6 2.5h-3.4l-0.6-2.5a7.2 7.2 0 0 1-2.2-1.3l-2.4 0.8-1.7-3 1.9-1.7a7.2 7.2 0 0 1 0-2.6l-1.9-1.7 1.7-3 2.4 0.8a7.2 7.2 0 0 1 2.2-1.3z"/>` + SVG_TAIL,
	},
	.Monitor = {
		name = "monitor",
		svg  = SVG_HEAD + `<rect x="2" y="3" width="20" height="14" rx="2" ry="2"/><line x1="8" y1="21" x2="16" y2="21"/><line x1="12" y1="17" x2="12" y2="21"/>` + SVG_TAIL,
	},
	.Scan = {
		name = "scan",
		svg  = SVG_HEAD + `<path d="M3 7V5a2 2 0 0 1 2-2h2"/><path d="M17 3h2a2 2 0 0 1 2 2v2"/><path d="M21 17v2a2 2 0 0 1-2 2h-2"/><path d="M7 21H5a2 2 0 0 1-2-2v-2"/>` + SVG_TAIL,
	},
	.Terminal = {
		name = "terminal",
		svg  = SVG_HEAD + `<rect x="3" y="3" width="18" height="18" rx="2" ry="2"/><path d="M7 15l3-3-3-3"/><path d="M12 15h5"/>` + SVG_TAIL,
	},
}

// count returns the number of named bundled icons (excluding .None).
count :: proc() -> int {
	return len(Icon) - 1
}

// name returns the canonical kebab-case name of icon ("" for .None).
name :: proc(icon: Icon) -> string {
	return ICON_TABLE[icon].name
}

// svg returns the complete SVG XML source for icon ("" for .None).
svg :: proc(icon: Icon) -> string {
	return ICON_TABLE[icon].svg
}

// svg_bytes returns the static SVG bytes for icon (nil for .None).
svg_bytes :: proc(icon: Icon) -> []u8 {
	s := ICON_TABLE[icon].svg
	if len(s) == 0 {
		return nil
	}
	return transmute([]u8)s
}

// image_id returns the stable reserved sdlhost image ID for icon (0 for .None).
image_id :: proc "contextless" (icon: Icon) -> u64 {
	if icon == .None {
		return 0
	}
	return ICON_IMAGE_ID_BASE | u64(icon)
}

// is_icon_image_id reports whether id belongs to the bundled icon namespace.
is_icon_image_id :: proc "contextless" (id: u64) -> bool {
	if (id & ICON_IMAGE_ID_MASK) != ICON_IMAGE_ID_BASE {
		return false
	}
	raw := id & 0xFFFF_FFFF
	return raw > 0 && raw < u64(len(Icon))
}

// from_image_id decodes a bundled icon image ID back to its Icon enum value.
from_image_id :: proc "contextless" (id: u64) -> (Icon, bool) {
	if !is_icon_image_id(id) {
		return .None, false
	}
	return Icon(id & 0xFFFF_FFFF), true
}

// by_name looks up a bundled icon by canonical kebab-case name or common alias
// (case-insensitive).
by_name :: proc(query: string) -> (Icon, bool) {
	if len(query) == 0 {
		return .None, false
	}
	for ic in Icon {
		if ic == .None {
			continue
		}
		if strings.equal_fold(ICON_TABLE[ic].name, query) {
			return ic, true
		}
	}
	// Common aliases so apps can use either Lucide or semantic names.
	switch {
	case strings.equal_fold(query, "cut"):        return .Scissors, true
	case strings.equal_fold(query, "edit"):       return .Pencil, true
	case strings.equal_fold(query, "close"):      return .Close, true
	case strings.equal_fold(query, "stop"):       return .Stop, true
	case strings.equal_fold(query, "volume"):     return .Volume, true
	case strings.equal_fold(query, "mute"):       return .Volume_Mute, true
	case strings.equal_fold(query, "refresh-cw"): return .Refresh, true
	case strings.equal_fold(query, "delete"):     return .Trash, true
	}
	return .None, false
}

// svg_by_name returns the SVG XML source for a named icon.
svg_by_name :: proc(query: string) -> (string, bool) {
	ic, ok := by_name(query)
	if !ok {
		return "", false
	}
	return ICON_TABLE[ic].svg, true
}
