#!/usr/bin/env python3
"""Pixel regression for smooth filled ellipses and rounded rectangles (GH #300).

examples/smooth-curves draws a 38 x 22 rounded track (radius 11) and an 18 x 18
ellipse knob on a 320 x 200 logical canvas, off (dark track) and on (blue
track, knob moved 16 logical pixels). The test renders both states with
sdlhost.render_png at output scale 1 and 2, and in a window with --snap on
SDL_VIDEODRIVER=dummy and offscreen (Linux; dummy elsewhere), then checks
every pixel in and around the switch against coverage computed here from the
geometry alone:

  * Pixels wholly outside the track's declared bounds keep the background
    colour exactly.
  * Pixels fully inside a shape keep its colour exactly: the track colour,
    and the knob colour where the knob covers the track.
  * Partially covered pixels on the track's rounded ends (against the
    canvas) and on the knob's outline (against the track) blend the two
    colours in proportion to coverage. Each must be within EDGE_TOLERANCE
    of the expected blend, and every curved edge must contain blended
    pixels, so a solid outline that steps between whole pixels fails.
"""

import math
import os
import struct
import subprocess
import sys
import tempfile
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
ODIN_SH = ROOT / "scripts" / "odin.sh"
EXE = ".exe" if os.name == "nt" else ""

# Geometry and colours from examples/smooth-curves/main.odin (logical px).
CANVAS = (320, 200)
BACKGROUND = (28, 30, 36)
TRACK_OFF = (60, 64, 76)
TRACK_ON = (40, 110, 220)
KNOB_FILL = (245, 246, 250)
TRACK = (141, 89, 38, 22)
KNOB_X, KNOB_Y, KNOB, TRAVEL = 143, 91, 18, 16

# The renderer samples coverage exactly across a row and at 16 lines down
# it, then rounds through 8-bit alpha; measured edges land within about 3
# levels of the coverage computed here. A stair-stepped edge is off by up to
# half the contrast at a curve (over 90 levels for the knob on the track).
EDGE_TOLERANCE = 8
SUPERSAMPLE = 16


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


class Shapes:
    """The switch in device pixels at one output scale."""

    def __init__(self, scale: int, on: bool):
        self.scale = scale
        tx, ty, tw, th = (v * scale for v in TRACK)
        self.track = (tx, ty, tw, th)
        self.radius = th / 2
        r = KNOB * scale / 2
        self.knob_c = ((KNOB_X + (TRAVEL if on else 0)) * scale + r, KNOB_Y * scale + r)
        self.knob_r = r
        self.track_color = TRACK_ON if on else TRACK_OFF

    def track_distance(self, x: float, y: float) -> float:
        """Signed distance from (x, y) to the track outline (negative inside)."""
        tx, ty, tw, th = self.track
        rad = self.radius
        cx = min(max(x, tx + rad), tx + tw - rad)
        cy = min(max(y, ty + rad), ty + th - rad)
        return math.hypot(x - cx, y - cy) - rad

    def knob_distance(self, x: float, y: float) -> float:
        return math.hypot(x - self.knob_c[0], y - self.knob_c[1]) - self.knob_r

    def coverage(self, distance, px: int, py: int) -> tuple[float, bool]:
        """Fraction of pixel (px, py) inside a convex shape, and whether that
        is exact: 0 when the centre is more than half a diagonal outside, 1
        when all four corners are inside, otherwise a supersampled estimate."""
        if distance(px + 0.5, py + 0.5) >= math.sqrt(0.5):
            return 0.0, True
        if all(distance(px + cx, py + cy) <= 0 for cx in (0, 1) for cy in (0, 1)):
            return 1.0, True
        n = SUPERSAMPLE
        inside = sum(1 for i in range(n) for j in range(n) if distance(px + (i + 0.5) / n, py + (j + 0.5) / n) < 0)
        return inside / (n * n), False


def blend(under, over, a):
    return tuple(u * (1 - a) + o * a for u, o in zip(under, over))


