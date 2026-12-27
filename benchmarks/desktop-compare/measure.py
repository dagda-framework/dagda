#!/usr/bin/env python3
"""Launch app bundles in turn and measure each from outside. Emit one JSON record per line.

    python3 benchmarks/desktop-compare/measure.py --app dagda=dist/Counter.app --app other=path/Other.app
    python3 benchmarks/desktop-compare/measure.py --windows 1,2,4,8 --app ...

Every bundle is measured the same way by probe.swift: launch until its windows
are on screen, idle memory and CPU of the whole process tree, and bundle size.
With --windows, each app is launched with BENCH_WINDOWS set to each count in
turn and must open that many windows.
"""
import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import platform
import statistics
import subprocess
import sys
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]


def emit(out, **record):
    out.write(json.dumps(record, separators=(",", ":")) + "\n")
    out.flush()


def probe(binary, *args):
    result = subprocess.run([str(binary), *map(str, args)], capture_output=True, text=True)
    if result.returncode != 0:
        raise RuntimeError(f"probe {' '.join(map(str, args))}: {result.stderr.strip()}")
    return json.loads(result.stdout)


def build_probe(out_dir):
    out_dir.mkdir(parents=True, exist_ok=True)
    binary = out_dir / "desktop-compare-probe"
    subprocess.run(["swiftc", "-O", str(HERE / "probe.swift"), "-o", str(binary)], check=True)
    return binary


def bundle_size(app):
    allocated = int(subprocess.check_output(["du", "-sk", str(app)], text=True).split()[0]) * 1024
    apparent = sum(p.stat().st_size for p in app.rglob("*") if p.is_file() and not p.is_symlink())
    return dict(bundle_allocated_B=allocated, bundle_apparent_B=apparent)


def host():
    def sysctl(key):
        return subprocess.check_output(["sysctl", "-n", key], text=True).strip()

    displays = subprocess.run(["system_profiler", "SPDisplaysDataType", "-json"], capture_output=True, text=True)
    return dict(
        macos=platform.mac_ver()[0],
        cpu=sysctl("machdep.cpu.brand_string"),
        memory_B=int(sysctl("hw.memsize")),
        logical_cpus=os.cpu_count(),
        load_avg=os.getloadavg(),
        displays=json.loads(displays.stdout or "{}").get("SPDisplaysDataType", []),
        swiftc=subprocess.check_output(["swiftc", "--version"], text=True, stderr=subprocess.STDOUT).splitlines()[0],
    )


def sample(binary, label, app, windows, idle_s, cpu_window_s, timeout_s):
    launched = probe(binary, "launch", app, timeout_s, windows)
    pid = launched["pid"]
    try:
        time.sleep(idle_s)
        first = probe(binary, "tree", pid)
        time.sleep(cpu_window_s)
        second = probe(binary, "tree", pid)
    finally:
        stopped = probe(binary, "stop", pid)
    return dict(
        app=label,
        windows=windows,
        process_s=round(launched["process_s"], 6),
        window_s=round(launched["window_s"], 6),
        idle_footprint_B=first["footprint_B"],
        idle_rss_B=first["rss_B"],
        idle_processes=len(first["processes"]),
        idle_cpu_s=round(second["cpu_s"] - first["cpu_s"], 6),
        cpu_window_s=cpu_window_s,
        responsible_lookup=first["responsible_lookup"],
        processes=first["processes"],
        killed_after_sigterm=stopped["killed"],
    )


def summary(records, labels, counts):
    rows = []
    for label in labels:
        base = None
        for n in counts:
            rs = [r for r in records if r["app"] == label and r["windows"] == n]
            med = lambda k: statistics.median(r[k] for r in rs)
            fp = med("idle_footprint_B") / 2**20
            if n == counts[0]:
                base = (n, fp)
            extra = f"{(fp - base[1]) / (n - base[0]):>9.1f}" if n != base[0] else f"{'':>9}"
            rows.append(
                f"{label:<16} {n:>4} {med('window_s') * 1000:>9.1f} {fp:>10.1f} "
                f"{med('idle_rss_B') / 2**20:>8.1f} {med('idle_cpu_s') * 1000:>9.1f} {med('idle_processes'):>6.0f} {extra}"
            )
    head = f"{'app':<16} {'wins':>4} {'window ms':>9} {'footprint':>10} {'rss MiB':>8} {'cpu ms':>9} {'procs':>6} {'MiB/win':>9}"
    return "\n".join([head, *rows])


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--app", action="append", required=True, metavar="LABEL=PATH.app")
    parser.add_argument("--samples", type=int, default=10)
    parser.add_argument("--windows", default="1", help="comma-separated window counts, such as 1,2,4,8")
    parser.add_argument("--warmup", type=int, default=1, help="unrecorded launches of each app first")
    parser.add_argument("--idle", type=float, default=5.0, help="seconds after the window appears before reading memory")
    parser.add_argument("--cpu-window", type=float, default=10.0, help="seconds of idle CPU to measure")
    parser.add_argument("--timeout", type=float, default=30.0)
    parser.add_argument("--settle", type=float, default=2.0, help="seconds between launches")
    parser.add_argument("--build-dir", type=Path, default=ROOT / "build")
    args = parser.parse_args()
    if sys.platform != "darwin":
        parser.error("this harness measures macOS app bundles")

    apps = []
    for spec in args.app:
        label, _, path = spec.partition("=")
        app = Path(path).resolve()
        if not label or not (app / "Contents/Info.plist").is_file():
            parser.error(f"--app {spec}: expected LABEL=PATH.app")
        apps.append((label, app))

    try:
        counts = sorted({int(n) for n in args.windows.split(",")})
    except ValueError:
        parser.error(f"--windows {args.windows}: expected counts such as 1,2,4,8")
    if not counts or counts[0] < 1:
        parser.error("--windows: counts start at 1")

    out = sys.stdout
    binary = build_probe(args.build_dir)
    rev = subprocess.run(["git", "rev-parse", "HEAD"], cwd=ROOT, capture_output=True, text=True).stdout.strip()
    emit(out, type="start", time=datetime.now(timezone.utc).isoformat(), dagda_revision=rev, host=host(),
         samples=args.samples, warmup=args.warmup, idle_s=args.idle, cpu_window_s=args.cpu_window,
         window_counts=counts)
    for label, app in apps:
        emit(out, type="bundle", app=label, path=str(app), **bundle_size(app))

    for _ in range(args.warmup):
        for label, app in apps:
            sample(binary, label, app, counts[-1], 0.5, 0.1, args.timeout)
            time.sleep(args.settle)

    records = []
    runs = [(label, app, n) for n in counts for label, app in apps]
    for i in range(args.samples):
        # Rotate the order so no app or count always runs first or last.
        order = runs[i % len(runs):] + runs[: i % len(runs)]
        for label, app, n in order:
            r = sample(binary, label, app, n, args.idle, args.cpu_window, args.timeout)
            r.update(type="sample", index=i, load_avg=os.getloadavg())
            emit(out, **r)
            records.append(r)
            time.sleep(args.settle)

    emit(out, type="end", time=datetime.now(timezone.utc).isoformat())
    print("\nMedians (footprint and rss in MiB, summed over the process tree;"
          " MiB/win is the footprint added per window over the smallest count)", file=sys.stderr)
    print(summary(records, [label for label, _ in apps], counts), file=sys.stderr)


if __name__ == "__main__":
    main()
