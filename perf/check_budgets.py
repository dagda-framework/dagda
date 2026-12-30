#!/usr/bin/env python3
"""Measure Dagda performance budget metrics and compare against perf/budgets.json (#172).

Usage:
    python3 perf/check_budgets.py --platform linux-x86_64
    python3 perf/check_budgets.py --platform linux-x86_64 --out-json build/perf-budget-results.json
    python3 perf/check_budgets.py --platform linux-x86_64 --repeat 5
    python3 perf/check_budgets.py --platform linux-x86_64 --update-baseline
"""
from __future__ import annotations

import argparse
import json
import math
import os
import platform
import signal
import socket
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_BUDGETS = ROOT / "perf" / "budgets.json"
ODIN_SH = ROOT / "scripts" / "odin.sh"
DEFAULT_BUILD_DIR = ROOT / "build" / "perf-budgets"

COLD_START_RUNS = 9
REBUILD_WARMUP = 5
REBUILD_SAMPLES = 25
SCROLL_BURST_EVENTS = 20
IDLE_SECONDS = 1.0


def headless_env() -> dict[str, str]:
    env = dict(os.environ)
    env["SDL_VIDEODRIVER"] = "dummy"
    env["SDL_AUDIODRIVER"] = "dummy"
    env["NO_AT_BRIDGE"] = "1"
    return env


def git_short_rev() -> str:
    try:
        return subprocess.check_output(
            ["git", "rev-parse", "--short", "HEAD"], cwd=ROOT, text=True
        ).strip()
    except Exception:
        return "unknown"


def build_binary(pkg: str, out: Path, extra_flags: list[str] | None = None) -> Path:
    out.parent.mkdir(parents=True, exist_ok=True)
    cmd = [str(ODIN_SH), "build", pkg, "-collection:dagda=.", f"-out:{out}"]
    if extra_flags:
        cmd.extend(extra_flags)
    subprocess.run(cmd, cwd=ROOT, check=True)
    assert out.is_file(), f"expected built binary at {out}"
    return out


def ensure_client(client_bin: Path) -> Path:
    if client_bin.is_file():
        return client_bin
    return build_binary("examples/dagda-client", client_bin)