def check_image(png: bytes, scale: int, on: bool, label: str) -> list[str]:
    w, h, rgb = read_png_rgb(png)
    assert (w, h) == (CANVAS[0] * scale, CANVAS[1] * scale), f"{label}: {w}x{h}"
    sh = Shapes(scale, on)
    tx, ty, tw, th = sh.track
    fails = []
    worst = 0.0
    blended = {"track-left": 0, "track-right": 0, "knob-left": 0, "knob-right": 0}
    margin = 3 * scale
    for py in range(int(ty) - margin, int(ty + th) + margin):
        for px in range(int(tx) - margin, int(tx + tw) + margin):
            o = (py * w + px) * 3
            got = tuple(rgb[o : o + 3])
            if not (tx <= px + 1 and px < tx + tw and ty <= py + 1 and py < ty + th):
                if got != BACKGROUND:
                    fails.append(f"{label}: ({px},{py}) outside the bounds is {got}, not the background")
                continue
            ct, ct_exact = sh.coverage(sh.track_distance, px, py)
            ck, ck_exact = sh.coverage(sh.knob_distance, px, py)
            if ct_exact and ct == 1.0 and ck_exact:
                want = KNOB_FILL if ck == 1.0 else sh.track_color
                if got != want:
                    fails.append(f"{label}: interior ({px},{py}) is {got}, expected {want}")
                continue
            want = blend(blend(BACKGROUND, sh.track_color, ct), KNOB_FILL, ck)
            err = max(abs(g - e) for g, e in zip(got, want))
            worst = max(worst, err)
            if err > EDGE_TOLERANCE:
                fails.append(f"{label}: edge ({px},{py}) track {ct:.2f} knob {ck:.2f} is {got}, expected {tuple(round(v) for v in want)}")
            # Count blended pixels per curved edge: strictly between the
            # two colours either side, not just near the expected value.
            if 0.15 < ck < 0.85 and ct == 1.0:
                side = "knob-left" if px < sh.knob_c[0] else "knob-right"
                if got not in (KNOB_FILL, sh.track_color):
                    blended[side] += 1
            elif 0.15 < ct < 0.85 and ck == 0.0 and ty + sh.radius * 0.3 < py + 0.5 < ty + th - sh.radius * 0.3:
                side = "track-left" if px < tx + tw / 2 else "track-right"
                if got not in (BACKGROUND, sh.track_color):
                    blended[side] += 1
    for side, n in blended.items():
        if n < 2 * scale:
            fails.append(f"{label}: the {side} curve has {n} blended pixels; its outline steps between whole pixels")
    return fails, worst, blended


def main() -> int:
    backends = ["dummy", "offscreen"] if sys.platform.startswith("linux") else ["dummy"]
    with tempfile.TemporaryDirectory(prefix="dagda-curves-") as td:
        td_path = Path(td)
        app = td_path / f"smooth-curves{EXE}"
        subprocess.check_call([*odin_cmd(), "build", "examples/smooth-curves", "-collection:dagda=.", f"-out:{app}"], cwd=ROOT)
        env = {k: v for k, v in os.environ.items() if k not in ("SDL_VIDEODRIVER", "SDL_RENDER_DRIVER")}
        env["SDL_AUDIODRIVER"] = "dummy"
        out = td_path / "export"
        out.mkdir()
        subprocess.run([str(app), "--export", str(out)], env=env, check=True, capture_output=True, timeout=60)
        images = []
        for on in (False, True):
            state = "on" if on else "off"
            for scale in (1, 2):
                images.append((f"render_png {state} scale {scale}", (out / f"switch-{state}-{scale}x.png").read_bytes(), scale, on))
            for drv in backends:
                snap = td_path / f"snap-{drv}-{state}.png"
                args = [str(app), "--snap", str(snap)] + (["--on"] if on else [])
                subprocess.run(args, env=dict(env, SDL_VIDEODRIVER=drv), check=True, capture_output=True, timeout=60)
                images.append((f"--snap {drv} {state}", snap.read_bytes(), 1, on))
        failed = False
        for label, png, scale, on in images:
            fails, worst, blended = check_image(png, scale, on, label)
            if fails:
                failed = True
                print(f"FAIL {label}:\n  " + "\n  ".join(fails[:12]) + (f"\n  ... {len(fails) - 12} more" if len(fails) > 12 else ""))
            else:
                print(f"PASS {label}: interiors and background exact, edges within {worst:.1f} of coverage, blended pixels per curve {blended}")
        return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
