#!/usr/bin/env python3
"""Run gui-bench style workloads on Dagda (30-row & 3000-row dashboard, 1M-row virtual scroll)."""
import argparse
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


def run_mode(binary: Path, mode: str, samples: int, env: dict):
    proc = subprocess.Popen(
        [str(binary), mode, str(samples)],
        cwd=ROOT,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    stdout_chunks = []
    stderr_chunks = []
    assert proc.stdout is not None and proc.stderr is not None
    out = proc.stdout.read()
    err = proc.stderr.read()
    _, status, rusage = os.wait4(proc.pid, 0)
    if not os.WIFEXITED(status) or os.WEXITSTATUS(status) != 0:
        raise RuntimeError(f"{mode} failed (status={status}):\n{err}\n{out}")

    meta = {}
    ops = {}
    rss_bytes = 0
    for line in out.splitlines():
        parts = line.split(",")
        if parts[0] == "meta":
            for kv in parts[1:]:
                k, v = kv.split("=", 1)
                meta[k] = v
        elif parts[0] == "sample":
            op = parts[1]
            ns = int(parts[3])
            ops.setdefault(op, []).append(ns / 1e6)
        elif parts[0] == "rss":
            rss_bytes = int(parts[1])

    cpu_s = rusage.ru_utime + rusage.ru_stime
    return {
        "meta": meta,
        "ops": ops,
        "rss_bytes": rss_bytes,
        "cpu_s": cpu_s,
        "maxrss_kib": rusage.ru_maxrss,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--backend", choices=("software", "native"), default="software")
    parser.add_argument("--samples", type=int, default=60)
    parser.add_argument("--scroll-frames", type=int, default=180, help="frames for 1M-row scroll (180 = 3s @ 60 Hz)")
    args = parser.parse_args()

    env = dict(os.environ)
    if args.backend == "software":
        env["SDL_VIDEODRIVER"] = "dummy"
        env["SDL_RENDER_DRIVER"] = "software"
        env["SDL_AUDIODRIVER"] = "dummy"

    print(f"Host: {platform.platform()} ({platform.processor() or platform.machine()})")
    rev = subprocess.check_output(["git", "rev-parse", "--short", "HEAD"], cwd=ROOT, text=True).strip()
    odin_ver = subprocess.check_output([str(ODIN), "version"], cwd=ROOT, text=True).strip()
    print(f"Dagda: {rev} | {odin_ver} | backend={args.backend}")

    with tempfile.TemporaryDirectory(prefix="dagda-guibench-") as tmp:
        binary = Path(tmp) / "gui-bench"
        subprocess.run(
            [str(ODIN), "build", "benchmarks/gui-bench", "-collection:dagda=.", "-o:speed", f"-out:{binary}"],
            cwd=ROOT,
            check=True,
        )
        bin_mb = binary.stat().st_size / 1e6
        print(f"Binary size (-o:speed): {bin_mb:.2f} MB\n")

        r30 = run_mode(binary, "dashboard-30", args.samples, env)
        r3000 = run_mode(binary, "dashboard-3000", max(20, args.samples // 2), env)
        r3000v = run_mode(binary, "dashboard-3000-virtual", args.samples, env)
        r1m = run_mode(binary, "scroll-1m", args.scroll_frames, env)

    print(f"Renderer: {r30['meta'].get('renderer', '?')}\n")
    print(f"{'Metric':<32} {'p50 ms':>8} {'p95 ms':>8} {'mean ms':>8}  Notes")
    print("-" * 82)

    def show_op(label, vals, note=""):
        s = sorted(vals)
        print(f"{label:<32} {statistics.median(s):8.2f} {percentile(s, 0.95):8.2f} {statistics.mean(s):8.2f}  {note}")

    show_op("Row hover (30-row)", r30["ops"]["row_hover_30"], f"elements={r30['meta'].get('elements')}")
    show_op("Chart toggle (30-row)", r30["ops"]["chart_toggle_30"], f"elements={r30['meta'].get('elements')}")
    show_op("Menu open (30-row)", r30["ops"]["menu_open_30"], "dropdown overlay")
    show_op(
        "Chart toggle (3,000-row full)",
        r3000["ops"]["chart_toggle_3000"],
        f"elements={r3000['meta'].get('elements')} (non-virtual)",
    )
    show_op(
        "Chart toggle (3,000-row virt)",
        r3000v["ops"]["chart_toggle_3000_virtual"],
        f"elements={r3000v['meta'].get('elements')} (virtual_list)",
    )

    s1m = sorted(r1m["ops"]["scroll_1m"])
    wall_60hz_s = args.scroll_frames / 60.0
    cpu_pct_60hz = (r1m["cpu_s"] / wall_60hz_s) * 100.0
    # Subtract startup overhead roughly using per-frame mean as an upper/lower check
    frame_cpu_pct = (statistics.mean(s1m) / 16.6667) * 100.0
    show_op(
        "1M-row virtual scroll",
        s1m,
        f"elements={r1m['meta'].get('elements')} | 60Hz CPU={cpu_pct_60hz:.1f}% (frame={frame_cpu_pct:.1f}%)",
    )

    print()
    print(f"End physical memory (30-row dashboard):      {r30['rss_bytes'] / 1e6:.1f} MB ({r30['rss_bytes'] / (1024*1024):.1f} MiB)")
    print(f"End physical memory (3,000-row full):        {r3000['rss_bytes'] / 1e6:.1f} MB ({r3000['rss_bytes'] / (1024*1024):.1f} MiB)")
    print(f"End physical memory (3,000-row virtual):     {r3000v['rss_bytes'] / 1e6:.1f} MB ({r3000v['rss_bytes'] / (1024*1024):.1f} MiB)")
    print(f"End physical memory (1M-row virtual scroll): {r1m['rss_bytes'] / 1e6:.1f} MB ({r1m['rss_bytes'] / (1024*1024):.1f} MiB)")


if __name__ == "__main__":
    main()
