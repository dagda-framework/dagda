#!/usr/bin/env python3
"""Painted position of a spring interrupted mid-transition (GH #301).

examples/spring-switch draws a switch whose knob moves 16 logical pixels on a
position spring. A solid 6x6 magenta square rides on the knob with the same
spring. The test reads the knob's painted position from that square's fully
covered pixels, so it does not depend on how the knob's anti-aliased outline
is rasterized (#300).

With the host clock driven (--driven-clock) and reduced motion off, each run:
  1. captures the knob at its off position, toggles it on and advances the
     clock in fixed 16 ms steps, capturing every step, until the knob is at
     least halfway out; some sample must fall strictly between the endpoints;
  2. at that sample toggles it off without advancing the clock, checks that the
     clock still reads the same time and captures again: the knob must be where
     it was;
  3. advances through the return, requiring a sample strictly between the
     origin and the reversal point, and checks that the knob settles at its
     original position.
Every sample's painted position must also match the bounds the driver reports
for the marker. A second run from a fresh process with the same inputs must
produce the same positions and byte-identical captures, frame by frame.

The same checks then run against two deliberately broken variants of the app,
`--knob-motion none` (no transition: the knob jumps to each endpoint) and
`--knob-motion snap-back` (animates out, jumps home when toggled off). Both must
fail, which shows that a snapped transition does not pass.

Runs on SDL_VIDEODRIVER=dummy and offscreen on Linux, dummy elsewhere.
"""

import hashlib
import json
import os
import queue
import struct
import subprocess
import sys
import tempfile
import threading
import time
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ODIN_SH = ROOT / "scripts" / "odin.sh"
EXE = ".exe" if os.name == "nt" else ""

# Geometry from examples/spring-switch/main.odin, in logical pixels.
CANVAS_W = 240
MARKER = 6
MARKER_RGB = (255, 0, 255)
ORIGIN_X = 102 + (18 - MARKER) / 2  # marker left edge with the switch off
TRAVEL = 16
ON_X = ORIGIN_X + TRAVEL

STEP_MS = 16
MAX_OUT_STEPS = 40
MAX_BACK_STEPS = 120
# Positions are read from whole device pixels, so a sample counts as strictly
# between two positions only when it is more than one pixel from each, and two
# readings of the same geometry may differ by up to one pixel.
RASTER = 1.0


def odin_cmd() -> list[str]:
    if os.environ.get("ODIN"):
        return [os.environ["ODIN"]]
    if os.name == "nt":
        return ["odin"]
    return [str(ODIN_SH)]


def read_png_rgb(data: bytes):
    """Minimal dependency-free PNG decoder (8-bit RGB/RGBA, non-interlaced)."""
    assert data[:8] == b"\x89PNG\r\n\x1a\n", "not a PNG"
    pos = 8
    w = h = bit_depth = color_type = 0
    idat = bytearray()
    while pos < len(data):
        length, ctype = struct.unpack(">I4s", data[pos : pos + 8])
        chunk = data[pos + 8 : pos + 8 + length]
        pos += 12 + length
        if ctype == b"IHDR":
            w, h, bit_depth, color_type, _, _, interlace = struct.unpack(">IIBBBBB", chunk)
            assert interlace == 0, "interlaced PNG"
        elif ctype == b"IDAT":
            idat.extend(chunk)
        elif ctype == b"IEND":
            break
    assert bit_depth == 8 and color_type in (2, 6), f"unsupported PNG format: {bit_depth}/{color_type}"
    bpp = 3 if color_type == 2 else 4
    raw = zlib.decompress(bytes(idat))
    stride = w * bpp
    out = bytearray(w * h * 3)
    prev = bytearray(stride)
    idx = 0
    for y in range(h):
        flt = raw[idx]
        idx += 1
        row = bytearray(raw[idx : idx + stride])
        idx += stride
        if flt == 1:
            for i in range(bpp, stride):
                row[i] = (row[i] + row[i - bpp]) & 0xFF
        elif flt == 2:
            for i in range(stride):
                row[i] = (row[i] + prev[i]) & 0xFF
        elif flt == 3:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                row[i] = (row[i] + ((a + prev[i]) >> 1)) & 0xFF
        elif flt == 4:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pred = a if pa <= pb and pa <= pc else (b if pb <= pc else c)
                row[i] = (row[i] + pred) & 0xFF
        else:
            assert flt == 0, f"bad PNG filter {flt}"
        for x in range(w):
            o = (y * w + x) * 3
            out[o : o + 3] = row[x * bpp : x * bpp + 3]
        prev = row
    return w, h, out


