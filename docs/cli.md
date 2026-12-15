# The `dagda` command

`dagda` finds running Dagda apps, inspects them and drives them: the same
elements and handlers a person reaches by clicking, reached from a shell
or an agent, with one JSON object per command when you ask for it.

```sh
./scripts/odin.sh build tools/dagda -collection:dagda=. -out:build/dagda
```

`dagda-client` (examples/dagda-client) still works and talks the same
socket protocol; `dagda` adds discovery, selectors, waits and stable
results on top.

## Start an app so `dagda` can find it

Any app that uses `sdlhost.parse_cli_args` or `sdlhost.parse_cli_args_split`
accepts `--driver` and the other Dagda host CLI flags (`--socket`, `--size`,
`--control-stdin`, `--auth-token-file`, `--snap`, `--tree`, `--script`,
`--trace`, `--virtual-time`, `--reduced-motion`, `--final-frame`,
`--driven-clock`, `--clock`, `--window`). Appearance scheme and text scale test overrides
(`DAGDA_APPEARANCE_SCHEME`, `DAGDA_APPEARANCE_TEXT_SCALE`) are environment
variables, not host CLI flags. Apps that accept their own CLI flags or
positional arguments (such as a file path) should call
`sdlhost.parse_cli_args_split(os.args[1:])` to obtain validated `Run_Options`
and the remaining app arguments in one call, `sdlhost.app_args(os.args[1:])` to
strip host flags and their values, or `sdlhost.is_host_flag(arg)` to test a
single argument. All helpers share the same canonical host-flag table and
decoder as `parse_cli_args`, expect `os.args[1:]` (without `argv[0]`), stop
host-flag scanning at `--` (forwarding everything after `--` verbatim),
preserve unknown flags in order, fail cleanly on missing host-flag values, and
default to `context.temp_allocator` with zero allocations when no app arguments
remain.

```sh
build/counter --driver &
build/dagda list
```

`--driver` opens the driver socket in a private per-user directory and
registers the app there. An app started with `--socket PATH` is
registered too; an app with neither is not reachable. The directory is
the first of:

| Where | When |
| --- | --- |
| `$DAGDA_RUNTIME_DIR` | set (tests use a private one) |
| `$XDG_RUNTIME_DIR/dagda` | Linux and other XDG systems |
| `<temp>/dagda-<uid>` | other POSIX, such as macOS |
| `%TEMP%\dagda` | Windows |

On POSIX it must be a real directory owned by you with mode 0700: `dagda`
and the app create it that way, and refuse one that is not (the app then
runs unlisted, and `--driver` fails). Each app writes `<pid>.json` (mode
0600: pid, app name, window title, executable, socket, start time, and
whether it needs a token; never a token) and removes it when it exits.
Files left by apps that crashed or were killed are removed by the next
`dagda` that reads the directory.

## Pick the app

| Option | Meaning |
| --- | --- |
| `--app NAME` | the executable's name, without directory or `.exe` |
| `--pid N` | that process |
| `--window TEXT` | a window title containing TEXT |
| `--socket PATH` | that socket, registered or not |
| `--latest` | of several matches, the most recently started |
| `--wait SECONDS` | keep looking (and, with a selector, for the element) until then |
| `--allow-stale` | drive a development build even if its sources changed since it was built |

With no option every registered app matches. One match is used; none
fails with `No_App`, several with `Ambiguous_App` and the candidates
listed (unless `--latest`).

A development build (`dagda dev`, or a rebuild command `dagda` prints)
records the sources it was built from, and reports them in its `about`
reply. After discovery and before sending the requested command, `dagda`
checks the sources again. It refuses a stale build with `Stale_Build`, and
when the source scan succeeds, with the exact rebuild command; otherwise
with a hint. See [Stale builds](stale-builds.md).

## Pick the element

`--id N` (the object ID; any u64), `--role ROLE` (exact), `--text TEXT`
(exact). Combine them to narrow. `invoke`, `edit`, `capture` and pointer
`input` need exactly one match (`Ambiguous_Element` lists the
candidates); `inspect` and `wait` accept several.

## Commands

```
dagda list
dagda inspect [SELECTOR] [--tree]
dagda capture [SELECTOR] --out FILE.png
dagda invoke  SELECTOR [--action NAME]
dagda edit    SELECTOR (--set-text TEXT | --rect X Y W H | --none) [--edit NAME] [--preview] [--revision N]
dagda input   click|double-click|right-click|move (SELECTOR | --x X --y Y) [--modifiers MODS]
dagda input   key NAME
dagda input   text STRING
dagda wait    [SELECTOR] [--text-is TEXT]
dagda doctor
dagda version
dagda verify  [DIR] [options]
```

- **inspect** prints elements exactly as the app reports them (`--tree`
  adds `clip`, `drawn` and `drawn_pixels`).
- **invoke** runs an element's action (`activate` by default) through the
  app's handler, as a click would.
- **edit** reads the element's advertised edits and current revision,
  picks the one edit that takes the argument you gave (or `--edit NAME`),
  and commits it, or previews it with `--preview`. `--revision` pins the
  base revision; a stale one is refused by the app.
