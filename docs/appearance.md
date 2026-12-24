# System Appearance, Platform Fonts, and Text Rendering

Dagda follows the desktop's appearance preferences and default UI font family on Linux, macOS, and Windows while keeping headless captures (`--snap`, `--tree`) and automated tests 100% deterministic.

---

## 1. System Appearance API

### Pure Core Types (`package dagda`, `dagda/appearance.odin`)

`package dagda` remains platform-neutral and `js_wasm32`-compatible:

- `dagda.Color_Scheme`: `.Unspecified`, `.Light`, `.Dark`
- `dagda.Contrast_Mode`: `.Normal`, `.High`
- `dagda.System_Appearance`:
  - `color_scheme: Color_Scheme`
  - `accent: Color` (normalized to `APPEARANCE_DEFAULT_ACCENT` when `has_accent == false`)
  - `has_accent: bool`
  - `text_scale: f32` (clamped to `[0.5, 4.0]`, default `1.0`)
  - `contrast: Contrast_Mode`
  - `reduced_motion: bool` (shared preference consumed by transitions/animations, `#161`)
  - `reduce_transparency: bool` (disables native window materials/vibrancy and forces opaque skin fallbacks, `#439`; see [window-materials.md](window-materials.md))
  - `scrollbar_style: Scrollbar_Style` (`.Always` or `.Overlay`, `#440`: follows OS scrollbar visibility preference on live desktop runs and pins to `.Always` in headless/dummy runs)
  - `locale: string`
  - `ui_font_family: string`, `ui_font_size: f32`: the desktop's interface font (#307), size in points as the desktop states it (0 when it gives none). `dagda.appearance_ui_font_px(a)` converts the size to logical pixels (96 per inch). Reported on Linux; empty on macOS and Windows for now, which keep loading their platform UI font as before.
  - `desktop_palette: Maybe(Desktop_Palette)` and `palette_source: Palette_Source` (`#308`, next section)

### Desktop Palette (`#308`)

`dagda.Desktop_Palette` is a semantic palette — `window`, `pane`, `hover`,
`border`, `text`, `dim_text`, `accent`, `selection`, `danger` — and
`dagda.Palette_Source` says where it came from: `.Omarchy`, or `.None`
(no palette; `desktop_palette` is then nil). `.Portal` is reserved for a
future portal that supplies a full palette; nothing sets it today.

On Omarchy, the host reads `<state>/omarchy/current/theme/colors.toml`,
where `<state>` is `$XDG_STATE_HOME` or `~/.local/state`. Light or dark
comes from its `mode`. The mapping follows Strata's: `window` uses
`background`, `pane` uses `dark_background`, `hover` uses
`lighter_background`, `border` uses `muted`, `selection` uses `selection`,
`accent` uses `accent`, and `danger` uses `red`; `text` is `foreground`
and `dim_text` is `dark_foreground`. Any missing value is derived from
`background` and `foreground`. A half-written or invalid file does not
parse, so the last valid palette is kept. Elsewhere on Linux there is
no desktop palette: `desktop_palette` is nil and `palette_source` is
`.None`, while light/dark and accent still come from the portal and
GSettings as before.

The host watches `<state>/omarchy/current/theme.generation`, which
changes on every theme switch, on the existing 1-second appearance poll.
A changed generation is acted on only once it has been stable for
200 ms, so the several writes of one switch fire `App.on_appearance`
once; if `colors.toml` is still invalid then, the pending generation is
retried on later polls until it parses.

Text contrast is kept at least 4.5:1: when a palette is built, a `text`
colour that falls short against `window` or `pane` is replaced by black
or white, whichever gives the higher worst-case ratio
(`dagda.desktop_palette_fix_contrast`). Menu text on the hover row is
fixed against that row in the same way.

Host-drawn menus, dialogs, colour pickers and toggles follow the palette
only when the app opts in with `App.follow_desktop_palette`. The desktop
palette is then laid under `App.palette`, so an explicit app colour
still wins; apps that do not opt in paint exactly as before. An app can
also read `system_appearance().desktop_palette` and style its own
elements from it. See [host-chrome.md](host-chrome.md).

The driver can simulate a palette and a theme switch, so apps can test
this without Omarchy installed. `{"op":"prefer"}` accepts a
`desktop_palette` object of `#rrggbbaa` colours and an optional
`palette_source` (`omarchy`, `portal`, `none`); a palette with no source
is a simulated Omarchy switch. Repeating the same palette fires no
second callback. `{"op":"appearance"}` reports `palette_source` and
`desktop_palette`. For file-based tests, `DAGDA_OMARCHY_STATE_HOME`
points the host at a temporary state root instead of the real one:
tests must use a temporary directory there or via `XDG_STATE_HOME`,
never the real desktop state. `examples/desktop-palette` demonstrates
both routes.

