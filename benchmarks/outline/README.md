# Document outline windowing

The two builders read the same ordered list of permanent slide IDs and titles. The eager builder emits a button for every slide. The windowed builder emits buttons for the rows intersecting the viewport, including partially visible rows. The app retains the full document in both cases. This is a prototype an app can use with the existing canvas API.

## Reproduce

From a Dagda checkout with the pinned compiler installed and the native SDL3 and FreeType dependencies available, run

```sh
SDL_VIDEODRIVER=dummy ./scripts/odin.sh test benchmarks/outline -collection:dagda=. -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
python3 benchmarks/outline/measure.py /tmp/outline-samples.csv
```

Choose a new output file. The script builds with `-o:speed` and starts a separate process for each document size and builder. Each process warms up five cycles, then times 101 cycles of scrolling by a nonintegral row, resizing between 384 and 480 logical pixels high, and exchanging two neighboring rows. The 8-row outline already fits in either viewport, so scrolling exercises a clamped request there. The timer covers the change, the app builder, host frame resolution, drawing, and return from SDL's software presentation call. The count of submitted rows includes offscreen buttons visited by the host painter. The CSV also counts rows intersecting the viewport.

## Linux sample

Measured on a shared Intel i7-1270P Linux x86-64 laptop, kernel 7.2.15-4-omarchy, pinned Odin dev-2026-12-nightly:709b1cf, SDL 3.4.18 dummy video and software rendering at 1×. Other compilation jobs were active. The samples come from harness commit `c434f011d7cae0c28df12916a42dd976a73ee6e7`, built against Dagda `32f6bc8`, which used a pairwise duplicate-ID check during canvas resolution. Renderer backend, version of the resolver, available CPU, and visible row count all affect these results. This run measures CPU-side presentation in a headless window. [Raw samples](linux-samples.csv)

Frame times in milliseconds. The two values in each cell are p95 and p99, using nearest rank.

| Rows and builder | Scroll | Resize | Reorder | Median rows submitted per operation |
| --- | ---: | ---: | ---: | --- |
| 8 eager | 0.29 / 0.31 | 0.39 / 0.42 | 0.28 / 0.29 | 8 |
| 8 windowed | 0.28 / 0.29 | 0.39 / 0.42 | 0.28 / 0.29 | 8 |
| 10,000 eager | 239.17 / 373.80 | 329.67 / 343.84 | 310.17 / 343.89 | 10,000 |
| 10,000 windowed | 2.05 / 3.79 | 2.15 / 2.76 | 1.97 / 2.13 | 16 scrolling, 13 resizing or reordering |

All configurations recorded one Odin allocation per measured frame. Live application allocations for the 10,000-row outline were about 2,358 KiB eager and 476–477 KiB windowed, including the document model. The 8-row controls both held about 8 KiB. The CSV reports allocation bytes separately from count and live bytes. These counters cover the tracking allocator and exclude SDL, FreeType, GPU storage, and process overhead. The eager resolver on the measured revision performs 49,995,000 duplicate-ID comparisons for 10,000 distinct rows, in addition to submitting 10,000 buttons.

## Selection, focus, and driver access

Page Up, Page Down, Home and End navigate the document selection and scroll it into view. Tab traverses materialized buttons, and Enter activates the focused button. The document selection and keyboard focus are independent. If a scroll evicts the focused row, the host clears its focus. If it remains visible, its stable ID keeps focus across reordering, and Enter selects that row even if a page key changed the document selection.

Driver inspection lists the materialized rows. Partially visible rows report clipped bounds and can be hit only inside the viewport. An offscreen row in the windowed builder is absent from the driver frame and an invocation by its ID returns `Unknown_Object`. The app can navigate to that ID and rebuild to expose it again. Applications that need all slides to be discoverable independently of scrolling can expose a separate document-level API.
