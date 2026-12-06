# Reusing paragraph layout

Dagda caches measured grapheme advances and ascenders in the SDL host. On a warm 128-paragraph document, typing in a paragraph or resizing its styled prefix remeasures one paragraph. Recoloring it or moving the caret remeasures zero. The previous host measured all 128 paragraphs on each of five to seven layout passes per input.

## Measurements

The table gives median milliseconds from input to software present across 36 warm samples per operation and variant. The span lookup column isolates a smaller change that resolves style again only at a span boundary. The cached timing uses that same lookup with the paragraph cache enabled. Each [raw sample](linux-samples.csv) records elapsed time, allocation calls, total requested bytes and paragraph measurements. Each process also records its cold first frame.

| Input | Original ms | Span lookup ms | With cache ms | Paragraphs measured, original → cache | Allocation calls, original → cache |
| --- | ---: | ---: | ---: | ---: | ---: |
| Typing | 84.27 | 66.55 | 58.47 | 896 → 1 | 81 → 83 |
| Color | 75.02 | 63.23 | 57.65 | 640 → 0 | 57 → 57 |
| Size | 75.23 | 62.32 | 56.46 | 640 → 1 | 57 → 57 |
| Caret | 24.20 | 11.56 | 6.19 | 640 → 0 | 55 → 55 |

Keep the cache. Adding the cache to span lookup reduced median latency by 5.37 ms on caret movement and 8.08 ms on typing. All three runs showed the same direction for every warm operation. A caret move still assembles five positioned layouts and requests 190,080 bytes of temporary storage. Each timed rebuild also validates all 128 spans.

The cold frame paid for admission with 407 allocation calls and 383,366 requested bytes, compared with 146 calls and 249,222 bytes on the original. Its three cached frame times were 120.17, 59.41, and 54.60 ms. Warm typing used two additional allocations to replace the edited paragraph's copy and cluster array. The other warm operations added no allocation calls.

## Reproduce on Linux

Install the pinned compiler with `bash scripts/setup-odin.sh` and the repository's SDL3, FreeType, and font dependencies. Run from the repository root.

```sh
benchmarks/paragraph-layout/run.sh > samples.csv
```

The published run used `DAGDA_BENCH_CPU=12` to pin benchmark processes to one efficiency core of an Intel Core i7-1270P. It used Linux x86-64, Odin dev-2026-12-nightly `709b1cf`, SDL 3.4.18, the software renderer on SDL dummy, and Liberation Sans. The host was shared and its clock speed was unmanaged. The script builds both executables with `-o:speed` and disables the test runner's tracking allocator. It instruments the original host from `bf58dd3` (#102) with one paragraph counter and uses the same benchmark fixture for all three variants. The published span-lookup and cache binaries used `f060afd`. A later fix to allocation failure during font setup runs before these timers start.

Each process opens a hidden 640 × 360 window and focuses one multiline canvas label. Its 128 different hard-break paragraphs each have a nine-byte bold, 18-point prefix in a validated style span. Input targets paragraph 65. The process records its initial frame, warms three cycles, and records 12 cycles of four operations. Each variant runs in three fresh processes, rotating their order across runs.

- **Typing** dispatches SDL `TEXT_INPUT` with one ASCII character in the middle paragraph. The app clones the new text and adjusts the later spans, then Dagda rebuilds and restores the caret.
- **Color** changes the middle prefix between two colors and calls the host rebuild path.
- **Size** alternates that same prefix between 18 and 22 points and calls the host rebuild path.
- **Caret** dispatches SDL Left, returning across the newly inserted character. Its text and style runs remain valid.

The warm timer starts immediately before dispatch or style mutation. It ends after selection synchronization and `host_present`, including painting, scroll/IME updates, and return from `SDL_RenderPresent`. The initial sample starts before the first frame rebuild and includes initial focus, caret placement, and the first software present. Window creation, font discovery, OS event delivery, event queue waits, external driver round trips, compositor presentation, and display scanout are outside these intervals.

A paragraph counts once per layout pass if at least one committed grapheme needs a fresh advance, or if the pass measures its transient IME line. Separate prefix-width queries for the caret and hit testing are outside this count. The host still assembles positioned lines and paint runs each pass. The allocation columns count successful, positive-size allocate and resize requests made through the Odin context allocator, including the requested size of resizes. Those bytes describe allocation traffic. SDL, FreeType, the process allocator's internal overhead, and RSS have separate accounting.

## Lifetime and correctness

The host copies each admitted paragraph's UTF-8 bytes and caches cluster ends and font metrics at relative offsets. A change to those bytes replaces the entry. Face and point size are checked against the resolved style for each cluster, including canvas zoom and label defaults. Overlapping span colors, underline, alignment, field width, selection, and vertical placement are resolved against the live frame. A new font face clears both intrinsic metrics and rasterized glyphs. A composing line measures its live preedit and selection replacement directly. Other paragraphs can continue using their cache.

Each font admits four styled fields, up to their first 256 paragraphs, up to 512 UTF-8 bytes per paragraph. Additional fields and oversized inputs use fresh layout. Removing a field or truncating its text releases the corresponding entries on frame rebuild. The worst-case owned payload is 8.5 MiB of text and cluster data, plus at most 32 KiB of paragraph descriptors on a 64-bit host. The sample deck's final cache owns about 128 KiB including those descriptors. The font releases it on teardown.

The memory-checked SDL tests compare every painted pixel, a grid of pointer hits, caret coordinates, and SDL's IME candidate rectangle and cursor with fresh layout at 1× and 2×. Cases cover a backward multiline selection, CJK fallback, combining marks, an in-place edit, overlapping paint spans, zoom, width, font size, alignment, a cross-paragraph preedit and cancellation, and switching to read-only label defaults. Further checks cover field and paragraph limits, removal, partial allocation and retry, changing fallback faces and replacing primary style variants across allocator scopes.
