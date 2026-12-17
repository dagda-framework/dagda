# Code view 100,000-line frame budget and benchmark

Issue #409. Measures the virtualised read-only `dagda/codeview` widget on a 100,000-line Odin file across four workloads and enforces the 60 Hz frame budget in CI.

## Budget

Every operation on a 100,000-line file must keep its **p95 frame time at or below 16.67 ms** (the 60 Hz frame budget) in `-o:speed` software rendering, enforced in `.github/workflows/linux-checks.yml` via:

```sh
python3 benchmarks/code-view/measure.py --rows 100000 --samples 15 --max-p95-ms 16.67
```

Additional invariants checked on every run:

- **`cold_jump`**: jumping from line 0 to the end of a freshly loaded (unlexed, `lexed_to = 0`) 100,000-line file advances the lexer by at most `LEX_LINES_PER_FRAME` (4,096 lines) in the first frame and draws not-yet-lexed lines plain until the host timer catches up.
- **`scroll`**: steady-state fractional-offset jumps across the 100,000-line file submit only visible + overscan elements (`~55` elements, O(visible), not O(100,000)).
- **`edit_1l`**: replacing a single line in the middle of the file re-lexes **exactly 1 line** (`relexed_lines == 1`).
- **`edit_unclosed`**: opening an unclosed `/*` block comment near line 10 of a fully lexed 100,000-line file re-lexes at most `DEFAULT_EDIT_RELEX_BUDGET` (256 lines) and pulls `doc.lexed_to` back to `line + relexed` so the remaining tail stays lazy.

## Reproduce

From the repository root with the pinned compiler installed:

```sh
python3 benchmarks/code-view/measure.py --rows 100000 --samples 101 --max-p95-ms 16.67
```

Pass `--out /tmp/code-view-samples.csv` to save the raw CSV.

## Reference sample (Apple Silicon macOS, software renderer at 1x)

Measured with `-o:speed`, `SDL_VIDEODRIVER=dummy`, `SDL_RENDER_DRIVER=software`, 800 × 500 window, 100,000 Odin lines, 5 warmup + 101 measured samples:

| Operation | Rows | Elements submitted | Frame p50 ms | Frame p95 ms | Frame p99 ms | Lex p50 µs | Max re-lexed lines | Budget (p95) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `cold_jump` | 100,000 | 53 | 1.48 | 1.62 | 1.82 | — | 4,096 | ≤ 16.67 ms |
| `scroll` | 100,000 | 55 | 2.45 | 2.53 | 2.59 | — | 0 | ≤ 16.67 ms |
| `edit_1l` | 100,000 | 55 | 1.29 | 2.24 | 2.25 | 0.67 | 1 | ≤ 16.67 ms |
| `edit_unclosed` | 100,000 | 51 | 0.81 | 0.90 | 1.08 | 36.04 | 256 | ≤ 16.67 ms |