- **input** sends synthetic pointer, key or text input that enters the
  app like a person's (`current_action_origin()` is `.Local`; traces mark
  it `driver_input`), and returns once the app has handled it. A pointer
  selector aims at the middle of what is painted of the element and
  checks that a press there hits it: an element scrolled or clipped out of
  view fails with `Not_Visible`, one under another with `Covered`, and
  nothing is sent. `--x`/`--y` are sent as given. Key names are those of
  the `key` verb in [scripts](scripts.md#verbs), such as `enter`, `shift+left` and
  `primary+z` (Cmd on macOS, Ctrl elsewhere). `--modifiers` on a click or
  double-click holds modifiers for that gesture only, such as `shift`,
  `ctrl+shift` or `primary` ([modifier-clicks.md](modifier-clicks.md)).
- **wait** succeeds once the app (and the element, and its text) is there.
- **capture** writes a PNG of the window or one element ([capture.md](capture.md)).
- **doctor** checks what building and running an app needs (below).
- **verify** builds an app and runs its first frame and every test script in
  light and dark, at several widths and text scales. It then checks
  accessible names and roles and clipped text, and writes one report
  ([verify.md](verify.md)).

Without `--json` the output is a short human summary. Each command uses
one connection; `--timeout SECONDS` (default 10) bounds each reply.

## Authentication

Apps started with `--auth-token-file FILE` (see
[driver-permissions.md](driver-permissions.md)) are listed with
`"auth":true`. Give `dagda` the same file with `--token-file FILE` or
`DAGDA_TOKEN_FILE`; tokens are read from the file only, never from the
command line, and never printed. `input` needs the `input` scope, which
no other scope implies and which an app with role allowlists refuses.

## Results

With `--json`, every command prints exactly one line, one JSON object:

```json
{"ok":true,"command":"invoke","app":{"pid":4242,"app":"counter","title":"Dagda — Counter","socket":"/run/user/1000/dagda/4242.sock","auth":false},
 "result":{"id":2,"action":"activate","reply":{"ok":true,"id":2,"action":"activate"}}}
```

```json
{"ok":false,"command":"invoke","app":{"pid":4242,...},
 "error":{"code":"Timeout","phase":"reply","message":"no reply within 10s (--timeout)","may_have_applied":true}}
```

`app` is `null` when no app was reached. Errors may also carry `hint`,
`candidates` (for the ambiguity errors and `No_App`), and `app_error`
(the app's own error name, such as `Stale_Revision` or `Unknown_Action`).

**`may_have_applied`** is `true` only when a request that changes the app
(invoke, edit commit, input) was sent and its outcome is unknown: the
reply timed out, the connection dropped, the command was cancelled after
sending, or input was queued but its handling could not be confirmed.
Then inspect before retrying. It is `false` whenever the request was not
sent, the app answered it (yes or no), or the command only reads.

| `phase` | What failed |
| --- | --- |
| `arguments` | the command line |
| `discover` | finding the app |
| `connect` | connecting to it |
| `auth` | authenticating |
| `resolve` | finding the element, its edit, or a point that hits it |
| `request` | sending the request |
| `reply` | waiting for or reading the reply, or confirming input |
| `app` | the app refused the request |
| `output` | writing a file |
| `doctor` | a required doctor check |

| `code` | Meaning |
| --- | --- |
| `Bad_Arguments` | the command line is wrong (exit 2) |
| `No_App`, `Ambiguous_App` | no app, or several, match the target options |
| `Connect_Failed`, `Connection_Lost` | the socket refused or closed |
| `Stale_Build` | a development build's sources changed since it was built; carries `rebuild` ([Stale builds](stale-builds.md)) |
| `Unauthorized`, `Permission_Denied` | no or wrong token; scope or allowlist refuses |
| `No_Element`, `Ambiguous_Element` | the selector matches none, or several |
| `Not_Visible`, `Covered` | a pointer selector's element cannot be hit |
| `No_Edit`, `Ambiguous_Edit` | no edit takes that argument, or several do |
| `App_Error` | the app refused; see `app_error` |
| `Timeout` | no reply, or input not handled, in time |
| `Unconfirmed` | input queued without a way to confirm it was handled |
| `Write_Failed` | the output file could not be written |
| `Cancelled` | SIGINT or SIGTERM (Ctrl+C on Windows) (exit 3) |
| `Doctor_Failed` | a required check failed |

Exit codes: **0** success, **1** the operation failed, **2** bad
arguments, **3** cancelled.

## doctor

```sh
build/dagda doctor
```

Each check reports `name`, `ok`, `required`, `detail` and, when it fails,
the `fix`: the pinned compiler from `dagda.lock` (set `DAGDA_ROOT` when
`dagda` was built from another checkout), SDL3 and FreeType (loaded at
run time, so a missing library is reported rather than fatal), a font
(`DAGDA_FONT` or the host's default list), the display, and the runtime
directory. The display check initialises SDL video with the backend you
configured: an `SDL_VIDEODRIVER` that cannot start is a failure whose fix
lists the backends this SDL offers; `dummy` and `offscreen` pass and are
noted as headless; a Linux machine with no display and nothing configured
gets a warning pointing at `SDL_VIDEODRIVER=dummy`. `doctor` exits 1 when
a required check fails, with the checks in `result`.

## An agent's loop

```sh
export DAGDA_RUNTIME_DIR=$(mktemp -d)        # private, for this session
build/counter --driver &
build/dagda wait    --app counter --wait 10 --json
build/dagda inspect --app counter --role counter.increment --json
build/dagda invoke  --app counter --role counter.increment --json
build/dagda inspect --app counter --role counter.value --json    # "text":"1"
build/dagda capture --app counter --out build/counter.png --json # then look at it
```

`tests/cli/cli_test.py` runs all of this, and every error path above,
against real app processes.
