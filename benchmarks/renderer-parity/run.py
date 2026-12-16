#!/usr/bin/env python3
"""Run the renderer-parity throughput benchmark (#319, #329) and check for regressions.

Measures four 1200x800 full-repaint scenes of 400 shapes (50x30):
  mode 0: 400 sharp opaque rectangles
  mode 1: 400 rounded rectangles (r = 6)
  mode 2: 400 rounded rectangles + translucent rounded overlay (a = 128, r = 16)
  mode 3: 400 rounded rectangles + translucent sharp scrim (a = 128, r = 0)

Defaults to Metal on macOS (SDL_VIDEODRIVER=cocoa DAGDA_GPU_RENDERER=metal)
and OpenGL on Linux (SDL_VIDEODRIVER=offscreen DAGDA_GPU_RENDERER=opengl).
Pass --software to benchmark the software renderer instead, or --opt=minimal
to match unoptimized `odin test` builds.
"""

import argparse
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BENCH_RE = re.compile(
    r"BENCH renderer=(\S+) mode=(\d+) mean=([0-9.]+) ms median=([0-9.]+) ms "
    r"metal_draws/f=(\d+) gl_copies/f=(\d+) readbacks/f=(\d+)"
)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--software", action="store_true", help="Benchmark the software renderer")
    ap.add_argument("--renderer", default=None, help="Explicit DAGDA_GPU_RENDERER (e.g. metal, opengl)")
    ap.add_argument("--video", default=None, help="Explicit SDL_VIDEODRIVER (e.g. cocoa, offscreen, wayland, dummy)")
    ap.add_argument("--opt", default="speed", choices=("speed", "minimal"), help="Odin optimization level")
    args = ap.parse_args()

    env = dict(os.environ)
    env.setdefault("SDL_AUDIODRIVER", "dummy")
    if args.software:
        env["SDL_VIDEODRIVER"] = args.video or "dummy"
        env.pop("DAGDA_GPU_RENDERER", None)
    else:
        if sys.platform == "darwin":
            env["SDL_VIDEODRIVER"] = args.video or env.get("SDL_VIDEODRIVER", "cocoa")
            env["DAGDA_GPU_RENDERER"] = args.renderer or env.get("DAGDA_GPU_RENDERER", "metal")
        else:
            env["SDL_VIDEODRIVER"] = args.video or env.get("SDL_VIDEODRIVER", "offscreen")
            env["DAGDA_GPU_RENDERER"] = args.renderer or env.get("DAGDA_GPU_RENDERER", "opengl")

    cmd = [
        str(ROOT / "scripts/odin.sh"),
        "test",
        "dagda/sdlhost",
        f"-collection:dagda={ROOT}",
        f"-o:{args.opt}",
        "-define:DAGDA_RENDERER_BENCH=true",
        "-define:ODIN_TEST_INLINE=true",
        "-define:ODIN_TEST_TRACK_MEMORY=false",
        "-define:ODIN_TEST_NAMES=sdlhost.test_renderer_parity_bench",
    ]
    proc = subprocess.run(cmd, cwd=ROOT, env=env, text=True, capture_output=True)
    combined = (proc.stdout or "") + "\n" + (proc.stderr or "")
    rows = []
    for line in combined.splitlines():
        m = BENCH_RE.search(line)
        if m:
            rows.append(m.groups())

    if rows:
        print(f"{'Renderer':<10} {'Mode':<5} {'Mean ms':>9} {'Median ms':>10} {'Metal/f':>8} {'GLcopy/f':>9} {'Read/f':>7}")
        for rname, mode, mean_s, med_s, md, gc, rb in rows:
            print(f"{rname:<10} {mode:<5} {mean_s:>9} {med_s:>10} {md:>8} {gc:>9} {rb:>7}")

    if proc.returncode != 0 or len(rows) != 4:
        sys.stderr.write(combined)
        return proc.returncode or 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