### Host Accessors & Change Notification (`package sdlhost`)

- `sdlhost.system_appearance() -> dagda.System_Appearance`: returns the host's current normalized appearance snapshot (safe inside `App.view`, `App.canvas`, `App.handle`, and `App.on_appearance`).
- `sdlhost.reduced_motion() -> bool`: convenience accessor returning `system_appearance().reduced_motion`.
- `sdlhost.reduce_transparency() -> bool`: convenience accessor returning `system_appearance().reduce_transparency` (`#439`).
- `sdlhost.default_font_path() -> string`: returns the primary font file path currently loaded by the host.
- `App.on_appearance: proc(user_data: rawptr, appearance: dagda.System_Appearance)`: invoked on the host thread whenever the effective `System_Appearance` changes, followed by a single frame rebuild.
- `App.follow_desktop_font: bool` (#307, default `false`): load the desktop's interface font (`ui_font_family`) as the face for all text that names no family, the host's menus and other chrome included, and switch to the new face when the desktop changes it. Left off, the host loads the face it always has (section 2) and only reports the desktop font; a change still fires `on_appearance`, so an app can react itself. Headless and `dummy`/`offscreen` runs keep the deterministic default face either way.

### Change Detection

Platform queries are factored out of `host.odin` into `appearance_linux.odin`, `appearance_darwin.odin`, and `appearance_windows.odin`:

| Preference | Linux | macOS | Windows |
| --- | --- | --- | --- |
| Light / Dark | `SDL_GetSystemTheme()` + GSettings `color-scheme` | `SDL_GetSystemTheme()` | `SDL_GetSystemTheme()` + `AppsUseLightTheme` |
| Accent colour | GSettings `accent-color` (GNOME 47+) | `NSGlobalDomain` `AppleAccentColor` | `DWM\AccentColor` |
| Text scale | GSettings `text-scaling-factor` | `NSGlobalDomain` `UICTContentSizeCategoryName` / `ApplePreferredContentSizeCategoryName` when set; default `1.0` (macOS has no global text-scaling-factor float; display scale is HiDPI) | `Accessibility\TextScaleFactor` |
| High contrast | GSettings `high-contrast` | `com.apple.universalaccess` `increaseContrast` | `SPI_GETHIGHCONTRAST` |
| Reduced motion | GSettings `enable-animations == false` | `com.apple.universalaccess` `reduceMotion` | `SPI_GETCLIENTAREAANIMATION == 0` |
| Reduce transparency | GSettings `org.gnome.desktop.a11y.interface` `reduced-transparency` (when present) | `com.apple.universalaccess` `reduceTransparency` / `NSWorkspace.accessibilityDisplayShouldReduceTransparency` | `HKCU\...\Themes\Personalize\EnableTransparency == 0` |
| Scrollbar style | GSettings `overlay-scrolling` (`false` → Always, else Overlay) | `NSGlobalDomain` `AppleShowScrollBars` (`"Always"` → Always, else Overlay) | `Control Panel\Accessibility` `DynamicScrollbars` (`0` → Always, else Overlay) |
| Interface font | Omarchy's font, else GNOME `font-name`, else fontconfig `sans-serif` (see below) | not reported | not reported |

A new desktop font (family or size) is an appearance change like any other: the poll notices it, `App.on_appearance` runs, and the frame rebuilds. When the app sets `App.follow_desktop_font`, a live host first loads the new face (glyph, shaping and paragraph caches are cleared); otherwise the loaded face does not change.

Live changes are picked up on `SDL_EVENT_SYSTEM_THEME_CHANGED`, `SDL_EVENT_WINDOW_FOCUS_GAINED`, and a bounded 1-second periodic poll on live desktop video drivers (skipped on `dummy`, `offscreen`, and headless runs).

> **Linux GSettings backend note**: Live mid-session updates for `reduced_motion` (`true → false`) and `text_scale` (`1.0 → 1.25 → 1.0`) in the same PID have been verified on X11 with the `dconf` GSettings backend. Backends that rely on a GLib main loop to dispatch file-monitor notifications (such as `GSETTINGS_BACKEND=keyfile`) may not deliver live updates without an active GLib main context.

### Deterministic Overrides & Inspection

- **Headless runs (`--snap` / `--tree`) and `dummy`/`offscreen` video drivers**: automatically pin to `dagda.appearance_default()` (`color_scheme = .Dark`, `contrast = .Normal`, `text_scale = 1.0`, `reduced_motion = false`, `has_accent = false`) and the bundled Inter (or `DEFAULT_FONT_PATHS` with `App.ui_font = .System`) so both headless snapshots and live `--socket` driver captures under `dummy`/`offscreen` stay pixel-identical across developer machines and CI runners.
- **Environment overrides** (applied in both live and headless runs):
  - `DAGDA_APPEARANCE_SCHEME=light|dark`
  - `DAGDA_APPEARANCE_ACCENT=#RRGGBB|#RRGGBBAA|none`
  - `DAGDA_APPEARANCE_TEXT_SCALE=<float in 0.5..4.0>`
  - `DAGDA_APPEARANCE_CONTRAST=normal|high`
  - `DAGDA_REDUCED_MOTION=1|0|true|false`
  - `DAGDA_REDUCE_TRANSPARENCY=1|0|true|false` (disables native window materials and forces opaque fallback, `#439`)
  - `DAGDA_SCROLLBAR_STYLE=overlay|always` (`auto`/`whenscrolling` alias `overlay`; `classic` aliases `always`)
  - `DAGDA_SCROLL_OVERSCROLL=1|0|true|false` (overrides the default macOS-only rubber-band overscroll policy)
  - `DAGDA_APPEARANCE_UI_FONT="Family 11"|none` (the reported interface font only; the loaded face is unchanged)
- **Live test control (`--control-stdin`)**:
  - `appearance scheme=light contrast=high reduced_motion=1 text_scale=1.25 accent=#ff6600`
  - `appearance accent=none`
  - `appearance reset`
- **Driver inspection & overrides (`{"op":"appearance"}`, `{"op":"prefer"}`, `{"op":"window-info"}`)**:
  - `{"op":"appearance"}` (access `.Read`) returns the live `System_Appearance` fields (including `"reduce_transparency"`, `"scrollbar_style"`, `"ui_font_family"`, and `"ui_font_size"`), window material state (`"material_requested"`, `"material_active"`, `"transparent"`), plus `"font_path"`, the loaded face as FreeType names it (`"font_family"`, `"font_style"`, e.g. `"Inter Variable"`, `"Regular"`) and `"font_source"` (`"bundled"`, `"system"`, `"env"` for `DAGDA_FONT`, or `"default_paths"`).
  - `{"op":"prefer","reduce_transparency":true|false}` toggles reduced transparency live (immediately disabling native OS window materials and falling back to opaque colours).
  - `{"op":"prefer","scrollbar_style":"overlay"|"always"}` overrides the scrollbar style for the session (`"reset"` or omitting restores the OS/env value).
  - `{"op":"window-info"}` (access `.Read`) reports window dimensions, scales, focus/fullscreen flags, `"transparent"`, `"reduce_transparency"`, `"material_requested"`, `"material_active"`, and `"material_regions"`. See [window-materials.md](window-materials.md).

---

## 2. Platform Font Defaults & Fallback Chain

On live desktop runs, `sdlhost` resolves the platform's default UI font and fallback chain before falling back to `DEFAULT_FONT_PATHS` / `DEFAULT_FALLBACK_FONT_PATHS`:

- **Linux (`appearance_linux.odin`, `appearance_font_linux.odin`)**: dynamically loads `libfontconfig.so.1` and `libgio-2.0.so.0` via `dlopen` (no new link-time dependency).
  - **The loaded face, by default**: on GNOME desktops (`XDG_CURRENT_DESKTOP` / `DESKTOP_SESSION`), `org.gnome.desktop.interface` `font-name` from GSettings, parsed from its Pango description (family, weight, slant, stretch, size) into a Fontconfig pattern; elsewhere, or when that yields nothing, `"sans-serif:style=Regular"`. This is unchanged by #307.
  - **The desktop's interface font** (#307), reported as `ui_font_family` / `ui_font_size` on every app and loaded as the face when the app sets `App.follow_desktop_font`. First source that answers:
    1. **Omarchy**: the family `omarchy font set` chose. `omarchy font current` asks fontconfig for `monospace`; Dagda reads the two files that answer it rather than running the command: the `prepend_first` rule `omarchy font set` writes to `$XDG_CONFIG_HOME/fontconfig/fonts.conf` (`~/.config` by default), else the `monospace` assignment in Omarchy's package default `/etc/fonts/conf.d/50-omarchy.conf`. That file's presence is what marks the desktop as Omarchy. Omarchy has no size of its own, so the size comes from `font-name` when it has one.
    2. **GNOME `org.gnome.desktop.interface` `font-name`** (for example `Adwaita Sans 11`), the font GTK apps use on any desktop: read through the desktop portal (`org.freedesktop.portal.Settings.ReadOne`) inside a Flatpak or Snap sandbox, else from GSettings via `libgio-2.0.so.0`. The Pango description gives the family, weight, slant and size.
    3. **fontconfig `sans-serif`**, with no size (the family is looked up once per process).

  With `follow_desktop_font`, the chosen family becomes the Fontconfig pattern for `FcFontSort` (if it is not installed, Fontconfig substitutes its configured fallback); when that yields no outline face it falls back to `"sans-serif:style=Regular"`. In all cases it selects the primary outline font and collects up to 16 deduplicated outline fallback fonts from `FcFontSort`, preserving each entry's Fontconfig `index` for `.ttc` font collections. Tests replace the sources (`linux_font_sources_override`) with a fake `font-name` and Omarchy files in a temporary directory, so they never read or change the machine's settings.
- **macOS (`appearance_darwin.odin`)**: resolves the language-aware OS UI face via Core Text (`CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, 0, nil)`) and its OS fallback cascade via `CTFontCopyDefaultCascadeListForLanguages`, matching `.ttc` collection faces by PostScript name (`FT_Get_Postscript_Name`). Fixed macOS paths are only used as a last resort.
- **Windows (`appearance_windows.odin`)**: resolves the live Windows Fonts directory via `GetWindowsDirectoryW` (supporting non-`C:` installs), queries the OS UI family via `SPI_GETNONCLIENTMETRICS` (`lfMessageFont.lfFaceName`), resolves its file path through `HKLM`/`HKCU` `...\Windows NT\CurrentVersion\Fonts`, and reads the OS fallback chain from `HKLM\...\FontLink\SystemLink` (`REG_MULTI_SZ`), matching `.ttc` collection faces by face name. Fixed filenames under `<WinDir>\Fonts` are only used as a last resort.
- **Other targets (`appearance_other.odin`)**: uses SDL's cross-platform theme query and preserves `DEFAULT_FONT_PATHS` / `DEFAULT_FALLBACK_FONT_PATHS`.

Precedence order for the interface font (the face for text that names no family, host chrome included):
1. `DAGDA_FONT` environment variable (always wins if set and valid).
2. Bundled Inter, when `App.ui_font` is `.Bundled` (the default). Inter 4.1 (`assets/fonts/inter`, SIL Open Font License 1.1) is compiled into every app and opened from memory, on live and headless runs alike, so captures stay byte-identical across machines. `Font.font_path` and the driver's `"font_path"` report it as `dagda:bundled/InterVariable.ttf`; italic comes from the bundled `InterVariable-Italic.ttf`, opened on first use.
3. Platform system UI font, when `App.ui_font` is `.System`, `DAGDA_UI_FONT=system` is set, `App.follow_desktop_font` is on, or the app was built with `-define:DAGDA_BUNDLED_FONT=false` (enabled by default on live desktop runs; disabled on headless `--snap`/`--tree` runs and `dummy`/`offscreen` video drivers unless `DAGDA_FONT_SYSTEM=1`; force-disabled anywhere with `DAGDA_FONT_SYSTEM=0`).
4. `DEFAULT_FONT_PATHS` (Liberation Sans / DejaVu Sans / Helvetica / Arial).

`DAGDA_UI_FONT=system|bundled` overrides `App.ui_font` (it also wins over `follow_desktop_font`). Whichever face is primary, the fallbacks for scripts and emoji it lacks are discovered as above (installed fonts take part on live runs, by `DAGDA_FONT_SYSTEM`), and document and user-content fonts (`App.font_families`, `Text_Style.font_family`, [font-families.md](font-families.md)) are resolved independently of it. The system text scale multiplies Inter's sizes as it does any face's.

Weights: `Label_Style.weight` and `Button_Style.weight` take `.Regular` (400), `.Medium` (500), `.Semibold` (600) or `.Bold` (700). A variable font (Inter, SF, Segoe UI Variable, Adwaita Sans) gets a face per weight with its `wght` axis set and its other axes as the regular face has them; a static family uses its `-Medium` / `-SemiBold` files (Segoe UI's `seguisb.ttf`) when the sibling patterns find them, else the nearest face it has (Medium draws Regular, Semibold draws Bold). Rich text's `bold` stays 700. Measurement, drawing and every glyph, shaping and measurement cache key on the weight.

`-define:DAGDA_BUNDLED_FONT=false` leaves Inter's bytes (about 1.8 MB) out of the executable; the app then starts from the platform font as `.System` does.

---

## 3. Assessment: Core Text (macOS) and DirectWrite (Windows) behind `Font`

Issue #170 asks us to assess whether native platform text rasterizers — **Core Text** on Apple platforms and **DirectWrite** on Windows — should sit behind Dagda's `Font` interface alongside FreeType.

### Current Architecture

Dagda's `sdlhost.Font` (`dagda/sdlhost/font.odin` + `shape.odin`) currently uses:
- **FreeType** for outline loading, per-codepoint/per-glyph alpha bitmap rasterization (`FT_LOAD_RENDER`), and metrics.
- **`vendor:kb_text_shape` (`kbts`)** (`shape.odin`, compiled directly into the host) for complex script shaping (Arabic, combining marks, RTL/BiDi runs, ligatures), initialized from the same font file and selected `.ttc` face index as FreeType.
- An **8-bit grayscale alpha cache** (`Cached_Glyph.alpha: []u8`, uploaded to `SDL_Texture` with color modulation) shared by both the SDL renderer and software `--snap` captures.

### Technical Evaluation

| Dimension | FreeType + `kb_text_shape` (Current) | Core Text (macOS) | DirectWrite (Windows) |
| --- | --- | --- | --- |
| **System font fidelity** | Good once fed the real system font (`SFNS.ttf` / `segoeui.ttf`), but lacks Apple optical-size/weight stem darkening and Windows ClearType gamma/hinting curves. | Exact native macOS rendering (SF Pro optical sizing, AAT/OpenType shaping, automatic CoreText cascade list, color emoji). | Exact native Windows rendering (ClearType / grayscale Y-direction antialiasing, OpenType shaping, `IDWriteFontFallback`, COLR/CPAL color emoji). |
| **Shaping & fallback** | OpenType shaping via `vendor:kb_text_shape` over the OS-discovered primary + fallback face list. | Built-in `CTLine` / `CTRun` shaping + OS fallback cascade. | Built-in `IDWriteTextLayout` / `IDWriteFontFallback`. |
| **Color modulation & alpha textures** | Single-channel `alpha: []u8` integrates directly with SDL texture color modulation and software capture. | Grayscale `CGBitmapContext` maps cleanly to `alpha: []u8`; subpixel LCD requires dual-source blending or pre-composited background colour. | `DWRITE_TEXTURE_ALIASED_1x1` / `IDWriteGlyphRunAnalysis` grayscale maps to `alpha: []u8`; ClearType `3x1` RGB requires dual-source blending or known background. |
| **Determinism (`--snap` / CI)** | Bit-identical across Linux/macOS/Windows when pinned to `DAGDA_FONT` / `DEFAULT_FONT_PATHS`. | Varies across macOS versions (Catalina/Ventura/Sonoma/Sequoia font smoothing changes). | Varies across Windows versions and ClearType registry settings. |
| **Integration cost in Odin** | Already implemented and tested across all 3 OSes. | Medium (~400–600 LOC): C bindings to `CoreText` + `CoreGraphics` + `CoreFoundation`, no Obj-C required. | Medium-High (~600–900 LOC): COM vtable bindings for `IDWriteFactory`, `IDWriteFontCollection`, `IDWriteGlyphRunAnalysis` (no C++ headers in Odin). |

### Recommendation

1. **Keep FreeType + `kb_text_shape` as the default deterministic backend** for Linux, headless `--snap`/`--tree` captures, and CI tests.
2. **Factor `Font` into a narrow rasterizer/shaper interface** in a follow-up PR before introducing native backends:
   - `rasterize_glyph(face_id, glyph_id, px_height, style) -> (width, height, bearing_x, bearing_y, advance_x, alpha: []u8)`
   - `shape_paragraph(text, px_height, style) -> []Shaped_Glyph`
   This keeps `Paragraph_Cache`, `Cached_Glyph` texture upload, software capture, and hit-testing/caret geometry (`shape.odin`) completely backend-agnostic.
3. **Adopt Core Text (macOS) and DirectWrite (Windows) incrementally on live desktop runs only**:
   - Start with **grayscale alpha rasterization** (matching the existing `alpha: []u8` pipeline without requiring SDL dual-source blending) + native OS font fallback discovery (`CTFontCopyDefaultCascadeListForLanguages` / `IDWriteFontFallback`).
   - Keep `DAGDA_TEXT_BACKEND=freetype` (and automatic FreeType selection on headless `--snap`) so cross-platform golden tests and deterministic captures never drift across OS updates.
   - Defer subpixel LCD / ClearType until Dagda's renderer supports per-channel RGB alpha compositing over arbitrary backgrounds.

The host's own menus, dropdowns, colour pickers and toggle buttons follow the
light or dark scheme too, unless `App.palette` themes them: see
[host-chrome.md](host-chrome.md) (#238).