def driver_call(client_bin: Path, sock: Path, *args: str, timeout: float = 10.0) -> dict[str, Any]:
    res = subprocess.run(
        [str(client_bin), str(sock), *args],
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    assert res.returncode == 0, (args, res.stdout, res.stderr)
    return json.loads(res.stdout.strip().splitlines()[-1])


def driver_raw(client_bin: Path, sock: Path, payload: dict[str, Any], timeout: float = 10.0) -> dict[str, Any]:
    return driver_call(client_bin, sock, "raw", json.dumps(payload), timeout=timeout)


def unix_driver_request(sock: Path, payload: dict[str, Any], timeout: float = 2.0) -> dict[str, Any]:
    """Send one driver JSON line directly over AF_UNIX (used for low-overhead cold-start timing)."""
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(timeout)
        s.connect(str(sock))
        s.sendall((json.dumps(payload) + "\n").encode("utf-8"))
        buf = bytearray()
        while True:
            chunk = s.recv(65536)
            if not chunk:
                break
            buf.extend(chunk)
            if b"\n" in buf:
                break
    return json.loads(bytes(buf).decode("utf-8").splitlines()[0])


def wait_for_socket(sock: Path, proc: subprocess.Popen, timeout: float = 10.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if sock.exists():
            return
        if proc.poll() is not None:
            raise RuntimeError(f"app exited early with code {proc.returncode}")
        time.sleep(0.002)
    raise TimeoutError(f"timed out waiting for driver socket {sock}")


def stop_proc(proc: subprocess.Popen) -> None:
    if proc.poll() is None:
        try:
            proc.send_signal(signal.SIGTERM)
            proc.wait(timeout=5.0)
        except Exception:
            proc.kill()
            proc.wait(timeout=5.0)


def measure_snap(binary: Path, extra_args: list[str], tmp: Path, tag: str) -> tuple[int, int]:
    png = tmp / f"{tag}.png"
    tree = tmp / f"{tag}.json"
    cmd = [str(binary), *extra_args, "--snap", str(png), "--tree", str(tree)]
    subprocess.run(cmd, cwd=ROOT, env=headless_env(), check=True, timeout=30)
    data = json.loads(tree.read_text(encoding="utf-8"))
    assert data.get("ok") is True, data
    return len(data.get("elements", [])), int(data["frame_serial"])


def wait_for_settled_frame(client_bin: Path, sock: Path, timeout: float = 10.0) -> int:
    """Wait for the first presented frame and let initial SDL startup events settle."""
    deadline = time.monotonic() + timeout
    last_count = 0
    while time.monotonic() < deadline:
        rep = driver_call(client_bin, sock, "perf", "--limit", "1")
        if rep.get("ok") and int(rep.get("frame_count", 0)) >= 1:
            last_count = int(rep["frame_count"])
            break
        time.sleep(0.01)
    assert last_count >= 1, "app never presented its first frame"
    # Allow initial SDL window-exposed / focus startup frames to settle.
    time.sleep(0.15)
    rep2 = driver_call(client_bin, sock, "perf", "--limit", "1")
    assert rep2.get("ok") is True, rep2
    return int(rep2["frame_count"])


def measure_scroll_burst(gui_bench_bin: Path, client_bin: Path, tmp: Path) -> dict[str, Any]:
    sock = tmp / "scroll.sock"
    proc = subprocess.Popen(
        [str(gui_bench_bin), "dashboard-300-app", "--socket", str(sock)],
        cwd=ROOT,
        env=headless_env(),
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
    )
    try:
        wait_for_socket(sock, proc)
        before_count = wait_for_settled_frame(client_bin, sock)

        # Send a fixed burst of wheel events over the 300-row table viewport.
        for _ in range(SCROLL_BURST_EVENTS):
            rep = driver_raw(
                client_bin,
                sock,
                {"op": "input", "kind": "wheel", "x": 640, "y": 550, "dx": 0, "dy": -2},
            )
            assert rep.get("ok") is True, rep

        # Confirm the scroll container (ID_TABLE_SCROLL = 100) actually moved so a
        # no-op scroll cannot falsely pass with zero rebuilds.
        sc = driver_raw(client_bin, sock, {"op": "scroll", "id": 100})
        assert sc.get("ok") is True, sc
        moved_y = float(sc.get("container", {}).get("offset", {}).get("y", 0.0))
        assert moved_y > 0.0, f"scroll burst did not move table scroll container: {sc}"

        after_perf = driver_call(client_bin, sock, "perf", "--limit", "64")
        assert after_perf.get("ok") is True, after_perf
        after_count = int(after_perf["frame_count"])
        frames = after_perf.get("frames", [])
        new_n = max(0, after_count - before_count)
        assert new_n <= len(frames), f"perf ring overflowed during scroll burst ({new_n} > {len(frames)})"
        new_frames = frames[len(frames) - new_n :] if new_n > 0 else []

        rebuilds = sum(1 for f in new_frames if not f.get("paint_only", False))
        scroll_moves = sum(1 for f in new_frames if f.get("paint_only", False) and f.get("scroll_moved", False))
        paint_only = sum(1 for f in new_frames if f.get("paint_only", False) and not f.get("scroll_moved", False))
        return {
            "rebuilds": rebuilds,
            "scroll_moves": scroll_moves,
            "paint_only": paint_only,
            "total_new_frames": new_n,
            "scroll_offset_y": round(moved_y, 2),
        }
    finally:
        stop_proc(proc)
        if proc.stderr is not None:
            proc.stderr.close()


def measure_idle_rebuilds(counter_bin: Path, client_bin: Path, tmp: Path) -> dict[str, Any]:
    sock = tmp / "idle.sock"
    proc = subprocess.Popen(
        [str(counter_bin), "--socket", str(sock)],
        cwd=ROOT,
        env=headless_env(),
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
    )
    try:
        wait_for_socket(sock, proc)
        before_count = wait_for_settled_frame(client_bin, sock)

        time.sleep(IDLE_SECONDS)

        after_perf = driver_call(client_bin, sock, "perf", "--limit", "64")
        assert after_perf.get("ok") is True, after_perf
        after_count = int(after_perf["frame_count"])
        frames = after_perf.get("frames", [])
        new_n = max(0, after_count - before_count)
        new_frames = frames[max(0, len(frames) - new_n) :] if new_n > 0 else []
        rebuilds = sum(1 for f in new_frames if not f.get("paint_only", False))
        return {
            "rebuilds": rebuilds,
            "new_frames": new_n,
        }
    finally:
        stop_proc(proc)
        if proc.stderr is not None:
            proc.stderr.close()


def measure_cold_start_ms(counter_bin: Path, tmp: Path, launches: int = COLD_START_RUNS) -> dict[str, Any]:
    samples_ms: list[float] = []
    env = headless_env()
    for i in range(launches):
        sock = tmp / f"cold-{i}.sock"
        t0 = time.monotonic()
        proc = subprocess.Popen(
            [str(counter_bin), "--socket", str(sock)],
            cwd=ROOT,
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        try:
            deadline = t0 + 10.0
            presented_at: float | None = None
            while time.monotonic() < deadline:
                if proc.poll() is not None:
                    raise RuntimeError(f"counter exited during cold start (rc={proc.returncode})")
                if sock.exists():
                    try:
                        rep = unix_driver_request(sock, {"op": "perf", "limit": 1}, timeout=1.0)
                        if rep.get("ok") and int(rep.get("frame_count", 0)) >= 1:
                            presented_at = time.monotonic()
                            break
                    except OSError:
                        pass
                time.sleep(0.0005)
            assert presented_at is not None, "counter never presented first frame"
            samples_ms.append(round((presented_at - t0) * 1000.0, 2))
        finally:
            stop_proc(proc)
    return {
        "median_ms": round(statistics.median(samples_ms), 2),
        "min_ms": min(samples_ms),
        "max_ms": max(samples_ms),
        "samples_ms": samples_ms,
    }


def measure_counter_rebuild_us(counter_bin: Path, client_bin: Path, tmp: Path) -> dict[str, Any]:
    sock = tmp / "rebuild.sock"
    proc = subprocess.Popen(
        [str(counter_bin), "--socket", str(sock)],
        cwd=ROOT,
        env=headless_env(),
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
    )
    try:
        wait_for_socket(sock, proc)
        for _ in range(REBUILD_WARMUP):
            rep = driver_call(client_bin, sock, "invoke", "2", "activate")
            assert rep.get("ok") is True, rep

        before_perf = driver_call(client_bin, sock, "perf", "--limit", "64")
        before_count = int(before_perf["frame_count"])

        for _ in range(REBUILD_SAMPLES):
            rep = driver_call(client_bin, sock, "invoke", "2", "activate")
            assert rep.get("ok") is True, rep

        after_perf = driver_call(client_bin, sock, "perf", "--limit", "64")
        assert after_perf.get("ok") is True, after_perf
        after_count = int(after_perf["frame_count"])
        frames = after_perf.get("frames", [])
        new_n = max(0, after_count - before_count)
        new_frames = frames[max(0, len(frames) - new_n) :]
        rebuild_us = [
            int(f["build_us"]) + int(f["layout_us"]) + int(f["resolve_us"])
            for f in new_frames
            if not f.get("paint_only", False)
        ]
        assert len(rebuild_us) >= REBUILD_SAMPLES, (
            f"expected at least {REBUILD_SAMPLES} rebuild frames, got {len(rebuild_us)}"
        )
        return {
            "median_us": round(statistics.median(rebuild_us), 2),
            "min_us": min(rebuild_us),
            "max_us": max(rebuild_us),
            "samples_us": rebuild_us,
        }
    finally:
        stop_proc(proc)
        if proc.stderr is not None:
            proc.stderr.close()


def run_measurements(
    *,
    build_dir: Path = DEFAULT_BUILD_DIR,
    only: set[str] | None = None,
    counter_bin: Path | None = None,
    gui_bench_bin: Path | None = None,
    client_bin: Path | None = None,
) -> tuple[dict[str, float | int], dict[str, Any]]:
    want = only or {
        "counter_binary_bytes",
        "counter_snap_elements",
        "counter_snap_frames",
        "gui_bench_300_snap_elements",
        "gui_bench_300_snap_frames",
        "gui_bench_300_scroll_rebuilds",
        "counter_idle_rebuilds",
        "counter_cold_start_ms",
        "counter_rebuild_us",
    }

    need_counter = bool(
        want
        & {
            "counter_binary_bytes",
            "counter_snap_elements",
            "counter_snap_frames",
            "counter_idle_rebuilds",
            "counter_cold_start_ms",
            "counter_rebuild_us",
        }
    )
    need_gui_bench = bool(
        want
        & {
            "gui_bench_300_snap_elements",
            "gui_bench_300_snap_frames",
            "gui_bench_300_scroll_rebuilds",
        }
    )
    need_client = bool(
        want
        & {
            "gui_bench_300_scroll_rebuilds",
            "counter_idle_rebuilds",
            "counter_rebuild_us",
        }
    )

    c_bin = counter_bin
    if need_counter and c_bin is None:
        c_bin = build_binary("examples/counter", build_dir / "counter")

    gb_bin = gui_bench_bin
    if need_gui_bench and gb_bin is None:
        gb_bin = build_binary("benchmarks/gui-bench", build_dir / "gui-bench")

    cli_bin = client_bin
    if need_client:
        cli_bin = ensure_client(cli_bin if cli_bin is not None else (ROOT / "build" / "dagda-client"))

    measured: dict[str, float | int] = {}
    details: dict[str, Any] = {}

    with tempfile.TemporaryDirectory(prefix="dagda-perf-") as td:
        tmp = Path(td)

        if "counter_binary_bytes" in want:
            assert c_bin is not None
            measured["counter_binary_bytes"] = c_bin.stat().st_size

        if want & {"counter_snap_elements", "counter_snap_frames"}:
            assert c_bin is not None
            els, frames = measure_snap(c_bin, [], tmp, "counter")
            if "counter_snap_elements" in want:
                measured["counter_snap_elements"] = els
            if "counter_snap_frames" in want:
                measured["counter_snap_frames"] = frames

        if want & {"gui_bench_300_snap_elements", "gui_bench_300_snap_frames"}:
            assert gb_bin is not None
            els, frames = measure_snap(gb_bin, ["dashboard-300-app"], tmp, "gui-bench-300")
            if "gui_bench_300_snap_elements" in want:
                measured["gui_bench_300_snap_elements"] = els
            if "gui_bench_300_snap_frames" in want:
                measured["gui_bench_300_snap_frames"] = frames

        if "gui_bench_300_scroll_rebuilds" in want:
            assert gb_bin is not None and cli_bin is not None
            sdet = measure_scroll_burst(gb_bin, cli_bin, tmp)
            measured["gui_bench_300_scroll_rebuilds"] = sdet["rebuilds"]
            details["gui_bench_300_scroll_rebuilds"] = sdet

        if "counter_idle_rebuilds" in want:
            assert c_bin is not None and cli_bin is not None
            idet = measure_idle_rebuilds(c_bin, cli_bin, tmp)
            measured["counter_idle_rebuilds"] = idet["rebuilds"]
            details["counter_idle_rebuilds"] = idet

        if "counter_cold_start_ms" in want:
            assert c_bin is not None
            cdet = measure_cold_start_ms(c_bin, tmp)
            measured["counter_cold_start_ms"] = cdet["median_ms"]
            details["counter_cold_start_ms"] = cdet

        if "counter_rebuild_us" in want:
            assert c_bin is not None and cli_bin is not None
            rdet = measure_counter_rebuild_us(c_bin, cli_bin, tmp)
            measured["counter_rebuild_us"] = rdet["median_us"]
            details["counter_rebuild_us"] = rdet

    return measured, details


def compute_limit(entry: dict[str, Any], baseline: float | int) -> float | int:
    kind = entry["kind"]
    if kind == "exact":
        return int(baseline)
    if "margin_pct" in entry:
        return int(math.ceil(float(baseline) * (1.0 + float(entry["margin_pct"]) / 100.0)))
    if "margin_factor" in entry:
        return round(float(baseline) * float(entry["margin_factor"]), 2)
    if "margin_add" in entry:
        return int(baseline) + int(entry["margin_add"])
    return entry["limit"]


def compare_budgets(
    budgets_doc: dict[str, Any],
    platform_key: str,
    measured: dict[str, float | int],
    *,
    only: set[str] | None = None,
) -> tuple[bool, list[dict[str, Any]], list[str]]:
    """Compare measured metric values against the platform's budget entries.

    Returns (all_ok, rows, errors).
    """
    platforms = budgets_doc.get("platforms")
    if not isinstance(platforms, dict) or platform_key not in platforms:
        known = sorted(platforms.keys()) if isinstance(platforms, dict) else []
        return False, [], [f"unknown platform {platform_key!r} (known: {known})"]

    plat = platforms[platform_key]
    entries = plat.get("metrics")
    if not isinstance(entries, list) or not entries:
        return False, [], [f"platform {platform_key!r} has no configured budget metrics"]

    rows: list[dict[str, Any]] = []
    errors: list[str] = []
    all_ok = True

    for entry in entries:
        name = entry["metric"]
        if only is not None and name not in only:
            continue
        kind = entry["kind"]
        baseline = entry["baseline"]
        limit = entry["limit"]
        unit = entry.get("unit", "")

        if name not in measured:
            all_ok = False
            errors.append(f"missing measured metric: {name}")
            rows.append({
                "metric": name,
                "kind": kind,
                "baseline": baseline,
                "limit": limit,
                "measured": None,
                "unit": unit,
                "status": "MISSING",
            })
            continue

        val = measured[name]
        if kind == "exact":
            ok = val == limit
        elif kind in ("count", "timing"):
            ok = float(val) <= float(limit)
        else:
            ok = False
            errors.append(f"unknown budget kind {kind!r} for metric {name}")

        if not ok:
            all_ok = False
        rows.append({
            "metric": name,
            "kind": kind,
            "baseline": baseline,
            "limit": limit,
            "measured": val,
            "unit": unit,
            "status": "PASS" if ok else "FAIL",
        })

    if only is not None:
        known_metrics = {e["metric"] for e in entries}
        for req in sorted(only - known_metrics):
            all_ok = False
            errors.append(f"unknown metric requested in --only: {req}")

    return all_ok, rows, errors


def format_table(rows: list[dict[str, Any]]) -> str:
    headers = ("Metric", "Kind", "Baseline", "Limit", "Measured", "Unit", "Status")
    str_rows = [
        (
            r["metric"],
            r["kind"],
            str(r["baseline"]),
            f"== {r['limit']}" if r["kind"] == "exact" else f"<= {r['limit']}",
            "-" if r["measured"] is None else str(r["measured"]),
            r["unit"],
            r["status"],
        )
        for r in rows
    ]
    widths = [max(len(h), *(len(row[i]) for row in str_rows)) for i, h in enumerate(headers)] if str_rows else [len(h) for h in headers]
    sep = "  "
    lines = [
        sep.join(h.ljust(widths[i]) for i, h in enumerate(headers)),
        sep.join("-" * widths[i] for i in range(len(headers))),
    ]
    for row in str_rows:
        lines.append(sep.join(row[i].ljust(widths[i]) for i in range(len(headers))))
    return "\n".join(lines)


def update_baselines(
    budgets_doc: dict[str, Any],
    platform_key: str,
    measured: dict[str, float | int],
    *,
    commit: str,
    runner: str | None = None,
    measured_runs: int | None = None,
) -> dict[str, Any]:
    plat = budgets_doc["platforms"][platform_key]
    plat["baseline_commit"] = commit
    if runner:
        plat["runner"] = runner
    if measured_runs is not None:
        plat["measured_runs"] = measured_runs
    for entry in plat["metrics"]:
        name = entry["metric"]
        if name in measured:
            val = measured[name]
            entry["baseline"] = val
            entry["limit"] = compute_limit(entry, val)
    return budgets_doc


def detect_default_platform() -> str:
    sysname = platform.system().lower()
    machine = platform.machine().lower()
    if sysname == "linux" and machine in ("x86_64", "amd64"):
        return "linux-x86_64"
    if sysname == "darwin" and machine in ("arm64", "aarch64"):
        return "macos-arm64"
    if sysname == "windows" and machine in ("amd64", "x86_64"):
        return "windows-x64"
    return f"{sysname}-{machine}"


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--budgets", type=Path, default=DEFAULT_BUDGETS)
    ap.add_argument("--platform", default=detect_default_platform())
    ap.add_argument("--out-json", type=Path)
    ap.add_argument("--update-baseline", action="store_true")
    ap.add_argument("--repeat", type=int, default=1, help="run full measurement N times and report median + spread")
    ap.add_argument("--only", help="comma-separated subset of metric names to measure and check")
    ap.add_argument("--counter-bin", type=Path, help="use a prebuilt examples/counter binary")
    ap.add_argument("--gui-bench-bin", type=Path, help="use a prebuilt benchmarks/gui-bench binary")
    ap.add_argument("--client-bin", type=Path, help="use a prebuilt examples/dagda-client binary")
    args = ap.parse_args(argv)

    if args.repeat < 1:
        print("--repeat must be >= 1", file=sys.stderr)
        return 2

    only_set = {s.strip() for s in args.only.split(",") if s.strip()} if args.only else None
    budgets_doc = json.loads(args.budgets.read_text(encoding="utf-8"))
    if args.platform not in budgets_doc.get("platforms", {}):
        known = sorted(budgets_doc.get("platforms", {}).keys())
        print(f"ERROR: unknown platform {args.platform!r} (known: {known})", file=sys.stderr)
        return 2

    t_start = time.monotonic()
    runs: list[dict[str, float | int]] = []
    last_details: dict[str, Any] = {}
    for _ in range(args.repeat):
        m, d = run_measurements(
            only=only_set,
            counter_bin=args.counter_bin,
            gui_bench_bin=args.gui_bench_bin,
            client_bin=args.client_bin,
        )
        runs.append(m)
        last_details = d

    measured: dict[str, float | int] = {}
    spread: dict[str, dict[str, Any]] = {}
    for name in runs[0]:
        vals = [r[name] for r in runs]
        med = statistics.median(vals)
        if all(isinstance(v, int) for v in vals) and float(med).is_integer():
            measured[name] = int(med)
        else:
            measured[name] = round(float(med), 2)
        spread[name] = {
            "median": measured[name],
            "min": min(vals),
            "max": max(vals),
            "runs": vals,
        }

    elapsed_s = round(time.monotonic() - t_start, 2)

    if args.update_baseline:
        update_baselines(
            budgets_doc,
            args.platform,
            measured,
            commit=git_short_rev(),
            measured_runs=args.repeat if args.repeat > 1 else None,
        )
        args.budgets.write_text(json.dumps(budgets_doc, indent=2) + "\n", encoding="utf-8")
        print(f"Updated baselines in {args.budgets} for {args.platform} (commit {git_short_rev()})")

    all_ok, rows, errors = compare_budgets(budgets_doc, args.platform, measured, only=only_set)

    print(f"Dagda performance budgets ({args.platform}, commit {git_short_rev()}, {elapsed_s:.2f}s):")
    print(format_table(rows))
    if args.repeat > 1:
        print(f"\nRepeat spread ({args.repeat} runs):")
        for name, sp in spread.items():
            print(f"  {name}: median={sp['median']} min={sp['min']} max={sp['max']} runs={sp['runs']}")
    for err in errors:
        print(f"ERROR: {err}", file=sys.stderr)

    result_payload = {
        "platform": args.platform,
        "commit": git_short_rev(),
        "elapsed_s": elapsed_s,
        "repeat": args.repeat,
        "ok": all_ok,
        "rows": rows,
        "errors": errors,
        "measured": measured,
        "spread": spread,
        "details": last_details,
    }
    if args.out_json is not None:
        args.out_json.parent.mkdir(parents=True, exist_ok=True)
        args.out_json.write_text(json.dumps(result_payload, indent=2) + "\n", encoding="utf-8")

    return 0 if all_ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
