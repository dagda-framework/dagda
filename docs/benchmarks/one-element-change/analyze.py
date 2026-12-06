#!/usr/bin/env python3
"""Summarize one-element-change work from editor-frame samples (issue #109).

Reads samples.csv files written by scripts/benchmark-frames.py and prints,
per canvas workload: the affected region, nearest-rank p50/p95 input-to-submit
time, the element paint loop, the time spent on the other 399 shapes
(elements_ns - id1_ns, per sample; unaffected for drag and colour, moved by
resize), and that as a fraction of the frame. With --compare, it also reports
the p50/p95 difference against a second sample set (for example the
paint-only-changed skip build). That difference is an optimistic comparison
for skipping those draw calls on this fixture, not a hard bound.

    python3 docs/benchmarks/one-element-change/analyze.py docs/benchmarks/editor-frame/samples.csv
    python3 docs/benchmarks/one-element-change/analyze.py full-*.csv --compare bound-*.csv
"""
import argparse
import csv
import math
from collections import defaultdict

VIEW = 800 * 500
# Changed pixels per workload, from the fixture geometry
# (tests/benchmarks/editor-frame/main.odin): a 26x16 rectangle moved 8 px
# horizontally, the same rectangle recoloured, and a window resize that
# changes the canvas transform for every element.
REGION = {
    "drag-shape": (34 * 16, VIEW, "34 x 16 (old and new bounds)"),
    "colour-only": (26 * 16, VIEW, "26 x 16"),
    "resize": (820 * 500, 820 * 500, "whole 820 x 500 window (transform)"),
}


def pct(values, p):
    ordered = sorted(values)
    return ordered[math.ceil(len(ordered) * p / 100) - 1]


def load(paths):
    groups = defaultdict(list)
    for path in paths:
        with open(path, newline="") as f:
            for row in csv.DictReader(f):
                if row["workload"] in REGION and row["ok"] == "true":
                    groups[row["workload"]].append(row)
    return groups


def ms(ns):
    return f"{ns / 1e6:.3f}"


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("samples", nargs="+", help="samples.csv files for the full path")
    ap.add_argument("--compare", nargs="+", help="samples.csv files for the skip build")
    args = ap.parse_args()
    groups = load(args.samples)
    print("| Workload | Samples | Affected region | Share of window | Input p50 | Input p95 | Element loop p50 | Other shapes p50 | Other shapes p95 | Other shapes / input (median) | Submit p50 |")
    print("| --- | ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
    for name in REGION:
        rows = groups.get(name, [])
        if not rows:
            continue
        inp = [int(r["input_ns"]) for r in rows]
        loop = [int(r["elements_ns"]) for r in rows]
        other = [int(r["elements_ns"]) - int(r["id1_ns"]) for r in rows]
        share = sorted(o / i for o, i in zip(other, inp))
        submit = [int(r["submit_ns"]) for r in rows]
        px, view, label = REGION[name]
        print(f"| {name} | {len(rows)} | {label} | {100 * px / view:.3f}% | {ms(pct(inp, 50))} | {ms(pct(inp, 95))} | "
              f"{ms(pct(loop, 50))} | {ms(pct(other, 50))} | {ms(pct(other, 95))} | {100 * share[len(share) // 2]:.1f}% | {ms(pct(submit, 50))} |")
    if args.compare:
        other_groups = load(args.compare)
        print()
        print("| Workload | Full p50 | Skip p50 | Full p95 | Skip p95 | p95 difference | Submit p50 full / skip |")
        print("| --- | ---: | ---: | ---: | ---: | ---: | ---: |")
        for name in REGION:
            a, b = groups.get(name, []), other_groups.get(name, [])
            if not a or not b:
                continue
            ia, ib = [int(r["input_ns"]) for r in a], [int(r["input_ns"]) for r in b]
            sa, sb = [int(r["submit_ns"]) for r in a], [int(r["submit_ns"]) for r in b]
            print(f"| {name} | {ms(pct(ia, 50))} | {ms(pct(ib, 50))} | {ms(pct(ia, 95))} | {ms(pct(ib, 95))} | "
                  f"{ms(pct(ia, 95) - pct(ib, 95))} | {ms(pct(sa, 50))} / {ms(pct(sb, 50))} |")


if __name__ == "__main__":
    main()
