# Code view 100,000-line scroll and incremental edit benchmark

Measures the read-only `dagda/codeview` widget on a 100,000-line Odin file (#409) across four workloads:

1. **Cold jump (`cold_jump`)**: jumps to the end of a freshly unlexed (`lexed_to = 0`) 100,000-line file, asserting bounded per-frame lexing (`<= 4,096` lines) and p95 frame time within the 16.67 ms budget.
2. **Steady-state scroll (`scroll`)**: jumps across fractional row offsets throughout the 100,000-line document with full syntax highlighting on every visible row.
3. **One-line incremental edit (`edit_1l`)**: replaces a single line in the middle of the 100,000-line file, asserting `relexed_lines == 1`.
4. **Unclosed block-comment edit (`edit_unclosed`)**: opens an unclosed `/*` near the top of a fully lexed 100,000-line file, asserting bounded re-lexing (`<= 256` lines) and lazy tail invalidation.

See [docs/benchmarks/code-view/README.md](../../docs/benchmarks/code-view/README.md) for the CI budget and reference numbers.

## Reproduce

```sh
python3 benchmarks/code-view/measure.py --rows 100000 --samples 101 --max-p95-ms 16.67
```

Pass `--out /tmp/code-view-samples.csv` to save the raw CSV, or `--samples 15 --max-p95-ms 16.67` for the CI gate.
