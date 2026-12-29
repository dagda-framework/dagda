# AGENTS.md

Dagda is a native UI framework for Odin. An app declares elements with
stable IDs and semantic roles; a person clicks them in an SDL3 window
and an agent reaches the same handler through the local driver socket.

Start with [docs/first-app.md](docs/first-app.md) (the counter, step by
step) and [examples/counter/main.odin](examples/counter/main.odin) (the
same app, in the tree). An installable skill for building apps is in
[skills/dagda-app/SKILL.md](skills/dagda-app/SKILL.md).

## Build and test

Prerequisites (Python 3, curl, tar, SDL3, FreeType, a sans-serif font)
are listed per platform in
[docs/first-app.md#prerequisites](docs/first-app.md#prerequisites).
From the repository root:

```sh
bash scripts/setup-odin.sh   # pinned compiler from dagda.lock, into .tools/
mkdir -p build
./scripts/odin.sh build examples/counter -collection:dagda=. -out:build/counter
./scripts/odin.sh build examples/dagda-client -collection:dagda=. -out:build/dagda-client
SDL_VIDEODRIVER=dummy ./scripts/odin.sh test dagda -collection:dagda=.
```

`.github/workflows/linux-checks.yml` lists every other test suite and
acceptance test CI runs; run the ones near the code you touched.

## Check your work through the driver

Compiling is not checking. Start the real app on a socket and query it
from a separate `dagda-client` process. This works without a display:

```sh
SOCK_DIR=$(mktemp -d /tmp/dagda-app.XXXXXX)
SOCK=$SOCK_DIR/app.sock
SDL_VIDEODRIVER=dummy ./build/counter --socket "$SOCK" &
APP=$!
for _ in $(seq 100); do [ -S "$SOCK" ] && break; sleep 0.1; done
./build/dagda-client "$SOCK" inspect                      # every element: id, role, kind, text, bounds, actions
./build/dagda-client "$SOCK" invoke 2 activate            # same handler a click reaches
./build/dagda-client "$SOCK" inspect counter.value | grep '"text":"1"'
./build/dagda-client "$SOCK" tree | grep '"drawn":{'      # where each element is painted, and its clip
./build/dagda-client "$SOCK" capture 2 --out build/counter-button.png   # PNG of one element; omit the ID for the window
kill "$APP"; wait "$APP"                                  # exits 0 and removes its socket
rmdir "$SOCK_DIR"
```

`inspect` cannot see overlap, clipping or wrong colours, so look at the
pixels too. Any app accepts `--snap` and `--tree` to render its first
frame headlessly, write a PNG and the same tree, and exit 0, with no
display and no socket:

```sh
./build/counter --snap build/counter.png --tree build/counter.json
grep '"role":"counter.value"' build/counter.json
```

Open the PNG to look at it. For the same app state, fonts and window size, two
`--snap` runs write byte-identical PNGs, so a snapshot taken before a
change and one taken after it show exactly what moved. Details:
[docs/capture.md](docs/capture.md).

The `dagda` command ([docs/cli.md](docs/cli.md)) does the same with
discovery: start the app with `--driver` instead of a socket path, then
select apps and elements by name, role or text, wait, and read one JSON
result with stable error codes and exit codes.

`dagda-client` with no arguments prints its other commands (`hit-test`,
`edits`, `preview`, `commit`). To drive real pointer and keyboard input,
start the app with `--control-stdin` and write `click X Y`, `key NAME`,
`text STRING` or `quit` lines to its stdin, as
[examples/counter/tests/acceptance_test.py](examples/counter/tests/acceptance_test.py)
does.
Multi-window apps (`sdlhost.run_multi`) take the same flags, ops and
control lines; `"window": N` or `--window N` picks a window
([docs/multiwindow.md](docs/multiwindow.md)).

## Rules for app code

These apply to any Dagda app, whether in `examples/`, `apps/` or your
own project.

- **Stable IDs.** Each element's `Object_Id` names one thing for the
  app's lifetime: the same ID on every rebuild, resize and reorder.
  Never derive it from a loop index or position. Give it a dotted
  role (`counter.value`) that agents can find with `inspect <role>`.
- **Borrowed storage.** `View`, `Element` text and roles, and every
  slice or table passed in `sdlhost.App` are borrowed, not copied.
  A view must stay valid until the next rebuild; `App` tables until
  `sdlhost.run` returns. Keep both in fields of your app struct, as the
  counter does with `elements` and `label_buf` (`fmt.bprintf` into an
  app-owned buffer). Never return a slice of a proc-local array.
  `fmt.tprintf` in a builder is fine: the host keeps a rebuild's temp
  memory until the rebuild after next. Temp memory allocated anywhere
  else, such as in `handle`, is freed at the end of that loop pass, so
  never keep it in app state.
- **Host thread.** View and canvas builders, `handle`, and the `on_*`
  callbacks run on the host thread, which is the only writer of the
  borrowed arrays. From another thread, call only the procs documented
  as safe from any thread: `sdlhost.request_rebuild`, `request_close`
  and `request_fullscreen` in `dagda/sdlhost/rebuild.odin`. A worker
  updates the model under its own lock, then requests a rebuild; it
  never touches SDL, the borrowed arrays or other host procs. See
  [examples/worker-rebuild](examples/worker-rebuild/).
- **One handler.** A click and a driver `invoke` reach the same
  `handle` proc. Do not add an agent-only code path.

## Rules for changes to this repository

- **Pinned compiler.** Build and test with `./scripts/odin.sh`
  (`scripts/odin.ps1` on Windows), never a system `odin`. Leave
  `dagda.lock` alone unless the task is to change the compiler pin.
  That change updates every platform entry in `dagda.lock` (URL,
  sha256, version) and the `.tools/odin-<version>` path in both
  `scripts/odin.sh` and `scripts/odin.ps1`, and passes CI on Linux,
  macOS and Windows.
- **Published commands are tested.** A command in `AGENTS.md`,
  `skills/` or `docs/first-app.md` runs in `tests/docs/`. If you
  change one, run `python3 tests/docs/agent_guide_smoke.py` or
  `python3 tests/docs/first_app_smoke.py`.
- **Test files start with `#+test`.** Every `*_test.odin` under `dagda/`
  begins with that line, so apps never compile the suites.
  `tests/test-guards/check_test_guards.py` checks it in CI.
- **Features come with an example and a test.** Follow the existing
  `examples/<feature>/` plus `tests/` pattern and add the test to
  `.github/workflows/linux-checks.yml`, in the Linux job for its topic
  (`linux-text`, `linux-pixels`, `linux-controls`, `linux-tools` or
  `linux-platform`).

## Repository map

- `dagda/` core types (`element.odin`, `core.odin`), `dagda/sdlhost/`
  the SDL3 window host, `dagda/driver/` the socket driver.
- `examples/` one directory per feature, most with `tests/`.
- `docs/` feature guides; `tests/docs/` runs the published commands.