def marker_left(png: bytes) -> float:
    """Painted left edge of the marker in logical pixels, from its fully covered pixels.

    Only pixels of exactly the marker colour count, so blended boundary pixels
    are ignored. They must form one solid rectangle of the marker's size (to
    within a pixel), which rules out a stray pixel of the same colour."""
    w, h, rgb = read_png_rgb(png)
    scale = w / CANVAS_W
    xs, ys = [], []
    for y in range(h):
        base = y * w * 3
        for x in range(w):
            o = base + x * 3
            if rgb[o] == MARKER_RGB[0] and rgb[o + 1] == MARKER_RGB[1] and rgb[o + 2] == MARKER_RGB[2]:
                xs.append(x)
                ys.append(y)
    assert xs, "marker not painted"
    x0, x1, y0, y1 = min(xs), max(xs), min(ys), max(ys)
    bw, bh = x1 - x0 + 1, y1 - y0 + 1
    assert len(xs) == bw * bh, f"marker pixels are not one solid rectangle ({len(xs)} in {bw}x{bh})"
    size = MARKER * scale
    assert abs(bw - size) <= 1 and abs(bh - size) <= 1, f"marker painted {bw}x{bh}, expected {size:g}"
    centre = (x0 + x1 + 1) / 2 / scale
    return centre - MARKER / 2


def start_reader(stream) -> queue.Queue:
    q: queue.Queue = queue.Queue()

    def _pump() -> None:
        try:
            for raw in iter(stream.readline, b""):
                q.put(raw.decode("utf-8", errors="replace").strip())
        finally:
            q.put(None)

    threading.Thread(target=_pump, daemon=True).start()
    return q


def wait_ready(proc, q: queue.Queue, timeout: float = 15.0) -> None:
    deadline = time.monotonic() + timeout
    seen = []
    while time.monotonic() < deadline:
        try:
            line = q.get(timeout=0.1)
        except queue.Empty:
            if proc.poll() is not None:
                raise AssertionError(f"app exited early ({proc.returncode}): {proc.stderr.read().decode(errors='replace')}")
            continue
        if line is None:
            raise AssertionError(f"EOF before READY; saw {seen}")
        if line == "READY":
            return
        seen.append(line)
    raise AssertionError(f"timed out waiting for READY; saw {seen}")


