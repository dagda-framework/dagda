package main

import "core:dynlib"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/driver"

// The checkout this CLI was built from (tools/dagda/../..). DAGDA_ROOT, at
// build time (-define) or at run time (environment), points elsewhere.
BUILD_ROOT :: #config(DAGDA_ROOT, #directory + "/../..")

Check :: struct {
	name:     string,
	ok:       bool,
	required: bool,
	detail:   string,
	fix:      string,
}

dagda_root :: proc() -> string {
	if v, found := os.lookup_env_alloc("DAGDA_ROOT", context.allocator); found && len(v) > 0 {
		return v
	}
	clean, _ := filepath.clean(BUILD_ROOT, context.allocator)
	return clean
}

check_compiler :: proc(root: string) -> Check {
	c := Check{name = "compiler", required = true}
	lock_path, _ := filepath.join({root, "dagda.lock"}, context.allocator)
	data, err := os.read_entire_file_from_path(lock_path, context.allocator)
	if err != nil {
		c.detail = fmt.tprintf("no dagda checkout at %s (dagda.lock not found)", root)
		c.fix = "set DAGDA_ROOT to your Dagda checkout"
		return c
	}
	v, perr := json.parse(data)
	version := ""
	if perr == nil {
		obj, _ := v.(json.Object)
		odin, _ := obj["odin"].(json.Object)
		s, _ := odin["version"].(json.String)
		version = string(s)
	}
	if len(version) == 0 {
		c.detail = fmt.tprintf("%s has no odin.version", lock_path)
		c.fix = "restore dagda.lock from git"
		return c
	}
	exe := ODIN_OS == .Windows ? "odin.exe" : "odin"
	compiler, _ := filepath.join({root, ".tools", fmt.tprintf("odin-%s", version), exe}, context.allocator)
	if !os.exists(compiler) {
		c.detail = fmt.tprintf("pinned compiler %s is not installed (%s)", version, compiler)
		c.fix = ODIN_OS == .Windows ? fmt.tprintf("cd %s; powershell -File scripts/setup-odin.ps1", root) : fmt.tprintf("cd %s && bash scripts/setup-odin.sh", root)
		return c
	}
	c.ok = true
	c.detail = fmt.tprintf("odin %s at %s", version, compiler)
	return c
}

try_load :: proc(candidates: []string) -> (string, bool) {
	for name in candidates {
		if lib, ok := dynlib.load_library(name); ok {
			_ = dynlib.unload_library(lib)
			return name, true
		}
	}
	return "", false
}

check_library :: proc(name: string, linux, darwin, windows: []string, fix_linux, fix_darwin, fix_windows: string) -> Check {
	c := Check{name = name, required = true}
	candidates := ODIN_OS == .Windows ? windows : ODIN_OS == .Darwin ? darwin : linux
	if found, ok := try_load(candidates); ok {
		c.ok = true
		c.detail = fmt.tprintf("loaded %s", found)
		return c
	}
	c.detail = fmt.tprintf("could not load any of %v", candidates)
	c.fix = ODIN_OS == .Windows ? fix_windows : ODIN_OS == .Darwin ? fix_darwin : fix_linux
	return c
}

// check_font reports the UI font an app built from this checkout starts
// with: DAGDA_FONT when set, else bundled Inter (App.ui_font's default,
// compiled in from assets/fonts/inter), else, with DAGDA_UI_FONT=system or
// without the bundled files, the platform font on live runs and the first
// of DEFAULT_FONT_PATHS headless. Only the last needs an installed font.
check_font :: proc(root: string) -> Check {
	c := Check{name = "font", required = true}
	if v, found := os.lookup_env_alloc("DAGDA_FONT", context.allocator); found && len(v) > 0 {
		if os.exists(v) {
			c.ok = true
			c.detail = fmt.tprintf("DAGDA_FONT=%s", v)
		} else {
			c.detail = fmt.tprintf("DAGDA_FONT=%s does not exist", v)
			c.fix = "point DAGDA_FONT at a .ttf file"
		}
		return c
	}
	system_default := ""
	for p in dagda.DEFAULT_FONT_PATHS {
		if os.exists(p) {
			system_default = p
			break
		}
	}
	source := dagda.Ui_Font_Source.Bundled
	if v, found := os.lookup_env_alloc("DAGDA_UI_FONT", context.allocator); found && strings.equal_fold(strings.trim_space(v), "system") {
		source = .System
	}
	bundled, _ := filepath.join({root, "assets", "fonts", "inter", "InterVariable.ttf"}, context.allocator)
	if source == .Bundled && os.exists(bundled) {
		c.ok = true
		fallback := len(system_default) > 0 ? system_default : "none installed"
		c.detail = fmt.tprintf("bundled Inter (%s); DAGDA_UI_FONT=system: platform font, headless %s", dagda.BUNDLED_UI_FONT_PATH, fallback)
		return c
	}
	label := source == .System ? "DAGDA_UI_FONT=system" : "no bundled Inter"
	if len(system_default) > 0 {
		c.ok = true
		c.detail = fmt.tprintf("%s: platform font, headless %s", label, system_default)
		return c
	}
	c.detail = fmt.tprintf("%s: no default sans-serif font found", label)
	c.fix = ODIN_OS == .Linux ? "unset DAGDA_UI_FONT, install Liberation Sans (fonts-liberation / ttf-liberation), or set DAGDA_FONT to a .ttf file" : "unset DAGDA_UI_FONT, or set DAGDA_FONT to a .ttf file"
	return c
}

