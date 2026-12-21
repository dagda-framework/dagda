# Custom title bar (#448)

An app can opt into a custom title bar where the app draws its own top strip in
its own colours and places its own controls (workspace switcher, search field,
breadcrumbs, document title, menu bar) inside it, while Dagda supplies the
window behaviour the system title bar used to provide.

Apps that do not opt in keep `App.title_bar = .System` (the default) and are
completely unchanged.

## Opting in

Set `App.title_bar = .Custom` and mark the strip's regions in
`App.title_bar_elements` (borrowed for the run and refreshed in the host-thread
builder, like `App.button_styles` and `App.label_styles`):

```odin
app := sdlhost.App{
	// ...
	title_bar          = .Custom,
	title_bar_elements = state.title_bar_els[:],
}
```

### Element roles (`dagda.Title_Bar_Role`)

| Role | Behaviour |
| --- | --- |
| `.Drag` | Dragging moves the window; double-clicking toggles maximize/restore. Interactive elements drawn over it (buttons, editable fields, selectable labels, links, menus, dropdowns, colour pickers) stay clickable; non-interactive labels and shapes pass through to drag. |
| `.Window_Minimize` | Ordinary `.Button` wired by Dagda to minimize the window on click or driver `invoke`. |
| `.Window_Maximize` | Ordinary `.Button` wired by Dagda to toggle maximize/restore on click or driver `invoke`. On Windows 11, reported as `HTMAXBUTTON` so hovering shows the system Snap Layout flyout. |
| `.Window_Close` | Ordinary `.Button` wired by Dagda to request window close (routing through `App.on_close_request` and tray close-to-tray, identically to the system close button). |
| `.Menu_Bar` | Places the host-drawn menu bar (`App.menus` on Windows/Linux/headless) inside this element's bounds instead of drawing a full-width bar at the top of the window. |

## Window buttons

Window buttons are ordinary `.Button` elements placed and optionally styled by
the app via `App.button_styles` or `App.palette`:

- When `el.text` is empty, Dagda draws standard geometric glyphs (minimize line,
  maximize square or restore overlapping squares, close X) with flat borderless
  chrome hover/pressed states (and a red hover/pressed highlight on Close).
- When `el.text` is non-empty, Dagda draws the app's label text.
- Any field set in `App.button_styles` overrides the defaults.
- Clicking a window button, activating it from the keyboard, pressing it via
  accessibility, or calling driver `invoke <id> activate` all run through the
  same host action handler (`action_dispatch_trampoline`).

## Reading window state on rebuild

Call `sdlhost.current_window_state()` in the builder or any host-thread
callback:

```odin
ws := sdlhost.current_window_state()
```

| Field | Meaning |
| --- | --- |
| `active` | Whether the window currently has focus (dim the strip when `false`). |
| `maximized` | Whether the window is maximized (switch maximize/restore icon). |
| `minimized` | Whether the window is minimized. |
| `fullscreen` | Whether the window is in fullscreen mode. |
| `custom_title_bar` | `true` when custom title bar mode is active on this platform/driver. |
| `system_window_buttons` | `true` when the OS shows its own window buttons (macOS traffic lights when visible, or Linux X11/Wayland system title bar). Skip drawing app window buttons when `true`. |
| `title_bar_insets` | Logical-point `{left, top, right, bottom}` safe insets inside the strip (on macOS, `left` is the traffic lights width when visible; `0` in fullscreen or when hidden). |

In `.Custom` mode, Dagda automatically rebuilds the frame when `active`,
`maximized`, `minimized`, or `fullscreen` changes.

## Menu bar inside the strip

Mark a strip container element with `.Menu_Bar` in `App.title_bar_elements`.
When the drawn menu bar is visible (Windows, Linux, and headless runs), Dagda
renders the top-level menu titles inside that element's bounds instead of
painting a separate full-width bar, anchors menu dropdowns at the bottom of the
slot, and treats menu titles as clickable client areas (never drag).

On macOS with `App.menu_bar = .Platform` ([native-menus.md](native-menus.md)),
`App.menus` stays in the system menu bar and nothing is drawn in the strip.

## Platform behaviour

- **Windows:** The window is created `SDL_WINDOW_BORDERLESS`. SDL keeps
  `WS_CAPTION`, `WS_SYSMENU`, `WS_MINIMIZEBOX` and, unless `App.fixed_size`,
  `WS_THICKFRAME` and `WS_MAXIMIZEBOX`, so Aero Snap, the DWM shadow, the
  minimize/maximize animations and Windows 11 rounded corners work. SDL removes
  the caption in `WM_NCCALCSIZE`, maximizes to the monitor's work area (the
  taskbar stays visible), and sizes the window without a frame, so
  `App.width`×`App.height` is the whole window and stays that way across DPI
  changes, `SDL_SetWindowSize`, `dagda dev` reloads and leaving fullscreen.
  Dagda subclasses the `HWND` (`SetWindowSubclass`) to answer `WM_NCHITTEST`
  (`HTCAPTION`, the resize edges, and `HTMAXBUTTON` over `.Window_Maximize` for
  the Windows 11 Snap Layout flyout) and keeps the shadow with
  `DwmExtendFrameIntoClientArea`. Non-client hover and clicks on `HTMAXBUTTON`
  route to the same window-button action. Double-clicking a `.Drag` region is
  handled by Windows itself (it is caption).
- **macOS:** Enables `NSWindowStyleMaskFullSizeContentView`,
  `titlebarAppearsTransparent = YES`, and `titleVisibility = NSWindowTitleHidden`,
  and installs `SDL_SetWindowHitTest` for `.Drag` regions (macOS keeps native
  resize edges). Not yet checked on a Mac: SDL takes the mouse-down on a drag
  region to move the window, so double-clicking the strip may not zoom. Keeps the system traffic lights by default and reports their
  width in `title_bar_insets.left`; set `App.title_bar_hide_traffic_lights = true`
  to hide them instead.
- **Linux (X11 / Wayland):** Stage 1 keeps the system title bar on live Linux
  desktops (`custom_title_bar = false`, `system_window_buttons = true`). Under
  headless/dummy/offscreen drivers (`--snap`, driver tests), custom mode is
  active so layout, snapshots, and e2e tests run identically across all OSes.

## Accessibility

Window button elements expose `Button` role and default accessible names
`"Minimize"`, `"Maximize"` (or `"Restore"` while maximized), and `"Close"`
through the existing Windows UI Automation, macOS NSAccessibility, and Linux
AT-SPI2 layers, unless overridden in `App.accessibility_nodes`.

## Driver inspection and testing

- `inspect` and `tree` add `"title_bar":"drag"|"window_minimize"|"window_maximize"|"window_close"|"menu_bar"` on marked elements and omit the key on all other elements.
- The read-only `"title-bar"` driver op returns the current mode, active/window
  state, insets, and all marked regions with their logical bounds:
  ```sh
  ./build/dagda-client "$SOCK" raw '{"op":"title-bar"}'
  ```

See [examples/custom-titlebar/main.odin](../examples/custom-titlebar/main.odin)
for both a chat-style strip (workspace name + search field) and a
document-style strip (document title + menu bar inside the strip), switchable
at runtime or with `--mode chat|document`:

```sh
./scripts/odin.sh build examples/custom-titlebar -collection:dagda=. -out:build/custom-titlebar
./build/custom-titlebar --mode chat
./build/custom-titlebar --mode document
SDL_VIDEODRIVER=dummy python3 examples/custom-titlebar/tests/e2e_custom_titlebar.py
```
