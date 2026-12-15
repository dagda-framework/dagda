# App updates

An app built with Dagda can check for a new version, download it, verify
it, and install it, through `dagda:dagda/update` (#353). The app draws its
own "update available" and "restart to update" UI. Dagda keeps the state
and runs the actions.

[`examples/updates`](../examples/updates/main.odin) is a complete app: a
version label, a status line and three buttons (Check, Download, Restart
to update). Its [end-to-end test](../examples/updates/tests/updates_e2e_test.py)
does a full update on macOS and Linux against a local server.

## Who does what

| Dagda does | The app or its publisher does |
| --- | --- |
| Fetches the manifest and its signature, verifies the Ed25519 signature with the public key compiled into the app, and refuses anything that does not verify | Makes a signing key once (`update-keygen`), keeps the secret key off the repository, and compiles the public key into the app |
| Compares versions (Semantic Versioning precedence) and offers only a newer one | Gives each release a higher `version` |
| Downloads this platform's artifact, checks its size and SHA-256 against the signed manifest, and keeps it in a private temporary folder | Hosts `update.json`, `update.json.sig` and the artifacts over HTTPS (any static file host or CDN) |
| Installs: swaps the `.app` bundle (macOS), replaces the AppImage (Linux), or runs the installer after the app exits (Windows) | Builds and packages each release with `dagda-package.py … --update`, and signs the manifest with `update-manifest` |
| Starts the new version once the old one has exited (install-and-relaunch) | Decides when to check (at start, from a menu, on a timer), shows the state, and saves documents before "Restart to update" |
| Reports every state change through a host-thread callback and the driver | Shows notes, progress and errors in its own UI |

Dagda never checks on its own, never downloads without the app asking, and
never installs or restarts without the app calling `install`.

## In the app

```odin
import "dagda:dagda/update"

APP_VERSION :: #config(MY_APP_VERSION, "1.0.0")    // the same value as the packager's --version
PUBLIC_KEY  :: #config(DAGDA_UPDATE_PUBLIC_KEY, "") // 64 hex digits from update-keygen

My_App :: struct {
	updater: update.Updater,
	// ...
}

update.init(&a.updater, {
	manifest_url    = "https://example.com/my-app/update.json",
	public_key      = PUBLIC_KEY,
	app_id          = "com.example.MyApp", // package.json "id"
	current_version = APP_VERSION,
	on_change       = my_update_changed,   // host thread, after each change
	user_data       = a,
})
defer update.destroy(&a.updater)

app := sdlhost.App{
	// ...
	updater = &a.updater,
}
```

`App.updater` connects it to the window: the updater's worker thread wakes
the window when its state changes, `on_change` runs on the host thread, the
frame rebuilds, and an install-and-relaunch closes the window when it is
done. An app with no updater pays one nil check per rebuild wake and paints
exactly as before.

In the view builder, read `update.status(&a.updater)` and show what it
says. From `handle` (one handler for clicks and driver invokes), call the
actions:

| Action | When it is allowed | What it does |
| --- | --- | --- |
| `update.check(u)` | not busy | Fetches and verifies the manifest. Ends in `Up_To_Date`, `Available` or `Failed`. |
| `update.download(u)` | `Available`, or `Failed` after a download | Fetches the artifact (`Downloading`, with `downloaded`/`total`), then checks it (`Verifying`). Ends in `Ready` or `Failed`. |
| `update.install(u, relaunch = true)` | `Ready` | Checks the download again and installs it (`Installing`). With relaunch: `Relaunching`, and the window closes. Without: `Installed`, used at the next start. An install error keeps `Ready` with the error, so the app can retry. |
| `update.cancel(u)` | any time | Stops a download: `Failed` with `Cancelled`. |

Every action returns false when it is not allowed, and does nothing.

`Status` has `state`, `error`, `detail` (a sentence for the user),
`current_version`, `version` and `notes` (the offer), `downloaded`,
`total` and `revision`. Its strings stay valid until the next `status` or
`pump` call.

| `Error` | Meaning |
| --- | --- |
| `Not_Configured` | A `Config` field is missing or invalid (`detail` says which). Set at `init`; nothing else works. |
| `Network` | The download tool failed: offline, DNS, TLS, HTTP 4xx/5xx. `detail` has the tool's message. |
| `Too_Large` | More bytes arrived than allowed (manifest: `max_manifest_bytes`; artifact: its signed size). |
| `Bad_Signature` | The manifest's signature does not verify with a trusted key (or the saved key-rotation state is corrupted). Nothing in the manifest was read. |
| `Bad_Manifest`, `Wrong_App`, `No_Artifact`, `Bad_Url` | The manifest verified, but is malformed (including missing `"expires"` when `allow_no_expiry` is false, invalid `"expires"`/`"next_key"`, or `"next_key"` equal to the signing key), is for another app id, has nothing for this platform, or names a URL the policy refuses. |
| `Manifest_Expired` | The manifest's signed `"expires"` timestamp has passed beyond `Config.clock_tolerance` (default 24 hours). |
| `Size_Mismatch`, `Checksum_Mismatch` | The download differs from the signed manifest. It is deleted. |
| `Not_Installable` | This copy cannot update itself (see [Install](#install)); `detail` says what to do. |
| `Install_Failed` | The new version could not be put in place; the old one is unchanged. |
| `Cancelled` | `cancel` stopped the download. |

Apps without `sdlhost` (or with their own loop) call `update.set_waker` to
be woken from the worker thread and `update.pump` on their own thread.

### Threads

`init`, `destroy`, the actions, `status` and `pump` are for the host
thread. `cancel`, `busy` and `set_waker` work from any thread. One worker
thread runs at a time; it never touches SDL, the view, or the app's
borrowed arrays.

## The manifest

`update.json` (format 1), served next to its signature `update.json.sig`:

```json
{
  "format": 1,
  "id": "com.example.MyApp",
  "version": "1.1.0",
  "notes": "Faster start-up.",
  "expires": "2027-01-15T00:00:00Z",
  "next_key": "<64 hex digits, optional — present only during key rotation>",
  "artifacts": [
    {"platform": "linux-x86_64", "kind": "appimage", "url": "my-app-1.1.0-x86_64.AppImage", "size": 41234567, "sha256": "…"},
    {"platform": "macos-arm64", "kind": "app-zip", "url": "my-app-1.1.0-macos-arm64.app.zip", "size": 9876543, "sha256": "…"},
    {"platform": "windows-x64", "kind": "installer", "url": "my-app-1.1.0-windows-x64-setup.exe", "size": 7654321, "sha256": "…"}
  ]
}
```

- `update.json.sig` is the base64 encoding of the 64-byte Ed25519
  signature over `update.json`'s exact bytes. The signature is checked
  before the JSON is parsed.
- `id` must equal `Config.app_id`, so a manifest signed for one app is
  refused by another app that happens to share a key.
- `expires` is an RFC 3339 timestamp inside the signed payload (never in an
  HTTP header or sidecar file). Tampering with `expires` invalidates the
  signature.
- `next_key` is optional; when present, it is a 64-hex-digit Ed25519 public
  key inside the signed payload announcing an upcoming signing-key rotation.
- `url` is relative to `update.json` or an absolute `https://` URL.
- `notes` is at most 4096 bytes.
- Each artifact's `size` and `sha256` are covered by the signature, so the
  artifact needs no signature of its own.

## Expiry and clock tolerance

Without an expiry date, an attacker who controls a mirror or network path
can replay an old signed manifest indefinitely so installed copies never
learn about a newer release (#372).

- **Signed expiry:** `dagda-package.py update-manifest` writes `"expires"`
  30 days from signing time by default (`--max-age 30d`). Set a different
  lifetime with `--max-age <duration>` (e.g. `14d`, `72h`) or a fixed UTC
  timestamp with `--expires <RFC3339>`.
- **Default policy (fail safe):** `Updater` refuses manifests that omit
  `"expires"` (`Error.Bad_Manifest`), because accepting unexpiring manifests
  by default would let an attacker replay any pre-v0.18.0 manifest forever.
  Legacy manifests without `"expires"` remain parseable by `parse_manifest`
  and verifiable with `update-verify --allow-no-expiry`; an app that must
  keep reading legacy manifests during a migration window can opt in with
  `Config.allow_no_expiry = true` (which still enforces `"expires"` whenever
  the field is present).
- **Clock tolerance (24 hours):** A manifest is refused with
  `Error.Manifest_Expired` when the local clock is more than
  `Config.clock_tolerance` past `"expires"` (default `DEFAULT_CLOCK_TOLERANCE`
  = 24 hours; override in `Config.clock_tolerance` or `--clock-tolerance`).
  24 hours covers common desktop clock skew — dual-boot Windows/Linux
  local-vs-UTC BIOS clock mismatches (up to ±14 hours across timezones) and
  laptops waking from hibernation before NTP catches up — while keeping the
  replay window small relative to a normal 14–30 day manifest lifetime.

## Signing-key rotation

A publisher can rotate the update signing key from `K1` (compiled into the
app) to a new key `K2` without shipping a new app binary first (#372):

1. **Generate `K2`:** `dagda-package.py update-keygen --out ~/.config/my-app-release-v2`
   (protect `K2` with the same mode `600` / offline discipline as `K1`).
2. **Announce `K2` (transition window):** Publish manifests signed with `K1`
   and `--next-key <K2>` (even re-signing the current version's manifest works,
   because key rotation is accepted on any valid, unexpired manifest with
   `version >= current_version`). When an app verifies such a manifest, it
   persists `{base_key: K1, active_key: K1, next_key: K2}` atomically
   (mode `0600`) to `update-keys.json` in its app data directory:
   - macOS: `~/Library/Application Support/<app_id>/update/update-keys.json`
   - Linux: `$XDG_DATA_HOME/<app_id>/update/update-keys.json` (else `~/.local/share/<app_id>/update/update-keys.json`)
   - Windows: `%LOCALAPPDATA%\<app_id>\update\update-keys.json`
   - Override with `Config.state_dir` (tests must point `state_dir` at a
     temporary directory).
3. **During the transition:** Apps trust **both** `K1` and `K2`. Replaying an
   earlier unexpired `K1`-signed manifest without `next_key` never clears the
   persisted `K2`.
4. **Cut over to `K2`:** Once active installs have had time to check in during
   the transition window, stop passing `--next-key` and sign manifests with
   `K2`. The first time an app verifies a valid, unexpired manifest for
   `version >= current_version` signed by `K2`, it promotes `active_key = K2`,
   persists `{base_key: K1, active_key: K2}`, and **refuses `K1` from then on**
   (`Error.Bad_Signature`) — including across restarts of older binaries whose
   compiled-in key is still `K1`.
5. **Ship `K2` in the next build:** Build subsequent releases with
   `-define:DAGDA_UPDATE_PUBLIC_KEY=<K2>` so fresh installs start directly on
   `K2`. (If a binary compiled with `K2` starts on a machine whose persisted
   `active_key` is already `K2`, it keeps any staged `next_key` for a further
   rotation `K2 -> K3`.)

### Threat model

- **Network, mirror and CDN replay:** Bounded by `"expires"` + 24 h clock
  tolerance. Legacy manifests without `"expires"` are refused by default.
  Older versions (`version < current_version`) are never offered and never
  modify key state.
- **Tampered `expires` or `next_key`:** Both fields are inside `update.json`,
  whose exact bytes are verified under Ed25519 before JSON parsing. Any edit
  fails with `Bad_Signature` before the manifest is read.
- **Cross-app key reuse:** `id == Config.app_id` is checked before accepting
  an offer or applying key rotation (`Wrong_App`).
- **Compromise of a retired key (`K1` after cutover):** Once an install has
  verified a manifest signed by `K2`, `K1` is dropped from its trusted set
  and permanently refused. A subsequent leak of `K1` cannot forge updates for
  transitioned installs. Installs that were offline for the entire transition
  never learned `K2`; they refuse `K2`-signed manifests and require a manual
  download of a build compiled with `K2`.
- **Compromise of the current active key (`K1` before cutover, or staged `K2`):**
  Single-key Ed25519 trust cannot prevent an attacker holding a currently
  trusted secret key from signing valid manifests — including announcing an
  attacker-controlled `next_key` and cutting over to it. If a current key
  leaks:
  1. Immediately stop serving compromised manifests and, if you still control
     the update host and the attacker has not cut users over, rotate to a new
     key `K_new` and cut over quickly.
  2. For full recovery (or if an attacker could serve manifests signed by the
     leaked key), ship an out-of-band release (website or app store) compiled
     with a fresh `Config.public_key = K_recovery`. Because persisted key
     state is anchored to `base_key`, a binary whose compiled-in key matches
     neither `base_key` nor `active_key` discards the old persisted state and
     trusts only `K_recovery`.
  3. On macOS, keep a real Developer ID signing identity; the installer checks
     `codesign --verify --deep --strict`, bundle identifier and version before
     swapping bundles.
- **Corrupted local key state:** `update-keys.json` is written atomically
  via temp file + rename. If an existing `update-keys.json` is unreadable or
  malformed, the updater fails closed (`Bad_Signature`) rather than silently
  reverting to the compiled-in key. Local-user tampering with the app data
  directory is out of scope because an attacker with write access to the
  user's profile already runs with the user's privileges and can modify the
  installed app directly.
- **Slow local clock:** Because Dagda does not contact an external time
  authority, a client whose clock is far behind real UTC accepts an expired
  manifest until its clock catches up. Version precedence (`is_newer`) still
  prevents downgrades.

### Transport

HTTPS goes through the platform's own tool, run as a child process on the
worker thread: `/usr/bin/curl` on macOS, `curl` (else `wget`) on Linux, and
`curl.exe` from System32 (else PowerShell's `Invoke-WebRequest`) on
Windows. The pinned Odin toolchain has TLS and sockets but no HTTP client,
and its TLS example says it is not a production HTTPS client; SDL3 has no
networking. The system tools bring the system trust store, proxies and
redirects. curl runs with `-q` (no `~/.curlrc`), `--proto =https` for the
request and every redirect, at most 5 redirects, and a size limit.

Trust does not rest on TLS: a proxy, a compromised mirror or a tampered
tool output can make an update fail, but it cannot make one install,
because the manifest signature and the artifact digest are checked in the
app. Apps with their own HTTP client can set `Config.fetch`.

Only `https://` URLs are allowed. `Config.allow_http_loopback` also allows
`http://127.0.0.1`, `localhost` and `[::1]`, for tests against a local
server; leave it false in shipped builds.

## Install

| Platform | Artifact | What install does | Cannot update itself when |
| --- | --- | --- | --- |
| macOS | `.app` zipped with `ditto --keepParent` | Unzips beside the installed bundle (same volume), checks the bundle identifier equals `app_id`, the bundle version equals the manifest version, and `codesign --verify --deep --strict` passes, then swaps the two bundles in one atomic `renamex_np(RENAME_SWAP)` and removes the old one. Relaunch runs the new bundle's executable with the same arguments. | The bundle's folder is not writable by the user (for example an admin-installed `/Applications` app on a standard account), or macOS is running a quarantined copy from App Translocation (the user should move it to Applications). |
| Linux | The AppImage | Copies it beside the running AppImage (`$APPIMAGE`), makes it executable and renames it over the old file. The running copy keeps its mounted image until it exits. Relaunch runs the new AppImage with the same arguments. | The app was installed from the tarball's `install.sh`, or runs from a build tree (no `$APPIMAGE`). |
| Windows | The Inno Setup installer | Starts a hidden PowerShell helper that waits for the app to exit, runs the installer with `/VERYSILENT /SUPPRESSMSGBOXES /NORESTART` (it upgrades in place, found by `windows.app_id`), removes the download folder and, with relaunch, starts the installed `.exe` (without arguments). | The copy is the portable `.zip` (no `.dagda-installed-files` beside the `.exe`). |

`Config.install_path` overrides the detected target; the end-to-end test
uses it to stay in a temporary folder. Nothing is installed with elevated
rights: Dagda never asks for an administrator password.

With relaunch, the helper is a child process that waits for this process to
exit (`kill -0` on macOS and Linux, `Wait-Process` on Windows), so the app
must exit after `Relaunching`. The `sdlhost` integration closes the window;
`run` returns and `main` returns as usual. `App.on_close_request` is not
asked again, so save before calling `install`.

## Publishing a release

Once, make the key and compile its public half into the app:

```sh
python3 "$DAGDA/scripts/dagda-package.py" update-keygen --out ~/.config/my-app-release
# public key: 3f2c…  build the app with: -define:DAGDA_UPDATE_PUBLIC_KEY=3f2c…
```

`update-signing-key.txt` is the secret key (hex, mode 600; the packager
refuses a key file other users can read). Keep it off the repository; anyone
with it can ship updates to every installed copy. If it leaks, ship a
version with a new public key through the old key as soon as possible, and
expect copies that never update to trust the leaked key.

For each release, build with the release version, then package on each
platform with `--update`:

```sh
python3 "$DAGDA/scripts/dagda-package.py" macos --manifest package.json --binary my-app --version 1.1.0 --out dist/macos --update
python3 "$DAGDA/scripts/dagda-package.py" linux --manifest package.json --binary my-app --version 1.1.0 --out dist/linux --update
python  "$env:DAGDA\scripts\dagda-package.py" windows --manifest package.json --binary my-app.exe --version 1.1.0 --out dist\windows --require-installer --update
```

Each writes its artifact (on macOS, `<exe>-<version>-macos-<arch>.app.zip`
next to the `.dmg`) and `update-<platform>.json` with its size and SHA-256.
Collect them on one machine and sign:

```sh
python3 "$DAGDA/scripts/dagda-package.py" update-manifest --manifest package.json --version 1.1.0 \
  --fragment dist/macos/update-macos-arm64.json --fragment dist/linux/update-linux-x86_64.json \
  --fragment dist/windows/update-windows-x64.json \
  --notes-file NOTES.txt --key-file ~/.config/my-app-release/update-signing-key.txt \
  --public-key 3f2c… --out release-1.1.0
python3 "$DAGDA/scripts/dagda-package.py" update-verify --dir release-1.1.0 --public-key 3f2c… --app-id com.example.MyApp
```

`update-manifest` writes `"expires"` 30 days ahead by default (`--max-age 30d`;
override with `--max-age <duration>`, `--expires <RFC3339>`, or `--no-expiry`),
and accepts `--next-key <64 hex>` during a key rotation. It refuses fragments
for another app id or version, refuses an artifact that changed after its
fragment was written, refuses `--next-key` equal to the signing key, signs,
and checks the signature against `--public-key`. `update-verify` checks the
signature (accepting `--next-key` during a transition), `"expires"` (with
`--clock-tolerance`, default `24h`, or `--allow-no-expiry` for legacy
manifests), `"next_key"` when present, and every local artifact's size and
SHA-256. Upload the contents of
`release-1.1.0/` (`update.json`, `update.json.sig` and the artifacts; the
`.dagda-package-out` marker can stay behind), with `update.json` and its
`.sig` last, so no client sees a manifest whose artifacts are not there
yet. Pass `--base-url https://cdn.example.com/my-app/1.1.0` when the
artifacts live elsewhere.

**Keys in a token or signing service.** Instead of `--key-file`, set
`DAGDA_UPDATE_SIGN_COMMAND` to a JSON array with `{file}` where the
manifest's path goes; it must print the base64 signature. `--public-key` is
then required, and the packager checks the signature before writing it.
`DAGDA_UPDATE_KEY` (hex) works too, for CI secrets. The built-in signer is
pure Python and not constant-time; run it on a machine you control.

`update-fragment --platform linux-x86_64 --file my.AppImage` describes an
artifact built some other way.

## The driver

With `App.updater` set, two ops answer on the driver socket (and in
scripts):

```sh
./build/dagda-client "$SOCK" raw '{"op":"update"}'
# {"ok":true,"update":{"state":"available","error":null,"detail":"","current_version":"1.0.0",
#  "version":"1.1.0","notes":"…","downloaded":0,"total":3506744,"revision":4,"busy":false}}
./build/dagda-client "$SOCK" raw '{"op":"update-action","action":"download"}'
# {"ok":true,"started":true,"update":{…}}
```

`update` is a read op; `update-action` (`check`, `download`, `install`,
`install-relaunch`, `cancel`) is a mutating op, subject to
[driver permissions](driver-permissions.md). Without an updater both reply
`Update_Unavailable`. An agent can also click the app's own buttons with
`invoke`, which reaches the same `handle` as a click; the example's test
does both.

## What is checked

- `dagda/update` unit tests: Semantic Versioning precedence, the URL
  policy, the RFC 8032 test vector, strict RFC 3339 expiry parsing, manifest
  parsing and every refusal, clock tolerance (default 24 h and custom),
  legacy `allow_no_expiry` opt-in, signing-key rotation (old and new keys
  during transition, persistence across restarts, old key refused after
  cutover, chained rotations, recovery build, corrupted key state, tampered
  `expires`/`next_key`), and the state machine against a fake server (bad
  signature, wrong key, tampered artifact, size mismatch, too large, network
  error, not installable). On Linux, an AppImage replacement.
- `dagda/sdlhost` tests: the driver ops, the host-thread callback, and the
  wake through the rebuild handle.
- [`tests/packaging/test_update_manifest.py`](../tests/packaging/test_update_manifest.py),
  on Linux, macOS and Windows: Ed25519 against the RFC 8032 vectors,
  keys, fragments, manifests, expiry (`--expires`, `--max-age`, `--no-expiry`,
  `--clock-tolerance`, `--allow-no-expiry`), key rotation (`--next-key`),
  signing (key file and sign command), and `update-verify`.
- [`examples/updates/tests/updates_e2e_test.py`](../examples/updates/tests/updates_e2e_test.py),
  on macOS and Linux: everything in a temporary folder against a server on
  127.0.0.1. A manifest changed after signing is refused (and no artifact is
  requested), an expired manifest is refused with `manifest_expired`, an
  unannounced key is refused, a `K1 -> K2` rotation is announced and
  persisted, cutover to `K2` drops `K1` and refuses `K1` afterwards (including
  across relaunch), an artifact changed after signing is refused after
  download with the installed copy unchanged, and the real `K2`-signed release
  downloads, installs, exits 0 and comes back as the new version on the same
  socket.

**Not checked by CI:** the Windows install (the installer helper is
written and compiles, but no CI job runs a silent upgrade through it yet),
HTTPS against a real server (the e2e test uses loopback HTTP; curl's TLS is
the system's), and installs into folders that need administrator rights
(refused by design).
