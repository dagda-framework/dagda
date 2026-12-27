# The Windows installer

`dagda-package.py windows` builds `<exe>-<version>-windows-x64-setup.exe`
with the Dagda installer. It needs no separate installer tool,
only the toolchain you build the app with. Packaging is covered in
[packaging.md](packaging.md); this page is about what `setup.exe` does on
the user's machine.

```powershell
python "$env:DAGDA\scripts\dagda-package.py" windows --manifest package.json --binary my-app.exe `
  --dll-dir C:\vcpkg\installed\x64-windows\bin --out dist
```

`setup.exe` is a small program with no SDL in it
([`tools/dagda-setup`](../tools/dagda-setup/main.odin), built on the
engine in [`dagda/installer`](../dagda/installer/)), followed by your app
compressed with xz and a footer holding the archive's SHA-256. Opened
normally, it unpacks a one-screen installer window
([`tools/installer-ui`](../tools/installer-ui/)), written in Dagda, to a
temporary folder and runs it. The window uses its own copy of your app's
SDL3 and FreeType and shows your icon, name, version and publisher.
With `--silent`, or when the package has no window (`--no-setup-ui`), it
installs with no window.

It installs for the current user only and never asks for administrator
rights.

## What it writes

| What | Where |
| --- | --- |
| App folder | `%LOCALAPPDATA%\Programs\<name>` (`name` from `package.json`), or `--dir` on a first install. An upgrade always uses the installed folder. |
| Files in it | Your app folder as packaged, plus `uninstall.exe`, `.dagda-install.json` (the install manifest) and `.dagda-installed-files` (every file this version owns) |
| While installing | `.<name>.partial` (unpacked files) and `.<name>.backup` (files being replaced) beside the app folder; both are removed when it finishes |
| Apps & features | `HKCU\Software\Microsoft\Windows\CurrentVersion\Uninstall\<windows.app_id>`: `DisplayName`, `DisplayVersion`, `Publisher`, `InstallLocation`, `DisplayIcon`, `UninstallString`, `QuietUninstallString`, `EstimatedSize`, `NoModify`, `NoRepair` |
| Document types | `HKCU\Software\Classes`: the ProgID `<id>.<ext>` with its name, `DefaultIcon` and `shell\open\command`, `.<ext>\OpenWithProgids`, and the extension's default and `Content Type` unless the type is `open_with_only` ([File associations](packaging.md#file-associations)) |
| URL schemes | `HKCU\Software\Classes\<scheme>`: `URL:<name>`, `URL Protocol`, `DefaultIcon`, and `shell\open\command` = `"<app>.exe" "%1"` ([url-scheme.md](url-scheme.md)) |
| Notifications | `HKCU\Software\Classes\AppUserModelId\<id>`: `DisplayName` and `IconUri`, so toasts show the app's name and icon ([notifications.md](notifications.md)) |
| Start menu | `%APPDATA%\Microsoft\Windows\Start Menu\Programs\<name>.lnk`, with the app's icon and `<id>` as its AppUserModelID |

After writing file types or URL schemes it tells Explorer that
associations changed.

**Upgrades.** The installed copy is found by `windows.app_id`. Each file
the new version ships replaces the old one; a file the previous version
listed in `.dagda-installed-files` and the new one does not ship is
removed. Nothing else in the folder is touched. A newer installed version
is refused unless `--allow-downgrade` is given. If any step fails, the
replaced files are put back and the new ones removed.

**Uninstall.** `uninstall.exe` (in the app folder, and what Settings > Apps
runs) asks first, copies itself to a temporary folder so it does not
lock the app folder, and removes: the files the installed version listed,
empty subfolders, the folder itself only if it is then empty, the
registry entries above, the launch-at-login `Run` and
`StartupApproved\Run` values named `<id>` ([tray.md](tray.md)), and the
Start menu entry. Files the user or another program put in the folder are
kept. A file extension's default is removed only while it still points at
this app.

## The installer window

The window's text comes from
[`tools/installer-ui/locales`](../tools/installer-ui/locales/en.json). The
screenshots below are its demo states (`--demo-state <name>`, no payload),
which the end-to-end test drives.

| State | Light | Dark |
| --- | --- | --- |
| Ready: first install | ![Ready, light](../tools/installer-ui/screenshots/ready-light.png) | ![Ready, dark](../tools/installer-ui/screenshots/ready-dark.png) |
| Upgrade: an older version is installed | ![Upgrade, light](../tools/installer-ui/screenshots/upgrade-light.png) | ![Upgrade, dark](../tools/installer-ui/screenshots/upgrade-dark.png) |
| Reinstall: the same version is installed | ![Reinstall, light](../tools/installer-ui/screenshots/reinstall-light.png) | ![Reinstall, dark](../tools/installer-ui/screenshots/reinstall-dark.png) |
| Unverified publisher: no trusted signature | ![Unverified, light](../tools/installer-ui/screenshots/unverified-light.png) | ![Unverified, dark](../tools/installer-ui/screenshots/unverified-dark.png) |
| Installing | ![Installing, light](../tools/installer-ui/screenshots/installing-light.png) | ![Installing, dark](../tools/installer-ui/screenshots/installing-dark.png) |
| Waiting: the app is open | ![Waiting, light](../tools/installer-ui/screenshots/waiting-light.png) | ![Waiting, dark](../tools/installer-ui/screenshots/waiting-dark.png) |
| Done | ![Done, light](../tools/installer-ui/screenshots/done-light.png) | ![Done, dark](../tools/installer-ui/screenshots/done-dark.png) |
| Failed, with the log path | ![Failed, light](../tools/installer-ui/screenshots/failed-light.png) | ![Failed, dark](../tools/installer-ui/screenshots/failed-dark.png) |
| Already newer: a newer version is installed | ![Already newer, light](../tools/installer-ui/screenshots/already-newer-light.png) | ![Already newer, dark](../tools/installer-ui/screenshots/already-newer-dark.png) |
| Machine-wide: an Inno Setup install for all users exists | ![Machine-wide, light](../tools/installer-ui/screenshots/machine-wide-light.png) | ![Machine-wide, dark](../tools/installer-ui/screenshots/machine-wide-dark.png) |

If the app is open, files it holds cannot be replaced: the window waits
two seconds, then shows Waiting with Retry. Without `--log`, the window
writes its log to `%TEMP%\<name> setup.log` and shows that path when it
fails. If the window cannot be unpacked or started, `setup.exe` installs
silently instead, so a broken window never blocks an install.

## Flags

`setup.exe`:

| Flag | Effect |
| --- | --- |
| `--silent` | Install with no window. |
| `--dir <folder>` | Install folder for a first install. Ignored on upgrade. |
| `--log <file>` | Write a log. A silent install writes none without it. |
| `--allow-downgrade` | Install over a newer version. |
| `--wait-pid <pid>` | Wait for that process to exit before replacing files (up to 30 seconds when silent). |
| `--relaunch` | After a silent install, start the installed app. |
| `--relaunch-args <command line>` | The relaunched app's arguments, quoted for Windows. |
| `--cleanup-dir <folder>` | After a silent install, empty this folder (it must be the one `setup.exe` runs from) and mark it done. [dagda/update](updates.md#install) passes its download folder. |
| `/VERYSILENT`, `/SILENT` | Same as `--silent`, for scripts written for Inno Setup. |
| `/DIR=<folder>`, `/LOG=<file>` | Same as `--dir` and `--log`. |
| `/SUPPRESSMSGBOXES`, `/NORESTART`, `/CURRENTUSER` | Accepted and ignored: the installer shows no message boxes when silent, never restarts Windows and always installs per user. |

Flags take `--flag value` or `--flag=value`. Any other argument is refused
with exit code 5. `dagda/update` runs `setup.exe --silent --wait-pid <pid>
--cleanup-dir <folder> --log %TEMP%\<app>-update.log`, plus `--relaunch
--relaunch-args <arguments>` when it relaunches.

`uninstall.exe` takes `--silent` (no question and no result box) and
`--log <file>`. It returns as soon as its temporary copy has started; the
copy does the removal and reports the result in a message box unless
`--silent` was given.

## Exit codes

| Code | Meaning |
| --- | --- |
| 0 | Installed (or, from the window, installed and then closed) |
| 1 | Error, or the window was closed before installing |
| 2 | The app stayed open: a file was still locked after the retry time, or `--wait-pid` did not exit |
| 3 | A newer version is installed and `--allow-downgrade` was not given |
| 4 | The installer is damaged: missing footer, wrong SHA-256 or a corrupt archive |
| 5 | Bad arguments |

The codes are defined in
[`dagda/installer/engine.odin`](../dagda/installer/engine.odin).

## Signing

With a signing certificate or sign command
([packaging.md, section 3](packaging.md#3-signing-and-notarization)), the
packager signs the app's `.exe`, every bundled DLL that has no signature
yet, `uninstall.exe`, the installer window and its DLLs, and finally
`setup.exe` itself. DLLs that already carry a signature, such as
Microsoft's VC runtime, are left as they are.

The window names the publisher only when Windows trusts `setup.exe`'s
Authenticode signature (`WinVerifyTrust`). Unsigned, tampered and
test-signed installers show "Unverified publisher". SmartScreen warns
about an unsigned `setup.exe` when it was downloaded from the internet.

## Taking over an Inno Setup install

Dagda v0.29.0 and earlier could build the installer with Inno Setup
(support was removed in v0.30.0). A Dagda
`setup.exe`, run by hand or by [dagda/update](updates.md#install), finds
an Inno install of the same `windows.app_id` by its
`Uninstall\<app_id>_is1` key, and the user needs to do nothing:

- **Per user** (`HKCU`, the Inno default Dagda used): it upgrades that
  install in its folder and removes the files the old version listed in
  `.dagda-installed-files` but the new one does not ship. Only after the
  install succeeds does it delete Inno's `unins000.exe`, `unins000.dat`
  and `_is1` key, so a failed install leaves the Inno copy as it was. Apps
  & features then lists the app once, with the Dagda uninstaller. If an
  earlier takeover left the `_is1` key behind, the next run removes it.
- **For all users** (in Program Files, under `HKLM`): this cannot be
  changed without administrator rights, which the installer never asks
  for. It installs a separate per-user copy and says so in its window (the
  Machine-wide state above) and its log. The user can remove the other
  copy from Settings > Apps.

## What CI checks

[`packaging.yml`](../.github/workflows/packaging.yml) builds the counter's
installer on Windows, unsigned and signed with a throwaway test
certificate. On a separate runner without vcpkg it installs into a path
with spaces, runs the installed app, checks the registry entries, Start
menu entry and signatures, upgrades 0.5.0 to 0.5.1 keeping a file the
installer does not own, and uninstalls
([`windows_clean_host.ps1`](../tests/packaging/windows_clean_host.ps1)).
It also installs through the window driven by `dagda-client`
([`installer_window_e2e.py`](../tests/packaging/installer_window_e2e.py)),
takes over a per-user Inno install, laid out as those installers left it
so the runner needs no Inno Setup
([`windows_inno_takeover.ps1`](../tests/packaging/windows_inno_takeover.ps1)),
and updates an installed app through `dagda/update`
([`updates_e2e_test.py`](../examples/updates/tests/updates_e2e_test.py)).
The planning code, argument parser and archive reader have unit tests in
`dagda/installer` that run on every platform.

Not checked by CI: a publisher-signed installer on a machine that trusts
its certificate, and installing beside a machine-wide Inno install (the
plan for it has a unit test, `test_plan_installs_beside_machine_wide_inno`).
