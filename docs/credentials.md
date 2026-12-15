# OS credential store

Dagda provides a small cross-platform API in `dagda/sdlhost` for storing
secrets — such as session tokens or API keys — in the operating system's
credential store rather than in files.

| Platform | Backend |
|---|---|
| macOS | Keychain Services (`Security.framework`, generic password items) |
| Windows | Credential Manager (`advapi32`, `CRED_TYPE_GENERIC` with `CRED_PERSIST_LOCAL_MACHINE`) |
| Linux | Freedesktop Secret Service over D-Bus (`org.freedesktop.secrets`, loaded dynamically from `libdbus-1.so.3`) |
| Other | Returns `.Unsupported` |

## API

```odin
credential_set    :: proc(service, account, secret: string) -> Credential_Error
credential_get    :: proc(service, account: string, allocator := context.allocator) -> (secret: string, err: Credential_Error)
credential_delete :: proc(service, account: string) -> Credential_Error

credential_secret_destroy :: proc(secret: ^string, allocator := context.allocator)
credential_zero           :: proc "contextless" (buf: []u8)
credential_error_string   :: proc(err: Credential_Error) -> string
```

- `service` and `account` must be non-empty valid UTF-8 without embedded NUL bytes; otherwise the call returns `.Invalid_Argument`.
- `credential_set` creates a new entry or overwrites an existing entry for `(service, account)`. On Windows, Credential Manager caps secrets at 2560 bytes (`CRED_MAX_CREDENTIAL_BLOB_SIZE`); longer secrets return `.Invalid_Argument`.
- `credential_get` returns an owned string allocated with `allocator` (when `err == .None` and non-empty). Always wipe and release it with `credential_secret_destroy(&secret, allocator)` once finished.
- `credential_delete` removes the entry for `(service, account)`, or returns `.Not_Found` if no matching entry exists.

## Call from a worker thread, not the host thread

All three procedures perform blocking OS IPC or disk I/O and may trigger a
system unlock prompt. **Never call them from `App.view`, `App.canvas`,
`App.handle`, or any `App.on_*` callback.** Run them on a worker thread,
publish only non-secret status under your own mutex, and wake the UI with
`sdlhost.request_rebuild`:

```odin
worker :: proc(data: rawptr) {
	s := (^State)(data)
	secret, err := sdlhost.credential_get(s.service, s.account)
	defer sdlhost.credential_secret_destroy(&secret)

	sync.mutex_lock(&s.mu)
	s.signed_in = (err == .None && len(secret) > 0)
	s.last_err = err
	sync.mutex_unlock(&s.mu)

	_ = sdlhost.request_rebuild(s.handle)
}
```

See [examples/credentials/main.odin](../examples/credentials/main.odin) for a
complete working app.

## No leaks

- Dagda never writes secrets (or `service`/`account` values) to host logs,
  traces, or driver responses.
- `credential_error_string(err)` returns fixed static messages only.
- On Windows, the buffer returned by `CredReadW` is explicitly wiped with
  `mem.zero_explicit` before `CredFree`.
- Callers must keep secrets out of `dagda.Element.text`, `core:log` entries,
  and driver edits, and wipe retrieved secrets with
  `credential_secret_destroy`.

## Errors

`Credential_Error` distinguishes common outcomes without exposing OS internals:

- `.None` — succeeded.
- `.Invalid_Argument` — empty, NUL-containing, or non-UTF-8 `service`/`account`, or secret exceeds OS size limit.
- `.Not_Found` — no credential stored for `(service, account)`.
- `.Unavailable` — no OS credential store or keyring daemon is running or reachable (for example on headless Linux without a D-Bus session bus or Secret Service daemon).
- `.Locked` — the keychain or default keyring collection is locked and interaction is not allowed or timed out.
- `.Access_Denied` — the OS refused access or the user dismissed an unlock prompt.
- `.Out_Of_Memory` — allocation failed.
- `.Unsupported` — no backend for the current target OS.
- `.Failed` — another OS error.

## Testing

- Unit tests live in `dagda/sdlhost/credential_test.odin`: invalid arguments,
  zeroing, target-name escaping, per-OS error mapping, Linux no-keyring
  `.Unavailable`, and a live set/get/overwrite/delete/worker round-trip.
- Live tests use a unique service name (`dev.dagda.test.<pid>.<random>`) and
  always delete every item they create. When no keyring is running or unlocked
  (for example on headless Linux CI), the live round-trip skips with a clear
  reason while deterministic and no-keyring checks still run.
- End-to-end acceptance tests live in
  [examples/credentials/tests/e2e_credentials.py](../examples/credentials/tests/e2e_credentials.py),
  which also verifies that sentinel secrets never appear in `inspect`, `tree`,
  `logs`, `--trace`, stdout or stderr, and exercises the real `libdbus-1`
  Secret Service wire protocol inside a private `dbus-run-session` on Linux.
