#!/usr/bin/env python3
"""Paired compile timings for #260: an app build with the dagda/ test suites
excluded by their `#+test` directive ("guarded", the shipped state) and with
the directive stripped so every *_test.odin file is parsed and type-checked
again ("with-tests", the state before #262).

Both variants are exported from the same Git revision into a scratch
directory; the only difference is the first line of each dagda/**/*_test.odin.
Each pair runs both variants back to back, alternating which goes first, and
the first pair is a warm-up that is recorded but not summarised.

    python3 docs/benchmarks/test-guards/bench.py --pairs 7 > results.jsonl
    python3 docs/benchmarks/test-guards/bench.py --summarize results.jsonl

Output is JSON Lines: one "env" record, one record per compiler run (wall
seconds plus Odin's -show-timings phases in milliseconds), and an "end"
record. --cpus pins the compiler to a CPU list with taskset (Linux) so other
load on the machine disturbs the pairs less.
"""

import argparse
import json
import os
import platform
import re
import shutil
import statistics
import subprocess
import sys
import tarfile
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
FIXTURE = "examples/paragraph-interleaving"
TIMING = re.compile(r"^\s*(Total Time|initialization|parse files|type check|LLVM API Code Gen|lld-link|ld-link|link)\s*-\s*([0-9.]+) ms", re.M)


def odin_path() -> Path:
    lock = json.loads((ROOT / "dagda.lock").read_text())
    key = {"Linux": "linux-amd64", "Darwin": "macos-arm64", "Windows": "windows-amd64"}[platform.system()]
    entry = lock["platforms"][key]
    exe = "odin.exe" if os.name == "nt" else "odin"
    path = ROOT / ".tools" / f"odin-{entry['version']}" / exe
    if not path.exists():
        sys.exit(f"{path} is missing: run scripts/setup-odin.sh first")
    return path


def export(revision: str, dest: Path) -> None:
    dest.mkdir(parents=True)
    archive = subprocess.run(["git", "archive", "--format=tar", revision], cwd=ROOT, check=True, capture_output=True).stdout
    tmp = dest.parent / (dest.name + ".tar")
    tmp.write_bytes(archive)
    with tarfile.open(tmp) as tar:
        tar.extractall(dest, filter="data")
    tmp.unlink()


def strip_guards(tree: Path) -> int:
    stripped = 0
    for path in sorted((tree / "dagda").rglob("*_test.odin")):
        lines = path.read_text().splitlines(keepends=True)
        if lines and lines[0].strip() == "#+test":
            path.write_text("".join(lines[1:]))
            stripped += 1
    return stripped


def run(odin: Path, tree: Path, mode: str, out: Path, cpus: str | None) -> dict:
    cmd = [str(odin), mode, FIXTURE, "-collection:dagda=.", "-thread-count:4", "-show-timings"]
    if mode == "build":
        cmd += ["-o:minimal", f"-out:{out}"]
    if cpus:
        cmd = ["taskset", "-c", cpus, *cmd]
    start = time.monotonic()
    done = subprocess.run(cmd, cwd=tree, capture_output=True, text=True)
    wall = time.monotonic() - start
    if done.returncode != 0:
        sys.exit(f"{' '.join(cmd)} failed:\n{done.stdout}{done.stderr}")
    phases = {name: float(ms) for name, ms in TIMING.findall(done.stdout + done.stderr)}
    return {"wall_s": round(wall, 4), "phases_ms": phases}


def summarize(path: Path) -> None:
    rows = [json.loads(line) for line in path.read_text().splitlines() if line.strip()]
    runs = [r for r in rows if r.get("kind") == "run" and r["pair"] > 0]
    print("| Operation | Measure | With tests | Guarded | Change |")
    print("| --- | --- | ---: | ---: | ---: |")
    for op in ("check", "build"):
        for label, get in (("wall s", lambda r: r["wall_s"]),
                           ("type check ms", lambda r: r["phases_ms"].get("type check")),
                           ("parse ms", lambda r: r["phases_ms"].get("parse files"))):
            vals = {}
            for variant in ("with-tests", "guarded"):
                xs = [get(r) for r in runs if r["operation"] == op and r["variant"] == variant and get(r) is not None]
                vals[variant] = statistics.median(xs) if xs else None
            a, b = vals["with-tests"], vals["guarded"]
            if a is None or b is None:
                continue
            print(f"| {op} | {label} median | {a:.3f} | {b:.3f} | {100 * (b - a) / a:+.1f}% |")
    pairs = sorted({r["pair"] for r in runs})
    deltas = []
    for p in pairs:
        w = [r["wall_s"] for r in runs if r["pair"] == p and r["operation"] == "check" and r["variant"] == "with-tests"]
        g = [r["wall_s"] for r in runs if r["pair"] == p and r["operation"] == "check" and r["variant"] == "guarded"]
        if w and g:
            deltas.append(g[0] - w[0])
    faster = sum(1 for d in deltas if d < 0)
    print(f"\ncheck: guarded faster in {faster} of {len(deltas)} measured pairs; median paired difference {statistics.median(deltas):+.3f} s")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--revision", default="HEAD")
    ap.add_argument("--pairs", type=int, default=7, help="pairs including the warm-up pair 0")
    ap.add_argument("--cpus", default=None, help="taskset CPU list, for example 0-3")
    ap.add_argument("--scratch", default=None)
    ap.add_argument("--summarize", type=Path, default=None)
    args = ap.parse_args()
    if args.summarize:
        summarize(args.summarize)
        return 0
    odin = odin_path()
    rev = subprocess.run(["git", "rev-parse", args.revision], cwd=ROOT, check=True, capture_output=True, text=True).stdout.strip()
    scratch = Path(tempfile.mkdtemp(prefix="dagda-test-guards-", dir=args.scratch))
    try:
        trees = {"guarded": scratch / "guarded", "with-tests": scratch / "with-tests"}
        for tree in trees.values():
            export(rev, tree)
        stripped = strip_guards(trees["with-tests"])
        test_files = sorted((trees["guarded"] / "dagda").rglob("*_test.odin"))
        # "<path>/odin version dev-..." without the local path.
        version = subprocess.run([str(odin), "version"], capture_output=True, text=True).stdout.strip().rsplit(" version ", 1)[-1]
        print(json.dumps({"kind": "env", "revision": rev, "fixture": FIXTURE, "odin": version,
                          "system": platform.platform(), "machine": platform.machine(), "cpus": args.cpus,
                          "logical_cpus": os.cpu_count(), "test_files": len(test_files), "stripped": stripped,
                          "test_lines": sum(len(p.read_text().splitlines()) for p in test_files)}), flush=True)
        if stripped != len(test_files):
            sys.exit(f"stripped {stripped} of {len(test_files)} test files: some lack #+test on their first line")
        for pair in range(args.pairs):
            order = ["with-tests", "guarded"] if pair % 2 == 0 else ["guarded", "with-tests"]
            for variant in order:
                for mode in ("check", "build"):
                    out = scratch / f"bench-{variant}{'.exe' if os.name == 'nt' else ''}"
                    rec = run(odin, trees[variant], mode, out, args.cpus)
                    print(json.dumps({"kind": "run", "pair": pair, "warmup": pair == 0, "variant": variant,
                                      "operation": mode, **rec}), flush=True)
        print(json.dumps({"kind": "end", "pairs": args.pairs}), flush=True)
    finally:
        shutil.rmtree(scratch, ignore_errors=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
