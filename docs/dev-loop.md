# The dev loop: `dagda new` and `dagda dev`

`dagda new` starts a project. `dagda dev` builds it with Dagda's pinned
compiler, runs it, and rebuilds and restarts it every time you save a
change. The window comes back where you left it, at the same size, with
whatever state the app chooses to keep.

```sh
./scripts/odin.sh build tools/dagda -collection:dagda=. -out:build/dagda   # once, in a Dagda checkout
./build/dagda new ~/src/my-app
cd ~/src/my-app
/path/to/dagda/build/dagda dev
```

## `dagda new PATH [--dagda DAGDA_CHECKOUT]`

`new` creates `PATH`, whose last component becomes the app's name: a
lowercase letter followed by lowercase letters, digits and `-`. It writes:

| File | What it is |
|------|------------|
| `dagda.json` | The manifest: `{"format":1,"name":"my-app","package":"src","dagda":"<checkout>"}` |
| `src/main.odin` | One window with File and Help menus, a greeting label, an editable name field, a Clear button and a status line. Every element has a stable ID and a dotted role (`my_app.greeting`). |
| `src/app_test.odin` | Tests for the app's model, including its dev-state round trip |
| `.github/workflows/ci.yml` | Tests, builds and renders the first frame headlessly on Linux, macOS and Windows against the Dagda commit `new` ran from |
| `README.md`, `.gitignore` | `.gitignore` ignores `build/` and `.dagda/` |

`new` refuses to write into a directory that already exists and is not
empty. When that happens, nothing is written. The Dagda checkout comes from
`--dagda`, then `DAGDA_ROOT`, then the checkout that the `dagda` executable
was built in.

## `dagda dev [DIR] [--dagda PATH] [--fresh] [--poll MS] [--opt none|minimal|size|speed] [-- APP_ARGS...]`

`dev` finds `dagda.json` in `DIR`, which defaults to `.`, or in one of its
parents. It builds the package with `-o:minimal`, starts the app, and watches
its sources for changes. Pass `--opt none` for shorter builds when testing
changes. On Linux, `dev` uses LLD when `ld.lld` is on `PATH` and watches files
with inotify. It falls back to polling when file notifications are unavailable.

- **A saved change** is built while the old app keeps running. If the build
  succeeds, `dev` asks the app to close and starts the new build. The app
  saves its state as it closes, and the new build restores it. On an
  unloaded machine the swap after the build takes about 0.1 s.
- **A failed build** prints the compiler's errors and leaves the running app
  alone. Fix the source and save again.
- **A change saved while a build runs** is built next, even if nothing is
  saved after it. `dev` always compares what is on disk with the fingerprint
  of what it last built, so this also covers a failed build whose error you
  fix before it finishes.
- **An app that exits during startup** (within 3 s, with a non-zero code)
  does not overwrite the saved state. The host saves only after the app has
  reached its first frame, so a build that crashes or fails to open its
  window leaves the last good state for the next one.
- **Ctrl+C** (or SIGTERM) reaches the app too. The app saves its state and
  exits, and `dev` exits 0. Ctrl+C is how a dev session normally ends,
  so it is not the `Cancelled` result (exit 3) that other `dagda`
  commands report when they are interrupted (docs/cli.md).
- **Arguments after `--`** go to the app unchanged, for example
  `dagda dev -- --driver` so that `dagda list` and `dagda inspect --app my-app`
  find it. Each build lands in its own slot directory
  (`.dagda/dev/slot-0/my-app`, `.dagda/dev/slot-1/my-app`), so the
  executable keeps the app's name across restarts. Two slots are needed
  because Windows cannot replace a running executable.
- `--fresh` discards the saved state before the first start. `--poll` sets
  how often the sources are checked; the default is 200 ms.

### Focus, caret and scroll across restarts

The dev state file also carries host-owned UI state (#261), restored
after the app's own `on_restore_dev_state` state has rebuilt the content
and before the first frame is presented, so the reset state is never
visible:

- the focused element, matched by stable object ID;
- the focused editable field's caret and selection (anchor and caret, so
  direction is kept), clamped to grapheme boundaries of the restored
  text when it changed in the meantime;
- scroll offsets by scroll-container ID, clamped to the new content
  size.

Elements and containers whose IDs no longer exist are skipped silently
and focus falls back to the window default. Document drafts, committed
text and undo history are not part of this: they stay with the app,
through `on_save_dev_state` / `on_restore_dev_state` as before. State
files written by older builds have no UI state and load unchanged.

### What counts as a source

`dev` watches exactly the files that `source_fingerprint` hashes, so the two
always agree. That set is every `.odin` file under the package directory,
including app-owned packages nested in it (`src/model`, imported by
`src/main.odin`). The scan skips:

- directories whose name starts with `.`, such as `.git`, `.dagda` and
  editor or tool caches;
- directories named `build`.

A build's own output therefore never looks like a change.

The scan fails closed: if any directory in the tree cannot be read, or
app directories nest more than 16 levels deep, there is no fingerprint
(`""`). `dev` then reports that it cannot read every source and retries,
and a stale-build check treats the build as not known to be fresh. Nothing outside
the package directory is watched: not the Dagda checkout, and not the
compiler's libraries.

