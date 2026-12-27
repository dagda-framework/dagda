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
| `Bad_Signature` | The manifest's signature does not verify with a trusted key, the persisted key-rotation chain failed cryptographic verification, or this binary's compiled-in key was permanently retired. Nothing in the manifest was read. |
| `Bad_Manifest`, `Wrong_App`, `No_Artifact`, `Bad_Url` | The manifest verified, but is malformed (including missing `"expires"` when `allow_no_expiry` is false, invalid `"expires"`/`"issued"`/`"next_key"`, or `"next_key"` equal to the signing key or a retired key), is for another app id, has nothing for this platform, or names a URL the policy refuses. |
| `Manifest_Expired` | The manifest's signed `"expires"` timestamp has passed beyond `Config.clock_tolerance` (default 24 hours). |
| `State_Error` | Persisted key-rotation state (`update-keys.json` or its directory) is unreadable, malformed, has unsafe ownership or group/world-writable permissions on POSIX, or could not be saved. |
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
  "issued": "2026-12-16T00:00:00Z",
  "expires": "2027-01-15T00:00:00Z",
  "next_key": "<64 hex digits, null to cancel a staged key, or omitted>",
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
- `issued` is an optional RFC 3339 timestamp inside the signed payload
  written automatically by `update-manifest`. It provides monotonic
  ordering for staged `next_key` changes and cancellations (falling back
  to `expires` when `issued` is omitted). Both `update-manifest` /
  `update-verify` and the client during staging refuse `"issued"`
  timestamps more than `clock_tolerance` in the future so a mis-dated
  manifest cannot freeze staging.
- `expires` is an RFC 3339 timestamp inside the signed payload (never in an
  HTTP header or sidecar file). Tampering with `expires` invalidates the
  signature.
- `next_key` is optional; when present as 64 hex digits, it announces an
  upcoming signing-key rotation; when explicitly `null`, it cancels any
  staged rotation key from an older manifest; when omitted, an already
  staged `next_key` is untouched.
- `url` is relative to `update.json` or an absolute `https://` URL.
- `notes` is at most 4096 bytes.
- Each artifact's `size` and `sha256` are covered by the signature, so the
  artifact needs no signature of its own.

## Expiry and clock tolerance

