# Driver Authentication and Permissions

By default (`driver.Policy{}` with `enabled = false`), the local driver socket preserves baseline unauthenticated behavior for existing apps and tests.

When an app enables `driver.Policy`, every driver connection must authenticate before issuing operations, and every request is authorized centrally on the canonical parsed `driver.Request` before reaching any registered `Host_Op` or built-in handler.

## Opt-In Configuration

`Policy` and its token grants are launch-scoped and fixed for the lifetime of a running `Server`; stop and restart the server to reconfigure them.

Configure `driver_policy` and optional `on_driver_clients` on `sdlhost.App`, or pass `--auth-token-file <path>` on the command line:

```odin
app := sdlhost.App{
    driver_policy = {
        enabled              = true,
        token_file_scopes    = {.Inspect},
        tokens               = grants[:],       // optional explicit Token_Grant entries
        allowed_invoke_roles = invoke_roles[:], // optional fail-closed role allowlist
        allowed_edit_roles   = edit_roles[:],   // optional fail-closed role allowlist
    },
    on_driver_clients = on_clients,             // called with authenticated client count
}
```

## Per-Launch Token File Lifecycle

When `Policy.token_file` (or `--auth-token-file <path>`) is set:

- The server generates a fresh 256-bit CSPRNG hex token at launch.
- **POSIX (Linux / macOS)**: created atomically with `O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW` and mode `0600` (socket is also `chmod 0600`).
- **Windows**: created atomically with `CREATE_NEW | FILE_FLAG_OPEN_REPARSE_POINT` and an explicit protected owner-only DACL `D:P(A;;FA;;;<current-user-sid>)` passed in `SECURITY_ATTRIBUTES` (blocking inherited directory ACEs).
- **Safe cleanup**: the server records the created file's inode (POSIX) or volume/file-index identity (Windows) and `server_stop` removes the file only if that exact identity still exists at the path, preserving any sibling file that replaced it.
- Any existing file, symlink, ACL, or I/O error fails closed and refuses server startup. Tokens are never logged or echoed in replies.

## Scopes and Fail-Closed Rules

| Scope | Operations |
| --- | --- |
| `.Inspect` | `inspect`, `hit-test`, `edits`, `tree` (and registered `.Read` host ops) |
| `.Preview` | Read-only `preview` (also granted when `.Edit` is held) |
| `.Invoke` | `invoke` (and registered `.Mutate` host ops not classified under `.Dialog`) |
| `.Edit` | `commit` (and `preview`) |
| `.Capture` | `capture`, `screenshot`, `snap`, `snapshot` (and registered `.Capture` host ops) |
| `.Trace` | `trace`, `script`, `run-script`, `replay`, `perf`, `logs` |
| `.Dialog` | `dialog`, `dialog-mode`, `dialog-answer`, `file-dialog`, `dialog-open`, `dialog-save`, `native-dialog` |
| `.Input` | `input`: synthetic local pointer, key and text input (`dagda input`, [cli.md](cli.md)). Never implied by another scope, and refused whenever `allowed_invoke_roles` or `allowed_edit_roles` is set, because input reaches whatever a person could. |

- Unauthenticated requests and invalid/empty tokens return `{"ok":false,"error":"Unauthorized"}`.
- Disallowed or unknown operations return `{"ok":false,"error":"Permission_Denied"}`.
- Ambiguous requests with duplicate top-level `"op"` keys are rejected as `Malformed_Request`.
- When `allowed_invoke_roles` or `allowed_edit_roles` is non-empty, requests whose `id` is missing, invalid, not resolvable in the current `Frame` (including off-frame `Edit_Source` targets), or whose role is not listed fail closed with `Permission_Denied`.
- `script` / `run-script` / `replay` requests carrying `"steps"` or `"ops"` arrays require the client to hold the app-approved scopes and role allowlists for every child operation.

## Using `dagda-client`

`dagda-client` authenticates and sends the requested command on the same socket connection using a token file (never a raw token in `argv` or logs):

```sh
dagda-client --token-file /path/to/launch.token /path/to/app.sock inspect
DAGDA_TOKEN_FILE=/path/to/launch.token dagda-client /path/to/app.sock tree
dagda-client --token-file /path/to/launch.token /path/to/app.sock raw '{"op":"tree"}'
```

## Traces and Launcher-Owned Scripts

- **Trace redaction**: when `--trace` is active, the driver observer records every external request and response (including `Unauthorized` and `Permission_Denied` refusals) while redacting `"auth"` token payloads (`{"op":"auth","token":"[REDACTED]"}`) so launch tokens never appear in trace files.
- **Launcher-owned scripts (`--script`)**: scripts supplied directly on the launching command line are trusted as launcher-owned and execute through `server_dispatch_line` without an external socket `Client_Conn` (so they are not blocked by external client token auth). External socket clients sending `script` / `run-script` / `replay` remain subject to `.Trace` plus every child operation's scope and role allowlist.
