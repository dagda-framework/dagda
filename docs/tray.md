# System tray icon and close to tray

An app can place an icon in the system tray (the notification area on Windows,
the menu bar on macOS, or the system tray / StatusNotifier on Linux) through
SDL3's tray API (`SDL_CreateTray`), attach a menu built from the same
`Menu_Item`, `Menu_Check` and `Submenu` types as `App.menus`, show unread state
with a badge or alternate icon, and optionally stay running when its last window
closes.

[`examples/tray/main.odin`](../examples/tray/main.odin) shows a complete
companion app with Open, Mute, Quit, an unread badge, and close to tray.
[`examples/tray-start-hidden/main.odin`](../examples/tray-start-hidden/main.odin)
shows starting hidden in the tray, reopening from a single-instance second
launch, and toggling launch at login.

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

## Start hidden

Set `Tray_Config.start_hidden = true` (alongside `enabled = true`) to start an
app in the system tray without flashing a window:

- **`sdlhost.run`**: creates the window with `SDL_WINDOW_HIDDEN` and never
  maps or presents it until `sdlhost.show_window()` is called. A driver can
  still inspect the tray menu (`inspect`), invoke tray items, and observe
  `"windows": []` and `"window_visible": false` while hidden, just as after
  close to tray. Headless `--snap` / `--tree` captures still render the window
  frame normally.
- **No-tray fallback**: on a desktop session where SDL cannot create a native
  tray (for example GNOME without an AppIndicator extension), `sdlhost.run`
  shows the window anyway so the app is never unreachable.
  `sdlhost.tray_native_active()` remains `false` so the app can adapt its UI
  wording (for example explaining that closing the window keeps running in the
  background). Under headless video drivers (`dummy`, `offscreen`), the window
  stays hidden so automated driver tests can exercise the hidden-start flow.
- **Single-instance reopen**: when a second launch forwards to the running
  instance (`App.on_second_instance`), the handler can call
  `sdlhost.show_window()` to map and raise the window.
- **`sdlhost.run_multi`**: the tray is initialized before `Multi_App.on_start`
  runs, so `on_start` can skip `open_window()` when `tray_native_active()` is
  `true` (or under headless drivers) and open a window as a fallback otherwise.

## Launch at login

Use `sdlhost.launch_at_login` and `sdlhost.set_launch_at_login` to query and
toggle whether the OS starts the app automatically when the user signs in:

```odin
login_cfg := sdlhost.Launch_At_Login_Config{
	app_id = "dev.example.MyApp", // package.json "id", not "windows.app_id"
	name   = "My App",
}

state := sdlhost.launch_at_login(login_cfg) // .Off, .On, .Needs_Approval, .Unavailable
args := [1]string{"--hidden"}
ok := sdlhost.set_launch_at_login(login_cfg, true, args[:])
```

`launch_at_login` always reads the real OS state (never a cached bool):

- **Linux**: writes `$XDG_CONFIG_HOME/autostart/<app_id>.desktop` (default
  `~/.config/autostart/<app_id>.desktop`) with `Exec=` quoted per the
  FreeDesktop Desktop Entry Specification. When running from an AppImage,
  `$APPIMAGE` is written instead of the temporary `/tmp/.mount_*` path.
  Reading back treats `Hidden=true` or `X-GNOME-Autostart-enabled=false` as
  `.Off`. Flatpak sandboxes currently report `.Unavailable` (Background portal
  support is planned).
- **Windows**: writes a `REG_SZ` value named `<app_id>` under
  `HKCU\Software\Microsoft\Windows\CurrentVersion\Run` with the quoted
  executable path followed by `args`. Reading back also inspects
  `HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run`,
  so an app disabled in Task Manager or Windows Settings reads as `.Off`.
  Re-enabling clears any stale `StartupApproved\Run` disable.

  **Set `app_id` to your `package.json` `"id"`** (the reverse-DNS name, such
  as `dev.example.MyApp`), the same value you pass to `single_instance` and
  `updates`. It is not `windows.app_id`, the installer's GUID. The Dagda
  Windows installer removes the `Run` and `StartupApproved\Run` values named
  `"id"` on uninstall; under any other name they stay behind and Windows
  keeps trying to start the deleted app at every sign-in.
- **macOS**: uses `SMAppService.mainAppService` (macOS 13+). Unbundled dev
  builds report `.Unavailable`. If macOS requires user approval,
  `launch_at_login` returns `.Needs_Approval` so the app can direct the user
  to **System Settings → Login Items**. Because `SMAppService.mainAppService`
  passes no custom launch arguments (`args` is ignored on macOS), apps wanting
  a hidden login start on macOS should set `Tray_Config.start_hidden = true`
  whenever `launch_at_login()` is `.On`.

For automated tests without touching real login items, set `XDG_CONFIG_HOME`
on Linux. On Windows, build with `-define:DAGDA_LAUNCH_AT_LOGIN_TEST_ROOT=true`
and set `DAGDA_LAUNCH_AT_LOGIN_REG_ROOT` to an `HKCU` subkey such as
`Software\MyAppTest\run-1`; apps built without the define (and every app you
ship) ignore the variable. `odin test` builds always honour it.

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
  "start_hidden": false,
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
