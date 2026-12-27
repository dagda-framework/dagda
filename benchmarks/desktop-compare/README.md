# Desktop comparison on macOS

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
