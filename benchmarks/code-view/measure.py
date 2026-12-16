#!/usr/bin/env python3
"""Benchmark scrolling a 100,000-line highlighted file and 1-line incremental edits (#409)."""
import argparse
import csv
import io
import math
import os
import platform
import statistics
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
ODIN = ROOT / "scripts/odin.sh"


def percentile(sorted_vals, q):
    idx = max(0, min(len(sorted_vals) - 1, math.ceil(len(sorted_vals) * q) - 1))
    return sorted_vals[idx]


def summarize(rows):
    print("operation  rows  submitted  p50 ms  p95 ms  p99 ms  lex p50 us  max_relexed")
    for op in dict.fromkeys(r["operation"] for r in rows):
        group = [r for r in rows if r["operation"] == op]
        ms = sorted(int(r["frame_ns"]) / 1e6 for r in group)
        lex_us = sorted(int(r["lex_ns"]) / 1e3 for r in group)
        max_relexed = max(int(r["relexed_lines"]) for r in group)
        med_sub = statistics.median(int(r["elements_submitted"]) for r in group)
        print(
            f"{op:9} {int(group[0]['rows']):>6} {med_sub:10g} "
            f"{statistics.median(ms):7.2f} {percentile(ms, 0.95):7.2f} {percentile(ms, 0.99):7.2f} "
            f"{statistics.median(lex_us):11.2f} {max_relexed:12d}"
        )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rows", type=int, default=100_000, help="file line count")
    parser.add_argument("--samples", type=int, default=101, help="samples per operation")
    parser.add_argument("--out", type=Path, default=None, help="optional CSV output path")
    parser.add_argument("--max-p95-ms", type=float, default=16.67, help="scroll p95 frame budget in ms (0 to skip)")
    args = parser.parse_args()

    env = {**os.environ, "SDL_VIDEODRIVER": "dummy", "SDL_RENDER_DRIVER": "software", "SDL_AUDIODRIVER": "dummy"}
    print(platform.platform())
    print(subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip())
    subprocess.run([str(ODIN), "version"], cwd=ROOT, check=True)

    with tempfile.TemporaryDirectory(prefix="dagda-codeview-bench-") as tmp:
        binary = Path(tmp) / "code-view-bench"
        subprocess.run(
            [str(ODIN), "build", "benchmarks/code-view", "-collection:dagda=.", "-o:speed", f"-out:{binary}"],
            cwd=ROOT,
            check=True,
        )
        raw = subprocess.check_output(
            [str(binary), str(args.rows), str(args.samples)],
            cwd=ROOT,
            env=env,
            text=True,
            timeout=300,
        )
    rows = list(csv.DictReader(io.StringIO(raw)))
    if len(rows) != 2 * args.samples:
        raise ValueError(f"expected {2 * args.samples} rows, got {len(rows)}")
    if args.out is not None:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        with args.out.open("w", newline="") as stream:
            writer = csv.DictWriter(stream, fieldnames=rows[0].keys(), lineterminator="\n")
            writer.writeheader()
            writer.writerows(rows)
    summarize(rows)

    edit_rows = [r for r in rows if r["operation"] == "edit_1l"]
    assert all(int(r["relexed_lines"]) == 1 for r in edit_rows), "1-line edit touched more than 1 line"
    if args.max_p95_ms > 0:
        scroll_ms = sorted(int(r["frame_ns"]) / 1e6 for r in rows if r["operation"] == "scroll")
        p95 = percentile(scroll_ms, 0.95)
        if p95 > args.max_p95_ms:
            raise SystemExit(f"FAIL: scroll p95 {p95:.2f} ms exceeded {args.max_p95_ms:.2f} ms budget")


if __name__ == "__main__":
    main()
