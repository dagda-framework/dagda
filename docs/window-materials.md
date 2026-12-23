# Native Window Materials and Translucent Backdrops

Dagda apps can request native OS window backdrops — Windows 11 Mica, Mica Alt, and Acrylic, macOS `NSVisualEffectView` vibrancy, and Linux Wayland/X11 compositor and KDE blur — while falling back automatically to readable opaque skin colours when the user enables **Reduce Transparency**, when running on unsupported OS builds, or during deterministic headless snapshots (`--snap`, `--tree`, `dummy`, `offscreen`).

See [examples/window-materials/main.odin](../examples/window-materials/main.odin) for a complete runnable example.

---

## 1. Core Types (`package dagda`, `dagda/material.odin`)

Core material types are pure Odin and `js_wasm32`-compatible:

- `dagda.Window_Material`:
  - `.None` — opaque window (default).
  - `.Mica` — Windows 11 Mica (`DWMSBT_MAINWINDOW`), macOS `underWindowBackground`, Linux compositor blur.
  - `.Mica_Alt` — Windows 11 Mica Alt / Tabbed (`DWMSBT_TABBEDWINDOW`), macOS `windowBackground`, Linux compositor blur.
  - `.Acrylic` — Windows 11 Acrylic (`DWMSBT_TRANSIENTWINDOW`), macOS `hudWindow`, Linux compositor blur.
  - `.Sidebar` — macOS `sidebar`, Windows 11 Mica, Linux compositor blur.
  - `.Window_Background` — macOS `windowBackground`, Windows 11 Mica, Linux compositor blur.
  - `.Popover` — macOS `popover`, Windows 11 Acrylic, Linux compositor blur.
  - `.Hud` — macOS `hudWindow`, Windows 11 Acrylic, Linux compositor blur.
