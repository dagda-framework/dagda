# Code view 100,000-line scroll and incremental edit benchmark

Measures the read-only `dagda/codeview` widget on a 100,000-line Odin file (#409):

1. **Scroll (`scroll`)**: jumps across fractional row offsets throughout the 100,000-line document, timing the scroll update, canvas rebuild (including per-line lexing of visible rows), host frame resolution, software rendering, and presentation.
2. **One-line incremental edit (`edit_1l`)**: replaces a single line in the middle of the 100,000-line file, asserts `relexed_lines == 1`, and times both incremental lexing (`lex_ns`) and the full rebuild + render frame (`frame_ns`).

## Reproduce

From the repository root with the pinned compiler installed:

```sh
python3 benchmarks/code-view/measure.py --rows 100000 --samples 101
```

Pass `--out /tmp/code-view-samples.csv` to save the raw CSV, or `--samples 15 --max-p95-ms 0` for a quick smoke check in CI.

## Reference sample (Apple Silicon macOS, software renderer at 1x)

Measured with `-o:speed`, `SDL_VIDEODRIVER=dummy`, `SDL_RENDER_DRIVER=software`, 800 × 500 window, 100,000 Odin lines, 5 warmup + 101 measured samples:

| Operation | Rows | Elements submitted | Frame p50 ms | Frame p95 ms | Frame p99 ms | Lex p50 µs | Max re-lexed lines |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `scroll` | 100,000 | 55 | 2.42 | 2.50 | 2.52 | — | 0 |
| `edit_1l` | 100,000 | 55 | 1.35 | 6.52 | 11.21 | 0.75 | 1 |

Scroll p95 (2.50 ms) stays well within the 16.67 ms 60 Hz frame budget, and a one-line edit re-lexes only that single line in under 1 µs.
