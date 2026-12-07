# Offscreen Fullscreen Inspection Timing Investigation (#212)

Investigation of [issue #212](https://github.com/dagda-framework/dagda/issues/212): intermittent loss of VisiDeck's Present controls (`present.previous` / `present.position`) between two separate driver inspections under `SDL_VIDEODRIVER=offscreen` and `SDL_RENDER_DRIVER=software`.

## Summary

- **No avoidable rebuild, layout, text shaping, or software render occurs in Dagda during read-only driver inspection.**
- With `DAGDA_FRAME_PROBE=true` active on the real `SDL_VIDEODRIVER=offscreen` + `SDL_RENDER_DRIVER=software` VisiDeck Present scenario at Dagda `v0.7.0` (`ec846248e652080abe5b2266fac5e9be785dca3e`):
  - A known mutating slide navigation (`click present.next`) positively increments both counters (`+1` rebuild, `+1` software present).
  - **21 mixed read-only driver requests** (`inspect`, `inspect <role>`, `tree`, `hit-test`) over the same socket dispatch path produce **`0` rebuilds and `0` software presents** (including zero independently scheduled redraws).
  - **1 single whole-frame `inspect`** produces **`0` rebuilds and `0` software presents**.
  - Waiting past VisiDeck's **1500 ms** auto-hide timer with zero driver writes produces **`+1` rebuild and `+1` software present**, after which `inspect present.previous` returns `Unknown_Role`.
- **Origin of the intermittent `Unknown_Role`:** Each sequential driver request waits up to Dagda's `16 ms` `sdl.WaitEventTimeout` poll cadence (`dagda/sdlhost/host.odin`). Across 28 separate per-role `inspect` calls in VisiDeck's `expect_slide` pattern, inspection alone takes **462.5–465.9 ms** (515.0–525.8 ms with a software screenshot, and longer under CPU contention), leaving a wide multi-frame window that can straddle VisiDeck's app-owned `1500 ms` auto-hide timer between two separate requests.
- **Consumer fix & follow-up:** Sampling **one whole-frame `inspect`** per slide drops inspection time ~18× to **24.6–26.8 ms** and makes multi-role checks atomic against the timer. For deterministic timer-driven acceptance tests without wall-clock races, see [#164](https://github.com/dagda-framework/dagda/issues/164) (driver-controlled host clock).

## Provenance & Environment

- **Dagda:** `v0.7.0` (`ec846248e652080abe5b2266fac5e9be785dca3e`)
- **VisiDeck engine (reference, unmodified):** `bc384e79d84fc13fc132b30b6309d3e5323bbae6`
- **Fixture:** `six-slides-v2.vdeck`, fullscreen Present (`1024x768`, `fullscreen=1`, `VISIDECK_PRESENT_CONTROLS_TIMEOUT_MS=1500`)
- **SDL environment:** `SDL_VIDEODRIVER=offscreen`, `SDL_RENDER_DRIVER=software`, `SDL_AUDIODRIVER=dummy`, `DAGDA_CARET_BLINK=0`

## Positive-Proof Rebuild & Present Counters (`DAGDA_FRAME_PROBE=true`)

Measured via `frame-checkpoint` on the existing `--control-stdin` + `--socket` dispatch path:

| Phase | Operations | Wall time (ms) | `delta_builds` | `delta_frames` | Notes |
| --- | --- | ---: | ---: | ---: | --- |
| Known mutation | `click present.next` | — | **+1** | **+1** | Positively proves instrumentation is live (`7 -> 8`) |
| Read-only burst | 21 mixed reads (`inspect`, `inspect <role>` ×4, `tree`, `hit-test`) | 358.46 | **0** | **0** | Zero rebuilds, zero software renders/redraws |
| Single read | 1 whole-frame `inspect` (`dagda-client`) | 18.76 | **0** | **0** | Zero rebuilds, zero software renders/redraws |
| App 1500 ms timer | Idle 1.6 s, then `inspect present.previous` | — | **+1** | **+1** | `present.previous` returns `Unknown_Role` |

## Separate Per-Role vs. Single Whole-Frame Inspection (`v0.7.0`)

| Mode | Inspect calls / slide | Inspect total (ms) | Screenshot (ms) | Total per-slide check (ms) | Atomic vs. 1500 ms timer? |
| --- | ---: | ---: | ---: | ---: | --- |
| Separate per-role (`expect_slide` pattern, 4 slides) | 28 | **462.5 – 465.9** | 49.0 – 55.6 | **515.0 – 525.8** | No (multi-frame window can straddle 1500 ms deadline) |
| Single whole-frame `inspect` (4 slides) | 1 | **24.6 – 26.8** | 49.1 – 64.2 | **76.2 – 91.9** | Yes (single-frame snapshot; ~18× less inspect time) |

## 45-Request Read-Only `inspect` Benchmark (`v0.7.0`)

| Client method | Median (ms) | Mean (ms) | p95 (ms) | Max (ms) | 45-req sum (ms) |
| --- | ---: | ---: | ---: | ---: | ---: |
| `dagda-client` subprocess (45×) | **15.74** | 15.89 | 17.51 | 20.44 | 714.93 |
| Persistent AF_UNIX socket, sequential (45×) | **15.77** | 15.73 | 16.72 | 16.97 | 707.68 |
| Persistent AF_UNIX socket, pipelined (45×) | — | **2.88 / req** | — | — | 129.51 |

Subprocess spawn overhead is negligible (`15.74 ms` vs `15.77 ms` persistent sequential); the ~16 ms per-request floor is the host event loop's `wait_ms = 16` poll cadence in `sdl.WaitEventTimeout`.

## App 1500 ms Auto-Hide Timer Isolation (3 Trials)

- `trial=0`: controls shown at `32.9 ms`, hidden at **`1519.9 ms`**
- `trial=1`: controls shown at `31.4 ms`, hidden at **`1518.5 ms`**
- `trial=2`: controls shown at `29.1 ms`, hidden at **`1521.4 ms`**

## Independent Shaping-Counter Verification (3 Offscreen Runs)

Independent instrumentation on the same `v0.7.0` (`ec846248e652080abe5b2266fac5e9be785dca3e`) + VisiDeck (`bc384e79d84fc13fc132b30b6309d3e5323bbae6`) `offscreen` + `software` scenario also tracked `shape_line_range` lookups and `shape_line_build` cache misses alongside rebuilds and draws across 3 runs (90 full read-only inspections total):

| Phase | Rebuilds | Draws | `shape_line_range` lookups | `shape_line_build` misses | Timing |
| --- | ---: | ---: | ---: | ---: | --- |
| 3 × 30 full read-only inspections (90 reads) | **0** | **0** | **0** | **0** | `~16.4–17.5 ms` / read |
| 1 full-frame inspect vs. 4 split role reads | **0** | **0** | **0** | **0** | `17.19–17.68 ms` vs. `64.83–64.89 ms` |
| App 1500 ms deadline straddle (`Unknown_Role`) | **+1** | **+1** | **+4** | **0** | — |
| Software screenshot | **0** | **+1** | **+4** | **0** | — |

## Regression Coverage

`dagda/sdlhost/readonly_inspect_test.odin` (`test_readonly_driver_inspect_does_not_rebuild_or_redraw`) runs on both `SDL_VIDEODRIVER=dummy` and `SDL_VIDEODRIVER=offscreen` + `SDL_RENDER_DRIVER=software` in CI, positively proving live build/present instrumentation on a mutating `invoke`, asserting `0` rebuilds and `0` presents across 21 mixed read-only socket requests, and verifying whole-frame atomicity vs. an app-owned hide transition (bounded by `testing.set_fail_timeout(t, 15 * time.Second)`).

Reproduce locally from the repository root:

```sh
SDL_VIDEODRIVER=dummy SDL_AUDIODRIVER=dummy \
  ./scripts/odin.sh test dagda/sdlhost -collection:dagda=. \
  -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true \
  -define:ODIN_TEST_NAMES=sdlhost.test_readonly_driver_inspect_does_not_rebuild_or_redraw

SDL_VIDEODRIVER=offscreen SDL_RENDER_DRIVER=software SDL_AUDIODRIVER=dummy \
  ./scripts/odin.sh test dagda/sdlhost -collection:dagda=. \
  -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true \
  -define:ODIN_TEST_NAMES=sdlhost.test_readonly_driver_inspect_does_not_rebuild_or_redraw
```
