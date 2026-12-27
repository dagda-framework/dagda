# Package, sign and release a Dagda app

`scripts/dagda-package.py` turns a built Dagda app into something a person
can install on a machine with no developer tools:

| Platform | Deliverable | Also produced |
| --- | --- | --- |
| Linux x86-64 | `<exe>-<version>-x86_64.AppImage` (one file, runs without installing) | `<exe>-<version>-linux-x86_64.tar.gz`: the same files as a prefix tree with `install.sh` / `uninstall.sh`, desktop entry, MIME type and icons |
| macOS (Apple Silicon) | `<exe>-<version>-macos-arm64.dmg` holding `<Name>.app` | the `.app` itself |
| Windows x64 | `<exe>-<version>-windows-x64-setup.exe` (Inno Setup installer) | the app folder and a portable `.zip` |

Each package carries the app's SDL3, FreeType and their dependencies, an
icon, the document types the app declares, and `THIRD-PARTY.txt` with a
`licenses/` folder: the notice of every bundled library, plus the notices of
everything compiled into the executable (see [Notices](#notices)). It uses only the Python 3.9+
standard library, so the same script works for every app built on Dagda.

## 1. Describe the app: `package.json`

Keep one manifest beside your app. The counter's is
[`examples/counter/package.json`](../examples/counter/package.json):

```json
{
  "id": "dev.dagda.Counter",
  "name": "Dagda Counter",
  "executable": "counter",
  "version": "0.5.0",
  "publisher": "Dagda contributors",
  "summary": "A one-button counter built with Dagda",
  "icons": ["../../assets/brand/app-icon/dagda-d-256.png", "../../assets/brand/app-icon/dagda-d-512.png"],
  "categories": ["Utility"],
  "document_types": [
    {"name": "Dagda Counter document", "mime": "application/x-dagda-counter",
     "extensions": ["dcounter"], "uti": "dev.dagda.counter-document"},
    {"name": "Dagda shared document", "mime": "application/x-dagda-shared",
     "extensions": ["dshared"], "uti": "dev.dagda.shared-document", "open_with_only": true}
  ],
  "opens_files": false,
  "windows": {"app_id": "{D903B6A1-1139-4165-88F4-1022CAC20C44}"},
  "macos": {"minimum_system_version": "13.0", "category": "public.app-category.utilities"},
  "linux": {"fonts": ["auto"]}
}
```

| Field | Meaning |
| --- | --- |
| `id` | Reverse-DNS identifier. Becomes the macOS bundle ID, the Linux desktop file and icon name, and the SDL app ID (so docks match windows to the entry). Never change it after release. |
| `executable` | File name of the built binary, without `.exe`. |
| `version` | `MAJOR.MINOR.PATCH[-PRERELEASE]`. Override per build with `--version`, e.g. from a git tag. |
| `icons` | Square PNGs, at least one of 256 px or larger. Each size goes into the `.icns`, the `.ico` (256 px and below) and the Linux hicolor theme; no resampling is done. |
| `document_types` | File types the app opens: a `name`, a MIME type (Linux, Windows `Content Type`), `extensions`, a UTI (macOS) and optionally `open_with_only`. Registered by every installer; by default the app becomes the type's default (see [File associations](#file-associations)). |
| `document_types[].open_with_only` | Optional, default `false`. `true` offers the app under "Open with" for this type without making it the default, for a type another app usually owns. Windows registers the ProgID and `OpenWithProgids` entry but never the extension's default or `Content Type`; macOS ranks the type `Alternate` and imports its UTI instead of exporting it; Linux is unchanged (the user picks defaults there). |
| `url_schemes` | Optional custom URL schemes the app handles (e.g. `[{"scheme": "myapp", "name": "My App link"}]` or `["myapp"]`). Adds `CFBundleURLTypes` to macOS `Info.plist`, `x-scheme-handler/<scheme>` and `%u` to the Linux `.desktop` entry (and AppImage), and `Software\Classes\<scheme>` (`URL Protocol` + `"%1"`) to the Windows installer. |
| `opens_files` | `true` if the app accepts a document path as its first argument. Adds `%f` to the Linux `Exec` line (or `%u` when `url_schemes` is set) and `"%1"` to the Windows open command. Leave it `false` until your app parses that argument (`sdlhost.parse_cli_args_split`). |
| `windows.app_id` | A GUID made once (`python3 -c "import uuid; print('{%s}' % str(uuid.uuid4()).upper())"`). Windows uses it to recognise upgrades; never change it. |
| `linux.fonts` | `["auto"]` bundles Liberation Sans from the build machine; or list `.ttf` paths. The launcher points `DAGDA_FONT` at it unless the user set one. macOS and Windows use their system fonts. |
| `notices` | Optional: `[{"component": "My parser", "file": "third_party/parser/LICENSE"}]`, for code your app compiles in itself, and your app's own license if you ship it. Paths are relative to the manifest. |

### Notices

`THIRD-PARTY.txt` has two parts. **Bundled files**: each shared library,
with the license its package manager installed (dpkg, pacman or rpm on
Linux, Homebrew on macOS, vcpkg on Windows) and the font license on Linux.
**Compiled into the executable**: always Dagda's `LICENSE` (Apache-2.0),
the pinned Odin compiler's `LICENSE` (its core, base and runtime packages
are in every Odin program), every file in Dagda's `LICENSES/` folder, and
your manifest's `notices`. Packaging fails if any of these is missing.

When Dagda starts compiling in third-party code or data, its license goes in
`LICENSES/` (for an Odin vendor package, `LICENSES/<package>-<SPDX>.txt`); a
unit test fails if `dagda/` imports a vendor package that statically links a
library and has no file there.

## 2. Build, then package

Build the app as usual (see [first-app.md](first-app.md)), with
optimisations on. For apps that hold private content, either compile the
driver out of the release binary with `-define:DAGDA_DRIVER=false` or enable
`driver.Policy` (see [driver-permissions.md](driver-permissions.md)). Then
run the packager from your project, using your Dagda checkout's copy:

```sh
# Linux (needs patchelf; desktop-file-validate is used if installed)
python3 "$DAGDA/scripts/dagda-package.py" linux --manifest package.json --binary my-app --out dist

# macOS (Xcode Command Line Tools; the system /usr/bin/python3 is enough)
python3 "$DAGDA/scripts/dagda-package.py" macos --manifest package.json --binary my-app --out dist
```

```powershell
# Windows (MSVC build tools for the VC runtime, Inno Setup 6 for the installer)
python "$env:DAGDA\scripts\dagda-package.py" windows --manifest package.json --binary my-app.exe `
  --dll-dir C:\vcpkg\installed\x64-windows\bin --out dist --require-installer
```

On Linux the first run downloads the pinned `appimagetool` and AppImage
runtime into `$DAGDA/.tools/appimage` and checks their SHA-256 against
[`scripts/dagda_package/tools.py`](../scripts/dagda_package/tools.py). Pass
`--no-appimage` to build only the prefix tree and tarball.

**The output directory.** `--out` must be new, empty, or an earlier
dagda-package output (it holds a `.dagda-package-out` marker). Anything else
is refused, so a mistaken `--out .` or `--out ~` cannot delete your files.
Inside it, only the packager's own staging folders (`staging/…`) and its own
output files are ever replaced, and never through a symbolic link.

What each step does:

- **Linux.** `ldd` finds every library the app needs. Only glibc, the
  GL/EGL/Vulkan loaders (which must match the GPU driver) and
  `libstdc++`/`libgcc_s` stay with the host. Everything else is copied beside
  the app with `RUNPATH=$ORIGIN`. That includes the audio and display client
  libraries a distribution's SDL3 may hard-link: Ubuntu's links ALSA,
  PulseAudio, X11, Wayland, xkbcommon, libdecor, libdrm and libgbm (45
  libraries for the counter), while Arch's loads them at run time (7
  libraries). The prefix tree becomes the
  AppImage's `usr/`. The binary only runs on glibc as new as the build
  machine's, so build on the oldest distribution you support.
- **macOS.** `otool` walks every non-system dylib. Each is copied to
  `Contents/Frameworks`, rewritten to load through `@executable_path` /
  `@loader_path`, and build-machine rpaths are removed. Two different dylibs
  with one file name are an error, not a silent substitution. The packager
  then checks that no load command points outside the bundle or the OS,
  signs inside-out, and builds the `.dmg`.
- **Windows.** A PE import walk finds every DLL that is not part of
  Windows, in `--dll-dir` and the Visual C++ redist folder, which is shipped
  app-locally. `check-windows` repeats that proof on any folder:
  `python scripts/dagda-package.py check-windows <folder>`. The installer is
  per-user by default, adds a Start menu entry, registers the document
  types under `Software\Classes`, and has an uninstaller.

### File associations

What each installer registers for a `document_types` entry, per extension
(`<progid>` is `<id>.<ext>`):

| | Default type | `"open_with_only": true` |
| --- | --- | --- |
| Windows install | `Software\Classes\<progid>` (name, `DefaultIcon`, `shell\open\command`), `.<ext>\OpenWithProgids\<progid>`, `.<ext>` default = `<progid>`, `.<ext>` `Content Type` = MIME | The ProgID and `OpenWithProgids` entry only. If `.<ext>` still points at `<progid>` from an earlier version, its default (and `Content Type`, if still this MIME) is removed |
| Windows uninstall | The ProgID key and `OpenWithProgids` entry. `.<ext>`'s default and `Content Type` only while the default is still `<progid>` (and `Content Type` still this MIME); if another app has taken the type over, both are left | The ProgID key and `OpenWithProgids` entry |
| macOS `Info.plist` | `LSHandlerRank` `Owner`, UTI in `UTExportedTypeDeclarations` | `LSHandlerRank` `Alternate`, UTI in `UTImportedTypeDeclarations` |
| Linux | MIME type in the `.desktop` `MimeType` line and a shared-mime-info package | The same: Dagda never writes `mimeapps.list`, so the user's chosen default stands |

On Windows, the extension's default under `Software\Classes` only takes
effect when the user has not picked an app in "Open with"; Windows keeps
that choice elsewhere and no installer changes it. Both Windows installers
write the same keys. Inno Setup's own uninstall log cannot make a removal
conditional, so its script leaves the extension's default and
`Content Type` out of the log and removes them from `[Code]` with the same
check. An app first installed by an Inno installer from an older Dagda
keeps that version's log entries, which remove both values
unconditionally when it is uninstalled.

### The Dagda installer (opt-in)

`--installer dagda` builds the installer with Dagda instead of Inno Setup.
Inno stays the default for now. The result has the same file name and
installs to the same place, with the same registry entries and Start menu
entry. It needs no Inno Setup, only the toolchain you build the app with.

```powershell
python "$env:DAGDA\scripts\dagda-package.py" windows --installer dagda --manifest package.json `
  --binary my-app.exe --dll-dir C:\vcpkg\installed\x64-windows\bin --out dist
```

`setup.exe` is a small program with no SDL in it, followed by your app
compressed with xz. Opened normally, it unpacks a one-screen installer
window, written in Dagda, to a temporary folder. The window uses its own
copy of your app's SDL3 and FreeType, shows your icon, name and version,
and installs when the user clicks Install. Upgrades and reinstalls are
detected and labelled as such. The window names the publisher only when
Windows trusts the installer's signature; otherwise it says "Unverified
publisher". If the app is open during an upgrade, the window asks the user
to close it and retry.

- `--silent` (or Inno's `/VERYSILENT /SUPPRESSMSGBOXES /NORESTART`) installs
  with no window; `--dir`, `--log` and `--wait-pid` work as with Inno's
  `/DIR=`, `/LOG=` and the updater.
- `uninstall.exe` in the app folder asks before it removes anything and
  says when it is done; `--silent` skips both. It removes only the files
  the installer put there.
- `--setup-ui <exe>` packs a window you built yourself
  (`tools/installer-ui`); `--no-setup-ui` leaves it out, so `setup.exe`
  always installs silently. The window is built only on Windows.
- Exit codes: 0 installed, 1 error or closed before installing, 2 the app
  stayed open, 3 a newer version is installed, 4 the installer is damaged,
  5 bad arguments.

**Moving from Inno Setup.** Switching an app to `--installer dagda` needs
no step from its users. A Dagda `setup.exe`, run by hand or by
[dagda/update](updates.md#install), finds a per-user Inno install of the
same `windows.app_id` (its `Uninstall\<app_id>_is1` key), upgrades it in
its folder and removes the files the old version listed in
`.dagda-installed-files` but the new one does not ship. Only after the
install succeeds does it delete Inno's `unins000.exe`, `unins000.dat` and
`_is1` key, so a failed install leaves the Inno copy as it was. Apps &
features then lists the app once, with the Dagda uninstaller. An Inno
install for all users (in Program Files, under `HKLM`) cannot be changed
without administrator rights, which Dagda never asks for: the installer
says so in its window and log and installs a separate per-user copy; the
user can remove the other one from Settings > Apps.

## 3. Signing and notarization

There are three levels, and only the last one is trusted by other people's
machines:

| Level | macOS | Windows | Who runs it |
| --- | --- | --- | --- |
| Unsigned / ad hoc | Always signed ad hoc (`codesign -s -`), which Apple Silicon requires in order to run at all. Gatekeeper blocks it on a machine that downloaded it. | Unsigned. SmartScreen warns. | Default; CI |
| Test identity | A throwaway self-signed certificate ([`macos_test_identity.sh`](../tests/packaging/macos_test_identity.sh)), with hardened runtime and library validation turned off ([below](#library-validation-and-the-team-id)). Gatekeeper still blocks it. | A throwaway self-signed certificate ([`windows_test_certificate.ps1`](../tests/packaging/windows_test_certificate.ps1)), via signtool and Inno Setup's SignTool. Windows reports it untrusted. | CI only, to exercise the signing code path |
| Publisher | Developer ID Application certificate + Apple notarization + stapled ticket | The publisher's code signing certificate, with an RFC 3161 timestamp | The publisher, opt-in |

The packager never prints a credential. Every value below is read from the
environment or the keychain/certificate store, and redacted from logs and
error messages. Keep these values in the publisher's own machine, or in a
protected deployment environment, never in the repository.

**macOS, publisher signing and notarization:**

```sh
export DAGDA_MACOS_SIGN_IDENTITY="Developer ID Application: Example Ltd (TEAMID1234)"
# Once, on the publisher's Mac (stores the credentials in the keychain):
#   xcrun notarytool store-credentials dagda-notary --apple-id … --team-id …
export DAGDA_NOTARY_PROFILE=dagda-notary
python3 "$DAGDA/scripts/dagda-package.py" macos --manifest package.json --binary my-app --out dist --notarize
```

In CI, use an App Store Connect API key instead of a profile:
`DAGDA_NOTARY_KEY` (path to the `.p8`), `DAGDA_NOTARY_KEY_ID`,
`DAGDA_NOTARY_ISSUER`, and `DAGDA_MACOS_KEYCHAIN` for a keychain you
imported the certificate into. With an identity, the packager signs with
the hardened runtime and a secure timestamp. `--notarize` then submits the
`.dmg`, waits, fails unless Apple answers `Accepted`, and staples the
ticket to the `.dmg` and the `.app`. Check the result with
`spctl --assess --type execute -vv "<Name>.app"`, which must say
`accepted, source=Notarized Developer ID`.

### Library validation and the Team ID

With the hardened runtime, macOS applies *library validation*: a process
may map only code signed by Apple or with the same Team ID as its own
executable. The Team ID comes from the signing certificate, and `codesign`
takes it only from a certificate Apple issued.

- **Developer ID (publisher).** The certificate carries the publisher's
  Team ID (the `TEAMID1234` in `Developer ID Application: Example Ltd
  (TEAMID1234)`). The packager signs every bundled dylib and then the app
  with that one identity, so the executable and each dylib in
  `Contents/Frameworks` have the same Team ID and library validation lets
  them load. A publisher build therefore needs no entitlement for this, and
  the packager adds none. `codesign -dvv "<Name>.app"` and
  `codesign -dvv "<Name>.app/Contents/Frameworks/libSDL3.0.dylib"` show the
  same `TeamIdentifier=` line; check that as part of the release evidence.
- **Ad hoc (the default).** No hardened runtime, so no library validation;
  the bundled dylibs load.
- **Test identity (CI only).** The self-signed certificate has no Team ID
  (`TeamIdentifier=not set`); a self-signed certificate cannot have one,
  even with an `OU` field, because `codesign` ignores it outside Apple's
  chain. On macOS 26 library validation then refuses the app's own
  dylibs: `mapping process and mapped file (non-platform) have different
  Team IDs` (issue #378; macOS 15 still loaded them). So CI signs the test build,
  and only it, with
  [`macos-test-identity.entitlements`](../tests/packaging/macos-test-identity.entitlements),
  which holds just `com.apple.security.cs.disable-library-validation`.
  `macos_clean_host.sh` asserts the test build has it and the ad hoc build
  does not, and the packager unit tests assert the packager never adds it
  and that no other CI build passes it.

What CI cannot confirm without a real Developer ID certificate is the
loading of a Developer ID build on macOS 26 itself; the reasoning above is
the documented rule, and the `TeamIdentifier` check above is how a
publisher confirms it on their own build. Do not pass the test
entitlements file to a publisher build: turning library validation off
lets any code signed by anyone be loaded into the app.

**Windows, publisher signing:** either a certificate in the Windows
certificate store, by thumbprint:

```powershell
$env:DAGDA_WINDOWS_SIGN_SHA1 = '<thumbprint>'
$env:DAGDA_TIMESTAMP_URL = 'http://timestamp.digicert.com'   # your CA's RFC 3161 server
```

or, for keys held in a hardware token or a cloud signing service, a sign
command as a JSON array with `{file}` where the file goes. The packager runs
it for the app, every unsigned bundled DLL, the installer and the
uninstaller:

```powershell
$env:DAGDA_WINDOWS_SIGN_COMMAND = '["signtool.exe","sign","/fd","sha256","/tr","http://timestamp.acs.microsoft.com","/td","sha256","/dlib","<provider dlib>","/dmdf","<metadata.json>","{file}"]'
```

DLLs that already carry a signature, such as Microsoft's VC runtime, are
left as they are.

## 4. Versions and upgrades

- Release with a new `version` (or `--version`). macOS gets it as
  `CFBundleShortVersionString`. `CFBundleVersion` and the Windows file
  version get its numeric part, which must grow with every release.
- **Windows** upgrades in place because `windows.app_id` stays the same.
  Each version installs a `.dagda-installed-files` list. On upgrade, setup
  deletes only the files the previous version listed that the new one no
  longer ships. Files the user or another program put in the folder are
  kept, and the uninstaller keeps them too.
- **macOS** upgrades by replacing the `.app` in `/Applications`.
- **Linux**: a new AppImage replaces the old file. `install.sh` from the
  tarball runs the previous version's `uninstall.sh` first (it removes only
  the files that version recorded) and then installs. Per user by default
  (`~/.local`); `sudo PREFIX=/usr/local sh install.sh` for everyone.
- Changing `id`, `windows.app_id` or the document UTIs breaks the upgrade
  path and file associations. Treat them as permanent.
- **In-app updates.** `--update` also writes the platform's update artifact
  (on macOS, a `.app.zip` beside the `.dmg`) and an
  `update-<platform>.json` fragment; `update-manifest` signs a manifest an
  app built with `dagda:dagda/update` checks, downloads and installs. See
  [App updates](updates.md).

## 5. What CI proves

[`.github/workflows/packaging.yml`](../.github/workflows/packaging.yml)
packages the counter on each OS. A **separate job on a fresh runner** (on
the self-hosted Mac, a separate job on the same machine, isolated from its
developer libraries as described below) then installs the uploaded artifacts and drives the installed app from a
separately built `dagda-client` with
[`packaged_counter_smoke.py`](../tests/packaging/packaged_counter_smoke.py).
That smoke:

1. starts the installed app and waits for it to listen on its socket;
2. has the client inspect `counter.value` = 0 and discover
   `counter.increment`'s ID, bounds and `activate` action;
3. clicks the button's centre through SDL's event queue → 1;
4. has the client invoke `activate` → 2;
5. screenshots the window and checks the PNG has rendered content (the
   bundled FreeType and font drew the text);
6. reads the running process's loaded libraries and requires SDL3 and
   FreeType (and on Windows the VC runtime) to come from the package's own
   library directory, found from where the app's executable is actually
   mapped, and nothing from developer-tool locations;
7. sends `quit` and requires exit status 0.

| Job | Host | Also checks |
| --- | --- | --- |
| package-linux | Ubuntu runner (has system SDL3) | packager unit tests; the AppImage run through FUSE still loads the bundled SDL3/FreeType rather than the system's |
| clean-linux | stock `ubuntu:<runner release>` containers, proven free of SDL3, FreeType, ALSA, PulseAudio, X11, Wayland, xkbcommon, fonts and compilers | AppImage (no-FUSE extract-and-run mode); `install.sh` into `~/.local`; `ldd` resolves into the bundle; then, with only shared-mime-info/desktop-file-utils/gio added: desktop entry validates, `.dcounter` resolves to `application/x-dagda-counter` with the app as handler, reinstall replaces in place, uninstall leaves nothing |
| package-macos / clean-macos | the self-hosted macOS 26 runner when it is enabled for the run, otherwise macOS 15 runners; the clean one launches the app under `sandbox-exec` with reads of Homebrew, `/usr/local`, Xcode and `/Library/Developer` denied (nothing on the host is changed; safe to run on a personal Mac, where it installs into a temp folder instead of `/Applications`) | `.dmg` mounts and installs to `/Applications` (hosted runner only, refused if already present); `codesign --verify --deep --strict`; ad hoc vs. test-certificate leaf; hardened runtime, no Team ID and `disable-library-validation` on the test build only; LaunchServices registers the UTI; Gatekeeper **rejects** both (expected); nothing mapped from Homebrew, `/usr/local`, Xcode or `/Library/Developer` |
| package-windows / clean-windows | Windows Server 2025 runners; the clean one has no vcpkg packages and no SDL3/FreeType on PATH | unsigned zip in a path with spaces passes `check-windows` and runs; test-signed installer installs per user into a path with spaces; signer of exe, DLLs, installer and uninstaller is the test certificate (reported untrusted, expected), VC runtime keeps Microsoft's valid signature; `.dcounter` association and Start menu entry; `.dshared` (`open_with_only`) in Open with only, releasing a default an earlier version left; upgrade 0.5.0 → 0.5.1 keeps an unrelated `user-sentinel.dll` and removes only a file the previous version owned; uninstall removes app, ProgIDs, Open with entries and the uninstall entry, keeps the sentinel, and keeps another app's `.dcounter` and `.dshared` defaults |

**Not proven by CI, needs publisher evidence:**

- **Trusted signatures.** Gatekeeper acceptance of a notarized Developer ID
  app, and Windows/SmartScreen acceptance of a publisher-signed installer,
  need the publisher's certificates and Apple account. Run the commands in
  section 3 and keep the `spctl` and `Get-AuthenticodeSignature` output as
  release evidence.
- **Truly clean machines.** Hosted macOS and Windows runners ship Xcode and
  Visual Studio. CI hides the package managers and proves nothing is
  *loaded* from those tools, but it does not boot a fresh OS install. One
  manual run per platform on a fresh VM or machine, plus a browser download
  (to get the quarantine / Mark-of-the-Web behaviour), completes the
  picture.
- **Licenses.** The packager copies the license files it can find, marks
  any it could not (`NOT FOUND` in `THIRD-PARTY.txt`) and adds the notices
  for code compiled into the executable. A person still has to review them
  before distributing. In particular, the Linux packages bundle LGPL
  libraries from the build distribution (on Ubuntu: ALSA, PulseAudio,
  libsndfile, mpg123, LAME, FriBidi, libsystemd, AppArmor, libdecor). LGPL
  lets you ship them because they stay replaceable shared libraries, but
  it also requires you to make their source available (with the package or
  as a written offer). The source is the distribution's source packages at
  the versions `THIRD-PARTY.txt` records.

## Known limits

- Apple Silicon only on macOS; x86-64 only for the AppImage.
- The Windows counter is a console-subsystem program, so a console window
  opens beside it. A shipped GUI app should be built with
  `-subsystem:windows`, and its own `.exe` icon embedded with Odin's
  `-resource:` flag. The installer and shortcuts already use the manifest
  icon.
- Only Liberation Sans is bundled on Linux. CJK fallback fonts come from the
  system when present.
