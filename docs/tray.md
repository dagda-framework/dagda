# System tray icon and close to tray

An app can place an icon in the system tray (the notification area on Windows,
the menu bar on macOS, or the system tray / StatusNotifier on Linux) through
SDL3's tray API (`SDL_CreateTray`), attach a menu built from the same
`Menu_Item`, `Menu_Check` and `Submenu` types as `App.menus`, show unread state
with a badge or alternate icon, and optionally stay running when its last window
closes.

[`examples/tray/main.odin`](../examples/tray/main.odin) shows a complete
companion app with Open, Mute, Quit, an unread badge, and close to tray.

## Setup

Pass a borrowed pointer to a `sdlhost.Tray_Config` in `App.tray` (for
`sdlhost.run`) or `Multi_App.tray` (for `sdlhost.run_multi`) with
`enabled = true`:

```odin
tray_items := [4]sdlhost.Menu_Item{
	{info = {id = ID_OPEN, role = "tray.open"}, text = "&Open", enabled = true},
	{info = {id = ID_MUTE, role = "tray.mute"}, text = "&Mute", enabled = true},
	sdlhost.TRAY_SEPARATOR,
	{info = {id = ID_QUIT, role = "tray.quit"}, text = "&Quit", enabled = true},
}

state.tray = {
	enabled       = true,
	close_to_tray = true,
	icon          = {id = 1, format = .RGBA, width = 24, height = 24, bytes = state.icon_rgba[:]},
	tooltip       = "Dagda Tray — 2 unread",
	unread        = true,
	items         = tray_items[:],
}

app := sdlhost.App{
	// ...
	handle      = handle,
	menus       = state.menus[:],
	menu_checks = state.checks[:],
	tray        = &state.tray,
}
```

Leaving `App.tray == nil` (or `enabled == false`) creates no tray and adds zero
per-frame work.

### Borrowed storage

Like `App.menus` and `App.palette`, `Tray_Config` and every slice, string and
image buffer it references are borrowed until `run` / `run_multi` returns.
Mutate its fields only on the host thread (inside your builder or callbacks
such as `handle`).

## Shared menu types and one handler

The tray menu uses the exact same `Menu_Item`, `dagda.Menu_Check` and `Submenu`
types as `App.menus`:

- Choosing an enabled tray item dispatches `.Activate` through `App.handle` (in
  `run`) or `Multi_App.on_shared_action` (in `run_multi`), with
  `current_action_origin() == .Local` for native tray clicks and `.Driver` for
  driver `invoke`.
- An item with a bound entry in `Tray_Config.menu_checks` (or `App.menu_checks`
  / `Multi_App.shared_menu_checks` as a fallback) becomes a native checkbox in
  the tray menu and reports `"checked": true|false` through `inspect`.
- An item with a bound entry in `Tray_Config.submenus` (or `App.submenus` /
  `Multi_App.shared_submenus`) becomes a native submenu in the tray menu.
- `sdlhost.TRAY_SEPARATOR` (`Menu_Item{}`) inserts a native separator row.
- Items shared by `Object_Id` between `App.menus` and `App.tray` appear once in
  driver `inspect`.

## Icon and unread state

`Tray_Config.icon` takes a `sdlhost.Image_Source` (`.RGBA`, `.PNG`, or `.JPEG`).
Publish a new `Image_Source.id` whenever you replace icon bytes so the host
rebuilds the SDL surface.

When `Tray_Config.unread` is `true`:

1. If `Tray_Config.unread_icon` has non-empty bytes, the host displays that
   alternate icon directly.
2. Otherwise, the host composites an anti-aliased circular badge dot onto the
   top-right corner of `icon` (using `unread_badge_color` or a default
   notification red `{235, 64, 52, 255}`). If `icon` is also empty, it
   synthesizes a 16×16 badge indicator.

## Close to tray

Close to tray is opt-in (`Tray_Config.close_to_tray = true`). When `false` (the
default), closing the last window quits the app exactly as before.

When `close_to_tray = true`:

- **`sdlhost.run`**: `WINDOW_CLOSE_REQUESTED` (after consulting
  `App.on_close_request`, if set) hides the window instead of quitting and
  invokes `Tray_Config.on_window_visibility(user_data, false)` if set. The
  event loop stays running. Call `sdlhost.show_window()` from your tray "Open"
  handler to reopen and raise the window, `sdlhost.hide_window()` to hide it
  programmatically, `sdlhost.window_visible()` to query whether it is visible,
  and `sdlhost.quit_app()` from your "Quit" handler to exit cleanly with code 0.
  Platform quit (`SDL_EVENT_QUIT` / Cmd+Q), `request_close`, control-stdin
  `quit`, and termination signals still quit the app.
- **`sdlhost.run_multi`**: closing the last window keeps `run_multi` alive
  until `quit_app()` or `request_quit(session)` is called, so a tray command
  can call `open_window(session, ...)` to open a fresh window.

## Driver inspection and headless tests

Tray menu items are reachable through the driver socket whether a window is
open or closed to tray, and whether or not the active SDL video driver supports
a native OS tray:

- `inspect` / `inspect <role>` lists every tray menu item with its `id`,
  `role`, `kind`, `text`, `actions`, `checked`, `submenu` and `menu_parent`.
  While closed to tray (zero open windows), `inspect` returns only the tray
  menu items and `windows` returns `{"ok":true,"active_window":null,"windows":[]}`.
- `invoke <id> activate` invokes any enabled tray item through the same
  `handle` proc (`current_action_origin() == .Driver`), including when zero
  windows are open.
- `{"op":"tray"}` (or `dagda-client <sock> tray`, requiring `.Inspect` scope
  under `driver.Policy`) reports app-scope tray state:

```json
{
  "ok": true,
  "enabled": true,
  "native": false,
  "video_driver": "dummy",
  "close_to_tray": true,
  "window_visible": false,
  "tooltip": "Dagda Tray — 2 unread",
  "unread": true,
  "icon": {"present": true, "width": 24, "height": 24, "source": "badge"},
  "items": [
    {"id": 100, "role": "tray.open", "text": "Open", "enabled": true, "kind": "button", "actions": ["activate"]},
    {"id": 101, "role": "tray.mute", "text": "Mute", "enabled": true, "kind": "checkbox", "checked": false, "actions": ["activate"]},
    {"separator": true},
    {"id": 102, "role": "tray.quit", "text": "Quit", "enabled": true, "kind": "button", "actions": ["activate"]}
  ]
}
```

Under headless backends (`SDL_VIDEODRIVER=dummy` or `offscreen`) and `--snap` /
`--tree` runs, the host does not create a native OS tray (`"native": false`),
while keeping the entire driver model operational. On desktop backends where
SDL cannot create a tray (for example Linux without a tray daemon), the host
falls back the same way without failing startup.
