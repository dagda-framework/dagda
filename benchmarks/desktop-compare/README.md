# Desktop comparison on macOS and Linux

Measures app bundles from outside, the same way for each, so the same
small app built with different desktop frameworks can be compared on one
machine (#485). No app reports its own numbers.

```sh
./scripts/odin.sh build examples/counter -collection:dagda=. -o:speed -out:build/counter
/usr/bin/python3 scripts/dagda-package.py macos --manifest examples/counter/package.json \
  --binary build/counter --out dist/macos-adhoc
python3 benchmarks/desktop-compare/measure.py --samples 10 \
  --app "dagda=dist/macos-adhoc/Dagda Counter.app" > desktop-compare.jsonl
```

Add one `--app LABEL=PATH.app` per build to compare. The web-runtime
builds are in `apps/` (see each `package.json` for its build command). Output is JSON Lines:
a `start` record with the host, a `bundle` record per app, one `sample`
record per launch and an `end` record. Medians go to stderr.

The harness opens real windows. Run it on a machine with a logged-in
desktop session and nothing else running, not over a CI job.

## What each number measures

`probe.swift` (built with `swiftc` on first run) does the measuring.

- **Launch to window (`window_s`).** From just before `open -n APP.app`
  until the window server lists as many on-screen, normal-layer windows
  larger than 1×1 owned by the app's main process as the sample asked
  for (one, unless `--windows` is given). It includes Launch Services.
  A listed window may not have painted its content yet. `process_s` is
  when the main process first appeared.
- **Idle memory (`idle_footprint_B`, `idle_rss_B`).** `--idle` seconds
  (default 5) after the window appears, summed over the process tree:
  the main process, its descendants, and every process macOS records it
  as responsible for. That last group catches web content and GPU
  processes that run as XPC services under launchd. Footprint is the
  figure Activity Monitor shows as Memory. Resident size counts shared
  pages once per process.
- **Idle CPU (`idle_cpu_s`).** User plus system CPU used by the same tree
  over `--cpu-window` seconds (default 10) with no input.
- **Bundle size.** Allocated (`du -sk`) and apparent bytes of the `.app`.

Each app gets `--warmup` unrecorded launches first (default 1). Samples
rotate the launch order so no app is always first. The app is stopped
with SIGTERM after each sample and anything left after 5 s is killed;
the record lists what was killed.

## Memory per window

`--windows 1,2,4,8` launches each app once per count, with
`BENCH_WINDOWS` set to that count, and waits for that many windows.
Each app opens that many independent counters on the same grid, four
per row, 380 by 240 points apart, so none is hidden behind another.
`examples/counter` has one window, so the sweep uses the Dagda build in
`apps/dagda`, the same counter under `sdlhost.run_multi`:

```sh
./scripts/odin.sh build benchmarks/desktop-compare/apps/dagda -collection:dagda=. -o:speed -out:build/multi-counter
/usr/bin/python3 scripts/dagda-package.py macos --manifest benchmarks/desktop-compare/apps/dagda/package.json \
  --binary build/multi-counter --out dist/bench-multi
python3 benchmarks/desktop-compare/measure.py --samples 5 --windows 1,2,4,8 \
  --app "dagda=dist/bench-multi/Dagda Multi Counter.app" --app ... > desktop-windows.jsonl
```

Each sample records `windows`. The summary adds `MiB/win`, the idle
footprint added per window over the smallest count.

## Long list

`--scene list` launches each app with `BENCH_SCENE=list`: one 480 by
640 point window holding `BENCH_ROWS` rows (default 10,000), each 32
points tall, with a line of text. `--rows 10000,100000` sweeps row
counts the way `--windows` sweeps windows. The Dagda build in
`apps/dagda` uses a virtual list (`list.odin`). The web apps load
`apps/list.html`, which `BENCH_LIST` switches between two variants:
`dom`, where every row is a DOM node, and `window`, where only the
visible rows and one each side exist, as a windowed list library
renders them. Pass the variant after the bundle path:

```sh
python3 benchmarks/desktop-compare/measure.py --scene list --samples 5 --rows 10000,100000 \
  --app "dagda=dist/bench-multi/Dagda Multi Counter.app" \
  --app "electron-dom=$ELECTRON_APP,BENCH_LIST=dom" --app "electron-window=$ELECTRON_APP,BENCH_LIST=window" \
  --app "tauri-dom=$TAURI_APP,BENCH_LIST=dom" --app "tauri-window=$TAURI_APP,BENCH_LIST=window" > desktop-list.jsonl
```

Input cannot be posted from an SSH session without an accessibility
grant, so each app scrolls itself on the same schedule, which the
harness passes in `BENCH_SCROLL_AT_MS`, `BENCH_SCROLL_MS` and
`BENCH_SCROLL_PX_S`: starting 1.5 s after the idle reading at the
latest, for `--scroll` seconds (default 5) at `--scroll-speed` points
per second (default 4000), by setting the scroll offset from elapsed
time on each frame. Each sample adds:

- **`scroll_footprint_B`**, the footprint halfway through the scroll.
  While any of these apps draws frames, macOS counts the window's
  presentation buffers as its footprint; at rest it marks them
  purgeable and stops counting them. A bare SDL3 window drawing every
  frame shows the same 50 to 100 MB.
- **`scroll_cpu_s`**, CPU from the idle reading to 1 s after the scroll
  is due to end, so it includes about 2.5 s with no scrolling.
- **`after_scroll_footprint_B`**, the footprint at that second reading.
  `idle_cpu_s` is then measured over `--cpu-window` after the scroll.

The screen must be unlocked. A locked screen occludes every window:
WebKit then reports the page hidden and stops its animation frames, so
a WKWebView app does not scroll at all, while the others keep drawing.

## Agent round trips

`agent.py` times what an agent does to a running counter, over one
persistent connection from the harness: read the value, press the
button and read until the new value shows (`press+see`), and read the
whole UI (`tree`). It also reports `ready`, from `open` until the first
read succeeds.

```sh
python3 benchmarks/desktop-compare/agent.py --samples 5 --iterations 200 \
  --dagda "dist/macos-adhoc/Dagda Counter.app" --electron "$ELECTRON_APP" > desktop-agent.jsonl
```

- **Dagda** is driven through its driver socket (`--socket`):
  `inspect` by role, `invoke` on the button (the handler a click
  reaches), and `inspect` with no role for the tree.
- **Electron** is driven through the Chrome DevTools Protocol
  (`--remote-debugging-port`), the connection tools such as Playwright
  use. `electron-script` presses by calling the button's `click()` in
  the page. `electron-input` looks up the button's centre and
  dispatches a mouse press and release, as Playwright's `click` does.
  The tree is `Accessibility.getFullAXTree`.
- **Tauri** is left out. WKWebView on macOS has no remote automation
  protocol, and Tauri's WebDriver support covers Windows and Linux only.

`--dagda` takes `LABEL=PATH.app` and can be repeated to compare two
Dagda builds in one run.

## Linux

`measure.py` and `agent.py` also run on Linux, where `linux_probe.py`
replaces `probe.swift`. Each `--app` is an executable instead of a
bundle; `SIZE=DIR` names the directory to measure as the app's size
(the Electron build is a directory, Dagda and Tauri a single file).

```sh
./scripts/odin.sh build examples/counter -collection:dagda=. -o:speed -out:build/counter
./scripts/odin.sh build benchmarks/desktop-compare/apps/dagda -collection:dagda=. -o:speed -out:build/multi-counter
(cd benchmarks/desktop-compare/apps/electron && npm ci && npm run build:linux)
(cd benchmarks/desktop-compare/apps/tauri && npm ci && npm run build:linux)
E="benchmarks/desktop-compare/apps/electron/dist/Electron Counter-linux-x64"
python3 benchmarks/desktop-compare/measure.py --samples 10 --app dagda=build/counter \
  --app "electron=$E/Electron Counter,SIZE=$E" \
  --app tauri=benchmarks/desktop-compare/apps/tauri/src-tauri/target/release/counter > linux.jsonl
```

What differs from macOS:

- **Compositor.** Every app runs in a private headless sway (one
  1920x1080 60 Hz output, no screen), so nothing opens on the desktop,
  every app gets the same output, and no window is ever occluded, so a
  locked screen does not stop web content from drawing. Wayland clients
  cannot place their own windows, so the probe moves them onto the same
  grid once they appear. Needs `sway`.
- **Process tree.** Each app starts in its own systemd user scope
  (`systemd-run --user --scope`), and the app is every process in that
  scope plus any scope its processes move to (Chromium moves its main
  process into one of its own). That includes WebKit's sandboxed web
  and network processes.
- **Memory.** `idle_footprint_B` is PSS from `/proc/PID/smaps_rollup`,
  summed over those processes: a page shared with other processes counts
  only its share. `idle_uss_B` (private pages), `idle_rss_B`,
  `idle_gpu_B` (`drm-resident-*` from each DRM file's fdinfo, once per
  client) and `idle_cgroup_memory_B` (the scopes' `memory.current`,
  which includes page cache) are recorded alongside.
- **CPU.** `usage_usec` from the scopes' `cpu.stat`, which counts every
  process the scope ever held, including exited ones.
- **Size.** Dagda and Tauri link system libraries (SDL3 and FreeType;
  WebKitGTK and GTK), which the size leaves out; Electron ships its own
  runtime.

Set `BENCH_APP_LOG=FILE` to keep each app's stdout and stderr.
