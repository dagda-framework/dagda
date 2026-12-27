# URL schemes and single-instance apps

A Dagda app can register a custom URL scheme (`myapp://…`) and run as a single
instance per user. Clicking a link or launching the app a second time forwards
the request to the running window on the host thread, raises that window, and
exits the second process cleanly.

See [examples/url-scheme/main.odin](../examples/url-scheme/main.odin) and
[examples/url-scheme/package.json](../examples/url-scheme/package.json) for a
complete working example.

## App configuration

Use `sdlhost.parse_cli_args_split` to separate Dagda host flags from your app's
arguments, then set `single_instance`, `url_schemes`, and `on_open_url` (and
optionally `on_second_instance`) on `sdlhost.App` (or `sdlhost.Multi_App`):

```odin
opts, remaining, ok := sdlhost.parse_cli_args_split(os.args[1:], context.allocator)
if !ok {
	os.exit(2)
}
defer delete(remaining)

schemes := [1]string{"myapp"}
app := sdlhost.App{
	title              = "My App",
	user_data          = &state,
	canvas             = build_canvas,
	handle             = handle_action,
	single_instance    = {
		app_id          = "dev.example.MyApp",
		launch_args     = remaining,
		has_launch_args = true,
	},
	url_schemes        = schemes[:],
	on_open_url        = on_open_url,
	on_second_instance = on_second_instance,
}
```

- **`single_instance.app_id`**: stable application identifier (match your
  `package.json` `"id"`). Leaving it empty disables single-instance locking with
  zero per-frame work.
- **`url_schemes`**: borrowed slice of scheme names (e.g. `{"myapp"}`, matched
  case-insensitively per RFC 3986). Used to pick URL arguments out of launch and
  forwarded CLI arguments. If empty, any valid RFC 3986 URI with a scheme of at
  least two characters (`scheme:…`, never a Windows drive path like `C:\…`) is
  delivered to `on_open_url`.
- **`on_open_url(user_data, url) -> bool`**: called on the host thread for
  launch URLs (before the first frame presentation), forwarded URLs from second
  instances, macOS Apple Events (`kInternetEventClass` / `kAEGetURL`), and the
  driver `open-url` op. `url` is borrowed for the call; copy it to retain it.
  Return `true` to rebuild the frame.
- **`on_second_instance(user_data, args) -> bool`**: called on the host thread
  when another launch forwards its arguments (even when `args` is empty). The
  host brings the running window forward before calling it.

Headless runs (`--snap`, `--tree`, `--final-frame`) never acquire or forward
through the single-instance lock so snapshots and verification run
independently, while still delivering any launch URL to `on_open_url` before the
frame is captured.

## Single-instance channel

The lock file (`si-<hash>.lock`) and Unix-domain socket (`si-<hash>.sock`) live
in the per-user runtime directory shared with the driver registry
(`driver.registry_dir`):

1. `$DAGDA_RUNTIME_DIR` (used by tests for complete isolation)
2. `$XDG_RUNTIME_DIR/dagda` on Linux
3. `<temp>/dagda-<uid>` (`0700`) on macOS and other POSIX systems
4. `<temp>\dagda` on Windows

The primary instance holds an OS-enforced exclusive lock (`flock` on POSIX,
exclusive `CreateFileW` on Windows). If a primary crashes, the OS releases the
lock and the next launch removes the stale socket automatically.

## Packaging registration

Declare `url_schemes` in `package.json` (see [docs/packaging.md](packaging.md)):

```json
"url_schemes": [
  { "scheme": "myapp", "name": "My App link" }
]
```

`scripts/dagda-package.py` registers every declared scheme on all three
platforms:

- **macOS**: adds `CFBundleURLTypes` (`CFBundleURLName`, `CFBundleTypeRole`,
  `CFBundleURLSchemes`) to `Info.plist`.
- **Linux**: adds `x-scheme-handler/<scheme>` to `MimeType=` and `%u` to `Exec=`
  in both the prefix `.desktop` entry and the AppImage `.desktop` entry.
- **Windows**: the [Dagda installer](installer.md) writes
  `HKCU\Software\Classes\<scheme>` (`URL:<name>`, `URL Protocol`,
  `DefaultIcon`, and `shell\open\command` with `"%1"`) for the current
  user, tells Explorer that associations changed, and removes the key on
  uninstall. The deprecated Inno Setup installer (`--installer inno`)
  writes the same keys.

## Testing with the driver

The driver exposes an app-scope `"open-url"` op (`Mutate` access) for both
`sdlhost.run` and `sdlhost.run_multi`:

```sh
./build/dagda-client "$SOCK" open-url "myapp://doc/42"
# {"ok":true,"url":"myapp://doc/42","handled":true}
```

Malformed or scheme-less URLs reply `Malformed_Request`; apps without
`on_open_url` reply `Not_Supported`.
