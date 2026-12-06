#!/usr/bin/env python3
"""Measure the same outline with all rows or only the rows touching the viewport."""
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


def summarize(rows):
    print("mode      rows operation submitted  p50 ms  p95 ms  p99 ms  allocs/frame  live KiB")
    for mode, count, op in dict.fromkeys((r["mode"], r["rows"], r["operation"]) for r in rows):
        group = [r for r in rows if (r["mode"], r["rows"], r["operation"]) == (mode, count, op)]
        times = sorted(int(r["frame_ns"]) / 1e6 for r in group)
        p95, p99 = (times[math.ceil(len(times) * q) - 1] for q in (.95, .99))
        def median(field):
            return statistics.median(int(r[field]) for r in group)
        print(f"{mode:8} {count:>5} {op:9} {median('rows_submitted'):7g} "
              f"{statistics.median(times):7.2f} {p95:7.2f} {p99:7.2f} "
              f"{median('allocs'):13g} {median('live_bytes') / 1024:9.1f}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="new raw sample CSV")
    parser.add_argument("--samples", type=int, default=101, help="frames per operation and configuration")
    args = parser.parse_args()
    if args.samples < 1:
        parser.error("--samples must be positive")
    env = {**os.environ, "SDL_VIDEODRIVER": "dummy", "SDL_RENDER_DRIVER": "software"}
    print(platform.platform())
    print(subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip())
    subprocess.run([ODIN, "version"], cwd=ROOT, check=True)
    rows = []
    with tempfile.TemporaryDirectory(prefix="dagda-outline-") as tmp:
        binary = Path(tmp) / "outline"
        subprocess.run([ODIN, "build", "benchmarks/outline", "-collection:dagda=.", "-o:speed",
                        f"-out:{binary}"], cwd=ROOT, check=True)
        for count in (8, 10_000):
            for mode in ("eager", "windowed"):
                raw = subprocess.check_output([binary, mode, str(count), str(args.samples)],
                                              cwd=ROOT, env=env, text=True, timeout=900)
                batch = list(csv.DictReader(io.StringIO(raw)))
                if len(batch) != 3 * args.samples:
                    raise ValueError(f"incomplete samples for {mode} at {count} rows")
                rows.extend(batch)
    with args.output.open("x", newline="") as stream:
        writer = csv.DictWriter(stream, fieldnames=rows[0].keys(), lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)
    summarize(rows)


if __name__ == "__main__":
    main()
