# File Shortcuts & Native Open/Save Dialogs

Demonstrates standard file menu shortcuts (`New`, `Open...`, `Save`, `Save As...`)
wired to `sdlhost.show_open_dialog` and `sdlhost.show_save_dialog`.

## Native Dialog Backends

`sdlhost` delegates native dialogs to SDL3's `SDL_ShowFileDialogWithProperties`:

- **Linux**: XDG Desktop Portal (`org.freedesktop.portal.FileChooser`)
- **macOS**: `NSOpenPanel` / `NSSavePanel`
- **Windows**: `IFileDialog`

Callbacks are always delivered on the host thread, with distinct `.Ok`,
`.Cancelled`, and `.Error` statuses, and clean teardown if the window closes
while a native OS dialog is still open.

## Driver Automation & Desktop Policy

SDL3 does not expose a programmatic dismissal handle for an already-open OS file
panel. To prevent an app callback from running while a modal OS panel remains
open (or double-delivering when the user later closes it), the driver enforces
an explicit desktop policy:

- **Headless backends (`dummy`, `offscreen`)**: No native OS panel is launched;
  pending dialogs are inspectable with `{"op":"dialog"}` and completed with
  `{"op":"dialog-answer", ...}`.
- **Desktop backends (X11, Wayland, Cocoa, Windows)**:
  - Calling `{"op":"dialog-answer", ...}` while a real OS panel is open returns
    `Native_Dialog_Open` and does not invoke the app callback.
  - Automated tests on desktop backends should either enable automated dialog
    mode before triggering the dialog (`{"op":"dialog-mode","automated":true}`)
    or pre-arm the next answer (`{"op":"dialog-answer","arm":true,...}`). Both
    prevent launching a native OS panel and deliver the result asynchronously on
    the host thread.
- **`--script` runs** start file dialogs in automated mode, so a script never
  opens a panel it cannot answer. `tests/portable/file-dialogs.dtest` opens,
  saves, cancels and fails dialogs with `answer dialog` and `cancel dialog`
  ([docs/scripts.md](../../docs/scripts.md#portable-tests-dtest)).

## Platform Notes & Limits

- `default_location` / `default_name` and `filters` follow each platform
  portal/panel's native behavior. `filter_index` is `-1` when the platform
  backend does not report a selected filter.
- `examples/file-shortcuts/tests/dialog_e2e_test.py` runs in CI across Linux
  (`dummy` and `offscreen`), macOS (`dummy`), and Windows (`dummy`).
- Real Linux GTK XDG Desktop Portal Open selection and Save cancellation have
  been verified on an isolated X11 desktop; interactive macOS and Windows OS
  panels are exercised in desktop sessions outside headless CI.