`source_fingerprint` returns `fnv1a64:` followed by 16 hex digits. It hashes
each file's `/`-separated path relative to the package, a NUL byte, the
file's contents and another NUL byte, in byte order of path. Touching a file
without changing its contents does not change the fingerprint. Every dev
build passes the fingerprint, the package directory and the Dagda checkout
to the app as `-define:DAGDA_SOURCE_FINGERPRINT=…`,
`-define:DAGDA_SOURCE_DIR=…` and `-define:DAGDA_BUILD_ROOT=…`, so the CLI's
stale-build check (#167) can compare against them.

### One `dev` per project

`dev` holds a lock on `.dagda/dev/owner.lock` for as long as it runs: an
`fcntl` lock on Linux and macOS, an unshared handle on Windows. A second
`dagda dev` on the same project exits 1 before it reads or writes any of the
project's dev files, and names the running one's pid. Separate projects run
side by side.

The operating system releases the lock when `dev` exits for any reason, so
a crash never leaves a stale lock. If `dev` itself is killed, the app it
started keeps running until you close it.

### `--json`

`dagda new --json` and `dagda dev --json` (or `dagda --json new|dev`) print
one result object on stdout, in the envelope every `dagda` command uses:

```json
{"ok":true,"command":"new","app":null,"result":{"project":"/abs/my-app","name":"my-app","dagda":"/abs/dagda","dagda_ref":"<commit>","files":["dagda.json","src/main.odin","src/app_test.odin",".github/workflows/ci.yml","README.md",".gitignore"]}}
{"ok":true,"command":"dev","app":null,"result":{"project":"/abs/my-app","name":"my-app","stopped":"interrupt","builds":3,"failed_builds":1,"starts":2,"fingerprint":"fnv1a64:…"}}
{"ok":false,"command":"dev","app":null,"error":{"code":"Already_Running","phase":"project","message":"another `dagda dev` (pid 4242) is already running this project","may_have_applied":false,"hint":"…"}}
```

Error codes:

| Code | Exit | Meaning |
|------|------|---------|
| `Bad_Arguments` | 2 | Bad arguments, or an invalid app name |
| `Project_Exists` | 1 | `new` was given a directory that exists and is not empty |
| `No_Project` | 1 | No `dagda.json` was found |
| `No_Dagda` | 1 | No Dagda checkout was found |
| `No_Compiler` | 1 | The checkout's pinned compiler is not installed |
| `Already_Running` | 1 | Another `dev` owns the project |
| `Io_Error` | 1 | A file or directory could not be read or written |

Under `--json`, `dev` writes its log lines, the compiler's output and the
app's own stdout to stderr, so stdout holds only the result. An `--json`
after `--` belongs to the app.

## Keeping app state across restarts

The host keeps the window's position, size and maximized state by itself.
To keep anything else, set the two optional `sdlhost.App` callbacks, as
`src/main.odin` does:

```odin
save_dev_state :: proc(user_data: rawptr, out: ^[dynamic]u8) {
	app := (^App)(user_data)
	append(out, ..transmute([]u8)fmt.tprintf("%d\n%s", app.clicks, name(app)))
}

restore_dev_state :: proc(user_data: rawptr, data: []u8) {
	// parse what save_dev_state wrote; ignore anything unexpected
}

app := sdlhost.App{
	// ...
	on_save_dev_state    = save_dev_state,
	on_restore_dev_state = restore_dev_state,
}
```

The bytes are opaque to Dagda. They are stored base64-encoded in
`.dagda/dev/state.json` next to the window geometry.
`on_restore_dev_state` runs once, before the first frame. `on_save_dev_state`
runs once, when the app closes after having reached its first frame. Both
run on the host thread, and only under `dagda dev`: the host reads the
`DAGDA_DEV_STATE` and `DAGDA_DEV_STOP` environment variables, which `dev`
sets, and does nothing without them. `--snap` and `--tree` runs neither read
nor write the state. Keep the format tolerant: a restored build may be one
whose save format changed.

### Window placement

- **Size and maximized** are restored on every platform. For a maximized
  window, the saved size is the one it had before it was maximized. If the
  app has never been windowed during dev, the saved size is the one it
  opened at; it is never zero.
- **Position** is restored on Windows, macOS and X11, but only if a display
  still contains the saved point. If the monitor is gone, the window opens
  where the system puts it.
- **Wayland** gives clients no way to read or set a window's position, so
  under the Wayland video driver dev keeps only size and maximized state,
  and the compositor places the window. To keep position under Wayland, run
  the app through XWayland with `SDL_VIDEODRIVER=x11`.
- A fullscreen exit keeps the previous windowed geometry.

## Checking it

```sh
./scripts/odin.sh test tools/devloop -collection:dagda=. -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
python3 tests/devloop/dev_owner_test.py build/dagda                      # one dev per project, --json
python3 tests/devloop/scaffold_ci_test.py build/dagda                    # the generated CI's steps
python3 tests/devloop/dev_loop_test.py build/dagda build/dagda-client    # the full loop (Linux, macOS)
python3 tests/devloop/dev_cross_smoke.py --repo . --cli build/dagda --client build/dagda-client   # Windows, macOS, Linux
```