Without an expiry date, an attacker who controls a mirror or network path
can replay an old signed manifest indefinitely so installed copies never
learn about a newer release (#372).

- **Signed expiry:** `dagda-package.py update-manifest` writes `"expires"`
  30 days from signing time by default (`--max-age 30d`, along with signed
  `"issued"`). Set a different lifetime with `--max-age <duration>` (e.g.
  `14d`, `72h`) or a fixed future UTC timestamp with `--expires <RFC3339>`
  (year must be ≤ 2260; past timestamps are refused unless
  `--allow-past-expiry` is passed for tests; lifetimes over 90 days emit a
  warning).
- **Re-signing cadence and offline keys:** With the default 30-day expiry
  and 24-hour clock tolerance, installs stop accepting the last published
  manifest about 31 days after it was signed and report `Manifest_Expired`
  until a freshly signed manifest is published. Even when you have no new
  release to ship, you must re-sign `update.json` on a schedule (for
  example every 14–21 days for a 30-day lifetime, or choose a longer
  `--max-age` up to ~90 days if your release cadence is slower). Keep the
  signing key offline or in a hardware token / HSM (`DAGDA_UPDATE_SIGN_COMMAND`):
  treat periodic manifest refresh as either a scheduled hardware-backed
  signing job or a brief offline re-signing ceremony using the existing
  release fragments rather than storing an unprotected secret key on a web
  host.
- **Default policy and rollout order:** `Updater` refuses manifests that
  omit `"expires"` (`Error.Bad_Manifest`), because accepting unexpiring
  manifests by default would let an attacker replay any pre-v0.18.0
  manifest forever. **Roll out in order:** re-sign your published manifests
  in the new format (including `"expires"`) **before** shipping a v0.18+
  app build; pre-v0.18 apps ignore `"expires"` and `"issued"` safely, while
  v0.18+ builds refuse legacy manifests without `"expires"` unless the app
  opts in with `Config.allow_no_expiry = true` (which still enforces
  `"expires"` whenever the field is present). Legacy manifests remain
  parseable by `parse_manifest` and verifiable with
  `update-verify --allow-no-expiry`.
- **Clock tolerance (24 hours):** A manifest is refused with
  `Error.Manifest_Expired` when the local clock is more than
  `Config.clock_tolerance` past `"expires"`. `Config.clock_tolerance` is
  `Maybe(time.Duration)`: `nil` (the default) means
  `DEFAULT_CLOCK_TOLERANCE` (24 hours); set `clock_tolerance = 0` for
  strict zero tolerance (matching `update-verify --clock-tolerance 0s`), or
  any positive `time.Duration`. 24 hours covers common desktop clock skew —
  dual-boot Windows/Linux local-vs-UTC BIOS clock mismatches (up to ±14
  hours across timezones) and laptops waking from hibernation before NTP
  catches up — while keeping the replay window small relative to a normal
  14–30 day manifest lifetime.

## Signing-key rotation

A publisher can rotate the update signing key from `K1` (compiled into the
app) to a new key `K2` without shipping a new app binary first (#372):

> **Pre-v0.18 installs:** Apps built with Dagda before v0.18.0 ignore
> `"next_key"` and trust only their compiled-in key. A cutover to `K2`
> strands any pre-v0.18 installs that have not first updated to a v0.18+
> build (or a build with `K2` compiled in); they will refuse `K2`-signed
> manifests and require a manual update.

1. **Generate `K2`:** `dagda-package.py update-keygen --out ~/.config/my-app-release-v2`
   (protect `K2` with the same mode `600` / offline discipline as `K1`).
2. **Announce `K2` (transition window):** Publish manifests signed with `K1`
   and `--next-key <K2>` (even re-signing the current version's manifest works,
   because key rotation is accepted on any valid, unexpired manifest with
   `version >= current_version`, and is applied before platform artifact
   matching so a release missing one platform still delivers rotation). When
   an app verifies such a manifest, it atomically persists the **signed
   announcement chain** (the exact manifest bytes and `.sig` that caused
   the transition) plus `retired_keys` (mode `0600`, under a file lock with
   monotonic re-read-and-merge) to `update-keys.json` in its app data
   directory:
   - macOS: `~/Library/Application Support/<app_id>/update/update-keys.json`
   - Linux: `$XDG_DATA_HOME/<app_id>/update/update-keys.json` (else `~/.local/share/<app_id>/update/update-keys.json`)
   - Windows: `%LOCALAPPDATA%\<app_id>\update\update-keys.json`
   - Override with `Config.state_dir` (tests must point `state_dir` at a
     temporary directory).
   - On load, the app re-verifies the entire signed chain from the file's
     `base_key` and requires its compiled-in key to appear along that verified
     chain (as `base_key`, a promoted key, or the currently staged `next_key`)
     for the chain to be trusted. If the compiled-in key is in `retired_keys`,
     it is refused with `Bad_Signature`; otherwise an unrelated key is isolated
     to itself and does not trust the file's chain. Bare-key tampering on disk
     cannot install an attacker key without a valid private key signature.
3. **During the transition (monotonic staging and cancellation):** Apps
   trust **both** `K1` and `K2`.
   - Replaying an earlier unexpired `K1`-signed manifest with no `next_key`
     field never clears a staged `K2`.
   - Staging is **monotonic**: replacing a staged key or cancelling it is
     accepted only from a manifest strictly newer than the last staging or
     cancellation manifest (by signed `"issued"`, falling back to `"expires"`
     when `"issued"` is absent). Replaying an older still-unexpired
     announcement of an abandoned key cannot re-stage it.
   - To explicitly cancel a staged key before cutover, publish a newer
     `K1`-signed manifest with `--cancel-next-key` (which writes
     `"next_key": null`). Treat any abandoned staged key as compromised and
     always publish the cancel manifest.
4. **Cut over to `K2`:** Once active installs have had time to check in during
   the transition window, stop passing `--next-key` and sign manifests with
   `K2`. The first time an app verifies a valid, unexpired manifest for
   `version >= current_version` signed by `K2`, it promotes `active_key = K2`,
   appends `K1` to `retired_keys`, appends the cutover link, and **refuses
   `K1` permanently from then on** (`Error.Bad_Signature`).
   - **CDN and mirror consistency:** Because cutover drops `K1` immediately
     on the first `K2`-signed manifest, a lagging CDN edge or mirror that
     later serves a stale `K1`-signed manifest to an already-transitioned
     install will be refused with `Bad_Signature` until the edge refreshes.
     Purge CDN caches (or wait for edge propagation) when cutting over.
5. **Ship `K2` in the next build:** Build subsequent releases with
   `-define:DAGDA_UPDATE_PUBLIC_KEY=<K2>` so fresh installs start directly on
   `K2`.
   - **After cutover:** When a binary compiled with `K2` loads a state file
     whose verified chain passed through `K2`, it re-roots at `K2`, drops
     superseded pre-`K2` manifest links to keep `update-keys.json` small, keeps
     any subsequent staged key (e.g. `K3`), and **preserves `retired_keys`**
     (`K1`) so running an older `K1`-compiled binary afterward still
     permanently refuses `K1`.
   - **Before cutover (early cutover):** Shipping a `K2`-compiled build while
     `K2` is still only staged as `next_key` is also supported. When a
     `K2`-compiled binary loads a state file where `K2` is the currently staged
     `next_key`, it performs an **early cutover**: it re-roots at `K2`, drops
     the superseded pre-`K2` staging link, and adds `K1` to `retired_keys`
     (persisted on the next verified manifest check with
     `version >= current_version`). From that point on it accepts `K2`-signed
     manifests and refuses `K1`-signed ones, so ship a `K2`-compiled build only
     when you are ready for those installs to trust `K2` exclusively.
   - **Unrelated build (default `allow_key_recovery = false`).** A binary
     whose compiled key is outside the chain, staged key and retired set
     trusts its compiled key. Ordinary signed releases leave the file intact.
     To start its own chain, that key must sign an unexpired stage or cancel
     for this app at the installed version or newer. The directive must pass
     the shared staging floor described below. A staged successor can then
     sign the cutover, which persists across restarts.
   - **Two feeds sharing a state directory.** The file stores one chain and
     its staged successor. Each qualifying re-root replaces
     them and preserves every retired key. The displaced active and staged
     keys are not retired merely by displacement. A returning feed needs
     a fresh signed announcement to stage its successor again. Give feeds
     separate state directories or app IDs to rotate independently.

### Threat model

- **Network, mirror and CDN replay:** Bounded by `"expires"` +
  `clock_tolerance` (default 24 h). Legacy manifests without `"expires"` are
  refused by default. Older versions (`version < current_version`) are never
  offered and never modify key state. Staged `next_key` updates and
  cancellations must clear both the current staging timestamp and the
  floor inherited from displaced chains, even on the first stage after a
  re-root. Once an install records a cancellation, replaying the cancelled
  announcement cannot restore the key through another feed's rotation.
- **Tampered `expires`, `issued`, or `next_key`:** All are inside
  `update.json`, whose exact bytes are verified under Ed25519 before JSON
  parsing. Any edit fails with `Bad_Signature` before the manifest is read.
- **Cross-app key reuse:** `id == Config.app_id` is checked before accepting
  an offer, applying key rotation, or re-verifying any link in
  `update-keys.json` (`Wrong_App` / `Bad_Signature`).
- **Compromise of a retired key (`K1` after cutover):** Once an install has
  verified a manifest signed by `K2`, `K1` is added to `retired_keys` and
  permanently refused — including across restarts, after a `K2`-compiled
  binary re-roots and compacts the chain, and if a future manifest tries to
  re-introduce `K1` as `next_key` (`Bad_Manifest`). A subsequent leak of
  `K1` cannot forge updates for transitioned installs. Installs that were
  offline for the entire transition never learned `K2`; they refuse
  `K2`-signed manifests and require a manual download of a build compiled
  with `K2`.
- **Compromise of an active key (`K1` before cutover) or staged key (`K2`):**
  Single-key Ed25519 trust cannot prevent an attacker holding a currently
  trusted secret key from signing valid manifests.
  - **If a staged key `K2` leaks or is abandoned before cutover:** Treat `K2`
    as compromised immediately. Publish a `K1`-signed manifest with
    `--cancel-next-key` (`"next_key": null`) and an `issued` newer than
    the last signed `issued` on each feed sharing the directory. If a prior
    directive carried only `expires`, give the cancel a strictly later
    expiry as well. Once an install records the cancel, re-rooting preserves
    its replay protection. **Be aware of the race:** any install that already staged `K2` trusts `K2` until it
    fetches your cancel manifest; an attacker who controls both `K2` and the
    user's network/mirror can race to deliver a `K2`-signed manifest first,
    cutting that install over to `K2` (and retiring `K1`). If `K2` may have
    been actively abused on the network, treat recovery as a full compromise
    and ship an out-of-band build compiled with a fresh recovery key.
  - **If the active key `K1` leaks:**
    1. Immediately stop serving compromised manifests. If you still control
       the update host and the attacker has not cut users over, you can race
       to announce and cut over to a fresh key, knowing that any client
       reached by the attacker first is lost to the leaked key.
    2. For full recovery, ship an out-of-band release (website or app store)
       compiled with a **fresh** `Config.public_key = K_recovery` (never reuse
       a retired key) **and** `Config.allow_key_recovery = true`.
       On a verified check at the installed version or newer, this build
       persists the new root and retires the displaced chain's active and
       staged keys. It preserves earlier retirements and the staging floor.
       If another feed already displaced the compromised chain, its former
       keys may be absent from the file. Distribute the recovery binary to
       every affected install and stop using binaries compiled with leaked
       keys.
    3. On macOS, keep a real Developer ID signing identity; the installer
       checks `codesign --verify --deep --strict`, bundle identifier and
       version before swapping bundles.
- **Persisted key state integrity, deletion, rollback, and recovery:**
  - `update-keys.json` stores the signed manifest chain rather than bare keys:
    on every load, the chain is re-verified from the file's `base_key`, and the
    compiled-in key must appear in that verified chain (or match the staged
    `next_key`) for the chain to be trusted. Writes enforce size and link
    bounds before saving (`State_Error` rather than writing an unloadable file)
    and happen atomically under a cross-process file lock (`fcntl(F_SETLKW)` on
    POSIX, `LockFileEx`/`UnlockFileEx` on Windows; in-process mutex everywhere)
    with monotonic re-read-and-merge, so concurrent processes on macOS, Linux,
    and Windows cannot roll back a cutover.
  - When an unrelated feed starts its own chain, the shared staging floor
    keeps the latest signed `issued` from the displaced staging directive
    and any inherited floor. Stage, replace and cancel directives must carry
    an `issued` strictly later than that time. If the displaced directive
    had only an `expires` and there was no earlier `issued` floor, any valid
    `issued` clears the floor. This lets the other feed stage immediately,
    even if the legacy directive expires years from now. Requiring `issued`
    prevents replay of an undated announcement after a cancellation.
    The floor only restricts staging. Each grant of trust still requires
    a signed announcement.
    `dagda-package update-manifest` always writes `issued`, and the updater
    accepts it only up to the current time plus `clock_tolerance`.
  - Explicit recovery retires the displaced active and staged keys and
    preserves the existing floor. Recovery from format 1 therefore writes
    format 1. A file carrying a floor uses format 2. Older updaters report
    `State_Error` on that file until it is deleted, which also drops the
    floor and the chain. Move every build sharing an app ID or state
    directory to 0.19 or later before any of their feeds rotates.
  - On POSIX, the updater refuses `update-keys.json` or its parent directory
    if it is a symlink (`lstat`), not owned by the current user (`euid`),
    writable by group or others, or inside an unreadable parent directory
    (`State_Error`), never silently falling back to the compiled-in key. On
    Windows, symlink/reparse-point state files, directories, and lock files are
    likewise refused with `State_Error`. Windows readers hold the same lock
    while opening and reading existing state so their handles cannot block
    replacement. The writer also retries briefly if an external reader blocks
    replacement. Windows does not check the owner or ACL of these paths.
  - **Deleting or restoring an older copy of `update-keys.json`:** If someone
    with write access to the user's profile deletes `update-keys.json` — or
    restores any older copy/backup of `update-keys.json` (which is equivalent
    to deleting it) — the app has no external state to detect the rollback and
    reverts to its compiled-in `Config.public_key` (or the older persisted
    state) until it sees a newer signed manifest. Shipping updated binaries
    compiled with the rotated key (`K2`) bounds this to old binaries;
    local-user compromise of the profile already permits modifying the
    installed app directly.
  - **Recovering from a corrupted or permission-rejected state file:** When
    an update check fails with `State_Error` (or `Bad_Signature` citing the
    saved key state), first check ownership and permissions on the state
    directory (`chmod 700`) and `update-keys.json` (`chmod 600`, owned by the
    user). If the file is truncated or corrupted, either install the latest
    release binary from the official download page (compiled with the current
    signing key) and remove the corrupted `update-keys.json`, or—if you have
    verified the installed binary's compiled-in key is still trusted—delete
    `update-keys.json` and re-check so a fresh verified chain is written.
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
| Windows | The installer `setup.exe` (the [Dagda installer](installer.md); Inno Setup with the deprecated `--installer inno`) | The Dagda `setup.exe` (told apart by its payload footer) is started directly, with no shell: `setup.exe --silent --wait-pid <pid> --cleanup-dir <download folder> --log %TEMP%\<app>-update.log`, plus `--relaunch --relaunch-args <arguments>` with relaunch. It waits for the app to exit, upgrades in place (found by `windows.app_id`, [taking over an Inno Setup install](installer.md#taking-over-an-inno-setup-install) of the same app), empties the download folder and, with relaunch, starts the installed `.exe` with the same arguments. The next check removes the emptied folder. An Inno Setup `setup.exe` goes through a hidden PowerShell helper that waits for the app, runs it with `/VERYSILENT /SUPPRESSMSGBOXES /NORESTART`, removes the download folder and starts the `.exe` without arguments; that path goes away with Inno Setup support in the next release. | The copy is the portable `.zip` (no `.dagda-installed-files` beside the `.exe`). |

`Config.install_path` overrides the detected target; the end-to-end test
uses it to stay in a temporary folder. Nothing is installed with elevated
rights: Dagda never asks for an administrator password.

With relaunch, the helper is a child process that waits for this process to
exit (`kill -0` on macOS and Linux; on Windows `setup.exe --wait-pid`, or
`Wait-Process` in the Inno Setup helper), so the app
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
python  "$env:DAGDA\scripts\dagda-package.py" windows --manifest package.json --binary my-app.exe --version 1.1.0 --out dist\windows --update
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

`update-manifest` writes `"issued"` and `"expires"` 30 days ahead by default
(`--max-age 30d`; override with `--max-age <duration>`, `--expires <RFC3339>`,
`--allow-past-expiry`, `--issued <RFC3339>`, or `--no-expiry`), and accepts
`--next-key <64 hex>` during a key rotation or `--cancel-next-key` to write
`"next_key": null`. It refuses fragments for another app id or version,
refuses an artifact that changed after its fragment was written, refuses
`--next-key` equal to the signing key, refuses `--issued` more than clock
tolerance in the future, refuses past or out-of-range expiry
(year > 2260), warns when lifetime exceeds 90 days, signs, and checks the
signature against `--public-key`. `update-verify` checks the signature
(accepting `--next-key` during a transition), `"issued"` and `"expires"`
(with `--clock-tolerance`, default `24h`, or `--allow-no-expiry` for legacy
manifests), `"next_key"` (including `null` cancellation) when present, and
every local artifact's size and SHA-256. Upload the contents of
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

  On Windows (the package-windows job), a separate pass installs 1.0.0 with a Dagda `setup.exe` and,
  separately, with an Inno Setup one, updates each to a Dagda `setup.exe`
  1.1.0 (taking the Inno install over), checks that the updater started
  `setup.exe` itself with no PowerShell, that the relaunched app is back on
  the same socket, and uninstalls with `uninstall.exe`.

**Not checked by CI:** HTTPS against a real server (the e2e test uses
loopback HTTP; curl's TLS is the system's), and installs into folders that need administrator rights
(refused by design).
