# One canvas element changes: is full repaint adequate?

Issue #109 asks whether Dagda should limit layout and paint work when one canvas element changes. This report uses the [#106 editor-frame harness](../editor-frame/README.md) on the dense-slide scene. The scene has 400 filled 26 × 16 rectangles on an 800 × 500 canvas, at 1×, on the Linux SDL dummy backend with the software renderer.

**Result: keep full rebuild and repaint.**
- **Drag and colour change:** the full path's p95, from input to submitted frame, is 4.3 and 4.2 ms. That is about a quarter of a 16.7 ms (60 Hz) frame.
- **Upper bound on savings:** an ideal painter that drew only the changed shape would save at most 2.4 ms of that p95. A real incremental path would save less, needs 1.7 MB of retained state at 1× (6.5 MB at 2×), and carries a broad correctness surface.
- **Resize:** the whole canvas transform changes, so incremental painting can skip nothing.

No incremental path is proposed, so the full path stays the only path and its own reference.

## Measurements

The comparison has three interleaved rounds:
- Each round runs the unmodified build, then the upper-bound build, in fresh processes, back to back.
- Each run records 36 warmed samples per workload, after three discarded warm-ups.
- That gives **108 samples per workload per build**: 324 per build across drag, colour and resize, 648 in total.
- **Revision and flags:** `69243d3`, with `-o:speed -define:DAGDA_FRAME_PROBE=true`.
- **Machine:** an i7-1270P running Linux 7.2, SDL 3.4.18. Load average was 1.4 to 5.6.
- Raw samples, percentiles and environments for each run are in [runs/](runs/).

Percentiles are nearest-rank over all 108 samples, in milliseconds.

| Workload | Affected region | Share of window | Input p50 | Input p95 | Input p99 | Element loop p50 | Unaffected shapes p50 / p95 | Submit p50 |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| drag-shape | 34 × 16 (old and new bounds) | 0.136% | 2.620 | 4.265 | 4.409 | 0.572 | 0.568 / 0.749 | 1.943 |
| colour-only | 26 × 16 | 0.104% | 2.599 | 4.182 | 4.360 | 0.610 | 0.606 / 0.762 | 1.890 |
| resize | whole 820 × 500 window | 100% | 3.250 | 5.632 | 5.877 | 0.588 | 0.584 / 0.751 | 2.459 |

**Unaffected shapes** is `elements_ns − id1_ns`, computed per sample. It is the paint loop's time on the other 399 shapes plus traversal. Each workload made one build and resolved 400 elements; resize made two builds and resolved 800 elements. Every frame visited all 400 elements in the paint loop.

### What skipping unaffected paint could save

The element loop understates the cost of unaffected shapes. The software renderer queues fills and executes them inside `SDL_RenderPresent`. So, to bound the possible saving, the upper-bound build applies [paint-only-changed.patch](paint-only-changed.patch):
- It skips every rectangle except element 1, the one that changes. It still clears and paints the canvas sheet.
- It is measurement-only and is never committed. Its frames are deliberately incomplete.
- Its builds, resolution, hit-testing and driver state are unchanged. The harness's model, build, resolve, visit and frame checks all passed for it.

| Workload | Full p50 | Bound p50 | Full p95 | Bound p95 | p95 saved at most | Submit p50, full / bound |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| drag-shape | 2.620 | 0.572 | 4.265 | 1.841 | 2.425 | 1.943 / 0.500 |
| colour-only | 2.599 | 0.585 | 4.182 | 2.087 | 2.095 | 1.890 / 0.497 |
| resize | 3.250 | 1.292 | 5.632 | 4.066 | not achievable | 2.459 / 1.197 |

**Scope of the bound:**
- **What it is:** the most that skipping paint for unaffected shapes could save on this backend: about 2.0 ms at p50 and 2.1–2.4 ms at p95, roughly 5 µs per unaffected shape.
- **What it leaves out:**
  - **Preserving the previous frame.** SDL does not preserve the back buffer across `SDL_RenderPresent`, so an incremental painter needs a retained render target, and would copy or present it every frame.
  - **Damage tracking and clipping.** Old and new bounds, overlaps, clips and z-order have to be tracked and redrawn correctly.
  - **Resolve and build.** Those costs are unchanged.
- **Resize:** the bound row is not achievable. A transform change moves every element, so an incremental painter must repaint everything.
- **Other measurements:**
  - These numbers are for the software renderer at 1× only.
  - GPU renderers execute fills differently, and 2× quadruples the pixels per fill.
  - The #106 baseline on the same harness, recorded under load average 12–14, showed drag p95 of 5.3 ms.

### Memory an incremental path would add

The minimum for this scene:
- **A retained frame target:** 800 × 500 × 4 B = 1.60 MB at 1×, or 6.40 MB at 2×.
- **The previous frame's resolved elements, for diffing:** 400 × 88 B = 35.2 KB.
- **The previous frame's graphics:** 400 × 56 B = 22.4 KB.

That totals about **1.66 MB at 1×** and **6.46 MB at 2×**, per window. Per-element caches would add more.

## Decision

The smallest change these measurements justify is none.
- The full path is within budget: its p95 is about 26% of a 60 Hz frame on the dense slide.
- The largest possible saving is 2.4 ms, and that ignores the retained-frame and damage costs above.
- An incremental painter would need a parity suite before it could be kept. It would have to compare final pixels after motion, overlap, clipping, removal and reorder, plus driver IDs, bounds, hit tests, focus and selection. That cost isn't justified by the saving.

**When to revisit:**
- A supported backend's drag or colour p95 exceeds half a frame (8 ms).
- Slides grow toward roughly 3,000 shapes. At about 5 µs per shape, that is where unaffected paint alone would fill a 60 Hz frame on this machine.

**Better next steps,** both independent of #109:
- **Offscreen culling:** #106's outline result. Its 1,000-row outline spends 14 ms placing labels, of which 17 rows are visible.
- **Resize:** coalescing the size and pixel-size notifications that make every resize rebuild twice (two builds and 800 resolved elements per measured resize).

## Reproduce

From a checkout of this branch, on Linux x86-64 with the pinned Odin compiler and the [native prerequisites](../../first-app.md):

```sh
sh docs/benchmarks/one-element-change/reproduce.sh
```

**What it does:**
- Alternates `ROUNDS` (default 3) rounds of the full and upper-bound builds, each with `SAMPLES` (default 36) warmed samples per workload.
- Writes them to a new `OUT` directory, by default `build/one-element-change-<timestamp>`, and prints both tables.

**Safety:**
- It refuses an `OUT` that already exists, and never deletes anything.
- It applies the upper-bound patch only for its build, and reverse-applies only that patch, only while it is applied. This also happens on error or interrupt, so other edits in the checkout are untouched.
- `ROUNDS=1 SAMPLES=1` is the short correctness check.

**To summarise existing samples:**

```sh
python3 docs/benchmarks/one-element-change/analyze.py docs/benchmarks/one-element-change/runs/full-*/samples.csv \
  --compare docs/benchmarks/one-element-change/runs/bound-*/samples.csv
```

The upper-bound build passes `--define DAGDA_BENCH_PAINT_ONLY_ID1=true` through a new `scripts/benchmark-frames.py --define` option. That option is recorded in `environment.json`.

The recorded runs used an equivalent temporary hook for the extra define. That is why their `source_changes` lists `scripts/benchmark-frames.py` (and `host.odin` for the bound runs).
