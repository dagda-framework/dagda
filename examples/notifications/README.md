# Notifications Example (#348)

Demonstrates native desktop notifications, unread dock/taskbar badges, and
window attention requests (`SDL_FlashWindow`).

## Build and run

```sh
./scripts/odin.sh build examples/notifications -collection:dagda=. -out:build/notifications
./build/notifications
```

On macOS, `UNUserNotificationCenter` requires a bundled `.app` with a
`CFBundleIdentifier` in `Contents/Info.plist`. Running the bare binary on
macOS will display a clear `.Not_Bundled` status message when clicking **Post
notification** (Dock badge and window flash still work). See
[docs/notifications.md](../../docs/notifications.md) for packaging and
per-platform manual checklists.

## Automated acceptance test

```sh
SDL_VIDEODRIVER=dummy python3 examples/notifications/tests/e2e_notifications.py
SDL_VIDEODRIVER=offscreen python3 examples/notifications/tests/e2e_notifications.py
```
