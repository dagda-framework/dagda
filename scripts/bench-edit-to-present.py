#!/usr/bin/env python3
"""Measure the edit-to-present loop for examples/counter (#185).

Measures every phase of `dagda dev`:
  1. Edit detection + settle (file write -> `dagda dev` begins building)
  2. Rebuild (Odin parse, type-check, LLVM codegen, link)
  3. Stop old app + spawn new process (`DAGDA_DEV_TIMING`)
  4. OS process start (`process_start_ms`)
  5. In-process startup through first present (`sdl_init_ms`, `font_init_ms`,
     `window_init_ms`, `dev_restore_ms`, `appearance_ms`, `first_build_ms`,
     `services_ms`, `first_present_ms`, `total_ms`, `spawn_to_present_ms`)
  6. Total wall-clock edit-to-present

Usage:
  # Real Cocoa window on macOS (or native window on Linux/Windows):
  python3 scripts/bench-edit-to-present.py

  # Headless (CI / non-interactive):
  python3 scripts/bench-edit-to-present.py --video dummy --renderer software

  # Custom trial count or optimisation level:
  python3 scripts/bench-edit-to-present.py --trials 5 --opt minimal
"""

import argparse
import json
import os
import platform
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def parse_kv(line: str) -> dict[str, str]:
    return dict(tok.split("=", 1) for tok in line.split()[1:] if "=" in tok)


