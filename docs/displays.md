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

- `sdlhost.window_display(session, window_id)` returns the **observed**
  `Display_Id` for a live window in `run_multi`.
- `sdlhost.current_window_display()` returns the observed `Display_Id` of the
  currently dispatching window on the host thread (for `run` and callbacks in
  `run_multi`).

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