SDL_LIBRARIES_LINUX  :: []string{"libSDL3.so.0", "libSDL3.so"}
SDL_LIBRARIES_DARWIN :: []string{"libSDL3.dylib", "libSDL3.0.dylib", "/opt/homebrew/lib/libSDL3.dylib", "/usr/local/lib/libSDL3.dylib"}
SDL_LIBRARIES_WINDOWS :: []string{"SDL3.dll"}

SDL_INIT_VIDEO :: u32(0x20)

// check_display initialises SDL's video subsystem the way an app would
// (honouring SDL_VIDEODRIVER), so a wrong or unavailable backend fails here
// rather than when the app starts. The library is loaded at run time, so a
// missing SDL3 is reported by the sdl3 check instead of stopping doctor.
check_display :: proc() -> Check {
	c := Check{name = "display", required = true}
	configured, has_configured := os.lookup_env_alloc("SDL_VIDEODRIVER", context.allocator)
	has_configured = has_configured && len(configured) > 0
	candidates := ODIN_OS == .Windows ? SDL_LIBRARIES_WINDOWS : ODIN_OS == .Darwin ? SDL_LIBRARIES_DARWIN : SDL_LIBRARIES_LINUX
	lib: dynlib.Library
	loaded := false
	for name in candidates {
		if l, ok := dynlib.load_library(name); ok {
			lib, loaded = l, true
			break
		}
	}
	if !loaded {
		c.detail = "not checked: SDL3 cannot be loaded (see the sdl3 check)"
		c.fix = "fix the sdl3 check first"
		return c
	}
	// Left loaded: SDL may register exit handlers.
	sdl_init, ok1 := dynlib.symbol_address(lib, "SDL_Init")
	sdl_quit, ok2 := dynlib.symbol_address(lib, "SDL_Quit")
	sdl_error, ok3 := dynlib.symbol_address(lib, "SDL_GetError")
	sdl_current, ok4 := dynlib.symbol_address(lib, "SDL_GetCurrentVideoDriver")
	sdl_count, ok5 := dynlib.symbol_address(lib, "SDL_GetNumVideoDrivers")
	sdl_driver, ok6 := dynlib.symbol_address(lib, "SDL_GetVideoDriver")
	if !(ok1 && ok2 && ok3 && ok4 && ok5 && ok6) {
		c.detail = "the loaded SDL3 lacks SDL_Init or the video driver queries"
		c.fix = "install SDL3 3.2 or later"
		return c
	}
	init := (proc "c" (flags: u32) -> b8)(sdl_init)
	quit := (proc "c" ())(sdl_quit)
	get_error := (proc "c" () -> cstring)(sdl_error)
	current := (proc "c" () -> cstring)(sdl_current)
	count := (proc "c" () -> i32)(sdl_count)
	driver_at := (proc "c" (index: i32) -> cstring)(sdl_driver)

	available := make([dynamic]string)
	for k in 0 ..< count() {
		append(&available, strings.clone_from_cstring(driver_at(k)))
	}
	drivers := strings.join(available[:], ", ")

	if init(SDL_INIT_VIDEO) {
		name := strings.clone_from_cstring(current())
		quit()
		c.ok = true
		if name == "dummy" || name == "offscreen" {
			c.detail = fmt.tprintf("video driver %q initialised (headless: windows are not shown; --driver, --snap and capture work)", name)
		} else {
			c.detail = fmt.tprintf("video driver %q initialised", name)
		}
		return c
	}
	why := strings.clone_from_cstring(get_error())
	quit()
	if has_configured {
		c.detail = fmt.tprintf("SDL_VIDEODRIVER=%s cannot initialise: %s", configured, why)
		c.fix = fmt.tprintf("unset SDL_VIDEODRIVER to use the desktop, or set it to one this SDL offers (%s); dummy or offscreen run headless", drivers)
		return c
	}
	when ODIN_OS == .Linux || ODIN_OS == .FreeBSD || ODIN_OS == .OpenBSD || ODIN_OS == .NetBSD {
		no_display := true
		for name in ([]string{"WAYLAND_DISPLAY", "DISPLAY"}) {
			if v, found := os.lookup_env_alloc(name, context.allocator); found && len(v) > 0 {
				no_display = false
			}
		}
		if no_display {
			// A headless machine with nothing configured: apps need an
			// explicit headless backend here, which is a choice, not a fault.
			c.required = false
			c.detail = fmt.tprintf("no display (WAYLAND_DISPLAY and DISPLAY unset) and no SDL_VIDEODRIVER: %s", why)
			c.fix = "set SDL_VIDEODRIVER=dummy (or offscreen) to run apps headless, or run inside a desktop session"
			return c
		}
	}
	c.detail = fmt.tprintf("no video driver could initialise: %s", why)
	c.fix = fmt.tprintf("check the desktop session (display server running, this user allowed to use it), or set SDL_VIDEODRIVER to one of: %s", drivers)
	return c
}