class App:
    def __init__(self, app_bin: Path, client_bin: Path, td: Path, video_driver: str, motion: str, tag: str):
        self.client_bin = client_bin
        self.td = td
        self.tag = tag
        self.sock = str(td / f"{tag}.sock")
        self.n = 0
        env = os.environ.copy()
        env["SDL_VIDEODRIVER"] = video_driver
        env["SDL_AUDIODRIVER"] = "dummy"
        env["SDL_RENDER_DRIVER"] = "software"
        env["NO_AT_BRIDGE"] = "1"
        env.pop("DAGDA_REDUCED_MOTION", None)
        self.proc = subprocess.Popen(
            [str(app_bin), "--socket", self.sock, "--driven-clock", "--knob-motion", motion],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        )
        wait_ready(self.proc, start_reader(self.proc.stdout))

    def call(self, *args: str) -> dict:
        p = subprocess.run([str(self.client_bin), self.sock, *args], capture_output=True, text=True, encoding="utf-8", timeout=10.0)
        assert p.returncode == 0, (args, p.stdout, p.stderr)
        r = json.loads(p.stdout.strip())
        assert r.get("ok") is True, (args, r)
        return r

    def now(self) -> int:
        return self.call("clock", "now")["now_ms"]

    def sample(self, label: str) -> dict:
        """Capture the window and read the marker's painted and reported positions."""
        self.n += 1
        out = self.td / f"{self.tag}-{self.n:03d}-{label}.png"
        self.call("capture", "--out", str(out))
        png = out.read_bytes()
        bounds = {e["role"]: e["bounds"] for e in self.call("inspect")["elements"]}
        reported = bounds["switch.marker"]["x"]
        knob = bounds["switch.knob"]["x"]
        # The marker is only a stand-in if it moves with the knob.
        assert abs(reported - (knob + (18 - MARKER) / 2)) < 0.01, f"marker at {reported} is not centred on the knob at {knob}"
        return {"label": label, "t": self.now(), "x": marker_left(png), "reported": reported, "png": hashlib.sha256(png).hexdigest()}

    def close(self) -> None:
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=5.0)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=5.0)


def between(x: float, a: float, b: float) -> bool:
    lo, hi = min(a, b), max(a, b)
    return lo + RASTER < x < hi - RASTER


def interrupted_run(app: App) -> dict:
    """Drive one fresh app through out, reverse and return. Never asserts on
    the motion itself, so a broken app still produces a trace to check."""
    run = {"origin": app.sample("origin"), "out": [], "back": []}
    app.call("invoke", "1", "activate")
    for _ in range(MAX_OUT_STEPS):
        app.call("clock", f"+{STEP_MS}")
        s = app.sample("out")
        run["out"].append(s)
        # Reverse at the first sample at least halfway out, so the return
        # leg has room for intermediate samples. A knob that jumps to the
        # end reverses there, and fails the outward check below.
        if s["x"] >= ORIGIN_X + TRAVEL / 2:
            break
    run["before"] = run["out"][-1]
    app.call("invoke", "1", "activate")
    run["after"] = app.sample("reversed")
    for _ in range(MAX_BACK_STEPS):
        r = app.call("clock", f"+{STEP_MS}")
        run["back"].append(app.sample("back"))
        if r["active_transitions"] == 0:
            break
    settle = app.call("clock", "settle")
    run["settled_clock"] = settle.get("settled")
    run["settled"] = app.sample("settled")
    return run


def check(run: dict) -> list[str]:
    """Every #301 acceptance check on one run; returns the failures."""
    fails = []
    origin = run["origin"]["x"]
    if abs(origin - ORIGIN_X) > RASTER:
        fails.append(f"origin: knob painted at {origin:g}, expected {ORIGIN_X:g}")

    out_mid = [s for s in run["out"] if between(s["x"], ORIGIN_X, ON_X)]
    if not out_mid:
        xs = [round(s["x"], 2) for s in run["out"]]
        fails.append(f"outward: no sample strictly between {ORIGIN_X:g} and {ON_X:g}; painted {xs}")

    before, after = run["before"], run["after"]
    if after["t"] != before["t"]:
        fails.append(f"retarget: clock moved from {before['t']} to {after['t']} ms while toggling")
    if abs(after["x"] - before["x"]) > RASTER:
        fails.append(f"retarget: knob jumped from {before['x']:g} to {after['x']:g} at {after['t']} ms")

    turn = before["x"]
    back_mid = [s for s in run["back"] if between(s["x"], ORIGIN_X, turn)]
    if not back_mid:
        xs = [round(s["x"], 2) for s in run["back"]]
        fails.append(f"return: no sample strictly between {ORIGIN_X:g} and the reversal at {turn:g}; painted {xs}")

    if run["settled_clock"] is not True:
        fails.append("settle: transitions did not settle")
    for s in (run["settled"], run["back"][-1] if run["back"] else run["settled"]):
        if abs(s["x"] - ORIGIN_X) > RASTER or abs(s["reported"] - ORIGIN_X) > 0.01:
            fails.append(f"settle: knob ended at {s['x']:g} (reported {s['reported']:g}), expected {ORIGIN_X:g}")
            break

    for s in [run["origin"], *run["out"], after, *run["back"], run["settled"]]:
        if abs(s["x"] - s["reported"]) > RASTER:
            fails.append(f"paint: marker painted at {s['x']:g} but reported at {s['reported']:g} ({s['label']}, {s['t']} ms)")
            break
    return fails


