# System Notifications, Unread Badge, and Window Attention

Dagda apps can post native desktop notifications, show an unread count or dot
on the dock/taskbar icon, and request window attention through `SDL_FlashWindow`
(#348).

Complete working example:
[`examples/notifications/main.odin`](../examples/notifications/main.odin).

## API overview

All calls run on the **host thread** (inside `App.handle`, `App.on_ready`,
`App.on_key`, `App.on_action`, `App.on_notification`, or host timers; never
from a worker thread or inside `App.view` / `App.canvas` builders). A worker
thread should update its model under its own lock and call
`sdlhost.request_rebuild` (or let a host timer run) to post on the host thread.

### Posting and withdrawing notifications

```odin
err := sdlhost.post_notification({
	id         = "build-42",
	title      = "Build finished",
	body       = "All checks passed.",
	image_path = "/abs/path/to/icon.png", // optional
})
if err != .None {
	fmt.eprintln(sdlhost.notification_error_string(err))
}

// Withdraw a previously posted notification:
_ = sdlhost.withdraw_notification("build-42")
```

- `id` is an app-defined non-empty string. Posting a new notification with an
  existing `id` replaces the active notification in place.
- `title` must be non-empty; `body` and `image_path` are optional.
- When the user (or a driver test) activates a notification, the host brings
  the window forward (`SDL_RestoreWindow` if minimized, then `SDL_RaiseWindow`)
  and invokes `App.on_notification` on the host thread:

```odin
on_notification :: proc(ud: rawptr, ev: sdlhost.Notification_Event) -> bool {
	// ev.id is borrowed for this call; copy it if you need to retain it.
	// Returning true requests a frame rebuild.
	return true
}
```

### Permission requests

```odin
err := sdlhost.request_notification_permission(on_perm, &state)
// Current known state:
perm := sdlhost.notification_permission() // .Unknown, .Granted, or .Denied
```

On macOS (`UNUserNotificationCenter`), `request_notification_permission` prompts
the user for alert/badge/sound authorization and delivers the result on the host
thread. Calling `post_notification` while permission is `.Unknown` also
triggers the authorization request automatically in a bundled `.app`. On Linux
and Windows, authorization resolves to `.Granted` without an extra prompt.

### Unread badge

```odin
_ = sdlhost.set_unread_badge({kind = .Count, count = 3}) // numeric count
_ = sdlhost.set_unread_badge({kind = .Dot})              // indicator dot
_ = sdlhost.set_unread_badge({kind = .None})             // clear (count <= 0 also clears)

current := sdlhost.unread_badge()
```

### Window attention

```odin
_ = sdlhost.request_attention(.Briefly)       // SDL_FLASH_BRIEFLY
_ = sdlhost.request_attention(.Until_Focused) // SDL_FLASH_UNTIL_FOCUSED
_ = sdlhost.request_attention(.Cancel)        // SDL_FLASH_CANCEL
```

`.Until_Focused` is automatically cleared in host state when the window receives
`SDL_EVENT_WINDOW_FOCUS_GAINED`.

## Platform backends

| Feature | macOS | Linux | Windows |
| --- | --- | --- | --- |
| Notifications | `UNUserNotificationCenter` (loaded on demand) | `org.freedesktop.Notifications` over runtime-loaded `libdbus-1.so.3` | WinRT `ToastNotificationManager` over runtime-loaded `combase.dll` |
| Unread badge | `NSApplication.sharedApplication.dockTile.badgeLabel` (`"N"` or `"•"`) | `com.canonical.Unity.LauncherEntry` `Update` signal (`count` / `count-visible` / `urgent`) where supported by the desktop dock | `ITaskbarList3::SetOverlayIcon` with a 16x16 badge icon (`1`..`99`, `99+`, or dot) |
| Window attention | `SDL_FlashWindow` (Dock bounce) | `SDL_FlashWindow` (urgency hint / compositor attention) | `SDL_FlashWindow` (taskbar flash) |

### macOS `.app` bundle requirement

Apple's `UNUserNotificationCenter` requires the running executable to be inside
a bundled `.app` directory whose `Contents/Info.plist` defines a non-empty
`CFBundleIdentifier` (for example, an app packaged with
[`scripts/dagda-package.py`](packaging.md)). Calling
`[UNUserNotificationCenter currentNotificationCenter]` from a bare binary throws
an Objective-C exception (`NSInternalInconsistencyException`) and aborts the
process.

Dagda checks `CFBundleGetMainBundle` before touching
`UserNotifications.framework`. From a bare macOS binary:

- `post_notification` and `request_notification_permission` return
  `Notification_Error.Not_Bundled` cleanly without crashing or prompting.
- `set_unread_badge` (Dock tile badge) and `request_attention` (Dock bounce)
  still work on a bare binary when running with the Cocoa video driver.
- Automated tests using `SDL_VIDEODRIVER=dummy` (or driver automated mode)
  bypass `UNUserNotificationCenter` and record notifications in the host so bare
  binaries can be tested end-to-end without bundling or prompting.

### Linux notes

- Uses runtime-loaded `libdbus-1.so.3` (no extra compile-time `-dev` packages).
- Registers the `"default"` action on `Notify` so clicking the banner emits
  `ActionInvoked`, which raises the window and fires `App.on_notification`.
- Passes `"image-path"` when `image_path` is set and `"desktop-entry"` when
  `SDL_APP_ID` or `SDL_PROP_APP_METADATA_IDENTIFIER_STRING` is set.
- Launcher badges use `com.canonical.Unity.LauncherEntry` with
  `application://<desktop-id>.desktop` (supported on Ubuntu Dock / GNOME
  Dash-to-Dock, KDE Plasma, Plank, Cinnamon, and Budgie; ignored cleanly where
  unsupported).

### Windows notes

- Uses runtime-loaded `combase.dll` WinRT activation with zero extra SDK
  compile-time libraries.
- Resolves the AppUserModelID from `SDL_PROP_APP_METADATA_IDENTIFIER_STRING` or
  a sanitized `Dagda.<Title>` fallback, registers its `DisplayName` under
  `HKCU\Software\Classes\AppUserModelId\<aumid>` so unpackaged Win32 binaries
  can display native toasts, and tags each toast with a deterministic 16-char
  hash of `id` under group `"dagda"` for in-place replacement and withdrawal via
  `ToastNotificationHistory.RemoveGroupedTagWithId`.

## Testing through the driver

Every Dagda host (`sdlhost.run` and `sdlhost.run_multi`) registers three driver
operations so tests never need a real desktop notification daemon:

| Op | Access | Request / behaviour |
| --- | --- | --- |
| `notifications` | Read | Returns `automated`, `permission`, `badge` (`kind`, `count`), `attention`, `raise_count`, and the `notifications` array (`id`, `title`, `body`, `image_path`). |
| `notification-activate` | Mutate | `{"op":"notification-activate","id":"alert-1"}` removes the matching active notification, raises the window (`raise_count += 1`), invokes `App.on_notification`, and rebuilds the frame if the handler returns `true`. Returns `Notification_Not_Found` if no active notification has that ID. |
| `notification-mode` | Mutate | `{"op":"notification-mode","automated":true,"permission":"granted"\|"denied"\|"unknown"}` forces simulated mode even on a real desktop video driver and lets tests simulate permission denial. |

On headless video drivers (`SDL_VIDEODRIVER=dummy` or `offscreen`), simulated
mode is automatic: no real OS notification is posted, no permission prompt is
shown, and the Dock/taskbar icon is not modified.

```sh
SDL_VIDEODRIVER=dummy python3 examples/notifications/tests/e2e_notifications.py
```

## Per-platform manual checklist

Run these checks manually on real desktop sessions (do **not** run them in
automated CI).

### macOS

1. **Bare binary guard:** Build and run `./build/notifications`.
   - Click **Post notification** -> status shows `macOS notifications require a bundled .app with a CFBundleIdentifier` (no crash, no permission prompt).
   - Click **Badge +1** -> Dock icon shows red `1`; click **Badge dot** -> Dock icon shows `•`; click **Clear badge** -> badge disappears.
   - Switch focus to another window and click **Flash briefly** / **Flash until focused** (or trigger via a short delay) -> Dock icon bounces once / bounces until focused.
2. **Bundled `.app`:** Package `examples/notifications` as a `.app` bundle with
   a valid `CFBundleIdentifier` in `Contents/Info.plist` (e.g. via
   `scripts/dagda-package.py macos`), then open the `.app`:
   - Click **Post notification** -> macOS prompts for notification permission; allow it -> banner appears with title `"Build finished"` and body `"Notification #1 from Dagda."`.
   - Click **Post with image** -> banner appears with the Dagda icon attachment; confirm `assets/brand/app-icon/dagda-d-256.png` was not moved or deleted.
   - Click **Withdraw latest** -> the latest notification is removed from Notification Center.
   - Minimize or cover the window, post a notification, and click the banner -> window comes forward and **Activated:** updates to the notification's `id`.

### Linux

1. Run `./build/notifications` on a desktop session with a freedesktop
   notification daemon (GNOME Shell, KDE Plasma, `dunst`, `mako`, or `swaync`).
2. Click **Post notification** -> native banner appears with title and body.
3. Click **Post with image** -> banner displays the Dagda icon.
4. Click **Withdraw latest** -> banner/history item disappears.
5. Post a notification, cover the window with another app, and click the
   notification -> window comes forward (compositor permitting) and
   **Activated:** updates to its `id`.
6. Click **Badge +1**, **Badge dot**, **Clear badge** on a dock that supports
   `com.canonical.Unity.LauncherEntry` (Ubuntu Dock / Dash-to-Dock / KDE Plasma
   with `SDL_APP_ID` matching a `.desktop` entry) -> launcher count updates and
   clears.
7. Unfocus the window and trigger **Flash briefly** / **Flash until focused** ->
   window/panel marks urgent or flashes until focused.

### Windows

1. Build and run `build\notifications.exe` on Windows 10 or Windows 11.
2. Click **Post notification** -> native Windows toast appears in the corner
   and in Action Center with title `"Build finished"` and body.
3. Click **Post with image** -> toast displays the Dagda icon via
   `appLogoOverride`.
4. Click **Withdraw latest** -> toast is removed from Action Center.
5. Minimize the window, post a notification, and click the toast -> window
   restores, comes to the foreground, and **Activated:** updates to its `id`.
6. Click **Badge +1** (repeat to verify 1-digit, 2-digit, and `99+`),
   **Badge dot**, and **Clear badge** -> taskbar button overlay icon updates and
   clears cleanly.
7. Unfocus the window and trigger **Flash briefly** / **Flash until focused** ->
   taskbar button flashes briefly / flashes until clicked.
