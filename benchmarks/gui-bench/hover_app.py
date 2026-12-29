#!/usr/bin/env python3
"""Row hover on the 3,000-row dashboard, through the path a real app takes (Linux).

Runs `gui-bench dashboard-3000-app` in a private headless sway (see
benchmarks/desktop-compare/linux_probe.py), moves the pointer between rows
with the driver's input op, and reads each resulting frame from the perf op:
build, resolve and draw time and the dirty tiles. BENCH_HOVER=style uses the
rows' built-in hover_fill (a paint-only frame); rebuild stores the hovered
row in the app and rebuilds.

    ./scripts/odin.sh build benchmarks/gui-bench -collection:dagda=. -o:speed -out:build/gui-bench
    python3 benchmarks/gui-bench/hover_app.py build/gui-bench [other builds...]
"""
import json
import os
import socket
import statistics as st
import sys
import tempfile
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "desktop-compare"))
import linux_probe as lp


class Driver:
    def __init__(self, path):
        self.s = socket.socket(socket.AF_UNIX)
        self.s.connect(path)
        self.f = self.s.makefile("rb")

    def call(self, req):
        self.s.sendall((json.dumps(req) + "\n").encode())
        return json.loads(self.f.readline())


def run(sway, exe, hover, n=60):
    tmp = tempfile.mkdtemp()
    sock = tmp + "/a.sock"
    app = lp.App(sway, exe, args=["dashboard-3000-app", "--socket", sock], env=[f"BENCH_HOVER={hover}"])
    try:
        app.wait_windows(1, 30)
        while not os.path.exists(sock):
            time.sleep(0.05)
        d = Driver(sock)
        time.sleep(1.5)
        rows = d.call({"op": "inspect", "role": "table.row"})
        els = rows.get("elements") or rows.get("matches") or []
        bounds = [e["bounds"] for e in els[:12]]
        if not bounds:
            raise SystemExit(f"no rows: {list(rows)[:6]}")
        frames = []
        for i in range(n + 5):
            r = bounds[i % len(bounds)]
            before = d.call({"op": "perf", "limit": 1})["frame_count"]
            d.call({"op": "input", "kind": "move", "x": r["x"] + 120, "y": r["y"] + r["height"] / 2})
            t = time.monotonic()
            p = None
            while time.monotonic() - t < 1:
                p = d.call({"op": "perf", "limit": 1})
                if p["frame_count"] > before:
                    break
                time.sleep(0.002)
            if i >= 5:
                frames.append(p["last"])
        return frames
    finally:
        app.stop()


def main():
    exes = sys.argv[1:]
    if not exes:
        raise SystemExit(__doc__)
    s = lp.Sway()
    try:
        for exe in exes:
            for hover in ("style", "rebuild"):
                fr = run(s, exe, hover)
                med = lambda k: st.median(f[k] for f in fr) / 1000
                dirty = st.median(f["dirty_tiles"] for f in fr)
                print(f"{os.path.basename(exe):16} {hover:7} n={len(fr)}: total {med('total_us'):5.2f} ms"
                      f"  build {med('build_us'):5.2f}  layout {med('layout_us'):5.2f}"
                      f"  resolve {med('resolve_us'):5.2f}  draw {med('draw_us'):5.2f}"
                      f"  present {med('present_us'):5.2f}  dirty {dirty:.0f}/{fr[0]['total_tiles']}"
                      f"  paint_only {sum(f['paint_only'] for f in fr)}", flush=True)
    finally:
        s.close()


if __name__ == "__main__":
    main()