def trace(run: dict) -> list[tuple]:
    return [(s["label"], s["t"], s["x"], s["reported"], s["png"]) for s in [run["origin"], *run["out"], run["after"], *run["back"], run["settled"]]]


def drive(app_bin: Path, client_bin: Path, td: Path, drv: str, motion: str, tag: str) -> dict:
    app = App(app_bin, client_bin, td, drv, motion, tag)
    try:
        return interrupted_run(app)
    finally:
        app.close()


def run_backend(app_bin: Path, client_bin: Path, drv: str) -> None:
    with tempfile.TemporaryDirectory(prefix=f"dagda-spring-{drv}-") as td:
        td_path = Path(td)
        first = drive(app_bin, client_bin, td_path, drv, "spring", "a")
        fails = check(first)
        assert not fails, f"[{drv}] spring run failed:\n  " + "\n  ".join(fails)
        second = drive(app_bin, client_bin, td_path, drv, "spring", "b")
        assert check(second) == [], check(second)
        ta, tb = trace(first), trace(second)
        assert len(ta) == len(tb), f"[{drv}] runs took {len(ta)} and {len(tb)} samples"
        for i, (sa, sb) in enumerate(zip(ta, tb)):
            assert sa == sb, f"[{drv}] sample {i} differs between fresh runs: {sa[:4]} vs {sb[:4]}"
        outs = ", ".join(f"{s['x']:g}@{s['t']}" for s in first["out"])
        backs = ", ".join(f"{s['x']:g}@{s['t']}" for s in first["back"][:8])
        print(f"PASS [{drv}] spring: origin {first['origin']['x']:g}; out {outs}; "
              f"reversed at {first['after']['t']} ms: {first['before']['x']:g} -> {first['after']['x']:g}; "
              f"back {backs} ...; settled {first['settled']['x']:g} at {first['settled']['t']} ms")
        print(f"PASS [{drv}] second fresh run matches frame by frame ({len(ta)} samples, captures byte-identical)")

        for motion, expect in (("none", "outward:"), ("snap-back", "retarget:")):
            fails = check(drive(app_bin, client_bin, td_path, drv, motion, motion))
            assert any(f.startswith(expect) for f in fails), f"[{drv}] --knob-motion {motion} passed the checks: {fails}"
            print(f"PASS [{drv}] snapped transition (--knob-motion {motion}) is caught: " + "; ".join(f.split(";")[0] for f in fails))


def main() -> int:
    backends = ["dummy", "offscreen"] if sys.platform.startswith("linux") else ["dummy"]
    with tempfile.TemporaryDirectory(prefix="dagda-spring-bin-") as td:
        td_path = Path(td)
        app_bin = td_path / f"spring-switch{EXE}"
        client_bin = td_path / f"dagda-client{EXE}"
        for pkg, out in (("examples/spring-switch", app_bin), ("examples/dagda-client", client_bin)):
            subprocess.check_call([*odin_cmd(), "build", pkg, "-collection:dagda=.", f"-out:{out}"], cwd=ROOT)
        for drv in backends:
            run_backend(app_bin, client_bin, drv)
    return 0


if __name__ == "__main__":
    sys.exit(main())
