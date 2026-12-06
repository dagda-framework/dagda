# Editor input through SDL frame submission

Run the Linux x86-64 benchmark from the repository root after installing the pinned Odin compiler and the [native prerequisites](../../first-app.md). It needs Python 3.10+, Git, and pkg-config.

```sh
python3 scripts/benchmark-frames.py
```

This builds an optimized native executable and writes `samples.csv`, `percentiles.json`, and `environment.json` to `build/frame-benchmark/`. Use `--runs 1 --samples 1` for the short correctness check. It drives the same inputs and asserts model state, caret position, builder invocations, element counts, and successful submissions. The checks use no performance thresholds.

## Workloads

Each run launches a fresh process for each scene. The first frame is the cold **host startup** sample, from entering `sdlhost.run` through the first successful `SDL_RenderPresent` return. The CSV also records process launch through receipt of that report, which includes the loader, fixture initialization, and pipe transit. OS page caches remain uncontrolled. The runner discards the first three iterations of each interaction in every process, then records 36. Three runs provide 108 warmed samples per workload.

- **Caret and text.** A focused two-paragraph editable label has a bold span and ordinary text. Left/Right moves one grapheme. One text event inserts a character at the caret, and an unmeasured backspace restores the initial content. For blink the probe schedules one 10 ms visible phase on the focused field using the real host timer, then restores the prior blink settings. The input timestamp is the due time of the transition. The sample verifies a hidden caret, a painted frame, and zero builder calls.
- **Dense canvas.** The visible 800 × 500 canvas contains 400 filled 26 × 16 rectangles. A captured SDL pointer motion moves rectangle 1 horizontally by eight pixels. A separate Space key toggles its red channel. Another sample resizes the window to 820 × 500 and lets SDL deliver the resulting window events through the production event loop. The runner observes each setup press, release and restoration before continuing.
- **Outline.** A 1,000-row app-owned outline holds read-only labels at 30-point intervals. Page Down/Up scrolls 16 rows. The builder supplies all rows at their new positions, including rows outside the viewport. This represents an unvirtualized outline.

## Reading the trace

The feature switch is `-define:DAGDA_FRAME_PROBE=true` on Linux. A normal build omits the probe code. Its instrumented host retains one armed request and fixed-size counters per host thread. The runner sends one matched input at a time. The probe emits its record after capturing the end timestamp. Here, **presented** means that SDL returned successfully from frame submission. These measurements have no display-confirmed presentation or scan-out timestamp.

| Field | Measurement |
| --- | --- |
| `input_ns` | SDL event timestamp to first submitted frame, including queueing. For blink it starts at the timer deadline. Startup starts at host entry. |
| `queue_ns` | Time to the host's first matched dispatch, or scheduling lateness for a blink. |
| `builder_ns`, `resolve_ns` | Elapsed time inside app view/canvas callbacks and core resolution respectively, summed across rebuilds before submission. |
| `draw_ns` | Host drawing and IME-area update before submission. `elements_ns` is the element paint-loop portion. `id1_ns` times element 1 within that loop. |
| `submit_ns`, `submit_cpu_ns` | Elapsed time around `SDL_RenderPresent` and Linux `CLOCK_THREAD_CPUTIME_ID` consumed on the submitting thread. Clock reads have finite overhead. |
| `builds`, `resolved`, `visited`, `frames` | Actual app builder invocations, successful core resolver output elements, element visits in the paint loop, and painted frames through first submission. |
| `builds_after_drain`, `frames_after_drain` | Independent cumulative counters from the matched input to the end of the checkpoint loop iteration, after pending SDL events, reconciliation and redraw. These include follow-on work after the first submit. |
| `styled_layouts`, `plain_labels`, `width_measures` | Calls building positioned styled text layouts, plain-label placements, and font width measurements. Width measurements include repeated substring or cluster measurements. |

The stage durations overlap where indicated. Input handling, selection reconciliation, window processing, and other host work can also contribute to elapsed time. A single resize can produce multiple events and rebuilds before the loop submits. The fixture verifies the requested size and the full resolved count for each rebuild.

## Linux release-build baseline

[Raw samples](samples.csv) · [All duration percentiles](percentiles.json) · [Exact revision and build environment](environment.json)

The baseline uses Odin's `-o:speed`, four compiler threads, and the Linux SDL dummy video backend with the software renderer. The viewport starts at 800 × 500 logical points at 1× output scale. Compilation, setup commands, verification output, and post-submission callbacks are outside the warmed interval. The release machine was shared with other builds. Percentiles use the nearest rank across all samples for the given workload. The three independent first frames per scene are kept separate from warmed interactions.

First submission in milliseconds. The stage columns show medians in the same units. **Draw** includes the element loop, and **submit CPU** is independent of elapsed submission time.

| Workload | Samples | Input p50 | Input p95 | Input p99 | Builder | Resolve | Draw | Submit elapsed | Submit CPU |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| caret-move | 108 | 1.911 | 4.407 | 5.178 | 0.000 | 0.000 | 0.121 | 1.751 | 1.735 |
| caret-blink | 108 | 2.616 | 5.149 | 7.136 | 0.000 | 0.000 | 0.129 | 1.900 | 1.836 |
| one-edit | 108 | 2.016 | 4.792 | 6.412 | 0.001 | 0.001 | 0.115 | 1.836 | 1.809 |
| drag-shape | 108 | 3.032 | 5.261 | 8.279 | 0.001 | 0.123 | 0.586 | 2.261 | 2.083 |
| colour-only | 108 | 3.030 | 5.976 | 10.105 | 0.001 | 0.122 | 0.586 | 2.284 | 2.164 |
| resize | 108 | 4.400 | 6.854 | 7.915 | 0.001 | 0.238 | 0.586 | 3.541 | 3.487 |
| scroll-outline | 108 | 19.997 | 26.281 | 30.544 | 0.009 | 0.952 | 14.052 | 4.569 | 4.395 |
| startup-text | 3 | 11.422 | 15.997 | 15.997 | 0.001 | 0.001 | 1.581 | 2.088 | 2.076 |
| startup-canvas | 3 | 11.885 | 14.094 | 14.094 | 0.001 | 0.169 | 0.908 | 1.836 | 1.767 |
| startup-outline | 3 | 34.788 | 35.432 | 35.432 | 0.010 | 1.073 | 20.522 | 3.447 | 3.418 |

### What the workloads justify

The outline placed and measured 1,000 labels to scroll 16 rows, with only 17 rows intersecting the viewport. The median element loop took 14.03 ms. Skipping offscreen label placement and drawing while retaining all rows in the semantic frame is the first paint optimization to evaluate.

Every measured blink painted once and invoked the app builder zero times, including through the post-input drain. It built three positioned styled layouts per frame. Caret movement built 4 and one character edit built 5. These counts make paragraph measurement reuse a candidate for a longer-text benchmark.

Moving the rectangle touches at most a 34 × 16 bounding box (0.136% of the window). Changing its colour affects 26 × 16 (0.104%). Both operations visited all 400 shapes. Subtracting the changed element from the element loop **per sample** gives a median of 0.567 ms for the other 399 elements plus traversal on drag and 0.564 ms on colour change. SDL can execute queued drawing during submission, so the trace assigns only the element-loop cost to individual shapes. Keep full painting as the reference for a separate comparison before taking on invalidation or cache memory.

Resize affects the canvas transform. On this backend the size and pixel-size notifications can both rebuild before the first submitted frame. Every measured resize built twice, resolved 800 elements, visited 400 in the paint loop and submitted one frame. Unlike the warmed interactions, all nine cold starts had a second paint and rebuild by the post-startup drain.
