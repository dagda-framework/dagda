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
  - `id: dagda.Object_Id` — element ID whose resolved frame bounds define the region when `bounds` is empty.
  - `bounds: dagda.Rect` — explicit region rectangle (canvas units for canvas apps, logical window points for flow views) when `width > 0 && height > 0`.
  - `material: dagda.Window_Material` — `.None` disables the slot in place.
  - `corner_radius: f32` — optional corner radius in logical points (used for macOS layer masking).
- Helpers: `dagda.window_material_name`, `dagda.window_material_parse`, `dagda.window_material_is_translucent`, `dagda.window_material_effective`, `dagda.material_region_active`.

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

- `sdlhost.set_window_material(material: dagda.Window_Material)` — changes the current window's requested material live. Return `true` from `App.handle` (or call `sdlhost.request_rebuild`) so translucent skin tokens repaint on the next frame.
- `sdlhost.set_window_material_for(session, window_id, material) -> bool` — switches a specific window's material in `run_multi`.
- `sdlhost.window_material_requested() -> dagda.Window_Material` — returns the requested material.
- `sdlhost.window_material_active() -> dagda.Window_Material` — returns the active OS material, or `.None` when headless, opaque, unsupported, or when `reduce_transparency` is enabled.
- `sdlhost.window_is_transparent() -> bool` — reports whether the window is currently rendering with a transparent backdrop.
- `sdlhost.reduce_transparency() -> bool` — convenience accessor for `system_appearance().reduce_transparency`.

When a live material or `transparent_window` is active on a desktop video driver, the host creates the SDL3 window with `SDL_WINDOW_TRANSPARENT`, clears transparent backgrounds and active `material_regions` with `alpha = 0` before elements paint, and preserves full compatibility with dirty-region partial repaints (`DAGDA_DAMAGE_CHECK=1`).

---

## 3. Platform Backends

| Platform | Material Application | Reduce Transparency Source | Fallback Behaviour |
| --- | --- | --- | --- |
| **Windows 11** (`material_windows.odin`) | `DwmSetWindowAttribute(DWMWA_SYSTEMBACKDROP_TYPE = 38)` (`DWMSBT_MAINWINDOW`, `DWMSBT_TABBEDWINDOW`, `DWMSBT_TRANSIENTWINDOW`) + `DwmExtendFrameIntoClientArea` (`-1` margins) + `DWMWA_USE_IMMERSIVE_DARK_MODE` | `HKCU\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize\EnableTransparency == 0` | Windows 10 / builds before 22H2 (22621) where DWM refuses attribute 38 restore `{0,0,0,0}` margins and report `.None` (opaque). |
| **macOS** (`material_darwin.odin`) | `NSVisualEffectView` positioned behind SDL's content view (`NSWindowBelow`), `blendingMode = behindWindow`, synced on window resize and theme changes; supports both window-wide and per-region views. | `com.apple.universalaccess` `reduceTransparency` and `NSWorkspace.accessibilityDisplayShouldReduceTransparency` | Removes all `NSVisualEffectView` subviews and restores window opacity immediately when `reduce_transparency` turns on or on close. |
| **Linux** (`material_linux.odin`) | Transparent Wayland/X11 surface for compositor blur (Hyprland, SwayFX, Niri, Picom, KWin) + optional KDE blur protocol via `dlopen`: `org_kde_kwin_blur_manager` on an isolated Wayland queue (`libwayland-client.so.0`) and `_KDE_NET_WM_BLUR_BEHIND_REGION` on X11 (`libX11.so.6`). | GSettings `org.gnome.desktop.a11y.interface` (`reduced-transparency` / `reduce-transparency` when present) + `DAGDA_REDUCE_TRANSPARENCY` | Clears KDE blur hints/objects and paints opaque when `reduce_transparency` turns on or on `dummy`/`offscreen` drivers. |
| **Headless / `--snap` / Other** (`material_other.odin`) | Always `.None` | `false` by default (overridable via `DAGDA_REDUCE_TRANSPARENCY`) | Deterministic opaque rendering; `--snap` PNGs stay byte-identical across machines. |

---

## 4. Skin Tokens & Readable Opaque Fallback (`package controls`)

`controls.Tokens` includes three translucent surface fills calibrated for light and dark schemes:

- `sheet_translucent` — subtle window tint over `.Mica` / `.Window_Background`.
- `surface_translucent` — sidebar / toolbar chrome over `.Sidebar` / `.Acrylic`.
- `raised_translucent` — popover / HUD / floating card over `.Popover` / `.Hud`.

Always resolve them through the provided helpers rather than reading raw alpha fields directly:

- `controls.material_color(tokens, role, active_material, reduce_transparency)` — returns the translucent fill only when `active_material != .None`, `!reduce_transparency`, and `!tokens.high_contrast`; otherwise returns the opaque skin token (`a = 255`, WCAG AA >= 4.5:1 text contrast).
- `controls.palette_for_material(tokens, active_material, reduce_transparency)` — builds a `dagda.Palette` with translucent sheet/chrome fills when live, and the exact opaque `controls.palette_of(tokens)` otherwise. `controls.set_theme` / `controls.follow_system` applies this automatically.
- `controls.material_surface_color(ui, role)` and `controls.material_panel(ui, id, rect, mat_role)` — host-aware helpers for building translucent sidebars and cards in a canvas builder.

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
