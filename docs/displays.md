# Displays & Multi-Display Targets (#297)

Dagda's `sdlhost` package exposes display listing, observed per-window display,
chosen-display window placement and borderless desktop fullscreen, and display
change notifications for both single-window (`sdlhost.run`) and multi-window
(`sdlhost.run_multi`) apps.

## Listing Displays & Observing a Window's Display

```odin
list := sdlhost.displays()
defer sdlhost.displays_destroy(list)
for d in list {
    // d.id (Display_Id), d.name, d.bounds (logical), d.pixel_bounds (physical),
    // d.scale (content scale), d.primary
}
```

On Windows, `d.bounds.x` and `d.bounds.y` are desktop pixels, because
displays with different scales share one pixel desktop there. The width
and height are logical points, as on macOS and Wayland.

- `sdlhost.window_display(session, window_id)` returns the **observed**
  `Display_Id` for a live window in `run_multi`.
- `sdlhost.current_window_display()` returns the observed `Display_Id` of the
  currently dispatching window on the host thread (for `run` and callbacks in
  `run_multi`).

## Display Scale

Apps work in logical points on every platform: `App.width` and
`App.height`, `current_viewport()`, element bounds, font sizes, hit
testing, and every bound the driver reports. The host renders them at the
display's scale, so text and controls are the same physical size as in
other apps on that display.

- **macOS and Wayland:** SDL window coordinates are already logical points
  and the renderer's output is denser.
- **Windows:** SDL window coordinates are physical pixels. At 150% the
  window's display scale is 1.5 and its pixel density 1, so the host
  takes a **content scale** of 1.5. It creates the window at 1.5 times
  `App.width` and `App.height`, divides pointer, wheel, pen and drop
  positions by 1.5, and multiplies the IME text area by 1.5 so the
  candidate window sits under the caret. Moving the window to a display
  with another scale updates the content scale; the logical layout stays.

A new window that would not fit on its display, frame included, is
shrunk to fit the display's usable area (the screen minus the taskbar or
Dock) and centred there (#446). Without this, 1280x820 points at 150% on a
1920x1080 display would open at 1920x1230 pixels, with the title bar above
the top of the screen. A size that fits is unchanged, and the app lays out
at the size the window really has, as after any resize. Headless drivers,
display simulation and fullscreen windows are never fitted.

Only a window at native density gets a content scale. `--snap`, headless
runs, `density = .One_X` and `DAGDA_SDL_HIGH_PIXEL_DENSITY=0` stay at 1, so
snapshots are byte-identical whatever the machine's display setting.

`window-info` on `--control-stdin` includes `content_scale=`, the
display's `usable=x,y,wxh` area and the window's `borders=top,left,bottom,right`, and the
`dagda` CLI reports each window's logical `width` and `height` beside its
`pixel_width` and `pixel_height`.

To test the Windows path anywhere, set `DAGDA_CONTENT_SCALE` (0.5 to 4):

```sh
DAGDA_CONTENT_SCALE=1.5 ./build/counter --snap build/counter-150.png --tree build/counter-150.json
```

The PNG is 540x270 instead of 360x180, and the tree's logical bounds are
the same as at 1x. `examples/counter/tests/e2e_content_scale.py` drives a
live window at several scales this way.

## Placing a Window & Desktop Fullscreen on a Chosen Display

- Set `App.display` (or call `sdlhost.open_window_on_display(session, app, display)`)
  to target a specific display when creating a window.
- Call `sdlhost.request_fullscreen_on_display(handle, true, display)` from any
  thread to place the window on `display` and enter borderless desktop
  fullscreen (never changing the user's real OS display resolution). Passing
  `fullscreen = false` leaves fullscreen; passing `display = 0` targets the
  window's current display, identical to `sdlhost.request_fullscreen`.

### Compositor Refusal

Desktop compositors — especially Wayland for non-fullscreen toplevel windows —
may ignore client placement requests or decline fullscreen transitions. Dagda
never fakes success: `window_display`, `current_window_display`, and
`App.on_fullscreen` always report the **actual observed** state.

## Display Change Notifications

- Single-window (`run`) and per-window (`run_multi`):
  `App.on_display_changed: proc(user_data: rawptr, ev: Display_Event) -> bool`
- Multi-window (`run_multi`):
  `Multi_App.on_display_changed: proc(user_data: rawptr, session: ^Window_Session, ev: Display_Event)`

`Display_Event.kind` reports `.Added`, `.Removed`, `.Moved`, `.Rescaled` (DPI /
scale or mode changes), and `.Window_Moved` (when a window moves onto another
display, including hot-unplug fallback).

## Headless & Driver Simulation

Both `run` and `run_multi` register two driver ops so multi-monitor, hot-unplug,
DPI rescale, and compositor-refusal flows can be tested deterministically
without mutating real user display settings:

- `{"op": "displays"}` (`.Read`): returns `"simulated"`, `"displays"`, and
  `"windows"` (`id`, `display`, `fullscreen`).
- `{"op": "display-sim", "action": ...}` (`.Mutate`):
  - `"add"`: adds a simulated display (`id`, `name`, `x`, `y`, `width`, `height`, `scale`, `primary`).
  - `"remove"`: hot-unplugs `id`, falling back any windows on it to the primary display (leaving fullscreen if they were fullscreen there) and emitting `.Window_Moved` + `.Removed`.
  - `"move"`: moves `id` to `(x, y)` and emits `.Moved`.
  - `"rescale"`: changes `id`'s content `scale` (updating `pixel_bounds`) and emits `.Rescaled`.
  - `"policy"`: sets `"refuse_placement"` and/or `"refuse_fullscreen"` to test compositor refusal.
  - `"reset"`: exits simulation mode back to live SDL3 displays.

See `examples/display-targets` for a complete presenter + audience reference app.