- `dagda.Material_Region`:
  - `id: dagda.Object_Id` — element ID whose resolved frame bounds define the region when `bounds` is empty. When the element sits inside a scroll container or canvas zoom clip, the resolved region is automatically clipped to its visible clip rect.
  - `bounds: dagda.Rect` — explicit region rectangle (canvas units for canvas apps, logical window points for flow views) when `width > 0 && height > 0`.
  - `material: dagda.Window_Material` — `.None` disables the slot in place.
  - `corner_radius: f32` — optional corner radius in canvas units (scaled automatically for both explicit-bounds and ID-resolved regions in a canvas frame; respected by both macOS layer masking and the host's rounded alpha-0 clear mask).
  - `corner_style: dagda.Corner_Style` — optional corner curve for the rounded alpha-0 mask (`.Circular` default; set `.Continuous` to match continuous-corner skins so outer corners leave zero alpha-0 slivers).
- Helpers: `dagda.window_material_name`, `dagda.window_material_is_translucent`, `dagda.window_material_effective`, `dagda.material_region_active`.

---

## 2. Host Configuration & Live Switching (`package sdlhost`)

Configure a window through `sdlhost.App` (works identically in single-window `sdlhost.run` and multi-window `sdlhost.open_window`):

```odin
app := sdlhost.App{
	title            = "My App",
	width            = 900,
	height           = 560,
	window_material  = .Mica,
	material_regions = state.regions[:], // borrowed slice, refreshed in builder
	// Optional: request SDL_WINDOW_TRANSPARENT even with window_material = .None
	transparent_window = false,
}
```

Host-thread runtime helpers:

- `sdlhost.set_window_material(material: dagda.Window_Material)` — changes the current window's requested material live. Return `true` from `App.handle` (or call `sdlhost.request_rebuild`) so translucent skin tokens repaint on the next frame. **Window creation opt-in:** windows that intend to enable or toggle materials at runtime must opt into a transparent SDL surface at creation (`window_material != .None`, `transparent_window = true`, or a non-`.None` entry in `material_regions`); calling `set_window_material` on a window created opaque records the request but keeps `window_material_active() == .None`.
- `sdlhost.set_window_material_for(session, window_id, material) -> bool` — switches a specific window's material in `run_multi`.
- `sdlhost.window_material_requested() -> dagda.Window_Material` — returns the requested window-level material.
- `sdlhost.window_material_active() -> dagda.Window_Material` — returns the active window-level OS material, or `.None` when `window_material == .None`, when headless/opaque/unsupported, or when `reduce_transparency` is enabled. (Per-region materials on an opaque window are reported in `window-info`'s `material_regions` and do not change `window_material_active()`.)
- `sdlhost.window_material_regions_active() -> bool` — reports whether per-region native materials from `App.material_regions` are currently live on the host window (`false` on Windows, headless/`--snap`, `dummy`/`offscreen`, or when `reduce_transparency` is enabled).
- `sdlhost.window_material_for_region(id: dagda.Object_Id) -> dagda.Window_Material` — returns the active material for the `App.material_regions` entry matching `id` when `window_material_regions_active()` is true, or `window_material_active()` otherwise.
- `sdlhost.window_is_transparent() -> bool` — reports whether the window is currently compositing with any live transparent backdrop or active material region (false when headless, opaque, or `reduce_transparency` is enabled).
- `sdlhost.reduce_transparency() -> bool` — convenience accessor for `system_appearance().reduce_transparency`.

When a live window material or `transparent_window` is active on a desktop video driver, the host creates the SDL3 window with `SDL_WINDOW_TRANSPARENT` and clears the window background to `alpha = 0` before painting. When `window_material == .None` and only `material_regions` are active (macOS / Linux), the window background stays opaque (`alpha = 255`) and the host clears `alpha = 0` only inside each region's contour (respecting `corner_radius` and scroll clips), preserving full compatibility with dirty-region partial repaints (`DAGDA_DAMAGE_CHECK=1`). Native backdrop tint (macOS `NSAppearance`, Windows DWM dark mode) follows the lightness of `App.palette.sheet` / `background` when set, falling back to the system colour scheme, so in-app Light/Dark theme toggles keep the native glass tint aligned.

---

## 3. Platform Backends

| Platform | Material Application | Reduce Transparency Source | Fallback Behaviour |
| --- | --- | --- | --- |
| **Windows 11** (`material_windows.odin`) | `DwmSetWindowAttribute(DWMWA_SYSTEMBACKDROP_TYPE = 38)` (`DWMSBT_MAINWINDOW`, `DWMSBT_TABBEDWINDOW`, `DWMSBT_TRANSIENTWINDOW`) + `DwmExtendFrameIntoClientArea` (`-1` margins) + `DWMWA_USE_IMMERSIVE_DARK_MODE` | `HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize\EnableTransparency == 0` | DWM backdrops are window-wide, so `material_regions` alone with `window_material = .None` stay opaque fallback. Apps that never apply a material leave `DWMSBT_AUTO` untouched. Windows 10 / pre-22H2 builds restore `{0,0,0,0}` margins and report `.None`. |
| **macOS** (`material_darwin.odin`) | `NSVisualEffectView` positioned behind SDL's content view (`NSWindowBelow`), `blendingMode = behindWindow`, synced on window resize and theme changes; supports both window-wide and per-region views. | `com.apple.universalaccess` `reduceTransparency` and `NSWorkspace.accessibilityDisplayShouldReduceTransparency` | Removes all `NSVisualEffectView` subviews and restores window opacity immediately when `reduce_transparency` turns on or on close. |
| **Linux** (`material_linux.odin`) | Transparent Wayland/X11 surface for compositor blur (Hyprland, SwayFX, Niri, Picom, KWin) + optional KDE blur protocol via `dlopen`: `org_kde_kwin_blur_manager` on an isolated Wayland queue (`libwayland-client.so.0`) and `_KDE_NET_WM_BLUR_BEHIND_REGION` on X11 (`libX11.so.6`). | GSettings `org.gnome.desktop.a11y.interface` (`reduced-transparency` / `reduce-transparency` when present) + `DAGDA_REDUCE_TRANSPARENCY` | Clears KDE blur hints/objects and paints opaque when `reduce_transparency` turns on or on `dummy`/`offscreen` drivers. |
| **Headless / `--snap` / Other** (`material_other.odin`) | Always `.None` | `false` by default (overridable via `DAGDA_REDUCE_TRANSPARENCY`) | Deterministic opaque rendering; `--snap` PNGs stay byte-identical across machines. |

> **Linux compositors without blur:** On Wayland/X11 compositors that do not implement blur, both window-wide materials and region-only windows still report active transparency (`window_material_regions_active() == true` for regions) and show what is behind the window through the translucent surface. The built-in translucent token alphas are calibrated so body and muted text remain readable (>= 4.5:1) even over unblurred backdrops.

---

## 4. Skin Tokens & Readable Opaque Fallback (`package controls`)

`controls.Tokens` includes three translucent surface fills calibrated for light and dark schemes:

- `sheet_translucent` — subtle window tint over `.Mica` / `.Window_Background`.
- `surface_translucent` — sidebar / toolbar chrome over `.Sidebar` / `.Acrylic`.
- `raised_translucent` — popover / HUD / floating card over `.Popover` / `.Hud`.

Always resolve them through the provided helpers rather than reading raw alpha fields directly:

- `controls.material_color(tokens, role, active_material, reduce_transparency)` — returns the translucent fill only when `active_material != .None`, `!reduce_transparency`, and `!tokens.high_contrast`; otherwise returns the opaque skin token (`a = 255`, WCAG AA >= 4.5:1 text contrast). The built-in translucent alphas are calibrated so both body and muted text remain >= 4.5:1 even over unblurred solid white or solid black backdrops.
- `controls.palette_for_material(tokens, active_material, reduce_transparency)` — builds a `dagda.Palette` with translucent sheet/chrome fills when live, and the exact opaque `controls.palette_of(tokens)` otherwise. `controls.set_theme` / `controls.follow_system` reads `sdlhost.window_material_active()` and `sdlhost.reduce_transparency()` when called, so call `set_theme` or `follow_system` inside your `canvas`/`build` builder (or `on_appearance`) rather than only once before `sdlhost.run` so translucent skin tokens track live material and `reduce_transparency` transitions automatically.
- `controls.material_surface_color(ui, role, region_id = 0, active_material = .None)` and `controls.material_panel(ui, id, rect, mat_role, role, radius, region_id = 0)` — host-aware helpers for building translucent sidebars and cards in a canvas builder (preserving `role_surface` and `corner_style`).
  - **Region-only opaque windows (`window_material = .None` with `App.material_regions`):** `controls.material_panel(ui, ID_SIDEBAR, ...)` passes `id` to `sdlhost.window_material_for_region(id)` automatically, so a panel registered in `App.material_regions` with `id = ID_SIDEBAR` paints its translucent token over the region hole while non-region panels on the same opaque window stay opaque (`alpha = 255`).
  - **Explicit-bounds regions (`bounds.width > 0 && bounds.height > 0`):** either assign a `Material_Region.id` and pass `region_id` to `controls.material_panel` / `controls.material_surface_color`, or check `sdlhost.window_material_regions_active()` and pass `active_material` to `controls.material_surface_color(ui, role, active_material = ...)`.

---

## 5. Inspection, Overrides & Driver Ops

- **Environment override:** `DAGDA_REDUCE_TRANSPARENCY=1|0|true|false` overrides OS detection in both live and headless runs.
- **`--control-stdin`:**
  - `appearance reduce_transparency=1` / `appearance reduce_transparency=0` / `appearance reset`
  - `window-info` appends `transparent=0|1 reduce_transparency=0|1 material_requested=<name> material_active=<name>`
- **Driver ops (available in both `run` and `run_multi`):**
  - `{"op":"window-info"}` (`.Read`) returns `driver`, `width`, `height`, `pixel_width`, `pixel_height`, `density`, `display_scale`, `content_scale`, `focused`, `fullscreen`, `transparent`, `reduce_transparency`, `material_requested`, `material_active`, and `material_regions`.
  - `{"op":"appearance"}` (`.Read`) includes `reduce_transparency`, `material_requested`, `material_active`, and `transparent`.
  - `{"op":"prefer","reduce_transparency":true|false}` (`.Mutate`) toggles reduced transparency live, immediately clearing or restoring native OS materials and rebuilding the window.