def percentile(values: list[float], p: float) -> float:
    ordered = sorted(values)
    idx = max(0, min(len(ordered) - 1, int((len(ordered) * p + 99) // 100) - 1))
    return ordered[idx]


def ensure_cli(repo: Path) -> Path:
    cli = repo / "build" / ("dagda.exe" if os.name == "nt" else "dagda")
    odin = repo / "scripts" / ("odin.ps1" if os.name == "nt" else "odin.sh")
    if not cli.exists():
        cmd = [str(odin), "build", "tools/dagda", "-collection:dagda=.", f"-out:{cli}"]
        if os.name == "nt":
            cmd = ["powershell", "-ExecutionPolicy", "Bypass", "-File", *cmd]
        subprocess.run(cmd, cwd=repo, check=True)
    return cli


def measure_cold_starts(repo: Path, opt: str, video: str | None, renderer: str | None, runs: int, system_fonts: bool) -> list[dict[str, str]]:
    odin = repo / "scripts" / "odin.sh"
    with tempfile.TemporaryDirectory(prefix="dagda-cold-bench-") as d:
        exe = Path(d) / "counter"
        subprocess.run(
            [str(odin), "build", "examples/counter", "-collection:dagda=.", f"-o:{opt}", f"-out:{exe}"],
            cwd=repo,
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        rows = []
        for _ in range(runs):
            env = dict(os.environ, SDL_AUDIODRIVER="dummy", DAGDA_TIMING="1", DAGDA_SPAWN_NS=str(time.time_ns()))
            if video:
                env["SDL_VIDEODRIVER"] = video
            if renderer:
                env["SDL_RENDER_DRIVER"] = renderer
            if system_fonts:
                env["DAGDA_FONT_SYSTEM"] = "1"
            r = subprocess.run(
                [str(exe), "--timing", "--control-stdin"],
                input="quit\n",
                env=env,
                capture_output=True,
                text=True,
                check=True,
            )
            for line in r.stderr.splitlines():
                if line.startswith("DAGDA_TIMING "):
                    rows.append(parse_kv(line))
                    break
        return rows


def measure_dev_loop(cli: Path, repo: Path, opt: str, video: str | None, renderer: str | None, trials: int, system_fonts: bool) -> list[dict[str, float]]:
    results = []
    with tempfile.TemporaryDirectory(prefix="dagda-edit-bench-") as work:
        proj = Path(work) / "counter"
        src = proj / "src"
        src.mkdir(parents=True)
        (proj / "dagda.json").write_text(
            json.dumps({"format": 1, "name": "counter", "package": "src", "dagda": str(repo)})
        )
        main_odin = src / "main.odin"
        shutil.copy(repo / "examples/counter/main.odin", main_odin)

        env = dict(os.environ, SDL_AUDIODRIVER="dummy", DAGDA_TIMING="1")
        if video:
            env["SDL_VIDEODRIVER"] = video
        if renderer:
            env["SDL_RENDER_DRIVER"] = renderer
        if system_fonts:
            env["DAGDA_FONT_SYSTEM"] = "1"

        proc = subprocess.Popen(
            [str(cli), "dev", str(proj), "--opt", opt, "--", "--timing"],
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            text=True,
            start_new_session=True,
        )

        def wait_line(prefix: str, timeout: float = 90.0) -> str:
            deadline = time.monotonic() + timeout
            seen = []
            while time.monotonic() < deadline:
                line = proc.stderr.readline()
                if not line:
                    break
                s = line.rstrip("\n")
                seen.append(s)
                if prefix in s:
                    return s
            raise RuntimeError(f"timed out waiting for {prefix!r}; last stderr:\n" + "\n".join(seen[-20:]))

        try:
            init_line = wait_line("DAGDA_TIMING ")
            init_kv = parse_kv(init_line)
            print(f"Initial start: video={init_kv.get('video')} renderer={init_kv.get('renderer')} total_ms={init_kv.get('total_ms')} spawn_to_present_ms={init_kv.get('spawn_to_present_ms')}")

            for i in range(trials):
                text = main_odin.read_text()
                old = '"Increment"' if i % 2 == 0 else '"Increment!"'
                new = '"Increment!"' if i % 2 == 0 else '"Increment"'
                assert old in text
                t_edit = time.monotonic()
                main_odin.write_text(text.replace(old, new, 1))
                wait_line("dagda dev: building")
                detect_ms = (time.monotonic() - t_edit) * 1000.0
                dev_line = wait_line("DAGDA_DEV_TIMING ")
                startup_line = wait_line("DAGDA_TIMING ")
                edit_to_present_ms = (time.monotonic() - t_edit) * 1000.0

                dkv = parse_kv(dev_line)
                skv = parse_kv(startup_line)
                row = {
                    "detect_ms": detect_ms,
                    "build_ms": float(dkv["build_ms"]),
                    "stop_ms": float(dkv["stop_ms"]),
                    "spawn_ms": float(dkv["spawn_ms"]),
                    "process_start_ms": float(skv["process_start_ms"]),
                    "sdl_init_ms": float(skv["sdl_init_ms"]),
                    "font_init_ms": float(skv["font_init_ms"]),
                    "window_init_ms": float(skv["window_init_ms"]),
                    "dev_restore_ms": float(skv["dev_restore_ms"]),
                    "appearance_ms": float(skv["appearance_ms"]),
                    "first_build_ms": float(skv["first_build_ms"]),
                    "services_ms": float(skv["services_ms"]),
                    "first_present_ms": float(skv["first_present_ms"]),
                    "startup_total_ms": float(skv["total_ms"]),
                    "spawn_to_present_ms": float(skv["spawn_to_present_ms"]),
                    "edit_to_present_ms": edit_to_present_ms,
                }
                results.append(row)
        finally:
            try:
                os.killpg(proc.pid, signal.SIGINT)
            except ProcessLookupError:
                pass
            try:
                proc.wait(timeout=15)
            except subprocess.TimeoutExpired:
                os.killpg(proc.pid, signal.SIGKILL)
                proc.wait(timeout=5)
    return results


def print_summary(title: str, rows: list[dict[str, float]], keys: list[str]) -> None:
    print(f"\n=== {title} (n={len(rows)}) ===")
    print(f"{'Phase':24s} {'min':>9s} {'p50':>9s} {'max':>9s}")
    print("-" * 55)
    for k in keys:
        vals = [float(r[k]) for r in rows]
        print(f"{k:24s} {min(vals):8.2f}ms {percentile(vals, 50):8.2f}ms {max(vals):8.2f}ms")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--trials", type=int, default=5, help="Number of edit-rebuild-present cycles (default: 5)")
    parser.add_argument("--cold-runs", type=int, default=10, help="Number of standalone cold starts (default: 10)")
    parser.add_argument("--opt", default="minimal", choices=["none", "minimal", "size", "speed"])
    parser.add_argument("--video", default=None, help="Override SDL_VIDEODRIVER (e.g. dummy, cocoa, wayland, x11)")
    parser.add_argument("--renderer", default=None, help="Override SDL_RENDER_DRIVER (e.g. software, metal, opengl)")
    parser.add_argument("--system-fonts", action="store_true", help="Force DAGDA_FONT_SYSTEM=1 even on dummy video")
    parser.add_argument("--json-out", type=Path, default=None, help="Write raw measurements to JSON file")
    args = parser.parse_args()

    cli = ensure_cli(ROOT)
    print(f"Host: {platform.system()} {platform.machine()} | opt={args.opt} | video={args.video or 'native'} | renderer={args.renderer or 'default'}")

    cold = measure_cold_starts(ROOT, args.opt, args.video, args.renderer, args.cold_runs, args.system_fonts)
    cold_keys = [
        "process_start_ms", "sdl_init_ms", "font_init_ms", "window_init_ms",
        "appearance_ms", "first_build_ms", "services_ms", "first_present_ms",
        "total_ms", "spawn_to_present_ms",
    ]
    print_summary("Cold start (warmed binary, --control-stdin quit)", cold, cold_keys)

    dev = measure_dev_loop(cli, ROOT, args.opt, args.video, args.renderer, args.trials, args.system_fonts)
    dev_keys = [
        "detect_ms", "build_ms", "stop_ms", "spawn_ms",
        "process_start_ms", "sdl_init_ms", "font_init_ms", "window_init_ms",
        "dev_restore_ms", "appearance_ms", "first_build_ms", "services_ms",
        "first_present_ms", "startup_total_ms", "spawn_to_present_ms",
        "edit_to_present_ms",
    ]
    print_summary("dagda dev edit -> rebuild -> relaunch -> first present", dev, dev_keys)

    if args.json_out:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        args.json_out.write_text(json.dumps({
            "platform": f"{platform.system()}-{platform.machine()}",
            "opt": args.opt,
            "video": args.video or "native",
            "renderer": args.renderer or "default",
            "cold": cold,
            "dev": dev,
        }, indent=2) + "\n")
        print(f"\nWrote raw JSON to {args.json_out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