check_runtime_dir :: proc() -> Check {
	c := Check{name = "runtime_dir", required = true}
	dir, ok := driver.registry_dir(true)
	if ok {
		c.ok = true
		c.detail = dir
		return c
	}
	c.detail = "no private directory for app discovery (must be owned by you, mode 0700)"
	c.fix = "set DAGDA_RUNTIME_DIR to a directory only you can access (mkdir -m 700 DIR)"
	return c
}

cmd_doctor :: proc(o: ^Options) -> int {
	root := dagda_root()
	checks := [?]Check{
		check_compiler(root),
		check_library("sdl3", SDL_LIBRARIES_LINUX, SDL_LIBRARIES_DARWIN, SDL_LIBRARIES_WINDOWS,
			"install SDL3 (Arch: pacman -S sdl3; Debian/Ubuntu: apt install libsdl3-0; see docs/first-app.md#prerequisites)",
			"brew install sdl3",
			"put SDL3.dll next to the app or on PATH (docs/first-app.md#prerequisites)"),
		check_library("freetype",
			{"libfreetype.so.6", "libfreetype.so"},
			{"libfreetype.6.dylib", "libfreetype.dylib", "/opt/homebrew/lib/libfreetype.6.dylib", "/usr/local/lib/libfreetype.6.dylib"},
			{"freetype.dll"},
			"install FreeType (Arch: pacman -S freetype2; Debian/Ubuntu: apt install libfreetype6)",
			"brew install freetype",
			"put freetype.dll next to the app or on PATH (docs/first-app.md#prerequisites)"),
		check_font(root),
		check_display(),
		check_runtime_dir(),
	}
	b: strings.Builder
	strings.builder_init(&b)
	h: strings.Builder
	strings.builder_init(&h)
	strings.write_string(&b, `{"root":`)
	driver.write_json_string(&b, root)
	strings.write_string(&b, `,"checks":[`)
	all_ok := true
	for c, i in checks {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		strings.write_string(&b, `{"name":`)
		driver.write_json_string(&b, c.name)
		fmt.sbprintf(&b, `,"ok":%v,"required":%v,"detail":`, c.ok, c.required)
		driver.write_json_string(&b, c.detail)
		strings.write_string(&b, `,"fix":`)
		driver.write_json_string(&b, c.fix)
		strings.write_byte(&b, '}')
		mark := c.ok ? "ok  " : c.required ? "FAIL" : "warn"
		fmt.sbprintf(&h, "%s %-12s %s\n", mark, c.name, c.detail)
		if !c.ok && len(c.fix) > 0 {
			fmt.sbprintf(&h, "     %-12s fix: %s\n", "", c.fix)
		}
		if c.required && !c.ok {
			all_ok = false
		}
	}
	strings.write_string(&b, "]}")
	if !all_ok {
		if !o.json {
			write_stdout(strings.to_string(h))
		}
		return emit_error(o, nil, {code = "Doctor_Failed", phase = "doctor", message = "a required check failed; each failed check prints its fix"}, strings.to_string(b))
	}
	return emit_ok(o, nil, strings.to_string(b), strings.to_string(h))
}
