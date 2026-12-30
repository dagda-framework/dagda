# Performance budgets in CI (#172)

Dagda tracks performance budgets in [`perf/budgets.json`](../perf/budgets.json)
and enforces a fast pull-request gate in the `linux-tools` CI job via
[`perf/check_budgets.py`](../perf/check_budgets.py).

## Why deterministic metrics + wide timing margins

GitHub's hosted runners are shared machines whose wall-clock timings routinely
vary by 20–50% from run to run. A pull-request gate that fails on small timing
wobbles quickly becomes flaky and gets ignored.

The PR gate therefore splits its checks into two categories:

1. **Deterministic and count-based metrics** (fail immediately on any regression
   past the limit):
   - **`counter_binary_bytes`** (`count`, limit = baseline + 5%): executable size
     of `examples/counter` built with CI's default flags
     (`./scripts/odin.sh build examples/counter -collection:dagda=.`).
   - **`counter_snap_elements`** (`exact`) and **`counter_snap_frames`**
     (`count`): element count and `frame_serial` from a fixed headless
     `--snap`/`--tree` of `examples/counter` (`360×180`).
   - **`gui_bench_300_snap_elements`** (`exact`) and
     **`gui_bench_300_snap_frames`** (`count`): element count and `frame_serial`
     from a fixed headless `--snap`/`--tree` of `benchmarks/gui-bench
     dashboard-300-app` (`1280×800`). Catches accidental extra elements.
   - **`gui_bench_300_scroll_rebuilds`** (`count`, limit = `<= 1`): launches
     `benchmarks/gui-bench dashboard-300-app` under `SDL_VIDEODRIVER=dummy`,
     sends a fixed burst of 20 wheel events over the 300-row table via
     `dagda-client`, confirms the scroll container moved, and counts full
     rebuilds (`paint_only == false`) versus scroll moves
     (`paint_only == true && scroll_moved == true`) in the `perf` driver op.
     This catches regressions like #515 and #516.
   - **`counter_idle_rebuilds`** (`count`, limit = `<= 0`): runs
     `examples/counter` with no input for 1.0 s after startup settles and counts
     full rebuilds in `perf`.
2. **Wide-margin timings** (3× baseline median, catching gross regressions
   without flaking on shared runners):
   - **`counter_cold_start_ms`** (`timing`, limit = 3× baseline): median of 9
     cold launches of `examples/counter` under `SDL_VIDEODRIVER=dummy` to first
     presented frame (`perf` `frame_count >= 1`).
   - **`counter_rebuild_us`** (`timing`, limit = 3× baseline): median of
     `build_us + layout_us + resolve_us` reported by `perf` across 25 activations
     of button `2` (after 5 warmup activations).

Tighter wall-clock budgets and multi-platform tracking (dedicated macOS M4,
Windows, and Linux) belong to the follow-up scheduled benchmark run rather than
the hosted PR gate.

## Running locally

From the repository root (after `bash scripts/setup-odin.sh`):

```sh
# Measure all Linux budgets and compare against perf/budgets.json
python3 perf/check_budgets.py --platform linux-x86_64

# Write full JSON results (including per-sample details)
python3 perf/check_budgets.py --platform linux-x86_64 --out-json build/perf-budget-results.json

# Run repeated calibration runs and print median + min/max spread
python3 perf/check_budgets.py --platform linux-x86_64 --repeat 5

# Run the unit tests and the deliberate slowdown test
python3 perf/tests/test_check_budgets.py
```

Note that `perf/budgets.json`'s `linux-x86_64` baselines are measured on
GitHub's `ubuntu-latest` runner; local developer machines may differ in binary
size (linker/system libraries) or timing speed.

## Updating baselines after a deliberate change

When an intentional change legitimately moves a budget (for example, adding an
element to a benchmarked example or growing a feature that increases binary
size):

1. Measure on the target platform (prefer `--repeat 5` on a matching runner so
   the baseline reflects the median and spread):
   ```sh
   python3 perf/check_budgets.py --platform linux-x86_64 --repeat 5 --update-baseline
   ```
2. Review the diff in `perf/budgets.json` and explain in your PR description why
   the baseline changed.

## Deliberate slowdown proof

[`perf/tests/test_check_budgets.py`](../perf/tests/test_check_budgets.py)
verifies both the comparison logic (pass, fail, missing metric, unknown
platform, baseline updates) and an end-to-end regression catch: it compiles
`benchmarks/gui-bench` with the test-only build flag
`-define:DAGDA_PERF_TEST_SLOWDOWN=true` (which is compiled out completely in
default builds, adding zero instructions or bytes) so the host rebuilds on
every wheel event instead of moving the frame, and asserts that
`perf/check_budgets.py` exits non-zero with `gui_bench_300_scroll_rebuilds`
marked `FAIL`.
