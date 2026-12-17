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
with inotify; on macOS, it watches sources with kqueue. It falls back to
polling when file notifications are unavailable.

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

## Timing the edit-to-present loop (#185)

Pass `--timing` to any Dagda app, or set `DAGDA_TIMING=1` in the environment,
to print one `DAGDA_TIMING` line on stderr right after the first frame is
presented (both live and headless `--snap` runs; inert when off):

```sh
DAGDA_TIMING=1 ./build/counter --snap build/counter.png
# DAGDA_TIMING video=dummy renderer=software headless=true process_start_ms=0.000 sdl_init_ms=0.656 font_init_ms=0.086 window_init_ms=0.047 dev_restore_ms=0.001 appearance_ms=1.311 first_build_ms=0.295 services_ms=0.011 first_present_ms=0.951 total_ms=3.315 spawn_to_present_ms=3.315
```

When `DAGDA_TIMING=1` is set (or `--timing` is forwarded after `--`), `dagda dev`
also sets `DAGDA_SPAWN_NS` right before spawning each build so the app reports
OS process-launch time (`process_start_ms` and `spawn_to_present_ms`), and
prints a `DAGDA_DEV_TIMING` line for the rebuild, old-process stop, and spawn
phases.

Run the benchmark script to measure the full loop on your machine:

```sh
# Real desktop window (Cocoa/Metal on macOS):
python3 scripts/bench-edit-to-present.py

# Headless (CI / non-interactive):
python3 scripts/bench-edit-to-present.py --video dummy --renderer software
```

### Measured breakdown (`examples/counter`, Apple M4)

Measured on an Apple M4 (macOS arm64, Dagda `cc41ae7`, Odin `dev-2026-12`,
`-o:minimal`, headless `SDL_VIDEODRIVER=dummy` + `SDL_RENDER_DRIVER=software`
unless noted):

| Phase | Before (`cc41ae7`) | After (#185) | Notes |
|---|---|---|---|
| Edit detection + settle | 121.3 ms | 11.7 ms | macOS kqueue (`watch_darwin.odin`) + 10 ms settle (was 200 ms poll + 25 ms settle) |
| Rebuild (`-o:minimal`) | ~965 ms | ~913–965 ms | 131 LLVM modules (`sdlhost` + `driver` + `dagda`): ~31 ms parse, ~115 ms check, ~665 ms LLVM codegen, ~101 ms `ld-link` |
| Stop previous app (`stop_ms`) | ~8–12 ms | 3.3 ms | `dev_watch_proc` polls every 2 ms (was 10 ms) |
| Spawn (`spawn_ms`) | ~1.0 ms | 1.0 ms | `os.process_start` |
| OS process start (fresh binary) | ~125 ms | ~122 ms | macOS arm64 AMFI/dyld first-exec verification on each newly linked Mach-O (warmed binary: ~6.6 ms) |
| In-process startup (`dummy` + `software`) | 7.8 ms | 6.1 ms | `font_init` 1.1 ms -> 0.27 ms; `first_build` 1.9 ms -> 1.25 ms; `first_present` ~0.6 ms |
| In-process startup (`DAGDA_FONT_SYSTEM=1`, `software`) | 11.7 ms | 5.5 ms | `font_init` 5.6 ms -> 2.7 ms (lazy CoreText cascade & fallbacks); `first_build` 4.9 ms -> 1.7 ms (lazy styled shaping faces) |
| **Total edit-to-present (dummy/software)** | **~1250 ms** | **~1120 ms** | Real Cocoa/Metal window adds native window/renderer init (confirm with `scripts/bench-edit-to-present.py`) |

Why glyph-atlas disk caching was not added: rasterizing and presenting the
counter's glyphs already takes ~0.36 ms (`first_present_ms`), less than the
I/O and validation cost of loading an on-disk cache.

### Evaluating in-process shared-library reload

Because full-executable rebuilds compile all 131 LLVM modules reachable from
`sdlhost.run()` (~913 ms) and incur macOS arm64 first-exec Mach-O verification
(~122 ms) on every edit, a process-restart loop cannot reach the 250 ms target
on current Dagda.

We prototyped compiling an app as a shared library (`-build-mode:shared`) on
the same Apple M4:

| Shared-library build | Compile + link | Fresh `dlopen` | Estimated edit-to-present (warm host) |
|---|---|---|---|
| Pure `dagda:dagda` core (no `sdlhost` import), `-o:none` | 170.3 ms (87 modules, 40 ms `ld-link`) | 42–45 ms | **~224 ms** (11 ms kqueue + 170 ms build + 42 ms `dlopen` + 1 ms rebuild/present) |
| Pure `dagda:dagda` core (no `sdlhost` import), `-o:minimal` | 192.5 ms (87 modules, 41 ms `ld-link`) | 42–45 ms | **~246 ms** |
| App importing `dagda/sdlhost` (without `run`), `-o:minimal` | 467.0 ms (161 modules, 77 ms `ld-link`) | 42–45 ms | ~521 ms |

In-process reload was **not** shipped in this change because making it safe for
ordinary Dagda apps requires an ABI split first:

1. **Duplicate host globals and runtime.** Existing apps (including
   `examples/counter`) import `dagda/sdlhost` for `current_viewport()`,
   `layout_canvas()`, and `App`. Linking `dagda/sdlhost` into both the host
   binary and the app `.dylib` duplicates package globals, `@(thread_local)`
   state (`dispatch_host`, `dispatch_in_builder`, `callback_host`), and Odin's
   `base:runtime`, breaking host callbacks and pushing compile time back to
   ~467 ms.
2. **Borrowed storage across `dlclose`.** `Frame` elements, menus, tooltips,
   and log records borrow `.rodata` string slices and procedure pointers from
   the app image. Unloading the old library while any reference survives causes
   a use-after-free; conversely, macOS and glibc retain images with TLS/ObjC
   sections across `dlclose`, leaking address space on repeated reloads.
3. **State layout drift.** Holding an in-memory `user_data` pointer across
   reloads corrupts state whenever fields are added or reordered; state still
   must pass through `on_save_dev_state` / `on_restore_dev_state`.

To reach < 250 ms in a future milestone, Dagda needs a thin host-vtable
package (pure `dagda:dagda` types plus host service function pointers) so app
`.dylib`s never import `dagda/sdlhost`, combined with a persistent `dagda-host`
process that copies borrowed frame strings and swaps libraries via serialized
dev state.

## Checking it

```sh
./scripts/odin.sh test tools/devloop -collection:dagda=. -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
python3 tests/devloop/dev_owner_test.py build/dagda                      # one dev per project, --json
python3 tests/devloop/scaffold_ci_test.py build/dagda                    # the generated CI's steps
python3 tests/devloop/dev_loop_test.py build/dagda build/dagda-client    # the full loop (Linux, macOS)
python3 tests/devloop/dev_restore_test.py build/dagda build/dagda-client # focus, caret and scroll across restarts
python3 examples/fast-reload/tests/e2e_fast_reload.py                    # timing flags + app state, focus and caret reload
python3 tests/devloop/dev_cross_smoke.py --repo . --cli build/dagda --client build/dagda-client   # Windows, macOS, Linux
```
